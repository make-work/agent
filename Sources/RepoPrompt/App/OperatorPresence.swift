import AppKit
import Combine
import KeyboardShortcuts
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct OperatorPresencePreferences: Equatable {
    enum Scope: String { case overseersAndOptedIn, allAgents }
    enum Mode: String, CaseIterable { case auto, on, off }

    static let scopeKey = "agentModeOperatorPresenceScope"
    static let inactivityKey = "agentModeOperatorPresenceInactivityMinutes"
    static let announcesAwayKey = "agentModeOperatorPresenceAnnounceAutomaticAway"
    static let sessionModesKey = "agentModeOperatorPresenceSessionModes"
    static let defaultInactivityMinutes = 25

    let scope: Scope
    /// Nil means Never.
    let inactivityMinutes: Int?
    let announcesAway: Bool

    init(_ defaults: UserDefaults) {
        scope = Scope(rawValue: defaults.string(forKey: Self.scopeKey) ?? "") ?? .overseersAndOptedIn
        let minutes = Self.normalizedMinutes(defaults.object(forKey: Self.inactivityKey) as? Int)
        inactivityMinutes = minutes == 0 ? nil : minutes
        announcesAway = defaults.bool(forKey: Self.announcesAwayKey)
    }

    static func normalizedMinutes(_ stored: Int?) -> Int {
        guard let stored, stored == 0 || OperatorPresenceAnnouncement.inactivityMinutes.contains(stored) else { return defaultInactivityMinutes }
        return stored
    }

    /// Nil when stored data is not a mode map. It is never replaced, and no chat shares presence.
    static func sessionModes(in defaults: UserDefaults) -> [String: String]? {
        guard let stored = defaults.object(forKey: sessionModesKey) else { return [:] }
        return stored as? [String: String]
    }

    /// Nil when stored data cannot be interpreted. Such a chat never shares.
    static func mode(for sessionID: UUID, in modes: [String: String]?) -> Mode? {
        guard let modes else { return nil }
        return modes[sessionID.uuidString].map(Mode.init) ?? .auto
    }
}

@MainActor
protocol OperatorPresenceReading: AnyObject {
    var state: String { get }
}

/// The one live presence owner. Only targeted external commands override the shared status.
/// It is informational: it grants nothing, and it is never persisted.
@MainActor
final class OperatorPresenceCoordinator: ObservableObject {
    typealias Endpoint = DomainAgentSessionLinkEndpointIdentity

    /// Evidence for one current writer. It holds no window, host or session.
    struct Carrier {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let endpoint: Endpoint
        weak var runtime: AgentSessionLinkExecutionRuntime?
        /// Canonical open-tab read for a writer that no pane presents. Nil when it is unknown.
        var openTab: @MainActor () async -> (isOpen: Bool, revision: UInt64)? = { nil }
        var stillCarriesOpenTab: @MainActor (UInt64) -> Bool = { _ in false }
        /// The project's saved tabs, active first.
        var projectTabs: @MainActor () -> [UUID] = { [] }
        /// Runtime-isolated async equivalents used by live hosts so `@MainActor` never calls
        /// `@AgentSessionActor` workspace activation synchronously.
        var asyncStillCarriesOpenTab: (@Sendable (UInt64) async -> Bool)?
        var asyncProjectTabs: (@Sendable () async -> [UUID])?
        var sessionIdentity: ObjectIdentifier?
        var initialMonitorProps: AgentMonitorPillProps?
    }

    enum Resolution {
        case live(Carrier)
        /// The claim may return unchanged. Suppress sharing but keep its deadline.
        case suspended
        case gone
    }

    /// One shared deadline and sleeper. Targeted CLI commands get a private lease until the next global choice.
    @MainActor
    fileprivate final class Lease {
        var lastActivity: ContinuousClock.Instant?
        var deadline: ContinuousClock.Instant?
        var timer: Task<Void, Never>?
        private nonisolated let value = OSAllocatedUnfairLock<(here: Bool, deadline: ContinuousClock.Instant?)>(initialState: (false, nil))

        deinit { timer?.cancel() }

        func publish() {
            let snapshot = (here: lastActivity != nil, deadline: deadline)
            value.withLock { $0 = snapshot }
        }

        nonisolated func state(at now: ContinuousClock.Instant) -> OperatorPresenceState {
            value.withLock { status in
                status.here && (status.deadline.map { now < $0 } ?? true) ? .here : .away
            }
        }
    }

    @MainActor
    final class Record: OperatorPresenceReading {
        let carrier: Carrier
        let sessionID: UUID
        fileprivate let now: () -> ContinuousClock.Instant
        fileprivate var lease: Lease
        /// A suspended provider start must still see a change away and back on its source chat.
        private nonisolated let generationValue: OSAllocatedUnfairLock<UInt64>
        fileprivate(set) nonisolated var generation: UInt64 {
            get { generationValue.withLock { $0 } }
            set { generationValue.withLock { $0 = newValue } }
        }

        fileprivate var occupancy: AnyCancellable?
        fileprivate var outbound: Set<DomainAgentSessionLinkReference> = []
        fileprivate var role: DomainAgentSessionLinkOutboundCommit?
        fileprivate var parkable: [DomainAgentSessionLinkReference: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping] = [:]
        fileprivate var openTabRevision: UInt64?
        fileprivate var cachedStillCarriesOpenTab = true
        /// The last window just left an unproven tab. It counts as open until the first proof settles.
        fileprivate var awaitsFirstProof = false
        /// A canonical read or commit showed the tab closed. An unread tab is unknown, not closed.
        fileprivate var isClosed = false
        /// The one unsettled announcement. Withdrawing it does not free the slot; settling does.
        fileprivate(set) var pending: AgentRunDispatchObservation?
        fileprivate var pendingSlot: (id: UUID, announcement: OperatorPresenceAnnouncement, isWithdrawn: Bool)?

        fileprivate init(_ carrier: Carrier, lease: Lease, generation: UInt64, now: @escaping () -> ContinuousClock.Instant) {
            self.carrier = carrier
            generationValue = OSAllocatedUnfairLock(initialState: generation)
            self.now = now
            sessionID = carrier.endpoint.sessionID
            self.lease = lease
        }

        fileprivate var isOverdue: Bool {
            lease.deadline.map { now() >= $0 } ?? false
        }

        /// An elapsed Here reads Away. Reading never settles it.
        var state: String {
            current.rawValue
        }

        fileprivate var current: OperatorPresenceState {
            lease.state(at: now())
        }
    }

    /// Plain lock-backed presence value for one live chat, readable from any thread without
    /// hopping to the main actor. `OperatorPresenceCoordinator` is its sole writer.
    private struct PublishedEntry {
        let endpoint: Endpoint
        let lease: Lease
        weak var runtime: AgentSessionLinkExecutionRuntime?
        let requiresRuntime: Bool

        var isTopLevel: Bool {
            !requiresRuntime || OperatorPresenceCoordinator.isTopLevelWriter(runtime, endpoint)
        }

        let preferences: OperatorPresencePreferences
        let role: DomainAgentSessionLinkOutboundCommit?
        let hasActiveParkedLink: Bool
        let isLive: Bool
        /// Non-nil only while exactly one unminimized window displays this chat and it shares presence.
        var listedWindowID: Int?
        var listedWorkspaceID: UUID?
        var listedMode: OperatorPresencePreferences.Mode?
    }

    private struct PublishedSnapshot {
        var isActive = false
        var globalLease: Lease?
        var entries: [UUID: PublishedEntry] = [:]
        var withdrawnAnnouncementSlots: Set<UUID> = []
    }

    /// Process-wide reference to the active shared presence coordinator so off-main readers
    /// (`OperatorPresenceRouting`, `AgentSessionLinkExecutionRuntime`) read its lock-backed value
    /// synchronously without hopping to the main actor.
    private nonisolated static let sharedValueCoordinator = OSAllocatedUnfairLock<OperatorPresenceCoordinator?>(initialState: nil)

    /// By chat.
    private nonisolated let published = OSAllocatedUnfairLock(initialState: PublishedSnapshot())
    /// `UserDefaults` is documented as thread-safe.
    private nonisolated(unsafe) let defaults: UserDefaults
    private nonisolated(unsafe) let clockForSampling: () -> ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private let grantCommit: @MainActor (Endpoint) async -> DomainAgentSessionLinkOutboundCommit
    private let customResolve: (@MainActor (UUID) -> Resolution)?
    private weak var manager: WindowStatesManager?
    /// Whether presence is running. The feature switch starts and stops it.
    @Published private(set) var isActive = false
    private var preferences: OperatorPresencePreferences
    private var sessionModes: [String: String]?
    private(set) var records: [UUID: Record] = [:]
    private var cachedLiveResolutions: [UUID: Resolution] = [:]
    private var sessionIDBySessionIdentity: [ObjectIdentifier: UUID] = [:]
    fileprivate var windows: [UUID: Set<Int>] = [:]
    fileprivate var presenters: [UUID: NSHashTable<WindowOperatorPresence>] = [:]
    private var global = Lease()
    private var globalState: OperatorPresenceState {
        global.state(at: now())
    }

    private var lastGeneration: UInt64 = 0
    private var isAsleep = false
    private(set) var observations: Set<AnyCancellable> = []
    private(set) var inputMonitor: Any?
    typealias Delivery = @MainActor () async -> String
    private var queuedStarts: [(record: Record, deliver: Delivery)] = []
    private var activeStarts = 0
    /// Each Back whose windows are not settled, oldest first. Only the first one runs, because until it ends
    /// a window it withdraws still hides its project.
    private var reveals: [(shown: [Shown], order: [NSWindow])] = []
    /// The chat being shown in each project the running Back opens.
    private var opening: [UUID: Shown] = [:]
    var presentation = Presentation()

    init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) },
        grantCommit: @escaping @MainActor (Endpoint) async -> DomainAgentSessionLinkOutboundCommit = {
            await AgentSessionLinkRuntimeBridge.shared.authority.outboundGrantCommit(observerEndpoint: $0)
        },
        resolve: (@MainActor (UUID) -> Resolution)? = nil
    ) {
        self.defaults = defaults
        self.now = now
        clockForSampling = now
        self.sleep = sleep
        self.grantCommit = grantCommit
        customResolve = resolve
        preferences = .init(defaults)
        sessionModes = OperatorPresencePreferences.sessionModes(in: defaults)
    }

    func preferencesChanged() {
        let old = preferences, oldModes = sessionModes
        preferences = .init(defaults)
        sessionModes = OperatorPresencePreferences.sessionModes(in: defaults)
        guard preferences != old || sessionModes != oldModes else { return }
        expireGlobal()
        schedule(global)
        expireGlobal()
        for record in records.values {
            if !preferences.announcesAway { withdrawAutomatic(record) }
            reconcile(record, keepingResumable: true)
            guard record.lease !== global, record.lease.lastActivity != nil, !settleIfOverdue(record) else { continue }
            schedule(record.lease, target: record)
            settleIfOverdue(record)
        }
    }

    private final class WeakCoordinatorBox: @unchecked Sendable {
        weak var value: OperatorPresenceCoordinator?
        init(_ value: OperatorPresenceCoordinator) {
            self.value = value
        }
    }

    private static func handleWriterInvalidated(_ box: WeakCoordinatorBox, id: UUID) {
        guard let coordinator = box.value, coordinator.isActive else { return }
        coordinator.writerInvalidated(id)
    }

    func start(in manager: WindowStatesManager?) {
        guard !isActive else { return }
        isActive = true
        let lease = global
        published.withLock {
            $0.isActive = true
            $0.globalLease = lease
        }
        if let manager, manager === WindowStatesManager.shared {
            Self.sharedValueCoordinator.withLock { $0 = self }
        }
        preferencesChanged()
        self.manager = manager
        guard let manager else { return }
        // Another `UserDefaults` instance can write the same suite, so this cannot filter by object.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in
                Task { [weak self] in self?.preferencesChanged() }
            }
            .store(in: &observations)
        let store = manager.agentRuntimeStore
        let weakSelf = WeakCoordinatorBox(self)
        store.addWriterInvalidationObserver { id in
            guard let coordinator = weakSelf.value else { return }
            coordinator.withdrawPublishedEntryForInvalidation(sessionID: id)
            Task {
                await Self.handleWriterInvalidated(weakSelf, id: id)
            }
        }
        .store(in: &observations)
        let runStatesTask = Task { [weak self, store] in
            let stream = await store.w25ObserveWriterRunStateChanges()
            for await ids in stream {
                guard let self, isActive else { break }
                refresh(ids)
            }
        }
        AnyCancellable { runStatesTask.cancel() }.store(in: &observations)
        GlobalSettingsStore.shared.automaticWakePauseChanges.sink { [weak self] paused in
            self?.automaticWakePauseChanged(paused)
        }.store(in: &observations)
        let scopeSnapshotTask = Task { [weak self] in
            let presentation = await AgentSessionLinkRuntimeBridge.shared.presentation
            guard !Task.isCancelled, let self, isActive else { return }
            let cancellable = presentation.$scopeSnapshot
                .map(\.revision)
                .removeDuplicates()
                .dropFirst()
                .sink { [weak self] _ in
                    self?.reconcileAllKeepingResumable()
                }
            observations.insert(cancellable)
        }
        AnyCancellable { scopeSnapshotTask.cancel() }.store(in: &observations)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification).map { _ in true }
            .merge(with: workspace.publisher(for: NSWorkspace.didWakeNotification).map { _ in false })
            .sink { [weak self] asleep in
                self?.systemSleepChanged(asleep)
            }
            .store(in: &observations)
        inputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            self?.handleLocalInputEvent(event) ?? event
        }
        manager.allWindows.forEach { $0.refreshOperatorPresence() }
        refreshRetainedWriters()
    }

    private func reconcileAllKeepingResumable() {
        records.values.forEach { reconcile($0, keepingResumable: true) }
    }

    private func handleLocalInputEvent(_ event: NSEvent) -> NSEvent? {
        if let state = OperatorPresenceShortcut.state(for: event) {
            performUIAction(state)
            return nil
        }
        noteInput(event)
        return event
    }

    private func refreshRetainedWriters() {
        guard let store = manager?.agentRuntimeStore else { return }
        let directoryIDs = Set(store.directory.snapshot.entriesByKey.values.compactMap(\.sessionID))
        refresh(directoryIDs, includingRetained: true)
    }

    /// Every chat reads as not sharing at once. Its saved mode and the other choices stay.
    func stop() {
        guard isActive else { return }
        isActive = false
        global.timer?.cancel()
        global = Lease()
        published.withLock {
            $0.isActive = false
            $0.globalLease = nil
            $0.entries.removeAll()
            $0.withdrawnAnnouncementSlots.removeAll()
        }
        Self.sharedValueCoordinator.withLock {
            if $0 === self { $0 = nil }
        }
        observations.removeAll()
        inputMonitor.map(NSEvent.removeMonitor)
        inputMonitor = nil
        cachedLiveResolutions.removeAll()
        sessionIDBySessionIdentity.removeAll()
        Array(records.keys).forEach(drop)
        manager?.allWindows.forEach { $0.operatorPresence.clear() }
    }

    /// Lock-backed activity flag readable from any thread without hopping to the main actor.
    nonisolated var isActiveValue: Bool {
        published.withLock(\.isActive)
    }

    /// Lock-backed activity flag for the shared coordinator, readable from any thread.
    nonisolated static var sharedIsActive: Bool {
        sharedValueCoordinator.withLock { $0 }?.isActiveValue ?? false
    }

    /// Readable from any thread without hopping to the main actor. Nil unless the live writer
    /// (displayed or hidden) shares presence right now under the current stored preferences.
    nonisolated func presenceState(
        for sessionID: UUID,
        tabID: UUID? = nil,
        at now: ContinuousClock.Instant = .now
    ) -> OperatorPresenceState? {
        let (active, entry) = published.withLock { ($0.isActive, $0.entries[sessionID]) }
        guard active, let entry, entry.isLive, entry.isTopLevel, tabID == nil || entry.endpoint.tabID == tabID else { return nil }
        let stored = OperatorPresencePreferences(defaults)
        let modes = OperatorPresencePreferences.sessionModes(in: defaults)
        guard shares(entry, stored: stored, modes: modes) else { return nil }
        return entry.lease.state(at: now)
    }

    private nonisolated func shares(
        _ entry: PublishedEntry, stored: OperatorPresencePreferences, modes: [String: String]?
    ) -> Bool {
        switch OperatorPresencePreferences.mode(for: entry.endpoint.sessionID, in: modes) {
        case .on: true
        case .off, nil: false
        case .auto: stored.scope == .allAgents || entry.role?.withLiveGrant { true } == true || entry.hasActiveParkedLink
        }
    }

    /// Silent snapshot. A targeted override is never evidence for the global lease. Sample
    /// defaults once, outside the publication lock, even when no chat currently shares.
    nonisolated func mapPresence(endpoint: Endpoint? = nil) -> OperatorPresenceState? {
        let snapshot = published.withLock { $0 }
        guard snapshot.isActive, let globalLease = snapshot.globalLease else { return nil }
        let stored = OperatorPresencePreferences(defaults)
        guard let modes = OperatorPresencePreferences.sessionModes(in: defaults) else { return nil }
        func eligible(_ entry: PublishedEntry) -> Bool {
            entry.isLive && shares(entry, stored: stored, modes: modes) && entry.isTopLevel
        }
        let entry: PublishedEntry
        if let endpoint {
            guard let exact = snapshot.entries[endpoint.sessionID], exact.endpoint == endpoint, eligible(exact) else { return nil }
            entry = exact
        } else {
            guard let shared = snapshot.entries.values.first(where: { $0.lease === globalLease && eligible($0) }) else { return nil }
            entry = shared
        }
        return entry.lease.state(at: clockForSampling())
    }

    nonisolated static func sharedMapPresence(endpoint: Endpoint? = nil) -> OperatorPresenceState? {
        guard GlobalSettingsStore.sharedOptionalFeatures().isOn(.operatorPresence) else { return nil }
        return sharedValueCoordinator.withLock { $0 }?.mapPresence(endpoint: endpoint)
    }

    /// Readable from any thread via the shared coordinator's lock-backed value.
    nonisolated static func sharedPresenceState(
        for sessionID: UUID,
        tabID: UUID? = nil,
        at now: ContinuousClock.Instant = .now
    ) -> OperatorPresenceState? {
        sharedValueCoordinator.withLock { $0 }?.presenceState(for: sessionID, tabID: tabID, at: now)
    }

    /// Readable from any thread via the shared coordinator's lock-backed window listing.
    nonisolated static func sharedListedState(
        windowID: Int, workspaceID: UUID?, tabID: UUID?, at now: ContinuousClock.Instant = .now
    ) -> String? {
        sharedValueCoordinator.withLock { $0 }?.listedState(
            windowID: windowID, workspaceID: workspaceID, tabID: tabID, at: now
        )
    }

    /// Readable from any thread. Nil unless the window shows this tab's chat and it shares presence now: a stored
    /// choice that is not applied yet, or a link that is no longer live, already hides it.
    private nonisolated func withdrawPublishedEntryForInvalidation(sessionID: UUID) {
        published.withLock { $0.entries[sessionID] = nil }
    }

    nonisolated func listedState(
        windowID: Int, workspaceID: UUID?, tabID: UUID?, at now: ContinuousClock.Instant = .now
    ) -> String? {
        let match = published.withLock { snapshot -> (UUID, PublishedEntry)? in
            guard snapshot.isActive else { return nil }
            return snapshot.entries.first {
                $0.value.listedWindowID == windowID
                    && $0.value.listedWorkspaceID == workspaceID
                    && $0.value.endpoint.tabID == tabID
            }
        }
        guard let (sessionID, entry) = match, entry.isTopLevel,
              let listedMode = entry.listedMode,
              entry.preferences == OperatorPresencePreferences(defaults),
              listedMode == OperatorPresencePreferences.mode(for: sessionID, in: OperatorPresencePreferences.sessionModes(in: defaults)),
              listedMode == .on || entry.preferences.scope == .allAgents || entry.role?.withLiveGrant({ true }) == true
        else { return nil }
        return entry.lease.state(at: now).rawValue
    }

    /// Refreshes the session's lock-backed value and lists it only while exactly one unminimized window shows it.
    fileprivate func list(_ sessionID: UUID) {
        guard isActive, let record = records[sessionID] else {
            published.withLock { $0.entries[sessionID] = nil }
            return
        }
        let live = isLive(record)
        let parked = record.parkable.contains { isParked($0.key, $0.value) }
        let windowID = uniqueWindow(for: sessionID)
        let presenter = presenters[sessionID]?.allObjects.first { $0.target?.windowID == windowID }
        let listedTarget: (windowID: Int, workspaceID: UUID, mode: OperatorPresencePreferences.Mode)? =
            if let target = presenter?.target, presenter?.record === record, shares(record),
            let mode = mode(for: sessionID) {
                (target.windowID, target.workspaceID, mode)
            } else {
                nil
            }
        let entry = PublishedEntry(
            endpoint: record.carrier.endpoint,
            lease: record.lease,
            runtime: record.carrier.runtime,
            requiresRuntime: customResolve == nil || record.carrier.runtime != nil,
            preferences: preferences,
            role: record.role,
            hasActiveParkedLink: parked,
            isLive: live,
            listedWindowID: listedTarget?.windowID,
            listedWorkspaceID: listedTarget?.workspaceID,
            listedMode: listedTarget?.mode
        )
        published.withLock { $0.entries[sessionID] = entry }
    }

    /// Its window may only be replacing its registration, so another window showing the chat is not
    /// treated as the only one before this main-thread turn ends.
    fileprivate func unlist(_ sessionID: UUID) {
        published.withLock {
            $0.entries[sessionID]?.listedWindowID = nil
            $0.entries[sessionID]?.listedWorkspaceID = nil
            $0.entries[sessionID]?.listedMode = nil
        }
        Task { list(sessionID) }
    }

    /// `refresh` lists the chat again once the change has settled.
    private func writerInvalidated(_ sessionID: UUID) {
        guard let store = manager?.agentRuntimeStore else {
            published.withLock { $0.entries[sessionID] = nil }
            return
        }
        let expectedWriter = records[sessionID]?.carrier.writer
        if let expectedWriter,
           let entry = store.directory.uniqueEntry(forSessionID: sessionID),
           entry.scopeID == expectedWriter.scopeID,
           entry.incarnationID == expectedWriter.incarnationID
        {
            // Keep published entry while confirming exact writer identity asynchronously.
        } else {
            published.withLock { $0.entries[sessionID] = nil }
        }
        Task { [weak self, store] in
            let identity = await store.w25UniqueWriterIdentity(for: sessionID)
            guard let self, isActive else { return }
            if identity != records[sessionID]?.carrier.writer {
                published.withLock { $0.entries[sessionID] = nil }
            }
            await refreshLiveResolutions([sessionID])
        }
    }

    func uniqueWindow(for sessionID: UUID) -> Int? {
        guard let ids = windows[sessionID], ids.count == 1 else { return nil }
        return ids.first
    }

    // MARK: Eligibility

    nonisolated static func supportsAgentKind(_ agent: AgentProviderKind) -> Bool {
        agent == .codexExec || agent.usesClaudeNativeRuntime || agent.acpProviderID != nil
    }

    private nonisolated static func isTopLevelWriter(_ runtime: AgentSessionLinkExecutionRuntime?, _ endpoint: Endpoint) -> Bool {
        guard let mirror = runtime?.w25LiveSessionMirror(forTabID: endpoint.tabID) else { return false }
        return mirror.parentSessionID == nil && mirror.hasLoadedPersistedState && !mirror.bindingTransitionInProgress
            && mirror.activeAgentSessionID == endpoint.sessionID && mirror.persistentBinding?.generation == endpoint.persistentBindingGeneration
            && mirror.bindingTransitionGeneration == endpoint.bindingTransitionGeneration && supportsAgentKind(mirror.selectedAgent)
    }

    private func resolve(_ sessionID: UUID) -> Resolution {
        if let customResolve { return customResolve(sessionID) }
        guard let manager, !manager.isTerminating else { return .gone }
        return cachedLiveResolutions[sessionID] ?? .suspended
    }

    private func refreshLiveResolutions(_ ids: Set<UUID>, includingRetained: Bool = false) async {
        guard isActive else { return }
        guard customResolve == nil, let manager, !manager.isTerminating else {
            for id in ids {
                cachedLiveResolutions.removeValue(forKey: id)
                applyResolvedRefresh(id)
            }
            return
        }
        let resolutions = await manager.agentRuntimeStore.w25ResolveOperatorPresenceCarriers(
            for: ids, includingRetained: includingRetained
        )
        guard isActive, !manager.isTerminating else { return }
        for (id, resolution) in resolutions {
            applyLiveResolution(resolution, for: id)
        }
    }

    private func applyLiveResolution(_ resolved: AgentSessionRuntimeStore.W25OperatorPresenceResolution, for sessionID: UUID) {
        switch resolved {
        case .gone:
            cachedLiveResolutions[sessionID] = .gone
        case .suspended:
            cachedLiveResolutions[sessionID] = .suspended
        case let .live(snapshot):
            let carrier = Carrier(
                writer: snapshot.writer,
                endpoint: snapshot.endpoint,
                runtime: snapshot.runtime,
                openTab: { await snapshot.openTab() },
                stillCarriesOpenTab: { [weak self] _ in
                    self?.records[sessionID]?.cachedStillCarriesOpenTab ?? true
                },
                projectTabs: { snapshot.initialProjectTabs },
                asyncStillCarriesOpenTab: snapshot.stillCarriesOpenTab,
                asyncProjectTabs: snapshot.projectTabs,
                sessionIdentity: snapshot.sessionIdentity,
                initialMonitorProps: snapshot.initialMonitorProps
            )
            cachedLiveResolutions[sessionID] = .live(carrier)
        }
        applyResolvedRefresh(sessionID)
    }

    /// A replacement inherits global status, never the old writer's targeted override.
    func refresh(_ sessionID: UUID) {
        refresh([sessionID])
    }

    private func refresh(_ ids: Set<UUID>, includingRetained: Bool = false) {
        guard isActive else { return }
        let live = customResolve == nil && manager?.isTerminating == false
        if live {
            Task { [weak self] in
                await self?.refreshLiveResolutions(ids, includingRetained: includingRetained)
            }
        }
        for id in ids {
            if live, cachedLiveResolutions[id] == nil {
                publish(id)
            } else {
                applyResolvedRefresh(id)
            }
        }
    }

    private func applyResolvedRefresh(_ sessionID: UUID) {
        guard isActive else { return }
        switch resolve(sessionID) {
        case .suspended: break
        case .gone:
            if records[sessionID] != nil {
                drop(sessionID)
                peerClosed(sessionID)
            }
        case let .live(carrier):
            if let record = records[sessionID], record.carrier.writer == carrier.writer, record.carrier.endpoint == carrier.endpoint {
                proveOpenTabIfHidden(record)
            } else {
                drop(sessionID)
                let record = Record(carrier, lease: global, generation: nextGeneration(), now: now)
                records[sessionID] = record
                if let identity = carrier.sessionIdentity {
                    sessionIDBySessionIdentity[identity] = sessionID
                }
                if let props = carrier.initialMonitorProps {
                    outboundLinksChanged(props, endpoint: carrier.endpoint)
                } else if let runtime = carrier.runtime {
                    Task { [weak self, weak record, runtime, endpoint = carrier.endpoint] in
                        guard let props = await runtime.w25MonitorProps(for: endpoint),
                              let self, let record, records[record.sessionID] === record else { return }
                        outboundLinksChanged(props, endpoint: endpoint)
                    }
                }
                proveOpenTabIfHidden(record)
            }
        }
        publish(sessionID)
    }

    /// Synchronous canonical tab-removal fence used by `publishCanonicalOversightMetadata` so
    /// stashed/closed hidden tabs end `Here` immediately without racing an async actor hop.
    func committedTabsChanged(records snapshots: [DomainWorkspaceSnapshot]) {
        guard !snapshots.isEmpty else { return }
        let byWorkspace = Dictionary(snapshots.map { ($0.document.workspaceID, $0) }, uniquingKeysWith: { first, _ in first })
        for record in records.values where !isPresented(record) {
            guard let snapshot = byWorkspace[record.carrier.endpoint.workspaceID] else { continue }
            let revision = record.openTabRevision ?? 0
            if snapshot.revisions.workingRevision > revision {
                let carries = DomainAgentCarrierPlacement(
                    tabID: record.carrier.endpoint.tabID,
                    sessionID: record.sessionID,
                    claims: snapshot.document.metadata.agentIdentityClaims
                ) == .openTab
                record.cachedStillCarriesOpenTab = carries
                if !carries {
                    close(record)
                    publish(record.sessionID)
                }
            }
        }
    }

    /// A committed stash or close ends a hidden Here, so reopening that tab cannot revive it.
    /// With no earlier read to defend, the committed tabs decide.
    func committedTabsChanged(in workspaces: Set<UUID>) {
        for record in records.values where workspaces.contains(record.carrier.endpoint.workspaceID) && !isPresented(record) {
            if let asyncCheck = record.carrier.asyncStillCarriesOpenTab {
                let revision = record.openTabRevision ?? 0
                Task { [weak self, weak record] in
                    let carries = await asyncCheck(revision)
                    guard let self, let record, records[record.sessionID] === record else { return }
                    record.cachedStillCarriesOpenTab = carries
                    if !carries, !isPresented(record) {
                        close(record)
                        publish(record.sessionID)
                    }
                }
            } else if !record.carrier.stillCarriesOpenTab(record.openTabRevision ?? 0) {
                close(record)
                publish(record.sessionID)
            }
        }
    }

    private func close(_ record: Record) {
        endSharing(record)
        guard !record.isClosed else { return }
        record.isClosed = true
        peerClosed(record.sessionID)
    }

    /// Ends each Here kept only for a parked link to this chat, so a later opt-in cannot revive it.
    private func peerClosed(_ sessionID: UUID) {
        for record in records.values where record.parkable.values.contains(where: { $0.targetEndpoint.sessionID == sessionID }) {
            reconcile(record, keepingResumable: true)
        }
    }

    private func drop(_ sessionID: UUID) {
        published.withLock { $0.entries[sessionID] = nil }
        guard let record = records.removeValue(forKey: sessionID) else { return }
        if let identity = record.carrier.sessionIdentity, sessionIDBySessionIdentity[identity] == sessionID {
            sessionIDBySessionIdentity[identity] = nil
        }
        endSharing(record)
    }

    /// Also stops an unwritten Away message, which `set` alone would let through.
    private func endSharing(_ record: Record) {
        withdrawPending(record)
        record.generation = nextGeneration()
        record.occupancy = nil
        record.lease = global
    }

    private func withdrawPending(_ record: Record) {
        if let slot = record.pendingSlot {
            record.pendingSlot?.isWithdrawn = true
            _ = published.withLock { $0.withdrawnAnnouncementSlots.insert(slot.id) }
        }
        record.pending?.withdrawSynchronously()
    }

    fileprivate func isLive(_ record: Record) -> Bool {
        guard let carrier = currentCarrier(record) else { return false }
        return isPresented(record) || record.awaitsFirstProof || record.openTabRevision.map(carrier.stillCarriesOpenTab) == true
    }

    /// Nil unless this exact writer is still the live one. It does not show that its tab is open.
    private func currentCarrier(_ record: Record) -> Carrier? {
        guard isActive, records[record.sessionID] === record, case let .live(carrier) = resolve(record.sessionID),
              carrier.writer == record.carrier.writer, carrier.endpoint == record.carrier.endpoint else { return nil }
        if customResolve == nil || carrier.runtime != nil {
            guard Self.isTopLevelWriter(carrier.runtime, carrier.endpoint) else { return nil }
        }
        return carrier
    }

    private func isPresented(_ record: Record) -> Bool {
        presenters[record.sessionID]?.allObjects.isEmpty == false
    }

    fileprivate func proveOpenTabIfHidden(_ record: Record) {
        guard !isPresented(record), record.openTabRevision.map(record.carrier.stillCarriesOpenTab) != true else { return }
        Task { [weak self, weak record] in
            guard let self, let record, !isPresented(record) else { return }
            _ = await proveOpenTab(record)
            publish(record.sessionID)
        }
    }

    private func proveOpenTab(_ record: Record) async -> Bool {
        let proof = await record.carrier.openTab()
        guard records[record.sessionID] === record else { return false }
        record.awaitsFirstProof = false
        let isOpen: Bool?
        if let proof {
            if let asyncCheck = record.carrier.asyncStillCarriesOpenTab {
                let carries = await asyncCheck(proof.revision)
                guard records[record.sessionID] === record else { return false }
                record.cachedStillCarriesOpenTab = carries
                isOpen = proof.isOpen && carries
            } else {
                isOpen = proof.isOpen && record.carrier.stillCarriesOpenTab(proof.revision)
            }
        } else {
            isOpen = nil
        }
        record.openTabRevision = isOpen == true ? proof?.revision : nil
        // Unknown evidence only suppresses. A closed or stashed tab withdraws this Here.
        if isOpen == true { record.isClosed = false }
        if isOpen == false, !isPresented(record) { close(record) }
        return record.openTabRevision != nil
    }

    func mode(for sessionID: UUID) -> OperatorPresencePreferences.Mode? {
        OperatorPresencePreferences.mode(for: sessionID, in: sessionModes)
    }

    fileprivate func setMode(_ mode: OperatorPresencePreferences.Mode, _ record: Record) {
        preferencesChanged()
        guard isLive(record), mode != self.mode(for: record.sessionID) else { return }
        guard sessionModes != nil else { return publish(record.sessionID) }
        sessionModes?[record.sessionID.uuidString] = mode == .auto ? nil : mode.rawValue
        defaults.set(sessionModes, forKey: OperatorPresencePreferences.sessionModesKey)
        reconcile(record)
    }

    fileprivate func setSharing(_ share: Bool, _ record: Record) {
        preferencesChanged()
        guard isLive(record), sessionModes != nil else { return publish(record.sessionID) }
        setMode(share ? .on : .off, record)
    }

    private func autoParticipates(_ record: Record, _ preferences: OperatorPresencePreferences) -> Bool {
        preferences.scope == .allAgents || record.role?.withLiveGrant { true } == true
            || record.parkable.contains { isParked($0.key, $0.value) }
    }

    private func participates(_ record: Record) -> Bool {
        participates(record, preferences, sessionModes)
    }

    private func participates(_ record: Record, _ preferences: OperatorPresencePreferences, _ modes: [String: String]?) -> Bool {
        switch OperatorPresencePreferences.mode(for: record.sessionID, in: modes) {
        case .on: true
        case .off, nil: false
        case .auto: autoParticipates(record, preferences)
        }
    }

    /// Reads the stored choices directly, so a change applies before its notification arrives.
    /// It changes nothing; `preferencesChanged` settles state later.
    func shares(_ record: Record) -> Bool {
        let stored = OperatorPresencePreferences(defaults)
        return isActive && participates(record, stored, OperatorPresencePreferences.sessionModes(in: defaults)) && isLive(record)
    }

    /// Participation can change while the state stays Away, so this always publishes. An Auto Here is only
    /// suppressed while a parked link may still resume. A change that is not about this chat also allows for
    /// the gap in which a link is no longer parked but not live yet.
    private func reconcile(_ record: Record, keepingResumable: Bool = false) {
        let mayResume = mode(for: record.sessionID) == .auto && preferences.scope == .overseersAndOptedIn
            && record.parkable.contains { reference, link in
                (keepingResumable || isParkedReference(reference, link)) && mayHaveOpenPeer(link) && hasConsent(link)
            }
        if !participates(record), !mayResume { endSharing(record) }
        publish(record.sessionID)
    }

    /// Monitor projections only say when to ask again. The link authority decides the role.
    func outboundLinksChanged(_ props: AgentMonitorPillProps, endpoint: Endpoint) {
        let outbound = Set(props.outbound.map { DomainAgentSessionLinkReference(linkID: $0.linkID, generation: $0.generation) })
        guard let record = records[endpoint.sessionID], record.carrier.endpoint == endpoint, record.outbound != outbound else { return }
        record.outbound = outbound
        Task { [weak self, weak record, grantCommit] in
            let commit = await grantCommit(endpoint)
            guard let self, let record, records[record.sessionID] === record, record.outbound == outbound else { return }
            if commit.withLiveGrant({ true }) == true {
                let bookkeeping = await AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference
                guard records[record.sessionID] === record, record.outbound == outbound else { return }
                let links = Dictionary(uniqueKeysWithValues: outbound.compactMap { reference in
                    bookkeeping[reference].flatMap { $0.observerEndpoint == endpoint ? (reference, $0) : nil }
                })
                // After a gap, Here survives only if the same saved link resumed. A new link starts Away.
                let saved = Set(record.parkable.values.compactMap(\.token))
                if !participates(record), saved.isDisjoint(with: links.values.compactMap(\.token)) { endSharing(record) }
                record.parkable = links.merging(record.parkable.filter { isParkedReference($0.key, $0.value) }) { live, _ in live }
            }
            record.role = commit
            reconcile(record)
        }
    }

    /// A switch or close parks a live link before revoking it. Honor only that exact parked reference
    /// while its peer is still open and any scoped consent stands. This never resumes a link.
    private func isParked(
        _ reference: DomainAgentSessionLinkReference, _ link: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping
    ) -> Bool {
        isParkedReference(reference, link) && hasLivePeer(link) && hasConsent(link)
    }

    private func hasLivePeer(_ link: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping) -> Bool {
        records[link.targetEndpoint.sessionID].map { $0.carrier.endpoint == link.targetEndpoint && isLive($0) } == true
    }

    /// Unlike `hasLivePeer`, this accepts a peer whose writer or tab is unknown for now.
    private func mayHaveOpenPeer(_ link: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping) -> Bool {
        guard let peer = records[link.targetEndpoint.sessionID], peer.carrier.endpoint == link.targetEndpoint,
              isPresented(peer) || !peer.isClosed else { return false }
        if case .suspended = resolve(peer.sessionID) { return true }
        return currentCarrier(peer) != nil
    }

    private func isParkedReference(
        _ reference: DomainAgentSessionLinkReference, _ link: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping
    ) -> Bool {
        guard let token = link.token, let generation = link.assertionGeneration else { return false }
        return AgentSessionLinkRuntimeBridge.sharedParkedReferences.contains(
            pair: link.pair, token: token, assertedAt: generation, reference: reference
        )
    }

    private func hasConsent(_ link: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping) -> Bool {
        link.pair.sourceScopeID.map {
            AgentSessionLinkRuntimeBridge.shared.delegationScopes.linkConsent.permits(
                scopeID: $0, observer: link.pair.observerSessionID, target: link.pair.targetSessionID, at: Date()
            )
        } ?? true
    }

    // MARK: State and time

    nonisolated func sample(sessionID: UUID, tabID: UUID) -> OperatorPresenceState? {
        presenceState(for: sessionID, tabID: tabID, at: clockForSampling())
    }

    func sample(_ session: AgentTabSession) -> OperatorPresenceState? {
        let identity = ObjectIdentifier(session)
        let sessionID: UUID? = sessionIDBySessionIdentity[identity]
            ?? presenters.first(where: { _, panes in
                panes.allObjects.contains { $0.pane?.scope?.sessionIdentity == identity }
            })?.key
        guard let id = sessionID, let record = records[id], shares(record) else { return nil }
        list(id)
        return presenceState(for: id, tabID: record.carrier.endpoint.tabID, at: now())
    }

    /// Targeted v1 operations stay local to the writer.
    fileprivate func set(_ state: OperatorPresenceState, _ record: Record) {
        guard state == .away || shares(record) else { return }
        if let slot = record.pendingSlot, slot.announcement.state != state { withdrawPending(record) }
        let changed = record.current != state || (state == .away && record.lease.lastActivity != nil)
        if changed || state == .away { record.generation = nextGeneration() }
        if record.lease === global { record.lease = Lease() }
        record.lease.lastActivity = state == .here ? now() : nil
        schedule(record.lease, target: record)
        if changed { publish(record.sessionID) } else { list(record.sessionID) }
    }

    @discardableResult
    private func setGlobal(_ state: OperatorPresenceState, reporting: Bool = false) -> Outcome {
        var outcome = Outcome()
        let changed = globalState != state || state == .away
        global.lastActivity = state == .here ? now() : nil
        schedule(global)
        for record in records.values {
            if let slot = record.pendingSlot, slot.announcement.state != state { withdrawPending(record) }
            if record.lease === global ? changed : (state == .away || record.current != state) {
                record.generation = nextGeneration()
            }
            if record.lease !== global {
                record.occupancy = nil
                record.lease = global
                list(record.sessionID)
            }
            if reporting, participates(record), isLive(record) { outcome.wakes[record.sessionID] = "none" }
        }
        redrawWindows()
        return outcome
    }

    private func redrawWindows() {
        for panes in presenters.values {
            panes.allObjects.forEach { $0.objectWillChange.send() }
        }
    }

    private func occupancyChanged(_ record: Record, since deadline: ContinuousClock.Instant) -> Bool {
        guard let runtime = record.carrier.runtime else { return false }
        guard let mirror = runtime.w25LiveSessionMirror(forTabID: record.carrier.endpoint.tabID) else { return true }
        return mirror.occupancyChangedAt.map { $0 >= deadline } ?? false
    }

    /// Later activity moves one deadline. The existing sleeper checks it again when it wakes.
    private func schedule(_ lease: Lease, target: Record? = nil) {
        let previous = lease.deadline
        lease.deadline = preferences.inactivityMinutes.flatMap { minutes in
            lease.lastActivity?.advanced(by: .seconds(minutes * 60))
        }
        lease.publish()
        guard let deadline = lease.deadline else {
            lease.timer?.cancel()
            lease.timer = nil
            target?.occupancy = nil
            return
        }
        if let record = target {
            if record.occupancy == nil, let runtime = record.carrier.runtime {
                let tabID = record.carrier.endpoint.tabID
                let task = Task { [weak self, weak record, runtime] in
                    let stream = await runtime.w25ObserveOccupancy(tabID: tabID)
                    for await _ in stream {
                        guard !Task.isCancelled, let self, let record, record.lease !== global else { break }
                        _ = settleIfOverdue(record)
                    }
                }
                record.occupancy = AnyCancellable { task.cancel() }
            }
        }
        if lease.timer != nil, let previous, previous <= deadline { return }
        lease.timer?.cancel()
        lease.timer = Task { [weak self, weak lease, weak target, sleep] in
            while let next = lease?.deadline {
                do { try await sleep(next) } catch { return }
                guard !Task.isCancelled, let self, let lease, let current = lease.deadline else { return }
                guard now() >= current else { continue }
                lease.timer = nil
                if let target, target.lease === lease {
                    expire(target)
                } else if global === lease {
                    // Sample idle writers once at expiry, before any of the bounded starts can delay another.
                    let ready = automaticAwayMinutes == nil ? [:] : await readyRecipients(for: .away)
                    guard !Task.isCancelled, global === lease, lease.deadline == current else { return }
                    expireGlobal(ready: ready)
                }
                return
            }
        }
    }

    private func expireGlobal(ready: [UUID: UInt64] = [:]) {
        guard let deadline = global.deadline, now() >= deadline else { return }
        global.lastActivity = nil
        schedule(global)
        let minutes = ready.isEmpty ? nil : automaticAwayMinutes
        for record in records.values where record.lease === global {
            let wasReady = ready[record.sessionID] == record.generation
            record.generation = nextGeneration()
            withdrawPending(record)
            guard wasReady, let minutes, !occupancyChanged(record, since: deadline),
                  record.pendingSlot == nil, record.pending == nil else { continue }
            let deliver = beginAnnouncement(.away, origin: .inactivity(minutes: minutes), record, inactivityDeadline: deadline)
            queuedStarts.append((record, deliver))
            startQueued()
        }
        redrawWindows()
    }

    private var automaticAwayMinutes: Int? {
        preferences.announcesAway && !isAsleep && !GlobalSettingsStore.sharedSessionSettings().automaticWakesPaused
            && preferences == OperatorPresencePreferences(defaults) ? preferences.inactivityMinutes : nil
    }

    @discardableResult
    fileprivate func settleIfOverdueOccupancyChanged(_ record: Record) -> Bool {
        // Global expiry filters each recipient independently. Reading one countdown must not silence the others.
        guard record.lease !== global, record.isOverdue, let deadline = record.lease.deadline,
              occupancyChanged(record, since: deadline) else { return false }
        return settleIfOverdue(record)
    }

    private func expire(_ record: Record) {
        if settleIfOverdueOccupancyChanged(record) { return }
        let minutes = automaticAwayMinutes
        set(.away, record)
        guard let minutes else { return }
        let deliver = beginAnnouncement(.away, origin: .inactivity(minutes: minutes), record)
        Task { _ = await deliver() }
    }

    @discardableResult
    private func settleIfOverdue(_ record: Record) -> Bool {
        guard record.isOverdue else { return false }
        if record.lease === global { expireGlobal() } else { set(.away, record) }
        return true
    }

    func systemSleepChanged(_ asleep: Bool) {
        isAsleep = asleep
        if !asleep {
            expireGlobal()
            records.values.forEach { settleIfOverdue($0) }
        }
    }

    /// A deadline that passed while paused stays silent, even if its sleeper has not fired yet.
    func automaticWakePauseChanged(_ paused: Bool) {
        if !paused { expireGlobal() }
        for record in records.values {
            if paused { withdrawAutomatic(record) } else { settleIfOverdue(record) }
        }
    }

    private func withdrawAutomatic(_ record: Record) {
        if case .inactivity = record.pendingSlot?.announcement.origin { withdrawPending(record) }
    }

    private func noteInput(_ event: NSEvent) {
        // Scroll momentum is not input.
        guard event.type != .scrollWheel || event.momentumPhase.isEmpty && (event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0),
              let proxy = event.window?.delegate as? InterceptingWindowDelegateProxy,
              let window = proxy.windowState ?? proxy.host?.state else { return }
        window.operatorPresence.record.map(noteActivity)
    }

    /// Renews a current Here. Activity alone never turns Away into Here.
    func noteActivity(_ record: Record) {
        guard record.lease.lastActivity != nil, !settleIfOverdue(record), participates(record), isLive(record) else { return }
        record.lease.lastActivity = now()
        schedule(record.lease, target: record.lease === global ? nil : record)
    }

    private func nextGeneration() -> UInt64 {
        lastGeneration += 1
        return lastGeneration
    }

    /// Also redraws a displayed overseer whose parked link depends on this chat's open tab.
    private func publish(_ sessionID: UUID) {
        list(sessionID)
        for (id, panes) in presenters where id == sessionID
            || records[id]?.parkable.values.contains(where: { $0.targetEndpoint.sessionID == sessionID }) == true
        {
            list(id)
            panes.allObjects.forEach { $0.objectWillChange.send() }
        }
    }

    // MARK: Announcement

    private nonisolated func isAnnouncementSlotCurrent(
        slotID: UUID,
        sessionID: UUID,
        tabID: UUID,
        state: OperatorPresenceState
    ) -> Bool {
        let isWithdrawn = published.withLock { $0.withdrawnAnnouncementSlots.contains(slotID) }
        guard !isWithdrawn else { return false }
        return presenceState(for: sessionID, tabID: tabID, at: clockForSampling()) == state
    }

    /// Take one actor hop per preview. The immutable generations bound confirmation to these exact writers.
    fileprivate func readyRecipients(for state: OperatorPresenceState, limitedTo confirmed: [UUID: UInt64]? = nil) async -> [UUID: UInt64] {
        preferencesChanged()
        let candidates = confirmed.map { snapshot in
            snapshot.compactMap { id, generation in records[id].flatMap { $0.generation == generation ? $0 : nil } }
        } ?? Array(records.values)
        let probes = candidates.compactMap { record -> (Endpoint, UInt64, AgentSessionLinkExecutionRuntime)? in
            guard record.current == state, record.pendingSlot == nil, record.pending == nil,
                  participates(record), isLive(record), !record.awaitsFirstProof || isPresented(record), let runtime = record.carrier.runtime else { return nil }
            return (record.carrier.endpoint, record.generation, runtime)
        }
        return await AgentSessionActor.run {
            var ready: [UUID: UInt64] = [:]
            for (endpoint, generation, runtime) in probes where runtime.operatorAnnouncementIsIdle(endpoint) {
                ready[endpoint.sessionID] = generation
            }
            return ready
        }
    }

    /// Checks idleness and reserves now; the returned step launches. Busy never retries.
    func beginAnnouncement(
        _ state: OperatorPresenceState, origin: OperatorPresenceAnnouncement.Origin, _ record: Record,
        inactivityDeadline: ContinuousClock.Instant? = nil
    ) -> Delivery {
        guard shares(record), let runtime = record.carrier.runtime else { return { "unavailable" } }
        // A withdrawn message that never left the queue has nothing to settle.
        if record.pendingSlot?.isWithdrawn == true, let index = queuedStarts.firstIndex(where: { $0.record === record }) {
            queuedStarts.remove(at: index)
            record.pendingSlot = nil
            record.pending = nil
        }
        guard record.pendingSlot == nil, record.pending == nil else { return { "busy" } }
        let slotID = UUID()
        let announcement = OperatorPresenceAnnouncement(state: state, origin: origin)
        let pendingObservation = AgentRunDispatchObservation(announcement: announcement)
        record.pendingSlot = (id: slotID, announcement: announcement, isWithdrawn: false)
        record.pending = pendingObservation
        list(record.sessionID)
        let endpoint = record.carrier.endpoint
        return { [weak self, weak record, runtime, pendingObservation] in
            guard let self, let record else { return "stale" }
            defer {
                if record.pendingSlot?.id == slotID {
                    record.pendingSlot = nil
                    record.pending = nil
                }
                published.withLock { _ = $0.withdrawnAnnouncementSlots.remove(slotID) }
            }
            guard record.pendingSlot?.id == slotID, record.pendingSlot?.isWithdrawn != true else { return "stale" }
            if let inactivityDeadline, case let .inactivity(minutes) = origin {
                guard automaticAwayMinutes == minutes, !occupancyChanged(record, since: inactivityDeadline) else { return "stale" }
            }
            let (pending, deliver) = await runtime.w25BeginOperatorAnnouncement(
                announcement,
                endpoint: endpoint,
                observation: pendingObservation,
                revalidate: { [weak self, weak record] in
                    guard let self, let record else { return false }
                    return await revalidateOpenTabForAnnouncement(record)
                },
                stillCurrent: { [weak self] in
                    guard let self else { return false }
                    return isAnnouncementSlotCurrent(
                        slotID: slotID,
                        sessionID: endpoint.sessionID,
                        tabID: endpoint.tabID,
                        state: state
                    )
                }
            )
            if record.pendingSlot?.id == slotID {
                record.pending = pending
            }
            if record.pendingSlot?.isWithdrawn == true {
                pending?.withdrawSynchronously()
                return "stale"
            }
            return await deliver()
        }
    }

    private func revalidateOpenTabForAnnouncement(_ record: Record) async -> Bool {
        if isPresented(record) { return true }
        return await proveOpenTab(record)
    }

    // MARK: Global actions

    /// Each chat the action applied to, with its message's first result, and the chats it began to show.
    struct Outcome {
        var wakes: [UUID: String] = [:]
        var fronted: Set<UUID> = []

        func summary(_ state: OperatorPresenceState) -> String {
            guard !wakes.isEmpty else { return "No open chats share your presence" }
            let parts = [("requested", "announcing"), ("busy", "busy"), ("unavailable", "unavailable")].compactMap { wake, label in
                let count = wakes.values.count { $0 == wake }
                return count > 0 ? "\(count) \(label)" : nil
            }
            return ([state == .here ? "Here" : "Away"] + parts).joined(separator: " · ")
        }
    }

    /// The window effects of Back. Away never reads this.
    struct Presentation {
        /// The attached window that still shows this exact chat, when nothing blocks it.
        var window: @MainActor (WindowOperatorPresence.Target) -> NSWindow? = { WindowOperatorPresence.presentable($0) }
        /// The key window, then the rest from front to back.
        var ordered: @MainActor () -> [NSWindow] = { [NSApp?.keyWindow].compactMap(\.self) + (NSApp?.orderedWindows ?? []) }
        var activate: @MainActor (NSWindow) -> Void = {
            NSApp?.activate(ignoringOtherApps: true)
            $0.makeKeyAndOrderFront(nil)
        }

        var backgroundProjects: @MainActor () -> Set<UUID> = { Set(WindowStatesManager.shared.backgroundProjects().map(\.id)) }
        /// Calls `show` only once a window displays the exact chat.
        var reopen: @MainActor (
            WorkspaceDeepLinkRoute, _ isCurrent: @escaping @MainActor () -> Bool, _ show: @escaping @MainActor (Showing) -> Void
        ) async -> Void = { await AppDeepLinkRouter.shared.revealPresence($0, isCurrent: $1, show: $2) }
    }

    /// A window that displayed a chat Back applied to. `window` is nil once it no longer does, or something blocks it.
    struct Showing {
        let windowID: Int
        let window: @MainActor () -> NSWindow?
    }

    /// Menu, shortcut and pill changes have no launch, restoration or window effects.
    @discardableResult
    func performUIAction(_ state: OperatorPresenceState) -> Task<Outcome, Never> {
        preferencesChanged()
        guard isActive, manager?.isTerminating != true else { return Task { Outcome() } }
        let outcome = setGlobal(state, reporting: true)
        return Task { outcome }
    }

    /// External requests alone may combine a status change with an announcement or reveal.
    @discardableResult
    func perform(
        _ state: OperatorPresenceState, announces: Bool = true, presents: Bool = true, on exact: Set<UUID>? = nil
    ) -> Task<Outcome, Never> {
        preferencesChanged()
        guard isActive, manager?.isTerminating != true else { return Task { Outcome() } }
        if let exact {
            refresh(exact)
        } else {
            refreshRetainedWriters()
            setGlobal(state)
        }
        var outcome = Outcome()
        var shown: [Shown] = [], unproven: [(record: Record, generation: UInt64)] = []
        var immediateAnnounceRecords: [Record] = []
        for record in exact.map({ $0.compactMap { records[$0] } }) ?? Array(records.values) {
            // Away also reaches chats that do not share now, so no pending reveal or composer mark outlives it.
            if exact != nil { set(state, record) }
            if shares(record) {
                if announces {
                    immediateAnnounceRecords.append(record)
                } else {
                    outcome.wakes[record.sessionID] = "none"
                }
                shown.append((record, hereCheck(record)))
            } else if participates(record), currentCarrier(record) != nil {
                // The latest choice wins, whichever proof returns first.
                record.generation = nextGeneration()
                unproven.append((record, record.generation))
            }
        }
        // The windows' order at the click decides which one ends in front.
        let order = presents && state == .here ? presentation.ordered() : nil
        return Task { [outcome] in
            var outcome = outcome
            for record in immediateAnnounceRecords {
                outcome.wakes[record.sessionID] = await enqueue(state, isGlobal: exact == nil, record)
            }
            // Sample busy state for all unproven chats in one session-actor pass before any
            // open-tab proof runs so a chat that was busy at the click stays skipped.
            let initialRefusals: [UUID: String]
            if announces, !unproven.isEmpty {
                var sampled: [UUID: String] = [:]
                var probes: [(sessionID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity, runtime: AgentSessionLinkExecutionRuntime)] = []
                probes.reserveCapacity(unproven.count)
                for (record, _) in unproven {
                    guard let runtime = record.carrier.runtime else {
                        sampled[record.sessionID] = "unavailable"
                        continue
                    }
                    guard record.pending == nil, record.pendingSlot == nil else {
                        sampled[record.sessionID] = "busy"
                        continue
                    }
                    probes.append((record.sessionID, record.carrier.endpoint, runtime))
                }
                if !probes.isEmpty {
                    let busyIDs = await AgentSessionActor.run {
                        var busy: Set<UUID> = []
                        for probe in probes where !probe.runtime.operatorAnnouncementIsIdle(probe.endpoint) {
                            busy.insert(probe.sessionID)
                        }
                        return busy
                    }
                    for id in busyIDs {
                        sampled[id] = "busy"
                    }
                }
                initialRefusals = sampled
            } else {
                initialRefusals = [:]
            }
            for (record, generation) in unproven {
                let initialRefusal = initialRefusals[record.sessionID]
                guard await proveOpenTab(record), record.generation == generation, shares(record) else { continue }
                if exact != nil { set(state, record) }
                // A chat that was busy at the click stays skipped.
                if announces {
                    if let initialRefusal {
                        outcome.wakes[record.sessionID] = initialRefusal
                    } else {
                        outcome.wakes[record.sessionID] = await enqueue(state, isGlobal: exact == nil, record)
                    }
                } else {
                    outcome.wakes[record.sessionID] = "none"
                }
                shown.append((record, hereCheck(record)))
            }
            if let order { outcome.fronted = present(shown, order: order) }
            return outcome
        }
    }

    /// Any Away since the click ends this. The writer can be briefly unresolved while a window adopts it.
    private func hereCheck(_ record: Record) -> @MainActor () -> Bool {
        { [weak self, generation = record.generation] in
            self?.records[record.sessionID] === record && record.generation == generation && record.current == .here
        }
    }

    private func refusal(_ record: Record) async -> String? {
        guard let runtime = record.carrier.runtime else { return "unavailable" }
        guard record.pending == nil, record.pendingSlot == nil else { return "busy" }
        return await runtime.operatorAnnouncementIsIdle(record.carrier.endpoint) ? nil : "busy"
    }

    /// The coordinator owns accepted requests even after the confirming popover disappears.
    fileprivate func announce(_ preview: WindowOperatorPresence.AnnouncementPreview, from source: Record, allSubscribers: Bool) -> Task<Int, Never> {
        Task {
            let confirmed = allSubscribers ? preview.recipients : preview.recipients.filter { $0.key == source.sessionID }
            let ready = await readyRecipients(for: preview.state, limitedTo: confirmed)
            var requested = 0
            for (id, generation) in ready {
                guard source.generation == preview.generation, source.current == preview.state, shares(source) else { break }
                guard let recipient = records[id], recipient.generation == generation, recipient.current == preview.state,
                      recipient.pendingSlot == nil, recipient.pending == nil else { continue }
                if await enqueue(preview.state, isGlobal: allSubscribers, recipient, source: source) == "requested" {
                    requested += 1
                }
            }
            return requested
        }
    }

    /// Reserves now and launches in turn. A busy chat is skipped, never queued.
    private func enqueue(_ state: OperatorPresenceState, isGlobal: Bool, _ record: Record, source: Record? = nil) async -> String {
        guard shares(record), let runtime = record.carrier.runtime else { return "unavailable" }
        if record.pendingSlot?.isWithdrawn == true, let index = queuedStarts.firstIndex(where: { $0.record === record }) {
            queuedStarts.remove(at: index)
            record.pendingSlot = nil
            record.pending = nil
        }
        guard record.pendingSlot == nil, record.pending == nil else { return "busy" }
        let slotID = UUID()
        let announcement = OperatorPresenceAnnouncement(state: state, origin: isGlobal ? .global : .window)
        record.pendingSlot = (id: slotID, announcement: announcement, isWithdrawn: false)
        list(record.sessionID)
        let endpoint = record.carrier.endpoint
        let sourceEndpoint = source?.carrier.endpoint, sourceGeneration = source?.generation
        let (pending, deliver) = await runtime.w25BeginOperatorAnnouncement(
            announcement,
            endpoint: endpoint,
            revalidate: { [weak self, weak record] in
                guard let self, let record else { return false }
                return await revalidateOpenTabForAnnouncement(record)
            },
            stillCurrent: { [weak self] in
                guard let self else { return false }
                if let sourceEndpoint {
                    guard published.withLock({ $0.entries[sourceEndpoint.sessionID]?.endpoint == sourceEndpoint }),
                          presenceState(for: sourceEndpoint.sessionID, tabID: sourceEndpoint.tabID, at: clockForSampling()) == state,
                          source?.generation == sourceGeneration else { return false }
                }
                return isAnnouncementSlotCurrent(
                    slotID: slotID,
                    sessionID: endpoint.sessionID,
                    tabID: endpoint.tabID,
                    state: state
                )
            }
        )
        guard let pending else {
            if record.pendingSlot?.id == slotID {
                record.pendingSlot = nil
                record.pending = nil
            }
            published.withLock { _ = $0.withdrawnAnnouncementSlots.remove(slotID) }
            return await refusal(record) ?? "unavailable"
        }
        if record.pendingSlot?.id == slotID {
            record.pending = pending
        }
        if record.pendingSlot?.isWithdrawn == true {
            await pending.withdraw()
            if record.pendingSlot?.id == slotID {
                record.pendingSlot = nil
                record.pending = nil
            }
            published.withLock { _ = $0.withdrawnAnnouncementSlots.remove(slotID) }
            return "stale"
        }
        let wrappedDeliver: Delivery = { [weak self, weak record] in
            defer {
                if let record, record.pendingSlot?.id == slotID {
                    record.pendingSlot = nil
                    record.pending = nil
                }
                self?.published.withLock { _ = $0.withdrawnAnnouncementSlots.remove(slotID) }
            }
            guard let record, record.pendingSlot?.isWithdrawn != true, source?.generation == sourceGeneration else { return "stale" }
            return await deliver()
        }
        queuedStarts.append((record, wrappedDeliver))
        startQueued()
        return "requested"
    }

    /// One action can reach many chats, so only four agents start at a time. An entry leaves the queue
    /// only as it starts; until then the opposite action can still replace it.
    private func startQueued() {
        guard activeStarts < 4 else { return }
        activeStarts += 1
        Task {
            while !queuedStarts.isEmpty {
                _ = await queuedStarts.removeFirst().deliver()
            }
            activeStarts -= 1
        }
    }

    private typealias Shown = (record: Record, isCurrent: @MainActor () -> Bool)

    /// Returns the chats it will show without waiting for a window to open, so a reply never does either.
    private func present(_ shown: [Shown], order: [NSWindow]) -> Set<UUID> {
        let chosen = choose(shown)
        let fronted = Set((chosen.visible.map(\.chat) + chosen.hidden).map(\.record.sessionID))
        guard !fronted.isEmpty else { return [] }
        if reveals.isEmpty, chosen.hidden.isEmpty {
            raise(chosen.visible.map(\.showing), order: order)
            return fronted
        }
        reveals.append((shown, order))
        guard reveals.count == 1 else { return fronted }
        Task {
            while let next = reveals.first {
                await reveal(next.shown, order: next.order)
                reveals.removeFirst()
            }
        }
        return fronted
    }

    /// Chooses again, since windows can change while an earlier Back finishes, then raises everything together.
    private func reveal(_ shown: [Shown], order: [NSWindow]) async {
        let chosen = choose(shown)
        var showing = chosen.visible.map(\.showing)
        opening = Dictionary(uniqueKeysWithValues: chosen.hidden.map { ($0.record.carrier.endpoint.workspaceID, $0) })
        for (record, isCurrent) in chosen.hidden {
            let endpoint = record.carrier.endpoint
            await presentation.reopen(
                .init(workspaceID: endpoint.workspaceID, tabID: endpoint.tabID, sessionID: endpoint.sessionID), isCurrent
            ) { showing.append($0) }
        }
        opening = [:]
        raise(showing, order: order)
    }

    /// Finds each chat's one window, and one chat for each project that no window shows: its active tab, or
    /// else its first eligible one.
    private func choose(_ shown: [Shown]) -> (visible: [(chat: Shown, showing: Showing)], hidden: [Shown]) {
        let shown = shown.filter { $0.isCurrent() }
        guard !shown.isEmpty else { return ([], []) }
        let visible = shown.compactMap { chat -> (chat: Shown, showing: Showing)? in
            guard let panes = presenters[chat.record.sessionID]?.allObjects, panes.count == 1, panes[0].record === chat.record,
                  let target = panes[0].target, presentation.window(target) != nil else { return nil }
            return (chat, .init(windowID: target.windowID) { [presentation] in chat.isCurrent() ? presentation.window(target) : nil })
        }
        let projects = presentation.backgroundProjects()
        let hidden = Dictionary(grouping: shown.filter { chat in
            let project = chat.record.carrier.endpoint.workspaceID
            // An opening window can already present its chat. It shows no other one unless it is being withdrawn.
            if let other = opening[project], other.record === chat.record || other.isCurrent() { return other.record === chat.record }
            return !isPresented(chat.record) && (projects.contains(project) || opening[project] != nil)
        }, by: \.record.carrier.endpoint.workspaceID)
        return (visible, hidden.values.compactMap { chats in
            let tabs = chats[0].record.carrier.projectTabs()
            func depth(_ chat: Shown) -> Int {
                tabs.firstIndex(of: chat.record.carrier.endpoint.tabID) ?? .max
            }
            return chats.min { depth($0) < depth($1) }
        })
    }

    /// Raises what still shows its chat from back to front, so the key window ends on top, then activates once.
    private func raise(_ showing: [Showing], order: [NSWindow]) {
        let windows = showing.compactMap { item in
            item.window().map { window in (item: item, window: window, depth: order.firstIndex { $0 === window } ?? .max) }
        }
        var last: NSWindow?
        for (item, window, _) in windows.sorted(by: { $0.depth > $1.depth }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            guard item.window() === window else { continue }
            MCPBackgroundModeCoordinator.shared.clearIfBackgroundedWindow(windowID: item.windowID)
            window.orderFront(nil)
            last = window
        }
        last.map(presentation.activate)
    }
}

/// The local chords for the App menu actions. Any assigned shortcut with the same keys wins.
@MainActor
enum OperatorPresenceShortcut {
    static func shortcut(for state: OperatorPresenceState) -> KeyboardShortcuts.Shortcut? {
        let shortcut = KeyboardShortcuts.Shortcut(state == .here ? .b : .a, modifiers: [.shift, .option, .command])
        let isTaken = KeyboardShortcutCatalog.sections.flatMap(\.bindings).contains { KeyboardShortcuts.getShortcut(for: $0.name) == shortcut }
        return LocalKeyboardShortcut.isEnabled && !isTaken ? shortcut : nil
    }

    static func title(_ title: String, _ state: OperatorPresenceState) -> String {
        shortcut(for: state).map { "\(title)    \($0)" } ?? title
    }

    static func state(for event: NSEvent) -> OperatorPresenceState? {
        guard event.type == .keyDown, event.modifierFlags.isSuperset(of: [.shift, .option, .command]), !event.isARepeat,
              let state = [OperatorPresenceState.here, .away].first(where: {
                  shortcut(for: $0).map { LocalKeyboardShortcut.matches(event, $0) } == true
              }),
              NSApp?.isActive == true, NSApp?.modalWindow == nil, event.window?.attachedSheet == nil,
              event.window == nil || event.window?.delegate is InterceptingWindowDelegateProxy else { return nil }
        return state
    }
}

/// One window's observable view of the record for its displayed chat.
@MainActor
final class WindowOperatorPresence: ObservableObject, OperatorPresenceReading {
    struct Target: Equatable {
        let windowID: Int
        let workspaceID, tabID, sessionID, bindingGeneration: UUID
        let presentationGeneration: UInt64
    }

    static var enabled: Bool {
        WindowStatesManager.shared.operatorPresenceIndex.isActive
    }

    /// Read-only. A displayed chat answers through its window; a hidden live writer through its record.
    static func lookup(sessionID: UUID) -> (any OperatorPresenceReading)? {
        let index = WindowStatesManager.shared.operatorPresenceIndex
        guard enabled, let record = index.records[sessionID], index.shares(record) else { return nil }
        return index.windows[sessionID] == nil ? record : displayed(sessionID: sessionID)
    }

    /// The v1 mutation surface reaches only a chat that exactly one unminimized window displays.
    static func displayed(sessionID: UUID) -> WindowOperatorPresence? {
        guard enabled, let id = WindowStatesManager.shared.operatorPresenceIndex.uniqueWindow(for: sessionID),
              let presence = lookup(windowID: id), presence.target?.sessionID == sessionID else { return nil }
        return presence
    }

    static func lookup(windowID: Int) -> WindowOperatorPresence? {
        guard WindowStatesManager.shared.indexedRegisteredWindow(withID: windowID)?.nsWindow?.isMiniaturized == false else { return nil }
        return attached(windowID: windowID)
    }

    /// The exact chat a window holds, minimized or not.
    static func attached(windowID: Int) -> WindowOperatorPresence? {
        guard enabled, let window = WindowStatesManager.shared.indexedRegisteredWindow(withID: windowID),
              let pane = window.operatorPresence.pane, pane == window.agentModeViewModel.ui.transcript.snapshot.paneTarget,
              window.presentsOperatorPane(pane) else { return nil }
        return window.operatorPresence
    }

    fileprivate static func presentable(_ target: Target) -> NSWindow? {
        guard attached(windowID: target.windowID)?.target == target else { return nil }
        return WindowStatesManager.shared.indexedRegisteredWindow(withID: target.windowID).flatMap(unblocked)
    }

    /// The native window, unless raising it now would interrupt something.
    static func unblocked(_ window: WindowState) -> NSWindow? {
        guard NSApp?.modalWindow == nil, !window.isClosing, let native = window.nsWindow, native.attachedSheet == nil,
              !window.hasUnfinishedRestoreExecution, !window.workspaceManager.isSwitchingWorkspace else { return nil }
        return native
    }

    static func failure(sessionID: UUID?, windowID: Int?) -> String {
        guard enabled else { return "disabled" }
        let manager = WindowStatesManager.shared
        if let sessionID {
            return (manager.operatorPresenceIndex.windows[sessionID]?.count ?? 0) > 1 ? "ambiguous" : "not_displayed"
        }
        guard let windowID, let window = manager.indexedRegisteredWindow(withID: windowID) else { return "not_found" }
        guard let native = window.nsWindow else { return "detached" }
        return native.isMiniaturized ? "minimized" : "not_displayed"
    }

    private let index: OperatorPresenceCoordinator
    private var display: (windowID: Int, sessionID: UUID)?
    private(set) weak var viewModel: AgentModeViewModel?
    fileprivate var pane: AgentTranscriptPaneTarget?
    @Published private(set) var target: Target?
    private var presentationGeneration: UInt64 = 0

    init(index: OperatorPresenceCoordinator, viewModel: AgentModeViewModel? = nil) {
        self.index = index
        self.viewModel = viewModel
    }

    fileprivate var record: OperatorPresenceCoordinator.Record? {
        guard let target, let record = index.records[target.sessionID] else { return nil }
        let endpoint = record.carrier.endpoint
        return endpoint.tabID == target.tabID && endpoint.workspaceID == target.workspaceID
            && endpoint.persistentBindingGeneration == target.bindingGeneration ? record : nil
    }

    /// The state shared with this chat, including any targeted CLI override.
    var effectiveState: OperatorPresenceState? {
        guard let record, index.shares(record) else { return nil }
        return record.current
    }

    var state: String {
        record?.state ?? OperatorPresenceState.away.rawValue
    }

    var generation: UInt64 {
        record?.generation ?? 0
    }

    /// Nil when Here has no deadline.
    var remaining: Duration? {
        guard let record else { return nil }
        index.settleIfOverdueOccupancyChanged(record)
        return record.lease.deadline.map { record.now().duration(to: $0) }
    }

    var isEligible: Bool {
        record.map(index.isLive) ?? false
    }

    var participates: Bool {
        record.map(index.shares) ?? false
    }

    /// Nil when the stored choice cannot be interpreted.
    var mode: OperatorPresencePreferences.Mode? {
        target.flatMap { index.mode(for: $0.sessionID) }
    }

    func setMode(_ mode: OperatorPresencePreferences.Mode) {
        if let record { index.setMode(mode, record) }
    }

    /// Explicit choices survive audience and role changes.
    func setSharing(_ share: Bool) {
        if let record { index.setSharing(share, record) }
    }

    /// Ends this presentation. The writer keeps its state and deadline.
    func clear() {
        removeDisplay()
        guard let sessionID = target?.sessionID else { return }
        pane = nil
        target = nil
        index.presenters[sessionID]?.remove(self)
        guard index.presenters[sessionID]?.allObjects.isEmpty != false else { return }
        index.presenters[sessionID] = nil
        guard let record = index.records[sessionID] else { return }
        record.awaitsFirstProof = record.openTabRevision == nil
        record.isClosed = false
        index.proveOpenTabIfHidden(record)
    }

    private func removeDisplay() {
        guard let display else { return }
        index.windows[display.sessionID]?.remove(display.windowID)
        if index.windows[display.sessionID]?.isEmpty == true { index.windows[display.sessionID] = nil }
        self.display = nil
        index.unlist(display.sessionID)
    }

    private func addDisplay(windowID: Int, sessionID: UUID) {
        if let display, display != (windowID, sessionID) { removeDisplay() }
        display = (windowID, sessionID)
        index.windows[sessionID, default: []].insert(windowID)
        index.list(sessionID)
    }

    /// Shared transcript readers count toward ambiguity but do not acquire a writable target.
    func indexDisplay(windowID: Int, sessionID: UUID) {
        clear()
        addDisplay(windowID: windowID, sessionID: sessionID)
    }

    /// A minimized window keeps its pane but leaves the v1 display index.
    func install(windowID: Int, pane: AgentTranscriptPaneTarget, isVisible: Bool = true) {
        guard let scope = pane.scope, let workspaceID = scope.owner.workspaceID, let binding = scope.binding,
              binding.workspaceID == workspaceID, binding.tabID == pane.tabID
        else { return clear() }
        if self.pane != pane {
            clear()
            presentationGeneration &+= 1
            self.pane = pane
            target = Target(
                windowID: windowID,
                workspaceID: workspaceID,
                tabID: binding.tabID,
                sessionID: binding.sessionID,
                bindingGeneration: binding.generation,
                presentationGeneration: presentationGeneration
            )
            let presenters = index.presenters[binding.sessionID] ?? .weakObjects()
            presenters.add(self)
            index.presenters[binding.sessionID] = presenters
        }
        if isVisible { addDisplay(windowID: windowID, sessionID: binding.sessionID) } else { removeDisplay() }
        index.refresh(binding.sessionID)
    }

    func miniaturizationChanged(_ name: Notification.Name, redisplay: () -> Void) {
        if name == NSWindow.didMiniaturizeNotification { removeDisplay() }
        if name == NSWindow.didDeminiaturizeNotification { redisplay() }
    }

    /// A key-window notification alone is not evidence of user input (e.g. URL or MCP reveal).
    static func isUserFocus(_ event: NSEvent?, windowNumber: Int) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return event.windowNumber == windowNumber
        case .keyDown:
            // Cycle Windows (⌘` / ⇧⌘`) originates in the previously focused window.
            return event.windowNumber > 0 && event.windowNumber != windowNumber
                && event.modifierFlags.intersection([.command, .option, .control]) == .command
                && (event.charactersIgnoringModifiers == "`" || event.charactersIgnoringModifiers == "~")
        default: return false
        }
    }

    func focusGained(userInitiated: Bool, autoHere: Bool, restoring: Bool, navigating: Bool) {
        guard userInitiated, autoHere, !restoring, !navigating, target != nil else { return }
        if participates { index.performUIAction(.here) }
    }

    /// A claim can still be blocked or withdrawn. Never let its eventual result override a later Away.
    func composerFinished(_ result: AgentModeViewModel.UserTurnSubmissionResult, manualGeneration: UInt64?) {
        guard result == .submitted, generation == manualGeneration else { return }
        if participates { index.performUIAction(.here) }
    }

    /// Repeating Here only renews it, so an already reserved launch stays valid.
    func setHere(_ here: Bool) {
        if let record { index.set(here ? .here : .away, record) }
    }

    @MainActor
    final class AnnouncementPreview {
        let state: OperatorPresenceState
        fileprivate let source: Target
        fileprivate let generation: UInt64
        fileprivate let recipients: [UUID: UInt64]
        fileprivate var consumed = false

        var thisChatCount: Int {
            recipients[source.sessionID] == nil ? 0 : 1
        }

        var allCount: Int {
            recipients.count
        }

        fileprivate init(_ state: OperatorPresenceState, source: Target, generation: UInt64, recipients: [UUID: UInt64]) {
            self.state = state
            self.source = source
            self.generation = generation
            self.recipients = recipients
        }
    }

    private func isCurrent(_ preview: AnnouncementPreview) -> Bool {
        target == preview.source && record?.generation == preview.generation && effectiveState == preview.state
    }

    func announcementPreview() async -> AnnouncementPreview? {
        guard let target, let state = effectiveState else { return nil }
        let sourceGeneration = generation
        let recipients = await index.readyRecipients(for: state)
        let preview = AnnouncementPreview(state, source: target, generation: sourceGeneration, recipients: recipients)
        return isCurrent(preview) ? preview : nil
    }

    func announce(_ preview: AnnouncementPreview, allSubscribers: Bool = false) -> Task<Int, Never> {
        guard !preview.consumed else { return Task { 0 } }
        preview.consumed = true
        guard isCurrent(preview), let record else { return Task { 0 } }
        return index.announce(preview, from: record, allSubscribers: allSubscribers)
    }

    /// Applies the state and checks idleness now. Run the returned step to launch.
    func beginAnnouncement(_ state: OperatorPresenceState) -> OperatorPresenceCoordinator.Delivery {
        guard let record else { return { "unavailable" } }
        index.set(state, record)
        return index.beginAnnouncement(state, origin: .window, record)
    }

    func announce() async -> String {
        guard let target, Self.displayed(sessionID: target.sessionID) === self else { return "stale" }
        return await beginAnnouncement(.here)()
    }
}

extension WindowState {
    fileprivate func presentsOperatorPane(_ pane: AgentTranscriptPaneTarget) -> Bool {
        guard !isClosing, nsWindow != nil, agentModeViewModel.isAgentModeActive,
              pane.sessionActivationGeneration == agentModeViewModel.sessionActivationGeneration,
              let scope = pane.scope, pane.owner == .owner(scope.owner), scope.owner.workspaceID == workspaceManager.activeWorkspaceID,
              let tabID = pane.tabID, tabID == promptManager.activeComposeTabID,
              let session = agentModeViewModel.sessions[tabID] else { return false }
        return agentModeViewModel.transcriptPresentationScope(for: session) == scope
    }

    func refreshOperatorPresence(_ incoming: AgentTranscriptPaneTarget? = nil) {
        let shared = agentModeViewModel.ui.sharedSession
        refreshOperatorPresence(incoming, unavailableTabID: shared.unavailableTabID, current: shared.current)
    }

    func refreshOperatorPresence(
        _ incoming: AgentTranscriptPaneTarget? = nil,
        unavailableTabID: UUID?,
        current: AgentWindowSessionProjection?
    ) {
        guard WindowOperatorPresence.enabled, !isClosing, let nsWindow, agentModeViewModel.isAgentModeActive,
              let tabID = promptManager.activeComposeTabID
        else { operatorPresence.clear()
            return
        }
        if unavailableTabID == tabID || current?.tabID == tabID {
            guard unavailableTabID != tabID, let writer = current?.transcript.writerIdentity, writer.workspaceID == workspaceManager.activeWorkspaceID else { operatorPresence.clear()
                return
            }
            if nsWindow.isMiniaturized { operatorPresence.clear() }
            else { operatorPresence.indexDisplay(windowID: windowID, sessionID: writer.sessionID) }
            return
        }
        let pane = incoming ?? agentModeViewModel.ui.transcript.snapshot.paneTarget
        guard presentsOperatorPane(pane) else { operatorPresence.clear()
            return
        }
        operatorPresence.install(windowID: windowID, pane: pane, isVisible: !nsWindow.isMiniaturized)
    }

    func operatorPresenceFocusGained(userInitiated: Bool) {
        guard nsWindow?.isKeyWindow == true, WindowOperatorPresence.lookup(windowID: windowID) === operatorPresence else { return }
        operatorPresence.focusGained(
            userInitiated: userInitiated,
            autoHere: UserDefaults.standard.bool(forKey: SettingKeys.agentModeOperatorPresenceAutoHereOnFocus),
            restoring: hasUnfinishedRestoreExecution || windowStatesManager?.restoreCoordinator.isRestoreInProgress == true,
            navigating: isProcessingCommandQueue || workspaceManager.isSwitchingWorkspace
        )
    }
}
