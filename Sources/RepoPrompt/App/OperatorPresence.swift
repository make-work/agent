import AppKit
import Combine
import KeyboardShortcuts
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct OperatorPresencePreferences: Equatable, Sendable {
    enum Scope: String, Sendable { case overseersAndOptedIn, optedInOnly }
    enum Mode: String, CaseIterable, Sendable { case auto, on, off }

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

/// The one live presence owner. State belongs to an exact writer, not to the window showing it.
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
    }

    enum Resolution {
        case live(Carrier)
        /// The claim may return unchanged. Suppress sharing but keep its deadline.
        case suspended
        case gone
    }

    @MainActor
    final class Record: OperatorPresenceReading {
        let carrier: Carrier
        let sessionID: UUID
        fileprivate let now: () -> ContinuousClock.Instant
        fileprivate var isHere = false
        fileprivate var lastActivity: ContinuousClock.Instant
        fileprivate var deadline: ContinuousClock.Instant?
        fileprivate(set) var generation: UInt64
        fileprivate var timer: Task<Void, Never>?
        fileprivate var occupancy: AnyCancellable?
        fileprivate var outbound: Set<DomainAgentSessionLinkReference> = []
        fileprivate var role: DomainAgentSessionLinkOutboundCommit?
        fileprivate var parkable: [DomainAgentSessionLinkReference: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping] = [:]
        fileprivate var openTabRevision: UInt64?
        /// The last window just left an unproven tab. It counts as open until the first proof settles.
        fileprivate var awaitsFirstProof = false
        /// A canonical read or commit showed the tab closed. An unread tab is unknown, not closed.
        fileprivate var isClosed = false
        /// The one unsettled announcement. Withdrawing it does not free the slot; settling does.
        fileprivate(set) var pending: AgentRunDispatchObservation?

        fileprivate init(_ carrier: Carrier, generation: UInt64, now: @escaping () -> ContinuousClock.Instant) {
            self.carrier = carrier
            self.generation = generation
            self.now = now
            sessionID = carrier.endpoint.sessionID
            lastActivity = now()
        }

        deinit { timer?.cancel() }

        fileprivate var isOverdue: Bool {
            isHere && deadline.map { now() >= $0 } ?? false
        }

        /// An elapsed Here reads Away. Reading never settles it.
        var state: String {
            current.rawValue
        }

        fileprivate var current: OperatorPresenceState {
            isHere && !isOverdue ? .here : .away
        }
    }

    /// Plain lock-backed presence value for one live chat, readable from any thread without
    /// hopping to the main actor. `OperatorPresenceCoordinator` is its sole writer.
    private struct PublishedEntry {
        let tabID: UUID
        let isHere: Bool
        var lastActivity: ContinuousClock.Instant
        var deadline: ContinuousClock.Instant?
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
        var entries: [UUID: PublishedEntry] = [:]
    }

    /// Process-wide reference to the active shared presence coordinator so off-main readers
    /// (`OperatorPresenceRouting`, `AgentSessionLinkExecutionRuntime`) read its lock-backed value
    /// synchronously without hopping to the main actor.
    private nonisolated static let sharedValueCoordinator = OSAllocatedUnfairLock<OperatorPresenceCoordinator?>(initialState: nil)

    /// By chat.
    private nonisolated let published = OSAllocatedUnfairLock(initialState: PublishedSnapshot())
    /// `UserDefaults` is documented as thread-safe.
    private nonisolated(unsafe) let defaults: UserDefaults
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
    fileprivate var windows: [UUID: Set<Int>] = [:]
    fileprivate var presenters: [UUID: NSHashTable<WindowOperatorPresence>] = [:]
    private var lastGeneration: UInt64 = 0
    private var isAsleep = false
    private(set) var observations: Set<AnyCancellable> = []
    private(set) var inputMonitor: Any?
    private var queuedStarts: [(record: Record, deliver: @MainActor () async -> String)] = []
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
        for record in records.values {
            if !preferences.announcesAway { withdrawAutomatic(record) }
            reconcile(record, keepingResumable: true)
            guard record.isHere, !settleIfOverdue(record) else { continue }
            schedule(record)
            settleIfOverdue(record)
        }
    }

    func start(in manager: WindowStatesManager?) {
        guard !isActive else { return }
        isActive = true
        published.withLock { $0.isActive = true }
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
        manager.agentRuntimeStore.writerInvalidations.sink { [weak self] id in
            self?.writerInvalidated(id)
        }.store(in: &observations)
        manager.agentRuntimeStore.writerRunStateChanges.sink { [weak self] ids in
            ids.forEach { self?.refresh($0) }
        }.store(in: &observations)
        GlobalSettingsStore.shared.automaticWakePauseChanges.sink { [weak self] paused in
            self?.automaticWakePauseChanged(paused)
        }.store(in: &observations)
        AgentSessionLinkRuntimeBridge.shared.presentation.$scopeSnapshot
            .map(\.revision)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                self?.reconcileAllKeepingResumable()
            }
            .store(in: &observations)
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
        let sessions = manager?.agentRuntimeStore.retainedExecutionHosts.flatMap(\.scope.sessions.values) ?? []
        Set(sessions.compactMap(\.activeAgentSessionID)).forEach(refresh)
    }

    /// Every chat reads as not sharing at once. Its saved mode and the other choices stay.
    func stop() {
        guard isActive else { return }
        isActive = false
        published.withLock {
            $0.isActive = false
            $0.entries.removeAll()
        }
        Self.sharedValueCoordinator.withLock {
            if $0 === self { $0 = nil }
        }
        observations.removeAll()
        inputMonitor.map(NSEvent.removeMonitor)
        inputMonitor = nil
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
        guard active, let entry, entry.isLive, tabID == nil || entry.tabID == tabID else { return nil }
        let stored = OperatorPresencePreferences(defaults)
        let modes = OperatorPresencePreferences.sessionModes(in: defaults)
        switch OperatorPresencePreferences.mode(for: sessionID, in: modes) {
        case .on:
            break
        case .off, nil:
            return nil
        case .auto:
            guard stored.scope == .overseersAndOptedIn,
                  entry.role?.withLiveGrant({ true }) == true || entry.hasActiveParkedLink
            else { return nil }
        }
        let isOverdue = entry.isHere && entry.deadline.map { now >= $0 } ?? false
        return entry.isHere && !isOverdue ? .here : .away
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
    nonisolated func listedState(
        windowID: Int, workspaceID: UUID?, tabID: UUID?, at now: ContinuousClock.Instant = .now
    ) -> String? {
        let match = published.withLock { snapshot -> (UUID, PublishedEntry)? in
            guard snapshot.isActive else { return nil }
            return snapshot.entries.first {
                $0.value.listedWindowID == windowID
                    && $0.value.listedWorkspaceID == workspaceID
                    && $0.value.tabID == tabID
            }
        }
        guard let (sessionID, entry) = match,
              let listedMode = entry.listedMode,
              entry.preferences == OperatorPresencePreferences(defaults),
              listedMode == OperatorPresencePreferences.mode(for: sessionID, in: OperatorPresencePreferences.sessionModes(in: defaults)),
              listedMode == .on || entry.role?.withLiveGrant({ true }) == true
        else { return nil }
        let isRecent = entry.preferences.inactivityMinutes.map { now < entry.lastActivity.advanced(by: .seconds($0 * 60)) } ?? true
        return (entry.isHere && isRecent ? OperatorPresenceState.here : .away).rawValue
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
               let mode = mode(for: sessionID)
            {
                (target.windowID, target.workspaceID, mode)
            } else {
                nil
            }
        let entry = PublishedEntry(
            tabID: record.carrier.endpoint.tabID,
            isHere: record.isHere,
            lastActivity: record.lastActivity,
            deadline: record.deadline,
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
        let current = manager?.agentRuntimeStore.resolveWriter(sessionID: sessionID)
        if case let .unique(writer)? = current, writer.identity == records[sessionID]?.carrier.writer { return }
        published.withLock { $0.entries[sessionID] = nil }
    }

    func uniqueWindow(for sessionID: UUID) -> Int? {
        guard let ids = windows[sessionID], ids.count == 1 else { return nil }
        return ids.first
    }

    // MARK: Eligibility

    static func supports(_ session: AgentTabSession) -> Bool {
        let agent = session.selectedAgent
        return agent == .codexExec || agent.usesClaudeNativeRuntime || agent.acpProviderID != nil
    }

    private func resolve(_ sessionID: UUID) -> Resolution {
        if let customResolve { return customResolve(sessionID) }
        guard let manager, !manager.isTerminating else { return .gone }
        switch manager.agentRuntimeStore.resolveWriter(sessionID: sessionID) {
        case .unavailable(.bindingTransition): return .suspended
        case .conflicting, .unavailable: return .gone
        case let .unique(writer):
            guard Self.supports(writer.session) else { return .gone }
            let tabID = writer.session.tabID
            guard let activation = writer.currentCanonicalHost?.workspaceActivation,
                  let runtime = writer.scope.linkExecution, runtime.commands.isAvailable(),
                  let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: tabID), runtime.admit(endpoint: endpoint) != nil
            else { return .suspended }
            return .live(.init(writer: writer.identity, endpoint: endpoint, runtime: runtime, openTab: { [weak activation] in
                await activation?.authority.agentCarrierPlacement(
                    .init(workspaceID: endpoint.workspaceID, contextID: tabID), sessionID: sessionID
                ).map { ($0.placement == .openTab, $0.workspaceRevision) }
            }, stillCarriesOpenTab: { [weak activation] revision in
                activation?.stillCarriesOpenTab(tabID: tabID, sessionID: sessionID, provenAt: revision) == true
            }, projectTabs: { [weak activation] in
                let project = activation?.workspaceLease?.snapshot.document.metadata
                return (project?.activeContextID.map { [$0] } ?? []) + (project?.contexts.map(\.identity.contextID) ?? [])
            }))
        }
    }

    /// One changed writer. A replacement always starts Away.
    func refresh(_ sessionID: UUID) {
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
                let record = Record(carrier, generation: nextGeneration(), now: now)
                records[sessionID] = record
                if let props = carrier.runtime?.scope?.presentation.monitorProps(for: carrier.endpoint) {
                    outboundLinksChanged(props, endpoint: carrier.endpoint)
                }
                proveOpenTabIfHidden(record)
            }
        }
        publish(sessionID)
    }

    /// A committed stash or close ends a hidden Here, so reopening that tab cannot revive it.
    /// With no earlier read to defend, the committed tabs decide.
    func committedTabsChanged(in workspaces: Set<UUID>) {
        for record in records.values where workspaces.contains(record.carrier.endpoint.workspaceID) && !isPresented(record)
            && !record.carrier.stillCarriesOpenTab(record.openTabRevision ?? 0)
        {
            close(record)
            publish(record.sessionID)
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
        records.removeValue(forKey: sessionID).map(endSharing)
    }

    /// Also stops an unwritten Away message, which `set` alone would let through.
    private func endSharing(_ record: Record) {
        record.pending?.withdraw()
        set(.away, record)
    }

    fileprivate func isLive(_ record: Record) -> Bool {
        guard let carrier = currentCarrier(record) else { return false }
        return isPresented(record) || record.awaitsFirstProof || record.openTabRevision.map(carrier.stillCarriesOpenTab) == true
    }

    /// Nil unless this exact writer is still the live one. It does not show that its tab is open.
    private func currentCarrier(_ record: Record) -> Carrier? {
        guard isActive, records[record.sessionID] === record, case let .live(carrier) = resolve(record.sessionID),
              carrier.writer == record.carrier.writer, carrier.endpoint == record.carrier.endpoint else { return nil }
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
        let isOpen = proof.map { $0.isOpen && record.carrier.stillCarriesOpenTab($0.revision) }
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
        let autoDefault = autoParticipates(record, preferences)
        let targetMode: OperatorPresencePreferences.Mode = share == autoDefault ? .auto : (share ? .on : .off)
        setMode(targetMode, record)
    }

    private func autoParticipates(_ record: Record, _ preferences: OperatorPresencePreferences) -> Bool {
        preferences.scope == .overseersAndOptedIn
            && (record.role?.withLiveGrant { true } == true || record.parkable.contains { isParked($0.key, $0.value) })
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
                let bookkeeping = AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference
                let links = Dictionary(uniqueKeysWithValues: outbound.compactMap { reference in
                    bookkeeping[reference].flatMap { $0.observerEndpoint == endpoint ? (reference, $0) : nil }
                })
                // After a gap, Here survives only if the same saved link resumed. A new link starts Away.
                let saved = Set(record.parkable.values.compactMap(\.token))
                if !participates(record), saved.isDisjoint(with: links.values.compactMap(\.token)) { endSharing(record) }
                record.parkable = links.merging(record.parkable.filter(isParkedReference)) { live, _ in live }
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
        return AgentSessionLinkRuntimeBridge.shared.launchCoordinator?
            .parkedReference(for: link.pair, token: token, assertedAt: generation) == reference
    }

    private func hasConsent(_ link: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping) -> Bool {
        link.pair.sourceScopeID.map {
            AgentSessionLinkRuntimeBridge.shared.delegationScopes.linkConsent.permits(
                scopeID: $0, observer: link.pair.observerSessionID, target: link.pair.targetSessionID, at: Date()
            )
        } ?? true
    }

    // MARK: State and time

    func sample(_ session: AgentTabSession) -> OperatorPresenceState? {
        guard let id = session.activeAgentSessionID, let record = records[id],
              record.carrier.endpoint.tabID == session.tabID, shares(record) else { return nil }
        list(id)
        return presenceState(for: id, tabID: session.tabID, at: now())
    }

    fileprivate func set(_ state: OperatorPresenceState, _ record: Record) {
        guard state == .away || shares(record) else { return }
        if record.pending?.announcement?.state != state { record.pending?.withdraw() }
        let changed = record.current != state || (state == .away && record.isHere)
        // Away outranks any composer submission already in flight, even when repeated.
        if changed || state == .away { record.generation = nextGeneration() }
        record.isHere = state == .here
        if record.isHere {
            record.lastActivity = now()
            schedule(record)
        } else {
            record.timer?.cancel()
            (record.timer, record.deadline, record.occupancy) = (nil, nil, nil)
        }
        list(record.sessionID)
        if changed { publish(record.sessionID) }
    }

    /// Later activity only moves the deadline; the one sleeper checks it again when it wakes.
    private func schedule(_ record: Record) {
        let previous = record.deadline
        record.deadline = preferences.inactivityMinutes.map { record.lastActivity.advanced(by: .seconds($0 * 60)) }
        published.withLock { [id = record.sessionID, time = record.lastActivity, deadline = record.deadline] in
            $0.entries[id]?.lastActivity = time
            $0.entries[id]?.deadline = deadline
        }
        guard let deadline = record.deadline else {
            record.timer?.cancel()
            (record.timer, record.occupancy) = (nil, nil)
            return
        }
        if record.occupancy == nil, let session = record.carrier.runtime?.sessions[record.carrier.endpoint.tabID] {
            // A blocker that changes after the deadline must not turn a late expiry into a message.
            record.occupancy = session.monitorReadinessChangePublisher.merge(with: session.operatorPresenceOccupancySignal)
                .sink { [weak self, weak record] in _ = record.map { self?.settleIfOverdue($0) } }
        }
        if record.timer != nil, let previous, previous <= deadline { return }
        record.timer?.cancel()
        record.timer = Task { [weak self, weak record, sleep] in
            while let next = record?.deadline {
                do { try await sleep(next) } catch { return }
                guard !Task.isCancelled, let self, let record else { return }
                if record.isOverdue { return expire(record) }
            }
        }
    }

    private func expire(_ record: Record) {
        // Stay silent if the stored preferences changed and that change is not applied yet.
        let isCurrent = preferences == OperatorPresencePreferences(defaults)
        let minutes = isCurrent && preferences.announcesAway && !isAsleep && !GlobalSettingsStore.sharedSessionSettings().automaticWakesPaused
            ? preferences.inactivityMinutes : nil
        record.timer = nil // This runs on that task; cancelling it would refuse the message below.
        set(.away, record)
        guard let minutes else { return }
        let deliver = beginAnnouncement(.away, origin: .inactivity(minutes: minutes), record)
        Task { _ = await deliver() }
    }

    @discardableResult
    private func settleIfOverdue(_ record: Record) -> Bool {
        guard record.isOverdue else { return false }
        set(.away, record)
        return true
    }

    func systemSleepChanged(_ asleep: Bool) {
        isAsleep = asleep
        if !asleep { records.values.forEach { settleIfOverdue($0) } }
    }

    /// A deadline that passed while paused stays silent, even if its sleeper has not fired yet.
    func automaticWakePauseChanged(_ paused: Bool) {
        for record in records.values {
            if paused { withdrawAutomatic(record) } else { settleIfOverdue(record) }
        }
    }

    private func withdrawAutomatic(_ record: Record) {
        if case .inactivity = record.pending?.announcement?.origin { record.pending?.withdraw() }
    }

    private func noteInput(_ event: NSEvent) {
        // Scroll momentum is not input.
        guard event.type != .scrollWheel || event.momentumPhase.isEmpty && (event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0),
              let proxy = event.window?.delegate as? InterceptingWindowDelegateProxy,
              let window = proxy.windowState ?? proxy.host?.state else { return }
        window.operatorPresence.record.map(noteActivity)
    }

    /// Renews a current Here. Activity alone never turns Away into Here.
    private func noteActivity(_ record: Record) {
        guard record.isHere, !settleIfOverdue(record) else { return }
        record.lastActivity = now()
        schedule(record)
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

    /// Checks idleness and reserves now; the returned step launches. Busy never retries.
    func beginAnnouncement(
        _ state: OperatorPresenceState, origin: OperatorPresenceAnnouncement.Origin, _ record: Record
    ) -> @MainActor () async -> String {
        guard shares(record), let runtime = record.carrier.runtime else { return { "unavailable" } }
        // A withdrawn message that never left the queue has nothing to settle.
        if record.pending?.isWithdrawn == true, let index = queuedStarts.firstIndex(where: { $0.record === record }) {
            queuedStarts.remove(at: index)
            record.pending = nil
        }
        guard record.pending == nil else { return { "busy" } }
        let (pending, deliver) = runtime.beginOperatorAnnouncement(
            .init(state: state, origin: origin), endpoint: record.carrier.endpoint,
            revalidate: { [weak self, weak record] in
                guard let self, let record else { return false }
                if isPresented(record) { return true }
                return await proveOpenTab(record)
            },
            stillCurrent: { [weak self, weak record] in
                record.map { $0.current == state && self?.shares($0) == true } ?? false
            }
        )
        record.pending = pending
        return {
            defer { if record.pending === pending { record.pending = nil } }
            return pending?.isWithdrawn == true ? "stale" : await deliver()
        }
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

    /// App UI actions: I'm Back wakes and shows sharing chats; I'm Away marks sharing chats Away
    /// silently without waking idle agents.
    @discardableResult
    func performUIAction(_ state: OperatorPresenceState) -> Task<Outcome, Never> {
        switch state {
        case .here:
            perform(.here, announces: true, presents: true)
        case .away:
            perform(.away, announces: false, presents: false)
        }
    }

    /// The one operation behind I'm Back, I'm Away and extended CLI requests. States and idle checks settle
    /// before this returns. The task then finishes hidden chats whose open tab must be read first, and Back's windows.
    @discardableResult
    func perform(
        _ state: OperatorPresenceState, announces: Bool = true, presents: Bool = true, on exact: Set<UUID>? = nil
    ) -> Task<Outcome, Never> {
        preferencesChanged()
        guard isActive, manager?.isTerminating != true else { return Task { Outcome() } }
        if let exact { exact.forEach(refresh) } else { refreshRetainedWriters() }
        var outcome = Outcome()
        var shown: [Shown] = [], unproven: [(record: Record, generation: UInt64, refusal: String?)] = []
        for record in exact.map({ $0.compactMap { records[$0] } }) ?? Array(records.values) {
            // Away also reaches chats that do not share now, so no pending reveal or composer mark outlives it.
            set(state, record)
            if shares(record) {
                outcome.wakes[record.sessionID] = announces ? enqueue(state, isGlobal: exact == nil, record) : "none"
                shown.append((record, hereCheck(record)))
            } else if participates(record), currentCarrier(record) != nil {
                // The latest choice wins, whichever proof returns first.
                record.generation = nextGeneration()
                unproven.append((record, record.generation, refusal(record)))
            }
        }
        // The windows' order at the click decides which one ends in front.
        let order = presents && state == .here ? presentation.ordered() : nil
        return Task { [outcome] in
            var outcome = outcome
            for (record, generation, refusal) in unproven {
                guard await proveOpenTab(record), record.generation == generation, shares(record) else { continue }
                set(state, record)
                // A chat that was busy at the click stays skipped.
                outcome.wakes[record.sessionID] = announces ? refusal ?? enqueue(state, isGlobal: exact == nil, record) : "none"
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

    private func refusal(_ record: Record) -> String? {
        guard let runtime = record.carrier.runtime else { return "unavailable" }
        return record.pending == nil && runtime.operatorAnnouncementIsIdle(record.carrier.endpoint) ? nil : "busy"
    }

    /// Reserves now and launches in turn. A busy chat is skipped, never queued.
    private func enqueue(_ state: OperatorPresenceState, isGlobal: Bool, _ record: Record) -> String {
        let previous = record.pending
        let deliver = beginAnnouncement(state, origin: isGlobal ? .global : .window, record)
        guard let pending = record.pending, pending !== previous else { return refusal(record) ?? "unavailable" }
        queuedStarts.append((record, deliver))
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

    var state: String {
        record?.state ?? OperatorPresenceState.away.rawValue
    }

    var generation: UInt64 {
        record?.generation ?? 0
    }

    /// Nil when Here has no deadline.
    var remaining: Duration? {
        record.flatMap { record in record.deadline.map { record.now().duration(to: $0) } }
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

    /// Stores `.auto` when the desired state matches this chat's `Auto` default, or an explicit
    /// `.on`/`.off` override otherwise.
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
        setHere(true)
    }

    /// A claim can still be blocked or withdrawn. Never let its eventual result override a later Away.
    func composerFinished(_ result: AgentModeViewModel.UserTurnSubmissionResult, manualGeneration: UInt64?) {
        guard result == .submitted, generation == manualGeneration else { return }
        setHere(true)
    }

    /// Repeating Here only renews it, so an already reserved launch stays valid.
    func setHere(_ here: Bool) {
        if let record { index.set(here ? .here : .away, record) }
    }

    /// Applies the state and checks idleness now. Run the returned step to launch.
    func beginAnnouncement(_ state: OperatorPresenceState) -> @MainActor () async -> String {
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

extension AgentSessionLinkExecutionRuntime {
    func operatorPresence(for session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID) -> OperatorPresenceState? {
        guard commands.isAvailable(), !dispatchID.isHeadlessRun, sessions[session.tabID] === session,
              let sessionID = session.activeAgentSessionID else { return nil }
        if let customOwner = customOperatorPresenceOwner {
            return customOwner()?.sample(session)
        }
        return operatorPresenceValue(sessionID, session.tabID)
    }

    private func operatorAnnouncementIsUnblocked(_ session: TabSession) -> Bool {
        !session.hasLinkedWakeDraft && !session.isComposerSubmissionInFlight
            && session.oversight.pendingAutoWake == nil && !session.oversight.autoWakeReevaluationOwed
            && !session.mcpFollowUpRunPending && session.waitingPrompt == nil
            && session.codexFallbackQueue.isEmpty && session.codexFallbackDispatchInFlight == nil
            && agentSessionLinkPeriodicPreparationIsUnblocked(session)
    }

    func operatorAnnouncementIsIdle(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard let session = sessions[endpoint.tabID] else { return false }
        return operatorAnnouncementIsUnblocked(session) && session.activeRunOwnership == nil
            && agentSessionLinkAutoWakeRoute(session) == .idleFollowUp && Self.agentSessionLinkPeriodicWakeSessionIsIdle(session)
    }

    /// Checks idleness now; `deliver` launches. A nil observation means nothing was admitted.
    func beginOperatorAnnouncement(
        _ event: OperatorPresenceAnnouncement, endpoint: DomainAgentSessionLinkEndpointIdentity,
        revalidate: @escaping @MainActor () async -> Bool = { true }, stillCurrent: @escaping @MainActor () -> Bool
    ) -> (AgentRunDispatchObservation?, deliver: @MainActor () async -> String) {
        guard commands.isAvailable(), let command = admit(endpoint: endpoint), stillCurrent() else { return (nil, { "stale" }) }
        let session = command.writer.session
        let agent = session.selectedAgent
        guard OperatorPresenceCoordinator.supports(session), session.pendingHandoff.providerSwitchDelivery == nil else {
            return (nil, { "unavailable" })
        }
        let stop = AgentRunStartStopFence(session: session)
        var attempt: AgentRunOwnership?
        var placement: AgentSessionLinkHostMarkerPlacement?
        let observation = AgentRunDispatchObservation(announcement: event) { [weak self] in
            // A late confirmation may record history, but only on the binding that sent it.
            guard let self, let placement, sessions[endpoint.tabID] === session,
                  agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint else { return }
            session.appendOperatorPresenceReceipt(event, placement: placement)
            requestUIRefresh(tabID: endpoint.tabID, urgent: true)
            scheduleSave(for: session)
        }
        func current() -> Bool {
            !Task.isCancelled && !observation.isWithdrawn && command.isCurrent && stillCurrent() && session.selectedAgent == agent
                && stop.permitsStart(of: session) && session.pendingHandoff.providerSwitchDelivery == nil
        }
        /// Before ownership transfers, repeat both idle gates. After transfer only our own
        /// active attempt is allowed; new composer work, interactions and wakes still win.
        func ready() -> Bool {
            guard current() else { return false }
            guard let attempt else { return operatorAnnouncementIsIdle(endpoint) }
            return operatorAnnouncementIsUnblocked(session) && session.isCurrentRunAttemptForCurrentBinding(attempt)
        }
        guard ready() else { return (nil, current() ? { "busy" } : { "stale" }) }
        placement = session.reserveHostMarkerPlacement()
        let options = AgentDirectRunStartOptions(
            skipsSlashExpansion: true, ignoresPendingHandoff: true, stopFence: stop,
            externalInputFence: AgentDispatchFence(isOperatorAnnouncement: true, ready, revalidate: revalidate)
        )
        let recorder = AgentRunStartOutcomeRecorder(allowsStartup: ready, attemptStarted: { attempt = $0 })
        recorder.dispatchObservation = observation
        return (observation, { [self] in
            let native = await startAgentRun(
                command: command, initialMessage: "", directStartOptions: options,
                startOutcome: recorder, providerSwitchPreparation: nil
            )
            if native != nil {
                observation.finish()
            } else if !recorder.outcome.didStart || attempt == nil {
                return current() ? "unavailable" : "stale"
            }
            switch await observation.outcome() {
            case .dispatched: return "started"
            case .unconfirmed: return "unconfirmed"
            case .queued, .notAttempted: return current() ? "unavailable" : "stale"
            }
        })
    }
}
