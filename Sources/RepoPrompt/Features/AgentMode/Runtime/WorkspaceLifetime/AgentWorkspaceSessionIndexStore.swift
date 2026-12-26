import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptInstrumentation

enum AgentSidebarDateSectionBucket: CaseIterable, Hashable, Identifiable {
    case pinned
    case today
    case yesterday
    case previous

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .pinned:
            "Pinned"
        case .today:
            "Today"
        case .yesterday:
            "Yesterday"
        case .previous:
            "Previous"
        }
    }

    static func bucket(
        for date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> AgentSidebarDateSectionBucket {
        let clampedDate = min(date, now)
        let todayStart = calendar.startOfDay(for: now)
        let dateStart = calendar.startOfDay(for: clampedDate)
        if dateStart == todayStart {
            return .today
        }
        if let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart),
           calendar.isDate(dateStart, inSameDayAs: yesterdayStart)
        {
            return .yesterday
        }
        return .previous
    }

    /// Model identity for one contiguous run of this bucket.
    ///
    /// The sidebar list does not use this as a `ForEach` key. Each row is keyed
    /// by its own id. `ordinal` keeps repeated runs of a day distinct during restoration.
    func sectionID(ordinal: Int) -> UUID {
        let bucketByte: UInt8 = switch self {
        case .pinned:
            0
        case .today:
            1
        case .yesterday:
            2
        case .previous:
            3
        }
        return UUID(uuid: (
            0xB7, 0xA1, 0xD0, bucketByte,
            0x00, 0x00,
            0x40, 0x00,
            0x80, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, UInt8(clamping: ordinal)
        ))
    }
}

/// Settlement of the selected tab's restoration, derived from the same presentation records and loader
/// exits as the pane (§5.5 selected side). Read-only; shared with the sidebar baseline join.
enum AgentSelectedRestorationSettlement: Equatable {
    enum Reason: Equatable {
        case payloadApplied
        case fresh
        case unbound
        case missing
        case loadFailed
        case persistenceSuppressed
        case interrupted
        case localStateReclassified
        case noSelection
        case workspaceUnavailable
    }

    case pending
    case settled(Reason)
}

/// Store-owned sidebar restoration baseline (§5.2): captured once per index owner from persisted
/// metadata only, then extended by admission. It stabilizes unpinned placement and date headings
/// and is never persisted. Pins retain their explicit order or sort by display title.
struct AgentSidebarRestoreBaseline: Equatable {
    struct Entry: Equatable {
        let ordinal: Int
        let persistedLastModified: Date
        let bucket: AgentSidebarDateSectionBucket
    }

    let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    let capturedAt: Date
    let calendar: Calendar
    private(set) var entries: [UUID: Entry] = [:]
    /// Monotonic in-memory revision; consumers fingerprint it instead of the entries.
    var revision: UInt64

    init(
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        capturedAt: Date,
        calendar: Calendar,
        orderedTabs: [ComposeTabState],
        revision: UInt64 = 0
    ) {
        self.owner = owner
        self.capturedAt = capturedAt
        self.calendar = calendar
        self.revision = revision
        _ = admit(orderedTabs)
    }

    /// Bucket of `date` against the captured clock/calendar, so headings cannot relabel mid-restore.
    func bucket(for date: Date) -> AgentSidebarDateSectionBucket {
        .bucket(for: date, relativeTo: capturedAt, calendar: calendar)
    }

    /// Appends uncovered tabs in their given order without renumbering; returns whether coverage grew.
    /// Removed rows keep their reservation, so a reappearing row returns to its original ordinal.
    mutating func admit(_ tabs: [ComposeTabState]) -> Bool {
        var admitted = false
        for tab in tabs where entries[tab.id] == nil {
            entries[tab.id] = Entry(
                ordinal: entries.count,
                persistedLastModified: tab.lastModified,
                bucket: bucket(for: tab.lastModified)
            )
            admitted = true
        }
        return admitted
    }
}

/// Two-sided restore join (§5.2/§5.5): normal release waits for index and selection.
/// A bounded positional deadline may release the baseline without settling either producer.
struct AgentSidebarRestoreJoin: Equatable {
    enum IndexOutcome: Equatable {
        case success
        case skipped
        case failed
        case cancelled
    }

    enum DeferralReason: Equatable {
        case agentModeInactive
    }

    enum IndexSide: Equatable {
        /// Awaiting the owner's refresh; `generation` is the existing refresh token once one started.
        case pending(generation: UInt64?)
        case deferred(DeferralReason)
        /// Staged final metadata; the latest local overlay is applied at release.
        case terminal(
            generation: UInt64?,
            outcome: IndexOutcome,
            entries: [UUID: AgentSessionIndexEntry],
            ready: Bool
        )

        var isTerminal: Bool {
            if case .terminal = self { true } else { false }
        }
    }

    enum SelectedReason: Equatable {
        case restoration(AgentSelectedRestorationSettlement.Reason)
        case selectionChanged
        case bindingChanged
        case notPresented
    }

    enum SelectedSide: Equatable {
        case discovering
        case waiting
        case settled(SelectedReason)

        var isSettled: Bool {
            if case .settled = self { true } else { false }
        }
    }

    /// The initially selected restoration target the selected side follows (never a later selection).
    let initialTabID: UUID?
    let initialBindingID: UUID?
    var index: IndexSide
    var selected: SelectedSide

    var isReleasable: Bool {
        index.isTerminal && selected.isSettled
    }
}

/// Reasons the session-index state changed, used by the store to notify the
/// delegate (the view model) so it can trigger sidebar UI sync.
enum SessionIndexStateChangeReason {
    case sessionIndex
    /// A row changed without changing the child-parent census.
    case sessionMetadata
    case sortDates
    case sessionList
    /// Coalesced restoration release or baseline-only change (§5.6): exactly one notification after the
    /// final index, dates, readiness and baseline removal are installed together.
    case restoreProjection
}

/// Delegate protocol for `AgentWorkspaceSessionIndexStore`. The view model
/// conforms to provide workspace queries and receive change notifications.
@MainActor
protocol AgentWorkspaceSessionIndexStoreDelegate: AnyObject {
    /// The active workspace ID used for owner-validation. Mirrors
    /// `AgentModeViewModel.activeWorkspaceIDForSessionIndexOwnership`.
    var activeWorkspaceIDForSessionIndexOwnership: UUID? { get }

    /// The manager's active workspace ID without last-known snapshot fallback.
    /// Used to validate an explicit nil workspace activation so unload cleanup
    /// is not rejected by a stale snapshot from the previous workspace.
    var activeWorkspaceIDForWorkspaceUnloadValidation: UUID? { get }

    /// Whether the active-workspace-ID check should be enforced for non-nil
    /// workspace activations. Mirrors the pre-extraction behavior: the check
    /// is enforced only when a workspace manager is present or a DEBUG test
    /// override is set. Without either (e.g. tests that drive
    /// `handleWorkspaceSwitch` directly with no manager), the check is skipped
    /// so owner validation does not fall back to a stale or nil
    /// `lastKnownWorkspaceSnapshot`.
    var enforcesActiveWorkspaceIDForSessionIndexOwnership: Bool { get }

    /// Captures the metadata-only sidebar restoration baseline for `workspace` (§5.3). Mirrors
    /// `AgentModeViewModel.makeSidebarRestoreBaseline(for:owner:now:calendar:)`.
    func makeSidebarRestoreBaseline(
        for workspace: WorkspaceModel,
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        now: Date,
        calendar: Calendar
    ) -> AgentSidebarRestoreBaseline

    /// Called when `sessionIndex`, `sessionListSortDates`, or
    /// `sessionListCacheReady` changes. The delegate dispatches to
    /// `syncSidebarUIState` as appropriate for the reason.
    func sessionIndexStore(
        _ store: AgentWorkspaceSessionIndexStore,
        didChangeStateWithReason reason: SessionIndexStateChangeReason
    )
}

/// Owns the session-index data and workspace-owner epoch machinery previously
/// embedded in `AgentModeViewModel`. The store publishes the three data
/// properties (`sessionIndex`, `sessionListSortDates`, `sessionListCacheReady`)
/// and validates owner currency before exposing them via `ownerValidated*`
/// projections.
///
/// The refresh-token machinery and the `refreshSessionListCache` flow remain on
/// the view model because they are deeply coupled to the refresh pipeline
/// (~500 lines, 107 references). The store owns the DATA and OWNER VALIDATION;
/// the view model owns the REFRESH FLOW that populates the data.
@MainActor
final class AgentWorkspaceSessionIndexStore: ObservableObject {
    private let perfRecorder: any AgentModePerfRecording

    private let restorationDeadlineWait: @Sendable () async throws -> Void

    init(
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        restorationDeadlineWait: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(10))
        }
    ) {
        self.perfRecorder = perfRecorder
        self.restorationDeadlineWait = restorationDeadlineWait
    }

    /// Owner epoch tracking which workspace activation produced the current
    /// session index. Moved out of `AgentModeViewModel` to reduce
    /// workspace-specific state on the view model. The VM retains a typealias
    /// for backward compatibility.
    struct SessionIndexOwner: Equatable {
        let workspaceID: UUID?
        let activationEpoch: UInt64
    }

    enum SessionIndexMembershipChange {
        case added(UUID)
        case removed(Set<UUID>)
        case replaced
    }

    private struct SessionIndexDelta {
        let id: UUID
        let tabIDs: Set<UUID>
        /// The chat was added, removed, reparented or moved, so the census must be rebuilt.
        let changesMembership: Bool
    }

    weak var delegate: AgentWorkspaceSessionIndexStoreDelegate? {
        didSet {
            syncOffMainSnapshot()
        }
    }

    var onSessionIndexMembershipChange: (@MainActor (SessionIndexMembershipChange) -> Void)?

    private var suppressDelegateNotifications = false
    private var suppressMembershipNotification = false
    /// Set just before a single-chat write; the write's observer takes it and touches only that chat.
    private var sessionIndexDelta: SessionIndexDelta?
    private var sessionIDsByTabID: [UUID: Set<UUID>] = [:]
    private var sessionEntriesByTabID: [UUID: [AgentSessionIndexEntry]] = [:]
    #if DEBUG
        var test_metadataRowsVisited = 0
    #endif

    // MARK: - Published data (formerly @Published on AgentModeViewModel)

    /// Changes on every index write. Compare this instead of keeping a copy of `sessionIndex`:
    /// a kept copy makes the next single-chat update copy the whole dictionary.
    private(set) var sessionIndexRevision: UInt64 = 0

    /// Not `@Published`: its setter copies the whole dictionary for a single-chat update.
    /// The delegate and `observeSnapshotChanges()` report changes.
    private(set) var sessionIndex: [UUID: AgentSessionIndexEntry] = [:] {
        didSet {
            sessionIndexRevision &+= 1
            if let delta = sessionIndexDelta {
                sessionIndexDelta = nil
                publish(delta)
            } else {
                DelegationDisplayNames.recordSessionTitles(sessionIndex)
                sessionIDsByTabID.removeAll(keepingCapacity: true)
                sessionEntriesByTabID.removeAll(keepingCapacity: true)
                for entry in sessionIndex.values {
                    #if DEBUG
                        test_metadataRowsVisited += 1
                    #endif
                    sessionIDsByTabID[entry.tabID, default: []].insert(entry.id)
                    sessionEntriesByTabID[entry.tabID, default: []].append(entry)
                }
                if !suppressMembershipNotification {
                    onSessionIndexMembershipChange?(.replaced)
                }
                syncOffMainSnapshot()
            }
            guard !suppressDelegateNotifications else { return }
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sessionIndex)
        }
    }

    @Published private(set) var sessionListSortDates: [UUID: Date] = [:] {
        didSet {
            guard !suppressDelegateNotifications else { return }
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sortDates)
        }
    }

    @Published private(set) var sessionListCacheReady: Bool = false {
        didSet {
            syncOffMainSnapshot()
            guard sessionListCacheReady != oldValue else { return }
            if !suppressMembershipNotification {
                onSessionIndexMembershipChange?(.replaced)
            }
            guard !suppressDelegateNotifications else { return }
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sessionList)
        }
    }

    // MARK: - Owner / epoch state

    struct W25SessionIndexSnapshot {
        var latestOwner: SessionIndexOwner?
        var owner: SessionIndexOwner?
        var readyOwner: SessionIndexOwner?
        var sessionListCacheReady: Bool = false
        var ownerValidatedSessionListCacheReady: Bool = false
        var ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] = [:]
        var entriesByTabID: [UUID: [AgentSessionIndexEntry]]
        var isOwnerCurrent: Bool = false

        nonisolated init(
            latestOwner: SessionIndexOwner? = nil,
            owner: SessionIndexOwner? = nil,
            readyOwner: SessionIndexOwner? = nil,
            sessionListCacheReady: Bool = false,
            ownerValidatedSessionListCacheReady: Bool = false,
            ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] = [:],
            entriesByTabID: [UUID: [AgentSessionIndexEntry]]? = nil,
            isOwnerCurrent: Bool = false
        ) {
            self.latestOwner = latestOwner
            self.owner = owner
            self.readyOwner = readyOwner
            self.sessionListCacheReady = sessionListCacheReady
            self.ownerValidatedSessionListCacheReady = ownerValidatedSessionListCacheReady
            self.ownerValidatedSessionIndex = ownerValidatedSessionIndex
            self.entriesByTabID = entriesByTabID ?? Dictionary(grouping: ownerValidatedSessionIndex.values, by: \.tabID)
            self.isOwnerCurrent = isOwnerCurrent
        }
    }

    private nonisolated let ownerSnapshotLock = OSAllocatedUnfairLock<W25SessionIndexSnapshot>(initialState: W25SessionIndexSnapshot())

    nonisolated func w25_snapshot() -> W25SessionIndexSnapshot {
        ownerSnapshotLock.withLock { $0 }
    }

    nonisolated var latestSessionIndexOwnerSnapshot: SessionIndexOwner? {
        ownerSnapshotLock.withLock { $0.latestOwner }
    }

    nonisolated var sessionIndexOwnerSnapshot: SessionIndexOwner? {
        ownerSnapshotLock.withLock { $0.owner }
    }

    private var snapshotObservers: [UUID: AsyncStream<Set<UUID>?>.Continuation] = [:]

    /// Yields the chats whose details changed, or nil when the whole snapshot must be read again.
    func observeSnapshotChanges() -> AsyncStream<Set<UUID>?> {
        let id = UUID()
        let (changes, signal) = AsyncStream<Set<UUID>?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        signal.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotObserver(id) }
        }
        snapshotObservers[id] = signal
        // Include any change between the consumer's first snapshot and registration.
        signal.yield(nil)
        return changes
    }

    private func removeSnapshotObserver(_ id: UUID) {
        snapshotObservers[id] = nil
    }

    private func signalSnapshotChange(_ sessionIDs: Set<UUID>?) {
        for observer in snapshotObservers.values {
            // A reader that has not caught up gets the unread change and this one together.
            guard case let .dropped(unread) = observer.yield(sessionIDs) else { continue }
            if let unread, let sessionIDs {
                observer.yield(unread.union(sessionIDs))
            } else {
                observer.yield(nil)
            }
        }
    }

    /// Changes one chat in place, so readers see either the old row or the new one.
    private func publish(_ delta: SessionIndexDelta) {
        let owner = sessionIndexOwner
        let entry = sessionIndex[delta.id]
        let tabs = delta.tabIDs.map { ($0, sessionEntriesByTabID[$0]) }
        if let entry {
            DelegationDisplayNames.recordSessionTitle(entry)
        }
        let updated = ownerSnapshotLock.withLock { snapshot -> Bool in
            guard snapshot.isOwnerCurrent, snapshot.owner == owner else { return false }
            snapshot.ownerValidatedSessionIndex[delta.id] = entry
            for (tabID, entries) in tabs {
                snapshot.entriesByTabID[tabID] = entries
            }
            return true
        }
        guard updated else { return syncOffMainSnapshot() }
        signalSnapshotChange(delta.changesMembership ? nil : [delta.id])
    }

    private func syncOffMainSnapshot() {
        let current = sessionIndexOwner
        let isCurrent = current.map { isOwnerCurrent($0) } ?? false
        let snapshot = W25SessionIndexSnapshot(
            latestOwner: latestSessionIndexOwner,
            owner: current,
            readyOwner: sessionListCacheReadyOwner,
            sessionListCacheReady: sessionListCacheReady,
            ownerValidatedSessionListCacheReady: ownerValidatedSessionListCacheReady,
            ownerValidatedSessionIndex: isCurrent ? sessionIndex : [:],
            entriesByTabID: isCurrent ? sessionEntriesByTabID : [:],
            isOwnerCurrent: isCurrent
        )
        ownerSnapshotLock.withLock { $0 = snapshot }
        signalSnapshotChange(nil)
    }

    private(set) var sessionIndexActivationEpoch: UInt64 = 0
    private(set) var latestSessionIndexOwner: SessionIndexOwner? {
        didSet {
            syncOffMainSnapshot()
        }
    }

    private(set) var sessionIndexOwner: SessionIndexOwner? {
        didSet {
            syncOffMainSnapshot()
        }
    }

    private(set) var sessionListSortDatesOwner: SessionIndexOwner?
    private(set) var sessionListCacheReadyOwner: SessionIndexOwner? {
        didSet {
            syncOffMainSnapshot()
        }
    }

    // MARK: - Local overlay (optimistic upserts/removals before refresh completes)

    private(set) var sessionIndexLocalUpserts: [UUID: AgentSessionIndexEntry] = [:]
    private(set) var sessionIndexLocalRemovals: Set<UUID> = []

    // MARK: - Sidebar restoration baseline and join (§5.2)

    /// Positional baseline for the installed owner's restoration; nil once released or abandoned.
    private(set) var sidebarRestoreBaseline: AgentSidebarRestoreBaseline?
    /// Index/selected join gating the baseline's single release.
    private(set) var sidebarRestoreJoin: AgentSidebarRestoreJoin?
    private var sidebarRestoreBaselineRevision: UInt64 = 0
    /// Armed once at owner installation; same-owner refreshes never extend the ten-second bound.
    private var sidebarRestoreDeadlineTask: Task<Void, Never>?

    deinit {
        for observer in snapshotObservers.values {
            observer.finish()
        }
        sidebarRestoreDeadlineTask?.cancel()
    }

    private func armSidebarRestoreDeadline(for owner: SessionIndexOwner) {
        let wait = restorationDeadlineWait
        sidebarRestoreDeadlineTask = Task { [weak self] in
            do {
                try await wait()
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.releaseSidebarRestore(owner: owner, allowIncomplete: true)
        }
    }

    private func cancelSidebarRestoreDeadline() {
        sidebarRestoreDeadlineTask?.cancel()
        sidebarRestoreDeadlineTask = nil
    }

    // MARK: - Workspace switch / owner creation

    @discardableResult
    func receiveWorkspaceSwitchNotification(_ workspace: WorkspaceModel?) -> SessionIndexOwner {
        sessionIndexActivationEpoch &+= 1
        let owner = SessionIndexOwner(
            workspaceID: workspace?.id,
            activationEpoch: sessionIndexActivationEpoch
        )
        latestSessionIndexOwner = owner
        return owner
    }

    // MARK: - Owner validation

    func isWorkspaceActivationCurrent(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?
    ) -> Bool {
        guard latestSessionIndexOwner == owner,
              owner.workspaceID == workspace?.id
        else {
            return false
        }
        if let delegate {
            if owner.workspaceID == nil, workspace == nil {
                return delegate.activeWorkspaceIDForWorkspaceUnloadValidation == nil
            }
            // Mirror the pre-extraction behavior: only enforce the
            // active-workspace-ID check when a workspace manager is present
            // or a DEBUG test override is set. Otherwise (e.g. tests that
            // drive `handleWorkspaceSwitch` with no manager) skip the check
            // so a stale/nil `lastKnownWorkspaceSnapshot` cannot reject a
            // fresh owner.
            guard delegate.enforcesActiveWorkspaceIDForSessionIndexOwnership else { return true }
            return delegate.activeWorkspaceIDForSessionIndexOwnership == owner.workspaceID
        }
        return true
    }

    func isOwnerCurrent(_ owner: SessionIndexOwner) -> Bool {
        guard latestSessionIndexOwner == owner,
              sessionIndexOwner == owner
        else {
            return false
        }
        return delegate?.activeWorkspaceIDForSessionIndexOwnership == owner.workspaceID
    }

    // MARK: - Owner-validated projections

    var ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
        guard let owner = sessionIndexOwner,
              isOwnerCurrent(owner)
        else {
            return [:]
        }
        return sessionIndex
    }

    /// Nil when the installed owner is not current, matching the empty owner-validated index.
    var ownerValidatedSessionIndexRevision: UInt64? {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner) else { return nil }
        return sessionIndexRevision
    }

    func ownerValidatedEntries(forTabID tabID: UUID) -> [AgentSessionIndexEntry] {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner) else { return [] }
        return (sessionIDsByTabID[tabID] ?? []).compactMap { id in
            #if DEBUG
                test_metadataRowsVisited += 1
            #endif
            return sessionIndex[id]
        }
    }

    var ownerValidatedSessionListSortDates: [UUID: Date] {
        guard let owner = sessionListSortDatesOwner,
              isOwnerCurrent(owner)
        else {
            return [:]
        }
        return sessionListSortDates
    }

    var ownerValidatedSessionListCacheReady: Bool {
        guard let owner = sessionListCacheReadyOwner,
              isOwnerCurrent(owner)
        else {
            return false
        }
        return sessionListCacheReady
    }

    var ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        guard let baseline = sidebarRestoreBaseline,
              isOwnerCurrent(baseline.owner)
        else {
            return nil
        }
        return baseline
    }

    /// The current owner's unreleased join, if any.
    var ownerValidatedSidebarRestoreJoin: AgentSidebarRestoreJoin? {
        guard let join = sidebarRestoreJoin, ownerValidatedSidebarRestoreBaseline != nil else { return nil }
        return join
    }

    func sidebarAutoArchiveOwner(workspaceID: UUID) -> SessionIndexOwner? {
        guard sessionListCacheReady,
              let owner = sessionListCacheReadyOwner,
              owner.workspaceID == workspaceID,
              isOwnerCurrent(owner)
        else {
            return nil
        }
        return owner
    }

    // MARK: - Mutation

    /// Installs a new owner, clearing all data and overlay state, and captures its restoration
    /// baseline/join together with the cleared index before one delegate notification (§5.3). The caller
    /// (the view model) is responsible for calling `cancelSessionIndexRefresh()` before this and
    /// resetting `lastSidebarContentFingerprint` after.
    func installOwner(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        cancelSidebarRestoreDeadline()
        suppressDelegateNotifications = true
        defer {
            suppressDelegateNotifications = false
            delegate?.sessionIndexStore(self, didChangeStateWithReason: .sessionIndex)
        }
        sessionIndexOwner = owner
        sessionListSortDatesOwner = owner
        sessionListCacheReadyOwner = owner
        sessionIndexLocalUpserts.removeAll()
        sessionIndexLocalRemovals.removeAll()
        sessionIndex.removeAll()
        sessionListSortDates.removeAll()
        sessionListCacheReady = false
        if let workspace, var baseline = delegate?.makeSidebarRestoreBaseline(
            for: workspace,
            owner: owner,
            now: now,
            calendar: calendar
        ) {
            sidebarRestoreBaselineRevision &+= 1
            baseline.revision = sidebarRestoreBaselineRevision
            sidebarRestoreBaseline = baseline
            let selectedTabID = workspace.activeComposeTabID
            sidebarRestoreJoin = AgentSidebarRestoreJoin(
                initialTabID: selectedTabID,
                initialBindingID: selectedTabID.flatMap { tabID in
                    workspace.composeTabs.first { $0.id == tabID }?.activeAgentSessionID
                },
                index: .pending(generation: nil),
                // No selection has nothing to restore: settle immediately (§5.5).
                selected: selectedTabID == nil ? .settled(.restoration(.noSelection)) : .discovering
            )
            armSidebarRestoreDeadline(for: owner)
        } else {
            sidebarRestoreBaseline = nil
            sidebarRestoreJoin = nil
        }
    }

    // MARK: - Restoration join operations (all owner/token checked)

    private func currentJoin(for owner: SessionIndexOwner) -> AgentSidebarRestoreJoin? {
        guard let join = sidebarRestoreJoin,
              sidebarRestoreBaseline?.owner == owner,
              isOwnerCurrent(owner)
        else { return nil }
        return join
    }

    /// The owner's refresh with `generation` started; a pending, deferred or staged-but-unreleased
    /// index side transfers to it without releasing the baseline. No-op after release.
    func beginSidebarRestoreIndex(generation: UInt64, owner: SessionIndexOwner) {
        guard currentJoin(for: owner) != nil else { return }
        sidebarRestoreJoin?.index = .pending(generation: generation)
    }

    /// Index work stopped without a terminal outcome (Agent Mode inactive, deferred System launch). A
    /// staged-but-unreleased terminal projection is discarded too: deactivation is never a release, and
    /// the same owner's replacement refresh restages it on reactivation (§5.5).
    func deferSidebarRestoreIndex(_ reason: AgentSidebarRestoreJoin.DeferralReason, owner: SessionIndexOwner) {
        guard currentJoin(for: owner) != nil else { return }
        sidebarRestoreJoin?.index = .deferred(reason)
    }

    /// Stages the owner's terminal index projection. Returns true when the active join absorbed it
    /// (the caller must not publish entries/readiness itself); false when no join is active.
    @discardableResult
    func recordSidebarRestoreIndexTerminal(
        generation: UInt64?,
        owner: SessionIndexOwner,
        outcome: AgentSidebarRestoreJoin.IndexOutcome,
        entries: [UUID: AgentSessionIndexEntry],
        ready: Bool
    ) -> Bool {
        guard let join = currentJoin(for: owner) else { return false }
        switch join.index {
        case let .pending(pendingGeneration):
            // A replacement refresh owns the transaction; a stale token cannot stage it.
            if let pendingGeneration, pendingGeneration != generation { return true }
        case .deferred:
            break
        case .terminal:
            // Duplicate terminal callbacks are idempotent.
            return true
        }
        sidebarRestoreJoin?.index = .terminal(generation: generation, outcome: outcome, entries: entries, ready: ready)
        releaseSidebarRestoreIfSettled()
        return true
    }

    /// Records the initially selected restoration's progress; once settled it never re-arms.
    func recordSidebarRestoreSelected(_ side: AgentSidebarRestoreJoin.SelectedSide, owner: SessionIndexOwner) {
        guard let join = currentJoin(for: owner),
              !join.selected.isSettled,
              join.selected != side
        else { return }
        sidebarRestoreJoin?.selected = side
        releaseSidebarRestoreIfSettled()
    }

    /// Admits rows the baseline does not cover (new chats, late tabs) in the given order, appending
    /// ordinals without renumbering. Called on the VM synchronization path before row publication;
    /// it never notifies, but advances the baseline revision consumers fingerprint.
    @discardableResult
    func admitSidebarRestoreCoverage(_ tabs: [ComposeTabState]) -> Bool {
        guard var baseline = ownerValidatedSidebarRestoreBaseline,
              tabs.contains(where: { baseline.entries[$0.id] == nil })
        else { return false }
        guard baseline.admit(tabs) else { return false }
        sidebarRestoreBaselineRevision &+= 1
        baseline.revision = sidebarRestoreBaselineRevision
        sidebarRestoreBaseline = baseline
        return true
    }

    /// Drops the restoration transaction for `owner` (nil: any) without publishing into a successor:
    /// teardown, mismatched restart or owner abandonment. Baseline removal notifies once.
    func abandonSidebarRestore(owner: SessionIndexOwner?) {
        guard sidebarRestoreBaseline != nil || sidebarRestoreJoin != nil else { return }
        if let owner, sidebarRestoreBaseline?.owner != owner { return }
        let hadBaseline = sidebarRestoreBaseline != nil
        cancelSidebarRestoreDeadline()
        sidebarRestoreBaseline = nil
        sidebarRestoreJoin = nil
        guard hadBaseline, !suppressDelegateNotifications else { return }
        delegate?.sessionIndexStore(self, didChangeStateWithReason: .restoreProjection)
    }

    private func releaseSidebarRestoreIfSettled() {
        guard let owner = sidebarRestoreBaseline?.owner else { return }
        releaseSidebarRestore(owner: owner, allowIncomplete: false)
    }

    /// One non-suspending transaction for normal settlement or positional expiry. Expiry preserves
    /// provisional metadata and honest readiness; it does not settle/cancel index or transcript work.
    private func releaseSidebarRestore(owner: SessionIndexOwner, allowIncomplete: Bool) {
        guard let join = currentJoin(for: owner),
              allowIncomplete || join.isReleasable
        else { return }
        let entries: [UUID: AgentSessionIndexEntry]
        let ready: Bool
        switch join.index {
        case let .terminal(_, _, staged, stagedReady):
            entries = staged
            ready = stagedReady
        case .pending, .deferred:
            entries = sessionIndex
            ready = false
        }
        cancelSidebarRestoreDeadline()
        do {
            let wasSuppressed = suppressDelegateNotifications
            suppressDelegateNotifications = true
            defer { suppressDelegateNotifications = wasSuppressed }
            let final = sessionIndexEntriesApplyingLocalOverlay(to: entries)
            if sessionIndex != final {
                sessionIndex = final
            }
            rebuildSessionSortDatesFromIndex()
            sessionListCacheReadyOwner = owner
            sessionListCacheReady = ready
            sidebarRestoreBaseline = nil
            sidebarRestoreJoin = nil
        }
        guard !suppressDelegateNotifications else { return }
        delegate?.sessionIndexStore(self, didChangeStateWithReason: .restoreProjection)
    }

    func setSessionListCacheReady(_ ready: Bool, for owner: SessionIndexOwner) {
        guard isOwnerCurrent(owner) else { return }
        sessionListCacheReadyOwner = owner
        sessionListCacheReady = ready
    }

    func sessionIndexEntriesApplyingLocalOverlay(
        to base: [UUID: AgentSessionIndexEntry]
    ) -> [UUID: AgentSessionIndexEntry] {
        var result = base
        for (sessionID, entry) in sessionIndexLocalUpserts {
            result[sessionID] = entry
        }
        for sessionID in sessionIndexLocalRemovals {
            result.removeValue(forKey: sessionID)
        }
        return result
    }

    /// Sets `sessionIndex` to the replacement value (if different) and
    /// rebuilds sort dates. Used by the view model's
    /// `publishSessionIndexReplacement` after checking the refresh token.
    func setSessionIndexAndRebuildSortDates(_ replacement: [UUID: AgentSessionIndexEntry]) {
        let indexChanged = sessionIndex != replacement
        let previousSortDates = sessionListSortDates

        // The index and its derived sort dates are one logical sidebar state.
        // Publishing their didSet notifications separately exposed an
        // intermediate index/new + dates/old fingerprint and rebuilt every row
        // twice per restore batch. Settle both values first, then notify once.
        do {
            suppressDelegateNotifications = true
            defer { suppressDelegateNotifications = false }
            if indexChanged {
                sessionIndex = replacement
            }
            rebuildSessionSortDatesFromIndex()
        }

        let sortDatesChanged = previousSortDates != sessionListSortDates
        guard indexChanged || sortDatesChanged else { return }
        delegate?.sessionIndexStore(
            self,
            didChangeStateWithReason: indexChanged ? .sessionIndex : .sortDates
        )
    }

    func applyLocalUpsert(_ entry: AgentSessionIndexEntry) {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner) else { return }
        sessionIndexLocalRemovals.remove(entry.id)
        sessionIndexLocalUpserts[entry.id] = entry
        let previous = sessionIndex[entry.id]
        guard previous != entry else { return }
        let wasSuppressed = suppressDelegateNotifications
        suppressDelegateNotifications = true
        if let previous {
            sessionIDsByTabID[previous.tabID]?.remove(entry.id)
            if sessionIDsByTabID[previous.tabID]?.isEmpty == true { sessionIDsByTabID.removeValue(forKey: previous.tabID) }
            if var list = sessionEntriesByTabID[previous.tabID] {
                list.removeAll { $0.id == entry.id }
                sessionEntriesByTabID[previous.tabID] = list.isEmpty ? nil : list
            }
        }
        sessionIDsByTabID[entry.tabID, default: []].insert(entry.id)
        sessionEntriesByTabID[entry.tabID, default: []].append(entry)
        sessionIndexDelta = .init(
            id: entry.id,
            tabIDs: Set([previous?.tabID, entry.tabID].compactMap(\.self)),
            changesMembership: previous?.tabID != entry.tabID || previous?.parentSessionID != entry.parentSessionID
        )
        sessionIndex[entry.id] = entry
        sessionListSortDatesOwner = sessionIndexOwner
        if previous?.tabID != entry.tabID || previous?.lastUserMessageAt != entry.lastUserMessageAt || previous?.savedAt != entry.savedAt {
            let affectedTabs = Set([previous?.tabID, entry.tabID].compactMap(\.self))
            for tabID in affectedTabs {
                let entries = ownerValidatedEntries(forTabID: tabID)
                let dates = AgentSessionRestoreSupport.sidebarSortDates(from: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }))
                if sessionListSortDates[tabID] != dates[tabID] { sessionListSortDates[tabID] = dates[tabID] }
            }
        }
        suppressDelegateNotifications = wasSuppressed
        if previous == nil, !suppressMembershipNotification {
            onSessionIndexMembershipChange?(.added(entry.id))
        }
        if !wasSuppressed {
            delegate?.sessionIndexStore(
                self,
                didChangeStateWithReason:
                previous != nil && previous?.parentSessionID == entry.parentSessionID ? .sessionMetadata : .sessionIndex
            )
        }
    }

    func applyLocalRemoval(sessionID: UUID) {
        guard let owner = sessionIndexOwner,
              isOwnerCurrent(owner)
        else {
            return
        }
        sessionIndexLocalUpserts.removeValue(forKey: sessionID)
        sessionIndexLocalRemovals.insert(sessionID)
        let existing = sessionIndex[sessionID]
        if let existing {
            sessionIDsByTabID[existing.tabID]?.remove(sessionID)
            if sessionIDsByTabID[existing.tabID]?.isEmpty == true {
                sessionIDsByTabID.removeValue(forKey: existing.tabID)
            }
            if var list = sessionEntriesByTabID[existing.tabID] {
                list.removeAll { $0.id == sessionID }
                sessionEntriesByTabID[existing.tabID] = list.isEmpty ? nil : list
            }
        }
        sessionIndexDelta = .init(id: sessionID, tabIDs: Set([existing?.tabID].compactMap(\.self)), changesMembership: true)
        let removed = sessionIndex.removeValue(forKey: sessionID)
        if removed != nil {
            if !suppressMembershipNotification {
                onSessionIndexMembershipChange?(.removed([sessionID]))
            }
            rebuildSessionSortDatesFromIndex()
        }
    }

    @discardableResult
    func applyLocalRemovals(sessionIDs: Set<UUID>) -> Bool {
        guard let owner = sessionIndexOwner, isOwnerCurrent(owner), !sessionIDs.isEmpty else { return false }
        var replacement = sessionIndex
        var removedIDs: Set<UUID> = []
        for id in sessionIDs {
            sessionIndexLocalUpserts.removeValue(forKey: id)
            sessionIndexLocalRemovals.insert(id)
            if replacement.removeValue(forKey: id) != nil {
                removedIDs.insert(id)
            }
        }
        guard !removedIDs.isEmpty else { return false }
        let wasSuppressed = suppressMembershipNotification
        suppressMembershipNotification = true
        setSessionIndexAndRebuildSortDates(replacement)
        suppressMembershipNotification = wasSuppressed
        if !suppressMembershipNotification {
            onSessionIndexMembershipChange?(.removed(removedIDs))
        }
        return true
    }

    func rebuildSessionSortDatesFromIndex() {
        #if DEBUG
            let rebuildStartMS = perfRecorder.timestampMSIfEnabled()
            let debugSessionIndexCount = sessionIndex.count
        #endif
        var sortDates = AgentSessionRestoreSupport.sidebarSortDates(from: sessionIndex)
        sessionListSortDatesOwner = sessionIndexOwner
        if sessionListSortDates != sortDates {
            sessionListSortDates = sortDates
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.rebuildSessionSortDates",
                startMS: rebuildStartMS,
                fields: [
                    "sessionIndexCount": String(debugSessionIndexCount),
                    "sortDateCount": String(sortDates.count)
                ]
            )
        #endif
    }

    // MARK: - Direct data setters (for refresh flow + test helpers)

    /// Sets `sessionIndex` directly, bypassing the local overlay. Used by the
    /// view model's `publishSessionIndexReplacement` after it has already
    /// applied the overlay and validated the refresh token.
    func setSessionIndex(_ entries: [UUID: AgentSessionIndexEntry]) {
        sessionIndex = entries
    }

    /// Removes a sort-date entry for a tab. Used by session teardown paths
    /// that previously called `sessionListSortDates.removeValue(forKey:)`.
    func removeSortDate(forTabID tabID: UUID) {
        sessionListSortDates.removeValue(forKey: tabID)
    }

    /// Sets a sort-date entry for a tab. Used by session hydration paths
    /// that previously called `sessionListSortDates[tabID] = date`.
    func setSortDate(_ date: Date, forTabID tabID: UUID) {
        guard sessionListSortDates[tabID] != date else { return }
        sessionListSortDates[tabID] = date
    }

    /// Sets `sessionListCacheReady` directly without owner validation. Used by
    /// test helpers.
    func setSessionListCacheReadyDirectly(_ ready: Bool) {
        sessionListCacheReady = ready
    }

    /// Directly installs owner state for test helpers.
    func test_installOwnerState(
        owner: SessionIndexOwner,
        latestOwner: SessionIndexOwner
    ) {
        latestSessionIndexOwner = latestOwner
        sessionIndexOwner = owner
        sessionListSortDatesOwner = owner
        sessionListCacheReadyOwner = owner
    }
}
