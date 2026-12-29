import Combine
import Foundation
import RepoPromptAgentRuntime

/// Where a restored window goes: into the tab group of an earlier restored window, or onto its
/// own frame. Tabbed windows share one saved frame, so without this they reopened as separate
/// windows stacked exactly on top of each other.
struct WindowRestorePlacementPlanner {
    struct Placement: Equatable {
        /// The window's own frame; for a tab, only the fallback if joining the group fails.
        var frame: NSRect?
        /// Registered window whose tab group this window joins.
        var tabHostWindowID: Int?
        /// Snapshot-relative tab order so foreground-first restore still preserves saved tab order.
        var tabOrderIndex: Int?
        var isMiniaturized = false

        var isLaunchFallback = false

        enum Presentation { case unchanged, background, initial, miniaturized }

        func presentation(for intent: MainWindowOpenIntent?, canPresentInitialWindow: Bool = false) -> Presentation {
            switch intent {
            case .restore:
                if isMiniaturized {
                    .miniaturized
                } else {
                    isLaunchFallback && canPresentInitialWindow ? .initial : .background
                }
            case nil: isMiniaturized ? .miniaturized : .unchanged
            case .empty, .mcp, .nativeRestored, .expiredProgrammatic: .unchanged
            }
        }
    }

    private(set) var tabHostByGroup: [Int: Int] = [:]
    private var groupByWindow: [Int: Int] = [:]

    /// A surviving native sibling or an unattached child can take over. Never
    /// pull a tab the user detached back into the group just because it was saved there.
    mutating func close(windowID: Int, survivingTabs: [Int]) -> Int? {
        guard let group = groupByWindow.removeValue(forKey: windowID),
              tabHostByGroup[group] == windowID else { return nil }
        let replacement = survivingTabs.first { groupByWindow[$0] == group }
        tabHostByGroup[group] = replacement
        return replacement
    }

    mutating func placement(
        for entry: WindowSessionEntry,
        windowID: Int,
        tabOrderIndex: Int? = nil,
        isWindowOpen: (Int) -> Bool
    ) -> Placement {
        let savedFrame = entry.frame.map(NSRectFromString).flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        // Equal frames are valid (for example, two maximized windows). Only explicit
        // group membership is evidence that a window belongs in a tab stack.
        var result = Placement(frame: savedFrame, isMiniaturized: entry.isMiniaturized == true)
        if let group = entry.tabGroup {
            groupByWindow[windowID] = group
            result.tabOrderIndex = tabOrderIndex
            if let host = tabHostByGroup[group], host != windowID, isWindowOpen(host) {
                result.tabHostWindowID = host
            } else {
                tabHostByGroup[group] = windowID
            }
        }
        return result
    }
}

/// Process-local opening intent. A returning scene has no live request and can
/// claim only the saved row keyed by its SwiftUI value.
enum MainWindowOpenIntent: Equatable {
    /// Opened by `WindowRestoreCoordinator` for one saved session slot.
    case restore(slotID: UUID)
    case empty
    case nativeRestored
    case expiredProgrammatic
    /// Programmatic MCP / Remote / workspace deep-link window; the request ID pairs it with its waiter.
    case mcp(requestID: UUID)
}

/// Native scenes claim their own saved rows. Only missing rows need a scene open.
/// Persistence remains gated through activation, including late and interrupted restores.
@MainActor
final class WindowRestoreCoordinator {
    enum Outcome: Equatable {
        case disabled
        case nothingToRestore
        case complete
        case incomplete(unopened: Int)
    }

    enum Phase: Equatable {
        case idle
        case loading
        case opening
        case settled(Outcome)
    }

    enum SlotState: Equatable {
        case awaitingWindow
        case opening
        case applying(windowID: Int)
        case applied(windowID: Int)
        case closedByUser
        case failed

        var owner: Int? {
            switch self {
            case let .applying(id), let .applied(id): id
            case .awaitingWindow, .opening, .closedByUser, .failed: nil
            }
        }

        var isTerminal: Bool {
            switch self {
            case .applied, .closedByUser, .failed: true
            case .awaitingWindow, .opening, .applying: false
            }
        }
    }

    struct Slot: Equatable {
        let id: UUID
        let snapshotIndex: Int
        let entry: WindowSessionEntry
        var state: SlotState
    }

    struct Configuration {
        /// Longest wait for one coordinator-opened window to register.
        var slotOpenTimeout: Duration = .seconds(15)
        /// How long to wait for the SwiftUI launch window before opening every slot ourselves.
        var launchWindowGrace: Duration = .seconds(5)
        /// Maximum wait without an active restore attempt completing and freeing capacity.
        var settleDeadline: Duration = .seconds(90)
        /// Saved-entry workspace activations allowed in flight at once. A hard limit: a slot waits
        /// for capacity until the settle deadline and is preserved (not opened) if none frees up.
        var maxConcurrentApplies = 2
        var pollInterval: Duration = .milliseconds(25)
        var sleepForDeadline: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    }

    /// Requests a main window tagged `.restore(slotID)`. Registration arrives separately.
    typealias OpenWindow = @MainActor (UUID) throws -> Void
    /// Hands `entry` (and its snapshot order index) to the registered window; the window calls `completion` exactly once.
    typealias ApplyEntry = @MainActor (Int, WindowSessionEntry, Int, @escaping @MainActor () -> Void) -> Void

    let snapshotDidLoad = PassthroughSubject<Void, Never>()
    private(set) var phase: Phase = .idle
    private(set) var slots: [Slot] = []
    private(set) var preferredSlotID: UUID?
    private(set) var persistenceGate = WindowSessionRestorePersistenceGate() {
        didSet { onDispatchStateChange?() }
    }

    /// Called synchronously whenever `persistenceGate` or `hasEagerDispatch` can have changed.
    var onDispatchStateChange: (() -> Void)?

    var openWindow: OpenWindow?
    var retireDuplicateWindow: ((Int) -> Void)?
    var onDispatchDeadline: (() -> Void)?
    var applyEntry: ApplyEntry?
    /// Whether the SwiftUI window-opening action is installed yet (it arrives with the first window).
    var isOpenerAvailable: (@MainActor () -> Bool)?
    /// Read-only check for queued, in-flight, or retained main-window requests.
    var hasPendingMainWindowRequest: (@MainActor () -> Bool)?
    var onPhaseChange: (@MainActor (Phase) -> Void)?
    /// Called when a restoring window finishes or state changes, so deferred persistence & consumers update.
    var onRestoreProgress: (@MainActor () -> Void)?

    private let configuration: Configuration
    private struct DispatchWaiter {
        let id: UUID
        let windowID: Int
        let minimized: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var dispatches: [(windowID: Int, background: Bool)] = [] {
        didSet { onDispatchStateChange?() }
    }

    private(set) var deadlineExpired = false
    private var dispatchWaiters: [DispatchWaiter] = []

    /// A deadline releases persistence while the switch can still publish a workspace.
    var hasEagerDispatch: Bool {
        dispatches.contains { ownedSlot[$0.windowID] != nil }
    }

    #if DEBUG
        var queuedDispatchCount: Int {
            dispatchWaiters.count
        }
    #endif

    var canUseLaunchWindow: ((Int) -> Bool)?
    private var waitingForKeyedScenes = false

    /// Native scenes can all register together. Limit actual switches, including retries
    /// after a catalog failure, without delaying acceptance or snapshot protection.
    func acquireDispatch(windowID: Int, minimized: Bool = false) async -> Bool {
        guard !isTerminating, !Task.isCancelled else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                dispatchWaiters.append(DispatchWaiter(id: id, windowID: windowID, minimized: minimized, continuation: continuation))
                admitWaiters()
                if deadlineExpired {
                    cancelWaiters { $0.id == id }
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiters { $0.id == id } }
        }
    }

    private func admitWaiters() {
        let limit = min(2, configuration.maxConcurrentApplies)
        while !isTerminating, dispatches.count < limit,
              let next = dispatchWaiters.firstIndex(where: { !$0.minimized }) ?? dispatchWaiters.indices.first
        {
            let background = dispatchWaiters[next].minimized
            if background, dispatches.contains(where: \.background) { return }
            let waiter = dispatchWaiters.remove(at: next)
            dispatches.append((waiter.windowID, background))
            waiter.continuation.resume(returning: true)
        }
    }

    func cancelDispatch(windowID: Int) {
        cancelWaiters { $0.windowID == windowID }
    }

    private func cancelWaiters(where shouldCancel: (DispatchWaiter) -> Bool) {
        dispatchWaiters.removeAll { waiter in
            guard shouldCancel(waiter) else { return false }
            waiter.continuation.resume(returning: false)
            return true
        }
    }

    func releaseDispatch(windowID: Int? = nil) {
        guard let index = dispatches.firstIndex(where: { windowID == nil || $0.windowID == windowID }) else { return }
        dispatches.remove(at: index)
        admitWaiters()
    }

    /// The observation is per installed state, not per reconstruction of a SwiftUI view.
    final class SceneSample {
        let initial: UUID?
        let stateInitial: UUID?
        var appeared = false
        var appearance: UUID?
        var moved = false
        var attached = false
        var attachment: UUID?
        var external: UUID?
        var changed = false
        var decoded = false
        var encoded = false
        var issued: MainWindowOpenIntent?
        var closed = false
        var synchronized = false
        var retiring = false
        var retirementIdentity: UUID?
        var retirementRefused = false
        var claimed = false

        var observedKey: UUID? {
            external ?? attachment ?? stateInitial ?? initial
        }

        func conflicts(with key: UUID?) -> Bool {
            changed || [initial, stateInitial, attachment, external].compactMap(\.self).contains { $0 != key }
        }

        init(initial: UUID?, stateInitial: UUID?) {
            self.initial = initial
            self.stateInitial = stateInitial
        }
    }

    enum SceneDecision: Equatable {
        case wait, ordinary, exact, launch, retire, blocked
    }

    private var samples: [Int: SceneSample] = [:]
    private var provisional: [Int: @MainActor () -> Void] = [:]
    private var originalKeys = Set<UUID>()
    private var identityCounts: [String: Int] = [:]
    private(set) var internalHandoff = false
    private(set) var nativeLaunch = false
    private var requestPendingAtGraceEnd: Bool?
    // Late claims reopen progress tracking after startup interaction monitoring has ended.
    private var startupSettled = false
    private var synchronizing = Set<Int>()
    private var synchronizationFailures = Set<Int>()

    func hasCompetingScene(for key: UUID, excluding id: Int) -> Bool {
        provisional.keys.contains { $0 != id && samples[$0]?.observedKey == key }
    }

    func observeScene(_ sample: SceneSample, windowID: Int, reconcile: @escaping @MainActor () -> Void) {
        guard !isTerminating, !startupSettled, isRestoreInProgress else { return }
        samples[windowID] = sample
        provisional[windowID] = reconcile
        identityCounts["peakLive"] = max(identityCounts["peakLive", default: 0], samples.count - identityCounts["closed", default: 0])
    }

    func isOriginalKey(_ key: UUID) -> Bool {
        originalKeys.contains(key)
    }

    func sceneDecision(windowID: Int, key: UUID?, decoded: Bool, issued: MainWindowOpenIntent? = nil) -> SceneDecision {
        func retirement(proven: Bool) -> SceneDecision {
            guard proven, !startupSettled, phase == .opening, !deadlineExpired, provisional[windowID] != nil,
                  isOpenerAvailable?() != false else { return .blocked }
            return .retire
        }

        if let issued {
            if case let .restore(slot) = issued, let index = sceneIndex[slot] {
                switch slots[index].state {
                case .applying, .applied, .closedByUser: return retirement(proven: true)
                default: break
                }
            }
            return .ordinary
        }
        if phase == .loading { return .wait }
        // A discarded saved key is positive evidence even after the normal grace period.
        if let key, discardedSceneIDs.contains(key) { return .retire }
        if !startupSettled, !nativeLaunch, phase == .opening, key == nil, !launchWindowClaimed { return .launch }
        if let key, originalKeys.contains(key), let i = sceneIndex[key] {
            switch slots[i].state {
            case .awaitingWindow, .opening, .failed: return .exact
            default: return retirement(proven: nativeLaunch && decoded)
            }
        }
        guard nativeLaunch, !slots.isEmpty, provisional[windowID] != nil else { return .ordinary }
        guard !startupSettled, phase == .opening, !deadlineExpired else { return .blocked }
        guard let requestPendingAtGraceEnd else { return .wait }
        if decoded {
            if key == nil, !launchWindowClaimed, slots.contains(where: { $0.state == .awaitingWindow }) {
                return .launch
            }
            return retirement(proven: true)
        }
        return canReuseUndecodedLaunchScene(
            windowID: windowID,
            key: key,
            requestPendingAtGraceEnd: requestPendingAtGraceEnd
        ) ? .launch : .blocked
    }

    private func canReuseUndecodedLaunchScene(
        windowID: Int,
        key: UUID?,
        requestPendingAtGraceEnd: Bool
    ) -> Bool {
        guard !requestPendingAtGraceEnd,
              hasPendingMainWindowRequest?() == false,
              key == nil,
              !launchWindowClaimed,
              !slots.isEmpty,
              slots.allSatisfy({ $0.state == .awaitingWindow }),
              provisional.count == 1,
              provisional[windowID] != nil,
              let candidate = samples[windowID],
              candidate.moved,
              candidate.attached,
              candidate.observedKey == nil,
              candidate.appearance == nil,
              !candidate.conflicts(with: nil),
              !candidate.decoded,
              !candidate.closed,
              !candidate.retiring,
              !candidate.retirementRefused,
              !candidate.claimed,
              candidate.issued == nil
        else { return false }

        for (otherID, other) in samples where otherID != windowID {
            let allowedIssued = switch other.issued {
            case .empty, .mcp: true
            case .restore, .nativeRestored, .expiredProgrammatic, nil: false
            }
            guard allowedIssued,
                  provisional[otherID] == nil,
                  other.synchronized,
                  !synchronizing.contains(otherID),
                  !synchronizationFailures.contains(otherID),
                  !other.decoded,
                  !other.claimed,
                  !other.retiring,
                  !other.retirementRefused,
                  let otherKey = other.observedKey,
                  !other.conflicts(with: otherKey),
                  other.appearance == nil || other.appearance == otherKey
            else { return false }
        }
        return true
    }

    func resolveScene(_ id: Int, issued: MainWindowOpenIntent? = nil) {
        samples[id]?.issued = issued
        provisional[id] = nil
    }

    func beginRetirement(_ id: Int, lastPresenter: Bool = false) {
        samples[id]?.retiring = true
        if lastPresenter, phase == .opening, slots.contains(where: { $0.state == .awaitingWindow }) {
            internalHandoff = true
        }
        identityCounts["retireRequested", default: 0] += 1
    }

    func noteCloseRefusal(_ id: Int) {
        samples[id]?.retiring = false
        internalHandoff = false
        identityCounts["closeRefused", default: 0] += 1
    }

    func willSynchronize(_ id: Int) {
        if samples[id] != nil { synchronizing.insert(id) }
    }

    func didSynchronize(_ id: Int, matches: Bool) {
        guard let sample = samples[id], !sample.closed else { return }
        sample.synchronized = matches
        synchronizing.remove(id)
        if matches {
            synchronizationFailures.remove(id)
        } else {
            synchronizationFailures.insert(id)
        }
        checkSettled()
    }

    func identityFields(checkpoint: Int) -> [String: Int] {
        var fields = identityCounts
        fields["checkpoint"] = checkpoint
        fields["slots"] = slots.count
        fields["pending"] = persistenceGate.pendingRestoreEntryCount
        fields["failed"] = failedSlotCount - blockedKeys.count
        fields["blocked"] = blockedKeys.count
        fields["protected"] = provisional.count
        fields["unsynchronized"] = synchronizing.count + synchronizationFailures.count
        for field in [
            "savedRows", "savedNonNil", "savedUnique", "savedDuplicateRows", "nativeAttached", "initNonNil",
            "stateInitNonNil", "appearNonNil", "attachNonNil", "initExact", "stateExact", "attachExact",
            "lateExact", "exactMatches", "launchReuse", "coldRequested", "coldAccepted", "retired",
            "closeRefused", "live", "bindingEqualsSaved", "anonymousSurplus"
        ] {
            fields[field, default: 0] += 0
        }
        for sample in samples.values {
            func count(_ field: String, _ yes: Bool) {
                fields[field, default: 0] += yes ? 1 : 0
            }
            func exact(_ key: UUID?) -> Bool {
                key.map(originalKeys.contains) == true
            }
            count("earlyMove", sample.moved)
            count("decodeSeen", sample.decoded)
            count("encodeSeen", sample.encoded)
            guard sample.attached else { continue }
            count("live", !sample.closed)
            count("bindingEqualsSaved", sample.claimed && sample.synchronized && !sample.closed)
            switch sample.issued {
            case .restore: count("issuedCold", true)
            case .empty: count("issuedNew", true)
            case .mcp: count("issuedMCP", true)
            case .expiredProgrammatic: count("expired", true)
            case .nativeRestored, nil:
                count("nativeAttached", true)
                count("initNonNil", sample.initial != nil)
                count("stateInitNonNil", sample.stateInitial != nil)
                count("appeared", sample.appeared)
                count("appearNonNil", sample.appearance != nil)
                count("attachNonNil", sample.attachment != nil)
                count("initExact", exact(sample.initial))
                count("stateExact", exact(sample.stateInitial))
                count("attachExact", exact(sample.attachment))
                count("nilToExactAtAttach", sample.stateInitial == nil && exact(sample.attachment))
                count("lateExact", !exact(sample.attachment) && exact(sample.external))
                count("changedNonNil", sample.changed)
                let key = sample.observedKey
                count("disjointNonNil", key != nil && !exact(key))
                count("neverKeyed", key == nil)
                count("anonymousSurplus", key == nil && !sample.claimed)
                count("unknownOrigin", !sample.decoded && !exact(key))
            }
        }
        return fields
    }

    private func logIdentity(_ checkpoint: Int) {
        guard nativeLaunch else { return }
        StartupPhaseLog.mark(.sceneIdentity, fields: identityFields(checkpoint: checkpoint))
    }

    private func reconcileScenes() {
        // Resolve exact claims before considering a proven launch fallback.
        let ids = provisional.keys.sorted()
        for id in ids where !isTerminating && samples[id]?.observedKey != nil {
            provisional[id]?()
        }
        for id in ids where !isTerminating && samples[id]?.observedKey == nil {
            provisional[id]?()
        }
    }

    private var sceneIndex: [UUID: Int] = [:]
    private var ownedSlot: [Int: Int] = [:] {
        didSet { onDispatchStateChange?() }
    }

    private var earlyScenes: [UUID: Int] = [:]
    private var closedEarlyScenes: Set<UUID> = []
    private var awaitingNativeRestoration = false
    private var firstTabByGroup: [Int: Int] = [:]
    private var launchWindowClaimed = false
    private var pendingLaunchWindowID: Int?
    private var openingTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var openingLoopFinished = false
    private(set) var isTerminating = false
    private var skippedEntryCount = 0
    /// True when snapshot inspection failed or was bypassed, so an empty slot list cannot prove absence.
    private var snapshotInventoryUnknown = false

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    var isRestoreInProgress: Bool {
        switch phase {
        case .loading, .opening: true
        case .idle, .settled: false
        }
    }

    var isLoadingSnapshot: Bool {
        phase == .loading
    }

    var hasFailedTabGroup: Bool {
        slots.contains { $0.state == .failed && $0.entry.tabGroup != nil }
    }

    var blockedSlotCount: Int {
        blockedKeys.count
    }

    var failedSlotCount: Int {
        slots.count { $0.state == .failed }
    }

    /// Saved entries of a launch that opens none of them, minus those the user has opened since.
    private(set) var heldEntries: [WindowSessionEntry] = []
    private(set) var discardedSceneIDs = Set<UUID>()

    /// A legacy row without a UUID can only be identified after catalog resolution.
    /// Keep each winner in snapshot order, even when a later, minimized row wins.
    nonisolated static func uniqueRestoreEntries(_ entries: [WindowSessionEntry]) -> [WindowSessionEntry] {
        var winners: [UUID: Int] = [:]
        var affectedGroups = Set<Int>()
        for (index, entry) in entries.enumerated() {
            guard let id = entry.workspaceID else { continue }
            guard let prior = winners[id] else {
                winners[id] = index
                continue
            }
            let replace = preferredEntryIndex(in: [entries[prior], entry], preferVisible: false) == 1
            if let group = entries[replace ? prior : index].tabGroup { affectedGroups.insert(group) }
            if replace { winners[id] = index }
        }
        var result = entries.enumerated().compactMap { index, entry in
            entry.workspaceID.map { winners[$0] == index } == false ? nil : entry
        }
        if !affectedGroups.isEmpty {
            let counts = result.compactMap(\.tabGroup).reduce(into: [Int: Int]()) { $0[$1, default: 0] += 1 }
            for index in result.indices {
                guard let group = result[index].tabGroup, affectedGroups.contains(group), counts[group] == 1 else { continue }
                result[index].tabGroup = nil
                result[index].isSelectedTab = nil
            }
        }
        return result
    }

    /// Entries currently waiting to be opened, held, or preserved after failure, in snapshot order.
    /// Used both to reserve saved `workspaceInstanceNumber`s and to preserve unopened entries on disk.
    var unclaimedEntries: [WindowSessionEntry] {
        heldEntries + slots.compactMap { slot -> WindowSessionEntry? in
            switch slot.state {
            case .awaitingWindow, .opening:
                return slot.entry
            case .failed:
                if blockedKeys.contains(slot.id) { return slot.entry }
                var entry = slot.entry
                entry.restoreFailureCount = (entry.restoreFailureCount ?? 0) + 1
                entry.lastFocused = false
                // Tab-group numbers are only meaningful within the snapshot that recorded them.
                entry.tabGroup = nil
                entry.isSelectedTab = nil
                return entry
            case .applying, .applied, .closedByUser:
                return nil
            }
        }
    }

    /// Entries that must survive in every capture after restore settles because their windows never opened.
    var preservedEntries: [WindowSessionEntry] {
        slots.compactMap { slot in
            guard slot.state == .failed else { return nil }
            if blockedKeys.contains(slot.id) { return slot.entry }
            var entry = slot.entry
            entry.restoreFailureCount = (entry.restoreFailureCount ?? 0) + 1
            entry.lastFocused = false
            entry.tabGroup = nil
            entry.isSelectedTab = nil
            return entry
        }
    }

    /// Returns true if an unopened/opening slot could still supply `workspaceID` (including UUID-less legacy entries).
    func hasPendingSlotPotentiallyMatching(workspaceID: UUID) -> Bool {
        guard phase == .opening else { return false }
        return slots.contains { slot in
            (slot.state == .awaitingWindow || slot.state == .opening)
                && (slot.entry.workspaceID == workspaceID || slot.entry.workspaceID == nil)
        }
    }

    // MARK: - Selection Helpers

    /// Prefer a visible launch window when reopening the whole session. The single-window
    /// policy still selects the last active workspace even if it was minimized.
    nonisolated static func preferredEntryIndex(in entries: [WindowSessionEntry], preferVisible: Bool = true) -> Int? {
        let hasVisibleWindow = preferVisible && entries.contains { $0.isMiniaturized != true }
        var firstEligible: Int?
        var focused: Int?
        var bestTimestampIndex: Int?
        var bestTimestamp: Date?
        for (index, entry) in entries.enumerated() {
            if hasVisibleWindow, entry.isMiniaturized == true { continue }
            if firstEligible == nil { firstEligible = index }
            if focused == nil, entry.lastFocused { focused = index }
            guard let timestamp = entry.lastFocusedAt else { continue }
            if let currentBest = bestTimestamp {
                if timestamp > currentBest {
                    bestTimestamp = timestamp
                    bestTimestampIndex = index
                } else if timestamp == currentBest,
                          entry.lastFocused,
                          bestTimestampIndex.map({ !entries[$0].lastFocused }) ?? false
                {
                    bestTimestampIndex = index
                }
            } else {
                bestTimestamp = timestamp
                bestTimestampIndex = index
            }
        }
        return bestTimestampIndex ?? focused ?? firstEligible
    }

    /// Open a group's selected tab first so attaching its siblings never needs to
    /// change selection. Older snapshots only have per-window focus history.
    private static func firstTabs(in entries: [WindowSessionEntry]) -> [Int: Int] {
        var groups: [Int: [Int]] = [:]
        for (index, entry) in entries.enumerated() {
            if let group = entry.tabGroup { groups[group, default: []].append(index) }
        }
        return groups.compactMapValues { indices in
            if let selected = indices.first(where: { entries[$0].isSelectedTab == true }) { return selected }
            let members = indices.map { entries[$0] }
            return preferredEntryIndex(in: members, preferVisible: false).map { indices[$0] }
        }
    }

    // MARK: - Lifecycle

    func disable() {
        guard phase == .idle else { return }
        pendingLaunchWindowID = nil
        transition(to: .settled(.disabled))
    }

    func beginLoading(awaitNativeRestoration: Bool = false) {
        guard phase == .idle else { return }
        nativeLaunch = awaitNativeRestoration
        awaitingNativeRestoration = awaitNativeRestoration
        waitingForKeyedScenes = awaitNativeRestoration
        persistenceGate.beginRestoreSessionLoad()
        transition(to: .loading)
    }

    func nativeRestorationFinished() {
        awaitingNativeRestoration = false
    }

    /// Keeps saved windows in every capture without opening them.
    func holdEntries(_ loaded: [WindowSessionEntry]) {
        // Live groups count up from 0 in every capture. Negative numbers cannot merge with them.
        var groups: [Int: Int] = [:]
        heldEntries = Self.uniqueRestoreEntries(loaded.filter { !$0.isEphemeral && !$0.isSystemWorkspace }).map { saved in
            guard let group = saved.tabGroup else { return saved }
            let heldGroup = groups[group] ?? -(groups.count + 1)
            groups[group] = heldGroup
            var entry = saved
            entry.tabGroup = heldGroup
            return entry
        }
    }

    /// A live presentation supersedes any unopened copy, even if a previous scene
    /// failed and arrives only after the live window has closed again.
    func releaseHeldEntry(workspaceID: UUID) {
        heldEntries.removeAll { $0.workspaceID == workspaceID }
        for index in slots.indices where slots[index].entry.workspaceID == workspaceID && slots[index].state == .failed {
            discardedSceneIDs.insert(slots[index].id)
            blockedKeys.remove(slots[index].id)
            slots[index].state = .closedByUser
        }
    }

    func finishLoading(
        entries loaded: [WindowSessionEntry],
        policy: WindowStartupRestorePolicy = .allSavedWindows,
        snapshotInventoryUnknown: Bool = false
    ) {
        guard !isTerminating, phase == .loading else { return }
        self.snapshotInventoryUnknown = snapshotInventoryUnknown
        defer {
            earlyScenes.removeAll()
            closedEarlyScenes.removeAll()
        }
        let savedRows = loaded.filter { !$0.isEphemeral && !$0.isSystemWorkspace }
        let eligible = Self.uniqueRestoreEntries(savedRows)
        discardedSceneIDs = Set(savedRows.compactMap(\.sceneID)).subtracting(eligible.compactMap(\.sceneID))
        for key in discardedSceneIDs {
            if let id = earlyScenes[key] { retireDuplicateWindow?(id) }
        }
        guard policy.restoresSavedWindows else {
            persistenceGate.finishRestoreSessionLoad(pendingEntryCount: 0)
            pendingLaunchWindowID = nil
            transition(to: .settled(.disabled))
            return
        }
        // Saved entries are never dropped automatically: an entry whose window failed to reopen
        // (on any number of launches) is retried and preserved until the user closes its window.
        // Legacy system-workspace ("Default") entries from pre-refactor snapshots are skipped so
        // empty chooser windows do not allocate restore slots.
        guard let preferredIndex = Self.preferredEntryIndex(in: eligible, preferVisible: policy == .allSavedWindows) else {
            slots = []
            preferredSlotID = nil
            persistenceGate.finishRestoreSessionLoad(pendingEntryCount: 0)
            pendingLaunchWindowID = nil
            transition(to: .settled(.nothingToRestore))
            return
        }

        switch policy {
        case .allSavedWindows:
            // Never guess which of two corrupt rows owns a returning scene.
            let counts = savedRows.compactMap(\.sceneID).reduce(into: [UUID: Int]()) { $0[$1, default: 0] += 1 }
            originalKeys = Set(eligible.compactMap(\.sceneID).filter { counts[$0] == 1 })
            identityCounts["savedRows"] = savedRows.count
            identityCounts["savedNonNil"] = counts.values.reduce(0, +)
            identityCounts["savedUnique"] = originalKeys.count
            identityCounts["savedDuplicateRows"] = counts.values.filter { $0 > 1 }.reduce(0, +)
            waitingForKeyedScenes = waitingForKeyedScenes && !originalKeys.isEmpty
            slots = eligible.enumerated().map { offset, entry in
                let id = entry.sceneID.flatMap { counts[$0] == 1 ? $0 : nil } ?? UUID()
                sceneIndex[id] = offset
                var saved = entry
                saved.sceneID = id
                return Slot(id: id, snapshotIndex: offset, entry: saved, state: .awaitingWindow)
            }
            firstTabByGroup = Self.firstTabs(in: eligible)
            let first = eligible[preferredIndex].tabGroup.flatMap { firstTabByGroup[$0] } ?? preferredIndex
            preferredSlotID = slots[first].id
        case .lastActiveWindow:
            skippedEntryCount = eligible.count - 1
            let preferredEntry = eligible[preferredIndex]
            let slot = Slot(id: UUID(), snapshotIndex: 0, entry: preferredEntry, state: .awaitingWindow)
            slots = [slot]
            sceneIndex[slot.id] = 0
            preferredSlotID = slot.id
        case .workspaceChooser:
            slots = []
            preferredSlotID = nil
        }

        persistenceGate.finishRestoreSessionLoad(pendingEntryCount: slots.count)
        guard !slots.isEmpty else {
            pendingLaunchWindowID = nil
            transition(to: .settled(.nothingToRestore))
            return
        }

        transition(to: .opening)
        guard !isTerminating else { return }
        for id in closedEarlyScenes {
            if let index = sceneIndex[id], earlyScenes[id] == nil,
               !provisional.keys.contains(where: { samples[$0]?.observedKey == id })
            {
                slots[index].state = .closedByUser
                persistenceGate.consumePendingRestoreEntry()
            }
        }
        for slot in slots {
            if let windowID = earlyScenes[slot.id] {
                windowRegistered(windowID: windowID, intent: .nativeRestored, sceneID: slot.id)
            }
        }
        reconcileScenes()
        logIdentity(1)
        if !awaitingNativeRestoration, !waitingForKeyedScenes { assignLaunchWindowIfNeeded() }
        guard !isTerminating else { return }
        startOpeningLoop()
        startSettleDeadline()
    }

    // Cancels background tasks during app shutdown without mutating preserved slots.
    #if DEBUG
        func resumeDispatchForTesting() {
            isTerminating = false
        }
    #endif

    func cancelForTermination() {
        if !isTerminating { logIdentity(4) }
        isTerminating = true
        internalHandoff = false
        provisional.removeAll()
        samples.removeAll()
        cancelWaiters { _ in true }
        openingTask?.cancel()
        openingTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    // MARK: - Window events

    func ownerWindowID(for sceneID: UUID) -> Int? {
        guard let index = sceneIndex[sceneID] else { return nil }
        return slots[index].state.owner
    }

    func savedEntry(windowID: Int) -> WindowSessionEntry? {
        ownedSlot[windowID].map { slots[$0].entry }
    }

    /// Called for every registered main window. Returns true when the window was (or, for a
    /// launch window registering while the session loads, will be) given a saved entry.
    @discardableResult
    func windowRegistered(
        windowID: Int,
        intent: MainWindowOpenIntent?,
        matchingRestoreWorkspaceID: UUID? = nil,
        sceneID: UUID? = nil,
        verifiedLaunch: Bool = false
    ) -> Bool {
        guard !isTerminating, ownedSlot[windowID] == nil else { return false }
        switch intent {
        case let .restore(slotID):
            guard let index = sceneIndex[slotID] else { return false }
            let failed = slots[index].state == .failed
            let opening = phase == .opening && (slots[index].state == .opening || slots[index].state == .awaitingWindow)
            guard opening || (failed && sceneID != nil) else { return false }
            identityCounts["coldAccepted", default: 0] += 1
            assign(slotIndex: index, to: windowID, consumePendingEntry: !failed)
            return true
        case .empty, .expiredProgrammatic: return false
        case .nativeRestored:
            guard let sceneID else { return false }
            if phase == .loading {
                if earlyScenes[sceneID] == nil { earlyScenes[sceneID] = windowID }
                return false
            }
            guard originalKeys.contains(sceneID), let index = sceneIndex[sceneID] else { return false }
            let state = slots[index].state
            guard state == .awaitingWindow || state == .opening || state == .failed else { return false }
            identityCounts["exactMatches", default: 0] += 1
            assign(slotIndex: index, to: windowID, consumePendingEntry: state != .failed)
            return true
        case .mcp:
            // A scoped workspace deep link may satisfy an exact matching unopened or previously-failed
            // slot for its target workspace so it inherits that slot's saved routing identity without
            // ever stealing another workspace's slot.
            guard let workspaceID = matchingRestoreWorkspaceID else { return false }
            let matching = slots.indices.filter { slots[$0].entry.workspaceID == workspaceID }
            guard matching.count == 1, let index = matching.first,
                  slots[index].state == .awaitingWindow || slots[index].state == .failed else { return false }
            let wasFailed = slots[index].state == .failed
            assign(slotIndex: index, to: windowID, consumePendingEntry: !wasFailed)
            return true
        case nil:
            guard !nativeLaunch || verifiedLaunch, !launchWindowClaimed else {
                return false
            }
            switch phase {
            case .idle, .loading:
                launchWindowClaimed = true
                pendingLaunchWindowID = windowID
                return true
            case .opening:
                launchWindowClaimed = true
                if awaitingNativeRestoration || waitingForKeyedScenes {
                    pendingLaunchWindowID = windowID
                    return true
                }
                guard canUseLaunchWindow?(windowID) != false, let index = initialSlotIndexForLaunchWindow() else { return false }
                identityCounts["launchReuse", default: 0] += 1
                assign(slotIndex: index, to: windowID)
                return true
            case .settled:
                return false
            }
        }
    }

    func windowUnregistered(windowID: Int, retired: Bool = false) {
        guard !isTerminating else { return }
        provisional[windowID] = nil
        synchronizing.remove(windowID)
        synchronizationFailures.remove(windowID)
        if let sample = samples[windowID], !sample.closed {
            if !retired, phase == .loading, sample.issued == nil, let key = sample.observedKey,
               !sample.conflicts(with: key)
            {
                closedEarlyScenes.insert(key)
            }
            sample.closed = true
            identityCounts["closed", default: 0] += 1
            if retired { identityCounts["retired", default: 0] += 1 }
        }
        cancelDispatch(windowID: windowID)
        if let id = earlyScenes.first(where: { $0.value == windowID })?.key {
            earlyScenes.removeValue(forKey: id)
            if !retired, samples[windowID]?.conflicts(with: id) != true { closedEarlyScenes.insert(id) }
        }
        if pendingLaunchWindowID == windowID {
            pendingLaunchWindowID = nil
            launchWindowClaimed = false
        }
        var freedCapacity = false
        if let index = ownedSlot.removeValue(forKey: windowID) {
            if case .applying = slots[index].state { freedCapacity = true }
            slots[index].state = .closedByUser
        }
        finishAttempt(windowID: windowID, freedCapacity: freedCapacity)
    }

    /// Called by the window when its restore attempt finished (successfully or not).
    func entryApplied(windowID: Int) {
        guard !isTerminating else { return }
        let index = slots.firstIndex { $0.state == .applying(windowID: windowID) }
        if let index {
            slots[index].state = .applied(windowID: windowID)
        }
        finishAttempt(windowID: windowID, freedCapacity: index != nil)
    }

    private func finishAttempt(windowID: Int, freedCapacity: Bool) {
        persistenceGate.finishRestoringWindow(windowID)
        onRestoreProgress?()
        checkSettled()
        // Closing an applying window releases the same slot as completing it. A duplicate
        // completion or an unrelated close must never extend a stalled restore.
        if freedCapacity, phase == .opening, deadlineTask != nil {
            startSettleDeadline()
        }
    }

    // MARK: - Persistence

    /// Workspaces can finish restoring before the native tab host attaches. Keep
    /// only unfinished groups in snapshot order. Respect the live placement of
    /// windows the user has since moved out of an unfinished group.
    func interruptedSnapshot(
        candidates allCandidates: [WindowSessionCaptureCandidate],
        excluding closed: Set<Int>,
        tabHosts: [Int: Int],
        settledLeftovers: [WindowSessionEntry]? = nil
    ) -> WindowSessionSnapshot {
        let candidates = WindowSessionCaptureCandidate.surviving(allCandidates, excluding: closed)
        let live = Dictionary(uniqueKeysWithValues: candidates.map { ($0.windowID, $0) })
        let liveIDs = Set(live.values.compactMap { $0.entry?.workspaceID })
        var pendingGroups = Set<Int>()
        var anchors = tabHosts
        for slot in slots {
            guard let group = slot.entry.tabGroup else { continue }
            // Native siblings can form a group before the planner's first window joins it.
            if let anchor = anchors[group], live[anchor]?.awaitingTabPlacement == true,
               let id = slot.state.owner, let sibling = live[id],
               !sibling.awaitingTabPlacement, sibling.entry?.tabGroup != nil
            {
                anchors[group] = id
            }
            switch slot.state {
            case .awaitingWindow, .opening, .failed:
                if settledLeftovers == nil { pendingGroups.insert(group) }
            case let .applying(id), let .applied(id):
                if live[id]?.awaitingTabPlacement == true { pendingGroups.insert(group) }
            case .closedByUser: break
            }
        }
        // Live group indices are compact and smaller than the number of candidates.
        var destination: [Int: Int] = [:]
        for group in pendingGroups.sorted() {
            let host = anchors[group].flatMap { live[$0]?.entry }
            destination[group] = host?.tabGroup ?? (allCandidates.count + destination.count)
        }

        // Keep missing slots in place, but fill the positions of attached tabs
        // from the live tab order, including user reorders during recovery.
        var livePositions: [Int: [Int]] = [:]
        var pendingSelection: [Int: Int] = [:]
        var attached = Set<Int>()
        var consumed = closed
        var position = 0
        var entries = slots.compactMap { slot -> WindowSessionEntry? in
            var entry = slot.entry
            let group = slot.entry.tabGroup
            let hostID = group.flatMap { anchors[$0] }
            let host = hostID.flatMap { live[$0]?.entry }
            let pendingGroup = group.flatMap { destination[$0] }
            switch slot.state {
            case .closedByUser: return nil
            case .awaitingWindow, .opening, .failed:
                guard settledLeftovers == nil, entry.workspaceID.map(liveIDs.contains) != true else { return nil }
                if slot.state == .failed, !blockedKeys.contains(slot.id) {
                    entry.restoreFailureCount = (entry.restoreFailureCount ?? 0) + 1
                    entry.lastFocused = false
                }
            case let .applying(id), let .applied(id):
                guard !closed.contains(id), let candidate = live[id] else { return nil }
                if let current = candidate.entry {
                    guard pendingGroup != nil,
                          candidate.awaitingTabPlacement || id == hostID ||
                          (host?.tabGroup != nil && current.tabGroup == host?.tabGroup)
                    else { return nil } // Append detached windows below in live order.
                    entry = current
                    if !candidate.awaitingTabPlacement, let liveGroup = current.tabGroup, liveGroup == pendingGroup {
                        livePositions[liveGroup, default: []].append(position)
                        attached.insert(id)
                    }
                    // AppKit has no selected-tab marker until the second tab joins.
                    if current.isSelectedTab == nil {
                        entry.isSelectedTab = slot.entry.isSelectedTab ?? (id == hostID)
                    }
                } else if slot.state == .applied(windowID: id) { return nil }
                consumed.insert(id)
            }
            // A missing selected tab has a fixed snapshot position. AppKit temporarily
            // selects one of its siblings until that tab arrives.
            if let pendingGroup, slot.entry.isSelectedTab == true,
               slot.state.owner.flatMap({ live[$0]?.entry?.tabGroup }) == nil
            {
                pendingSelection[pendingGroup] = position
            }
            entry.tabGroup = pendingGroup
            if let host, pendingGroup != nil {
                entry.frame = host.frame ?? entry.frame
                entry.isMiniaturized = host.isMiniaturized ?? entry.isMiniaturized
            }
            position += 1
            return entry
        }
        for candidate in candidates.reversed() where attached.contains(candidate.windowID) {
            guard let entry = candidate.entry, let group = entry.tabGroup, let index = livePositions[group]?.popLast() else { continue }
            entries[index] = entry
        }
        entries.append(contentsOf: candidates.compactMap { consumed.contains($0.windowID) ? nil : $0.entry })
        for index in entries.indices {
            if let group = entries[index].tabGroup, let selected = pendingSelection[group] {
                entries[index].isSelectedTab = index == selected
            }
        }
        entries.append(contentsOf: (settledLeftovers ?? []).filter { $0.workspaceID.map(liveIDs.contains) != true })
        return WindowSessionSnapshot(version: WindowSessionSnapshotBuilder.currentVersion, windows: Self.uniqueRestoreEntries(entries))
    }

    func shouldPersistNow(reason: String) -> Bool {
        persistenceGate.shouldPersistNow(reason: reason)
    }

    func takeFlushableDeferredReason() -> String? {
        persistenceGate.takeFlushableDeferredReason()
    }

    /// Computes the oversight restore topology state from coordinator phase and per-window execution.
    func oversightTopologyState(
        hasPendingWindowExecution: Bool,
        windowAbandonedCount: Int
    ) -> AgentSessionOversightRestoreTopologyState {
        switch phase {
        case .idle, .loading, .opening:
            return .pending
        case .settled(.disabled):
            return .dormantAutoRestoreDisabled
        case .settled(.nothingToRestore), .settled(.complete), .settled(.incomplete):
            guard !hasPendingWindowExecution, !persistenceGate.isRestoreInProgress else { return .pending }
            // A launch that restores only one window, or whose snapshot could not be inspected,
            // cannot prove omitted or unobserved windows' sessions are gone.
            let unobservedEntryCount = failedSlotCount + windowAbandonedCount + skippedEntryCount
                + provisional.count + synchronizing.count + synchronizationFailures.count
                + (snapshotInventoryUnknown ? 1 : 0)
            guard unobservedEntryCount == 0 else {
                return .incompleteLeftoversAbandoned(count: unobservedEntryCount)
            }
            return .completeAllEntriesConsumed
        }
    }

    // MARK: - Private

    private func assignLaunchWindowIfNeeded() {
        guard let windowID = pendingLaunchWindowID else { return }
        pendingLaunchWindowID = nil
        if ownedSlot[windowID] == nil, canUseLaunchWindow?(windowID) != false, let index = initialSlotIndexForLaunchWindow() {
            identityCounts["launchReuse", default: 0] += 1
            assign(slotIndex: index, to: windowID)
        }
    }

    private func initialSlotIndexForLaunchWindow() -> Int? {
        orderedSlotIDsToOpen().first.flatMap { sceneIndex[$0] }
    }

    private func assign(slotIndex index: Int, to windowID: Int, consumePendingEntry: Bool = true) {
        internalHandoff = false
        samples[windowID]?.claimed = true
        blockedKeys.remove(slots[index].id)
        ownedSlot[windowID] = index
        let slot = slots[index]
        // Begin before consuming: routing reads each step, and must never see restore as finished here.
        persistenceGate.beginRestoringWindow(windowID)
        if consumePendingEntry {
            persistenceGate.consumePendingRestoreEntry()
        }
        slots[index].state = .applying(windowID: windowID)
        // A failed slot may return after the opening loop settled and cancelled its timer.
        // Reuse the progress deadline without replaying the loop or refunding permits.
        if case .settled = phase {
            deadlineExpired = false
            startSettleDeadline()
            transition(to: .opening)
        }
        guard let applyEntry else {
            entryApplied(windowID: windowID)
            return
        }
        applyEntry(windowID, slot.entry, slot.snapshotIndex) { [weak self] in
            self?.entryApplied(windowID: windowID)
        }
    }

    private func startOpeningLoop() {
        openingTask?.cancel()
        openingTask = Task { @MainActor [weak self] in
            await self?.runOpeningLoop()
        }
    }

    private func runOpeningLoop() async {
        // AppKit completion includes zero-window launches. SwiftUI attachment can lag it.
        while awaitingNativeRestoration, persistenceGate.pendingRestoreEntryCount > 0, phase == .opening, !Task.isCancelled {
            try? await Task.sleep(for: configuration.pollInterval)
        }
        let clock = ContinuousClock()
        let graceDeadline = clock.now.advanced(by: configuration.launchWindowGrace)
        while waitingForKeyedScenes || !launchWindowClaimed, persistenceGate.pendingRestoreEntryCount > 0,
              clock.now < graceDeadline, phase == .opening, !Task.isCancelled
        {
            try? await Task.sleep(for: configuration.pollInterval)
        }
        guard phase == .opening, !Task.isCancelled else { return }
        waitingForKeyedScenes = false
        requestPendingAtGraceEnd = hasPendingMainWindowRequest?() ?? true
        reconcileScenes()
        logIdentity(2)
        assignLaunchWindowIfNeeded()
        let orderedSlotIDs = orderedSlotIDsToOpen()
        for slotID in orderedSlotIDs {
            guard phase == .opening, !Task.isCancelled else { break }
            guard let index = sceneIndex[slotID],
                  slots[index].state == .awaitingWindow
            else { continue }
            if !provisional.isEmpty, !awaitingSceneCallback { break }
            await waitForOpener()
            await waitForApplyCapacity(visible: slots[index].entry.isMiniaturized != true)
            guard !Task.isCancelled, phase == .opening else { return }
            guard let currentIndex = sceneIndex[slotID],
                  slots[currentIndex].state == .awaitingWindow
            else { continue }
            // The native launch window can still claim a slot while the opener is unavailable.
            guard provisional.isEmpty, !internalHandoff || isOpenerAvailable?() != false else {
                preserveBlockedSlots()
                break
            }
            launchWindowClaimed = true
            identityCounts["coldRequested", default: 0] += 1
            slots[currentIndex].state = .opening
            await openWithTimeout(slotID: slotID)
            guard !Task.isCancelled else { return }
            if let afterOpen = sceneIndex[slotID],
               slots[afterOpen].state == .opening
            {
                markFailed(slotIndex: afterOpen)
            }
        }
        openingLoopFinished = true
        if !provisional.isEmpty { preserveBlockedSlots() }
        checkSettled()
    }

    private func orderedSlotIDsToOpen() -> [UUID] {
        var ids: [UUID] = []
        if let preferredSlotID,
           let preferred = slots.first(where: { $0.id == preferredSlotID && $0.state == .awaitingWindow })
        {
            ids.append(preferred.id)
        }
        var scheduled = Set(ids)
        let visibleGroups = Set(slots.compactMap { $0.entry.isMiniaturized == true ? nil : $0.entry.tabGroup })
        let ordered = slots.sorted { lhs, rhs in
            func visible(_ entry: WindowSessionEntry) -> Bool {
                entry.isMiniaturized != true || entry.tabGroup.map(visibleGroups.contains) == true
            }
            return visible(lhs.entry) && !visible(rhs.entry)
        }
        for slot in ordered where slot.state == .awaitingWindow {
            if let group = slot.entry.tabGroup, let index = firstTabByGroup[group],
               slots[index].state == .awaitingWindow, scheduled.insert(slots[index].id).inserted
            {
                ids.append(slots[index].id)
            }
            if scheduled.insert(slot.id).inserted { ids.append(slot.id) }
        }
        return ids
    }

    /// Throttle requests for new scenes, but do not let a backlog of already
    /// registered minimized windows delay missing visible ones. Dispatch itself
    /// is bounded independently, even for simultaneous native registrations.
    private func waitForApplyCapacity(visible: Bool) async {
        while phase == .opening, !Task.isCancelled,
              applyingCount(visibleOnly: visible) >= configuration.maxConcurrentApplies || awaitingSceneCallback
        {
            try? await Task.sleep(for: configuration.pollInterval)
        }
    }

    private var awaitingSceneCallback: Bool {
        provisional.keys.contains {
            guard let sample = samples[$0] else { return false }
            return sample.retiring || (sample.moved && !sample.attached)
        }
    }

    private func waitForOpener() async {
        guard let isOpenerAvailable else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.slotOpenTimeout)
        while !isOpenerAvailable(), clock.now < deadline, phase == .opening, !Task.isCancelled {
            try? await Task.sleep(for: configuration.pollInterval)
        }
    }

    private func applyingCount(visibleOnly: Bool) -> Int {
        slots.count { slot in
            if case .applying = slot.state { !visibleOnly || slot.entry.isMiniaturized != true } else { false }
        }
    }

    private func openWithTimeout(slotID: UUID) async {
        guard let openWindow else { return }
        do {
            try openWindow(slotID)
        } catch {
            return
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.slotOpenTimeout)
        while clock.now < deadline, !Task.isCancelled,
              let index = sceneIndex[slotID],
              slots[index].state == .opening
        {
            try? await Task.sleep(for: configuration.pollInterval)
        }
    }

    private func markFailed(slotIndex index: Int) {
        guard !slots[index].state.isTerminal else { return }
        if case let .applying(windowID) = slots[index].state {
            // The window exists and keeps capturing its own live state.
            persistenceGate.finishRestoringWindow(windowID)
            slots[index].state = .applied(windowID: windowID)
            return
        }
        slots[index].state = .failed
        persistenceGate.consumePendingRestoreEntry()
    }

    private var blockedKeys = Set<UUID>()

    private func preserveBlockedSlots() {
        for i in slots.indices where slots[i].state == .awaitingWindow {
            blockedKeys.insert(slots[i].id)
            markFailed(slotIndex: i)
        }
    }

    private func startSettleDeadline() {
        deadlineTask?.cancel()
        let deadline = configuration.settleDeadline
        let sleep = configuration.sleepForDeadline
        deadlineTask = Task { @MainActor [weak self] in
            try? await sleep(deadline)
            guard !Task.isCancelled, let self, phase == .opening else { return }
            openingTask?.cancel()
            deadlineExpired = true
            cancelWaiters { _ in true }
            if !provisional.isEmpty { preserveBlockedSlots() }
            for index in slots.indices where !slots[index].state.isTerminal {
                markFailed(slotIndex: index)
            }
            onDispatchDeadline?()
            openingLoopFinished = true
            onRestoreProgress?()
            checkSettled()
        }
    }

    private func checkSettled() {
        guard !isTerminating, phase == .opening, openingLoopFinished, slots.allSatisfy(\.state.isTerminal) else { return }
        guard deadlineExpired || (!awaitingSceneCallback && synchronizing.isEmpty) else { return }
        deadlineTask?.cancel()
        deadlineTask = nil
        let failed = failedSlotCount
        let unresolved = !provisional.isEmpty || !synchronizing.isEmpty || !synchronizationFailures.isEmpty
        // The launch window already claimed the preferred slot. Focus now belongs to the user.
        transition(to: .settled(failed == 0 && !unresolved ? .complete : .incomplete(unopened: failed)))
    }

    private func transition(to newPhase: Phase) {
        guard phase != newPhase else { return }
        let finishedLoading = isLoadingSnapshot
        phase = newPhase
        if case .settled = phase {
            startupSettled = true
            internalHandoff = false
            reconcileScenes()
            logIdentity(3)
        }
        onPhaseChange?(newPhase)
        if finishedLoading { snapshotDidLoad.send() }
    }
}
