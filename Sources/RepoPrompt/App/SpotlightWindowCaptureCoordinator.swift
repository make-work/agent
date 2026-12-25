import Foundation

// MARK: - Off-Main Capture & Session-Summary Boundary

struct SpotlightWindowTabCaptureRequest: Sendable {
    let windowsToRefresh: Set<Int>
    let windowsToFullScan: Set<Int>
    let tabsToRefresh: [Int: Set<UUID>]
    let knownWindowSnapshotByWindowID: [Int: SpotlightRawWindowSnapshot]
}

struct SpotlightWindowTabCaptureResult: Sendable {
    struct RefreshedWindowState: Equatable, Sendable {
        let snapshot: SpotlightRawWindowSnapshot?
    }

    struct TabEntry: Equatable, Sendable {
        let tabID: UUID
        let sessionID: UUID?
        let workspaceID: UUID
        let tabName: String
    }

    struct SpecificTabResult: Equatable, Sendable {
        let entry: TabEntry?
    }

    struct WindowFullScan: Sendable {
        let composeTabsDecodeWasLossy: Bool
        let workspaceMatchesSnapshot: Bool
        let totalTabCount: Int
        let boundTabs: [TabEntry]
    }

    struct SpecificTabsScan: Sendable {
        let fallbackFullScan: WindowFullScan?
        let tabEntriesByTabID: [UUID: SpecificTabResult]
    }

    let refreshedWindowSnapshots: [Int: RefreshedWindowState]
    let fullScansByWindowID: [Int: WindowFullScan]
    let specificScansByWindowID: [Int: SpecificTabsScan]
}

struct SpotlightSessionCaptureRequest: Sendable {
    let sessionID: UUID
    let agreedWorkspaceID: UUID
    let agreedTabID: UUID
    let candidateWindowIDs: [Int]
    let activeWorkspaceWindowIDs: Set<Int>
}

struct SpotlightSessionCaptureFacts: Equatable, Sendable {
    enum WriterState: Equatable, Sendable {
        case absent
        case unavailableUnscopedBinding
        case unavailableBindingTransition
        case conflicting
        case unique(
            scopeID: UUID,
            incarnationID: UUID,
            workspaceID: UUID,
            tabID: UUID,
            permitsBoundOperationAndSave: Bool
        )
    }

    struct CandidateWindowFact: Equatable, Sendable {
        let hasValidUniqueCarrier: Bool
        let carrierTabName: String?
        let hasOwnerValidatedMetadata: Bool
        let allowsColdIndexing: Bool
        let hasPreparedRuntime: Bool
    }

    let isPermanentlyDeleted: Bool
    let isTerminating: Bool
    let hasManagerPreparedRuntime: Bool
    let hasConflictingOtherWindow: Bool
    let writer: WriterState
    let uniqueWriterOwnerWindowID: Int?
    let candidateFactsByWindowID: [Int: CandidateWindowFact]
}

/// Narrow async capture seam between off-main Spotlight reconciliation and window/session state.
/// Ready to switch from the `@MainActor` live adapter to `AgentSessionDirectory` snapshots in W4.
protocol SpotlightCaptureSource: Sendable {
    func captureWindowAndTabFacts(request: SpotlightWindowTabCaptureRequest) async -> SpotlightWindowTabCaptureResult
    func captureSessionFacts(requests: [SpotlightSessionCaptureRequest]) async -> [UUID: SpotlightSessionCaptureFacts]
    func syncTrackedSessionObservations(added: Set<UUID>, removed: Set<UUID>) async
}

final class SpotlightWorkerDispatchSerial: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTask: Task<Void, Never>?

    func enqueue(_ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let previous = lastTask
            lastTask = Task.detached(priority: .utility) {
                _ = await previous?.value
                await work()
            }
        }
    }

    func waitUntilDrained() async {
        while true {
            guard let current = lock.withLock({ lastTask }) else { return }
            await current.value
            let latest = lock.withLock { lastTask }
            if latest == nil || latest == current { return }
        }
    }
}

#if DEBUG
    final class SpotlightCaptureDebugCounters: @unchecked Sendable {
        private let lock = NSLock()
        private var windows = 0
        private var tabRows = 0
        private var sessions = 0
        private var lookups = 0
        private var metadata = 0
        private var flushes = 0

        var windowsVisitedCount: Int {
            lock.withLock { windows }
        }

        var tabRowsVisitedCount: Int {
            lock.withLock { tabRows }
        }

        var sessionsEvaluatedCount: Int {
            lock.withLock { sessions }
        }

        var bindingLookupsCount: Int {
            lock.withLock { lookups }
        }

        var metadataMembershipEventsCount: Int {
            lock.withLock { metadata }
        }

        var flushCount: Int {
            lock.withLock { flushes }
        }

        func addWindowsVisited(_ count: Int = 1) {
            lock.withLock { windows += count }
        }

        func addTabRowsVisited(_ count: Int = 1) {
            lock.withLock { tabRows += count }
        }

        func addSessionsEvaluated(_ count: Int = 1) {
            lock.withLock { sessions += count }
        }

        func addBindingLookups(_ count: Int = 1) {
            lock.withLock { lookups += count }
        }

        func addMetadataMembershipEvents(_ count: Int = 1) {
            lock.withLock { metadata += count }
        }

        func addFlush(_ count: Int = 1) {
            lock.withLock { flushes += count }
        }

        func reset() {
            lock.withLock {
                windows = 0
                tabRows = 0
                sessions = 0
                lookups = 0
                metadata = 0
                flushes = 0
            }
        }
    }
#endif

/// Lock-protected dirty queue and off-main 200 ms debounce timer shared between observer hooks
/// and `SpotlightCaptureCoordinator`.
final class SpotlightPendingDirtyQueue: @unchecked Sendable {
    struct DrainedBatch: Sendable {
        let windowsToRefresh: Set<Int>
        let windowsRemoved: Set<Int>
        let windowsToFullScan: Set<Int>
        let tabsToRefresh: [Int: Set<UUID>]
        let sessionsToEvaluate: Set<UUID>

        var isEmpty: Bool {
            windowsToRefresh.isEmpty
                && windowsRemoved.isEmpty
                && windowsToFullScan.isEmpty
                && tabsToRefresh.isEmpty
                && sessionsToEvaluate.isEmpty
        }
    }

    struct Mirror {
        var windowIDsBySessionID: [UUID: Set<Int>] = [:]
        var trackedByWindow: [Int: Set<UUID>] = [:]
        var publishedWindows: Set<Int> = []
        var workspaceByWindow: [Int: UUID] = [:]
        var sceneByWindow: [Int: UUID] = [:]
        var pendingMetaByWindow: [Int: Set<UUID>] = [:]
        var loadedMetaByWindow: [Int: Set<UUID>] = [:]
        var writersBySession: [UUID: SpotlightSessionCaptureFacts.WriterState] = [:]
    }

    private let lock = NSLock()
    private let scheduler: any SpotlightWindowScheduler
    private let freezeFlag: SpotlightAtomicFreezeFlag
    private var flushHandler: (@Sendable () async -> Void)?
    private var dirtyWindowIDs: Set<Int> = []
    private var removedWindowIDs: Set<Int> = []
    private var fullWindowSessionScanIDs: Set<Int> = []
    private var dirtyTabTargetsByWindowID: [Int: Set<UUID>] = [:]
    private var dirtySessionIDs: Set<UUID> = []
    private var flushTimer: (any SpotlightScheduledWork)?
    private var lastFlushTask: Task<Void, Never>?
    private var inFlightFlushCount = 0
    private var mirror = Mirror()

    init(scheduler: any SpotlightWindowScheduler, freezeFlag: SpotlightAtomicFreezeFlag) {
        self.scheduler = scheduler
        self.freezeFlag = freezeFlag
    }

    func setFlushHandler(_ handler: @escaping @Sendable () async -> Void) {
        lock.withLock { flushHandler = handler }
    }

    func registerSceneID(_ sceneID: UUID, for windowID: Int) {
        lock.withLock { mirror.sceneByWindow[windowID] = sceneID }
    }

    func readMirror<T>(_ body: (Mirror) -> T) -> T {
        lock.withLock { body(mirror) }
    }

    func seedObservedWriter(_ observed: SpotlightSessionCaptureFacts.WriterState, for sessionID: UUID) {
        lock.withLock {
            guard !freezeFlag.isFrozen, mirror.writersBySession[sessionID] == nil else { return }
            mirror.writersBySession[sessionID] = observed
        }
    }

    func noteObservedWriter(_ observed: SpotlightSessionCaptureFacts.WriterState, for sessionID: UUID) -> Bool {
        lock.withLock {
            guard mirror.windowIDsBySessionID[sessionID]?.isEmpty == false,
                  mirror.writersBySession[sessionID] != observed else { return false }
            mirror.writersBySession[sessionID] = observed
            return true
        }
    }

    func markWindowDirty(_ windowID: Int, sceneID: UUID? = nil, fullSessionScan: Bool) {
        enqueueLocked {
            if let sceneID { mirror.sceneByWindow[windowID] = sceneID }
            removedWindowIDs.remove(windowID)
            dirtyWindowIDs.insert(windowID)
            if fullSessionScan { fullWindowSessionScanIDs.insert(windowID) }
            return true
        }
    }

    func markWindowFullSessionScan(_ windowID: Int) {
        enqueueLocked {
            fullWindowSessionScanIDs.insert(windowID)
            return true
        }
    }

    func markTabsDirty(windowID: Int, tabIDs: Set<UUID>) {
        guard !tabIDs.isEmpty else { return }
        enqueueLocked {
            dirtyTabTargetsByWindowID[windowID, default: []].formUnion(tabIDs)
            return true
        }
    }

    func markSessionsDirty(_ sessionIDs: Set<UUID>) {
        guard !sessionIDs.isEmpty else { return }
        enqueueLocked {
            dirtySessionIDs.formUnion(sessionIDs)
            return true
        }
    }

    func markWindowRemoved(_ windowID: Int) {
        enqueueLocked {
            dirtyWindowIDs.remove(windowID)
            fullWindowSessionScanIDs.remove(windowID)
            dirtyTabTargetsByWindowID.removeValue(forKey: windowID)
            mirror.sceneByWindow.removeValue(forKey: windowID)
            mirror.workspaceByWindow.removeValue(forKey: windowID)
            mirror.pendingMetaByWindow.removeValue(forKey: windowID)
            mirror.loadedMetaByWindow.removeValue(forKey: windowID)
            let tracked = mirror.trackedByWindow.removeValue(forKey: windowID) ?? []
            for sessionID in tracked {
                if var members = mirror.windowIDsBySessionID[sessionID] {
                    members.remove(windowID)
                    if members.isEmpty {
                        mirror.windowIDsBySessionID.removeValue(forKey: sessionID)
                        mirror.writersBySession.removeValue(forKey: sessionID)
                    } else {
                        mirror.windowIDsBySessionID[sessionID] = members
                    }
                }
                dirtySessionIDs.insert(sessionID)
            }
            let hadPublished = mirror.publishedWindows.remove(windowID) != nil
            removedWindowIDs.insert(windowID)
            return hadPublished || !tracked.isEmpty || inFlightFlushCount > 0
        }
    }

    func drainBatch() -> DrainedBatch {
        lock.withLock {
            let batch = DrainedBatch(
                windowsToRefresh: dirtyWindowIDs,
                windowsRemoved: removedWindowIDs,
                windowsToFullScan: fullWindowSessionScanIDs,
                tabsToRefresh: dirtyTabTargetsByWindowID,
                sessionsToEvaluate: dirtySessionIDs
            )
            dirtyWindowIDs.removeAll(keepingCapacity: true)
            removedWindowIDs.removeAll(keepingCapacity: true)
            fullWindowSessionScanIDs.removeAll(keepingCapacity: true)
            dirtyTabTargetsByWindowID.removeAll(keepingCapacity: true)
            dirtySessionIDs.removeAll(keepingCapacity: true)
            return batch
        }
    }

    func syncMirror(_ next: Mirror, observedWriters: [UUID: SpotlightSessionCaptureFacts.WriterState]) {
        lock.withLock {
            guard !freezeFlag.isFrozen else { return }
            var merged = next
            for (windowID, sceneID) in mirror.sceneByWindow where merged.sceneByWindow[windowID] == nil {
                merged.sceneByWindow[windowID] = sceneID
            }
            var writers = mirror.writersBySession
            for (sessionID, writer) in observedWriters {
                writers[sessionID] = writer
            }
            merged.writersBySession = writers.filter { merged.windowIDsBySessionID[$0.key]?.isEmpty == false }
            mirror = merged
        }
    }

    var hasPendingTimer: Bool {
        lock.withLock { flushTimer != nil }
    }

    func freezeAndCancelTimerSynchronously() {
        let pendingTimer: (any SpotlightScheduledWork)? = lock.withLock {
            let timer = flushTimer
            flushTimer = nil
            dirtyWindowIDs.removeAll()
            removedWindowIDs.removeAll()
            fullWindowSessionScanIDs.removeAll()
            dirtyTabTargetsByWindowID.removeAll()
            dirtySessionIDs.removeAll()
            mirror = Mirror()
            flushHandler = nil
            return timer
        }
        pendingTimer?.cancel()
    }

    func waitUntilFlushesIdle() async {
        while true {
            guard let current = lock.withLock({ lastFlushTask }) else { return }
            await current.value
            let latest = lock.withLock { lastFlushTask }
            if latest == nil || latest == current { return }
        }
    }

    private func enqueueLocked(_ mutate: () -> Bool) {
        guard !freezeFlag.isFrozen else { return }
        lock.lock()
        guard !freezeFlag.isFrozen else {
            lock.unlock()
            return
        }
        if mutate(), flushTimer == nil {
            flushTimer = scheduler.schedule(after: SpotlightWindowIndexer.flushDelay) { [weak self] in
                self?.handleFlushTimerFired()
            }
        }
        lock.unlock()
    }

    private func handleFlushTimerFired() {
        lock.lock()
        flushTimer = nil
        guard !freezeFlag.isFrozen, let handler = flushHandler else {
            lock.unlock()
            return
        }
        let previous = lastFlushTask
        inFlightFlushCount += 1
        lastFlushTask = Task.detached(priority: .utility) { [weak self] in
            defer {
                self?.lock.withLock {
                    self?.inFlightFlushCount = max(0, (self?.inFlightFlushCount ?? 1) - 1)
                }
            }
            _ = await previous?.value
            await handler()
        }
        lock.unlock()
    }
}

/// Off-main capture, binding reconciliation, conflict resolution, and delta coordinator.
actor SpotlightCaptureCoordinator {
    private struct OpenTabBinding: Equatable {
        let tabID: UUID
        let sessionID: UUID
        let workspaceID: UUID
        let tabName: String
    }

    private struct WindowMirror {
        var lastWindowSnapshot: SpotlightRawWindowSnapshot?
        var composeTabsDecodeWasLossy = false
        var openBindingsByTabID: [UUID: OpenTabBinding] = [:]
        var openTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        var trackedSessionIDs: Set<UUID> = []
        var pendingMetadataSessionIDs: Set<UUID> = []
        var loadedPublishedSessionIDs: Set<UUID> = []
    }

    private struct PrefilteredCandidate {
        let workspaceID: UUID
        let tabID: UUID
        let snapshotsByWindowID: [Int: SpotlightRawWindowSnapshot]
    }

    private let pendingQueue: SpotlightPendingDirtyQueue
    private let captureSource: any SpotlightCaptureSource
    private let worker: SpotlightIndexWorker
    private let freezeFlag: SpotlightAtomicFreezeFlag
    #if DEBUG
        private let counters: SpotlightCaptureDebugCounters
    #endif

    private var windowsByID: [Int: WindowMirror] = [:]
    private var windowIDsByActiveWorkspaceID: [UUID: Set<Int>] = [:]
    private var windowIDsBySessionID: [UUID: Set<Int>] = [:]
    private var publishedAgentBySessionID: [UUID: SpotlightRawAgentSnapshot] = [:]
    private var observedTrackedSessionIDs: Set<UUID> = []

    #if DEBUG
        init(
            pendingQueue: SpotlightPendingDirtyQueue,
            captureSource: any SpotlightCaptureSource,
            worker: SpotlightIndexWorker,
            freezeFlag: SpotlightAtomicFreezeFlag,
            counters: SpotlightCaptureDebugCounters
        ) {
            self.pendingQueue = pendingQueue
            self.captureSource = captureSource
            self.worker = worker
            self.freezeFlag = freezeFlag
            self.counters = counters
        }
    #else
        init(
            pendingQueue: SpotlightPendingDirtyQueue,
            captureSource: any SpotlightCaptureSource,
            worker: SpotlightIndexWorker,
            freezeFlag: SpotlightAtomicFreezeFlag
        ) {
            self.pendingQueue = pendingQueue
            self.captureSource = captureSource
            self.worker = worker
            self.freezeFlag = freezeFlag
        }
    #endif

    func flush() async {
        guard !freezeFlag.isFrozen else { return }
        let batch = pendingQueue.drainBatch()
        guard !batch.isEmpty else { return }
        #if DEBUG
            counters.addFlush()
        #endif

        var delta = SpotlightCaptureDelta()
        var sessionsToEvaluate = batch.sessionsToEvaluate
        for windowID in batch.windowsRemoved {
            guard let existing = windowsByID.removeValue(forKey: windowID) else { continue }
            if let wsID = existing.lastWindowSnapshot?.workspaceID {
                removeWindow(windowID, fromWorkspace: wsID)
            }
            for sessionID in existing.trackedSessionIDs {
                removeWindow(windowID, fromSession: sessionID)
                sessionsToEvaluate.insert(sessionID)
            }
            if existing.lastWindowSnapshot != nil {
                delta.removedWindowIDs.insert(windowID)
            }
        }

        let effectiveTabsToRefresh = batch.tabsToRefresh.filter { !batch.windowsToFullScan.contains($0.key) }
        if !batch.windowsToRefresh.isEmpty || !batch.windowsToFullScan.isEmpty || !effectiveTabsToRefresh.isEmpty {
            let captureResult = await captureSource.captureWindowAndTabFacts(
                request: SpotlightWindowTabCaptureRequest(
                    windowsToRefresh: batch.windowsToRefresh,
                    windowsToFullScan: batch.windowsToFullScan,
                    tabsToRefresh: effectiveTabsToRefresh,
                    knownWindowSnapshotByWindowID: windowsByID.compactMapValues(\.lastWindowSnapshot)
                )
            )
            guard !freezeFlag.isFrozen else { return }

            for windowID in batch.windowsToRefresh {
                guard let refreshed = captureResult.refreshedWindowSnapshots[windowID] else { continue }
                #if DEBUG
                    counters.addWindowsVisited()
                #endif
                var mirror = windowsByID[windowID] ?? WindowMirror()
                let next = refreshed.snapshot
                if mirror.lastWindowSnapshot != next {
                    if let prev = mirror.lastWindowSnapshot?.workspaceID, prev != next?.workspaceID {
                        removeWindow(windowID, fromWorkspace: prev)
                    }
                    if let wsID = next?.workspaceID {
                        windowIDsByActiveWorkspaceID[wsID, default: []].insert(windowID)
                    }
                    mirror.lastWindowSnapshot = next
                    if let next {
                        delta.updatedWindows[windowID] = next
                    } else {
                        delta.removedWindowIDs.insert(windowID)
                    }
                    sessionsToEvaluate.formUnion(mirror.trackedSessionIDs)
                }
                windowsByID[windowID] = mirror
            }

            for windowID in batch.windowsToFullScan {
                guard let fullScan = captureResult.fullScansByWindowID[windowID] else { continue }
                #if DEBUG
                    if !batch.windowsToRefresh.contains(windowID) { counters.addWindowsVisited() }
                #endif
                sessionsToEvaluate.formUnion(reconcileAllOpenTabBindings(windowID: windowID, scan: fullScan))
            }

            for (windowID, tabIDs) in effectiveTabsToRefresh {
                guard let scan = captureResult.specificScansByWindowID[windowID] else { continue }
                #if DEBUG
                    if !batch.windowsToRefresh.contains(windowID) { counters.addWindowsVisited() }
                #endif
                if let fallback = scan.fallbackFullScan {
                    sessionsToEvaluate.formUnion(reconcileAllOpenTabBindings(windowID: windowID, scan: fallback))
                } else {
                    sessionsToEvaluate.formUnion(reconcileSpecificOpenTabs(windowID: windowID, tabIDs: tabIDs, scan: scan))
                }
            }
        }

        let nextTracked = Set(windowIDsBySessionID.keys)
        let added = nextTracked.subtracting(observedTrackedSessionIDs)
        let removed = observedTrackedSessionIDs.subtracting(nextTracked)
        if !added.isEmpty || !removed.isEmpty {
            observedTrackedSessionIDs = nextTracked
            await captureSource.syncTrackedSessionObservations(added: added, removed: removed)
            guard !freezeFlag.isFrozen else { return }
        }

        var prefilteredRequests: [SpotlightSessionCaptureRequest] = []
        var agreedBySessionID: [UUID: PrefilteredCandidate] = [:]
        var observedWriters: [UUID: SpotlightSessionCaptureFacts.WriterState] = [:]

        for sessionID in sessionsToEvaluate {
            #if DEBUG
                counters.addSessionsEvaluated()
            #endif
            for windowID in windowIDsBySessionID[sessionID] ?? [] {
                windowsByID[windowID]?.pendingMetadataSessionIDs.remove(sessionID)
                windowsByID[windowID]?.loadedPublishedSessionIDs.remove(sessionID)
            }
            guard let candidateWindowIDs = windowIDsBySessionID[sessionID],
                  !candidateWindowIDs.isEmpty,
                  let agreed = prefilterAgentCandidate(sessionID: sessionID, candidateWindowIDs: candidateWindowIDs)
            else { continue }
            agreedBySessionID[sessionID] = agreed
            prefilteredRequests.append(
                SpotlightSessionCaptureRequest(
                    sessionID: sessionID,
                    agreedWorkspaceID: agreed.workspaceID,
                    agreedTabID: agreed.tabID,
                    candidateWindowIDs: Array(agreed.snapshotsByWindowID.keys),
                    activeWorkspaceWindowIDs: windowIDsByActiveWorkspaceID[agreed.workspaceID] ?? []
                )
            )
        }

        let sessionFactsByID = prefilteredRequests.isEmpty
            ? [:]
            : await captureSource.captureSessionFacts(requests: prefilteredRequests)
        guard !freezeFlag.isFrozen else { return }

        for sessionID in sessionsToEvaluate {
            let nextAgent: SpotlightRawAgentSnapshot?
            if let agreed = agreedBySessionID[sessionID], let facts = sessionFactsByID[sessionID] {
                observedWriters[sessionID] = facts.writer
                nextAgent = evaluateAgentCandidate(sessionID: sessionID, agreed: agreed, facts: facts)
            } else {
                nextAgent = nil
            }
            if publishedAgentBySessionID[sessionID] != nextAgent {
                if let nextAgent {
                    publishedAgentBySessionID[sessionID] = nextAgent
                    delta.updatedAgents[sessionID] = nextAgent
                } else {
                    publishedAgentBySessionID.removeValue(forKey: sessionID)
                    delta.removedSessionIDs.insert(sessionID)
                }
            }
        }

        syncMirrorsToPendingQueue(observedWriters: observedWriters)
        if !delta.isEmpty, !freezeFlag.isFrozen {
            await worker.applyDelta(delta)
        }
    }

    func reset() {
        windowsByID.removeAll()
        windowIDsByActiveWorkspaceID.removeAll()
        windowIDsBySessionID.removeAll()
        publishedAgentBySessionID.removeAll()
        observedTrackedSessionIDs.removeAll()
    }

    private func reconcileAllOpenTabBindings(
        windowID: Int,
        scan: SpotlightWindowTabCaptureResult.WindowFullScan
    ) -> Set<UUID> {
        var mirror = windowsByID[windowID] ?? WindowMirror()
        mirror.composeTabsDecodeWasLossy = scan.composeTabsDecodeWasLossy
        var affected = mirror.trackedSessionIDs
        var nextBindings: [UUID: OpenTabBinding] = [:]
        var nextBySession: [UUID: Set<UUID>] = [:]
        var nextSessions: Set<UUID> = []

        if mirror.lastWindowSnapshot != nil, scan.workspaceMatchesSnapshot, !scan.composeTabsDecodeWasLossy {
            #if DEBUG
                counters.addTabRowsVisited(scan.totalTabCount)
            #endif
            for entry in scan.boundTabs {
                guard let sessionID = entry.sessionID else { continue }
                nextBindings[entry.tabID] = OpenTabBinding(
                    tabID: entry.tabID,
                    sessionID: sessionID,
                    workspaceID: entry.workspaceID,
                    tabName: entry.tabName
                )
                nextBySession[sessionID, default: []].insert(entry.tabID)
                nextSessions.insert(sessionID)
                affected.insert(sessionID)
            }
        }
        for sessionID in mirror.trackedSessionIDs.subtracting(nextSessions) {
            removeWindow(windowID, fromSession: sessionID)
            mirror.pendingMetadataSessionIDs.remove(sessionID)
            mirror.loadedPublishedSessionIDs.remove(sessionID)
        }
        for sessionID in nextSessions.subtracting(mirror.trackedSessionIDs) {
            windowIDsBySessionID[sessionID, default: []].insert(windowID)
        }
        mirror.openBindingsByTabID = nextBindings
        mirror.openTabIDsBySessionID = nextBySession
        mirror.trackedSessionIDs = nextSessions
        windowsByID[windowID] = mirror
        return affected
    }

    private func reconcileSpecificOpenTabs(
        windowID: Int,
        tabIDs: Set<UUID>,
        scan: SpotlightWindowTabCaptureResult.SpecificTabsScan
    ) -> Set<UUID> {
        var mirror = windowsByID[windowID] ?? WindowMirror()
        var affected: Set<UUID> = []
        for tabID in tabIDs {
            #if DEBUG
                counters.addTabRowsVisited()
            #endif
            let previous = mirror.openBindingsByTabID[tabID]
            if let entry = scan.tabEntriesByTabID[tabID]?.entry, let sessionID = entry.sessionID {
                if let previous, previous.sessionID != sessionID {
                    removeOpenTabBindingIndex(tabID, forSession: previous.sessionID, in: &mirror)
                    affected.insert(previous.sessionID)
                }
                mirror.openBindingsByTabID[tabID] = OpenTabBinding(
                    tabID: entry.tabID,
                    sessionID: sessionID,
                    workspaceID: entry.workspaceID,
                    tabName: entry.tabName
                )
                mirror.openTabIDsBySessionID[sessionID, default: []].insert(tabID)
                affected.insert(sessionID)
            } else {
                mirror.openBindingsByTabID.removeValue(forKey: tabID)
                if let previous {
                    removeOpenTabBindingIndex(tabID, forSession: previous.sessionID, in: &mirror)
                    affected.insert(previous.sessionID)
                }
            }
        }
        for sessionID in affected {
            #if DEBUG
                counters.addBindingLookups()
            #endif
            if !(mirror.openTabIDsBySessionID[sessionID]?.isEmpty ?? true) {
                if mirror.trackedSessionIDs.insert(sessionID).inserted {
                    windowIDsBySessionID[sessionID, default: []].insert(windowID)
                }
            } else if mirror.trackedSessionIDs.remove(sessionID) != nil {
                removeWindow(windowID, fromSession: sessionID)
                mirror.pendingMetadataSessionIDs.remove(sessionID)
                mirror.loadedPublishedSessionIDs.remove(sessionID)
            }
        }
        windowsByID[windowID] = mirror
        return affected
    }

    private func removeOpenTabBindingIndex(_ tabID: UUID, forSession sessionID: UUID, in mirror: inout WindowMirror) {
        mirror.openTabIDsBySessionID[sessionID]?.remove(tabID)
        if mirror.openTabIDsBySessionID[sessionID]?.isEmpty == true {
            mirror.openTabIDsBySessionID.removeValue(forKey: sessionID)
        }
    }

    private func prefilterAgentCandidate(
        sessionID: UUID,
        candidateWindowIDs: Set<Int>
    ) -> PrefilteredCandidate? {
        var agreed: (workspaceID: UUID, tabID: UUID)?
        var snapshots: [Int: SpotlightRawWindowSnapshot] = [:]
        for windowID in candidateWindowIDs {
            guard let mirror = windowsByID[windowID],
                  let snapshot = mirror.lastWindowSnapshot,
                  !mirror.composeTabsDecodeWasLossy else { return nil }
            #if DEBUG
                counters.addBindingLookups()
            #endif
            guard let matching = mirror.openTabIDsBySessionID[sessionID],
                  matching.count == 1,
                  let bindingTabID = matching.first,
                  let binding = mirror.openBindingsByTabID[bindingTabID],
                  binding.workspaceID == snapshot.workspaceID,
                  !ComposeTabState.isDefaultName(binding.tabName) else { return nil }
            if let agreed {
                guard agreed.workspaceID == snapshot.workspaceID, agreed.tabID == binding.tabID else { return nil }
            } else {
                agreed = (snapshot.workspaceID, binding.tabID)
            }
            snapshots[windowID] = snapshot
        }
        guard let agreed, !snapshots.isEmpty else { return nil }
        return PrefilteredCandidate(
            workspaceID: agreed.workspaceID,
            tabID: agreed.tabID,
            snapshotsByWindowID: snapshots
        )
    }

    private func evaluateAgentCandidate(
        sessionID: UUID,
        agreed: PrefilteredCandidate,
        facts: SpotlightSessionCaptureFacts
    ) -> SpotlightRawAgentSnapshot? {
        guard !facts.isPermanentlyDeleted, !facts.isTerminating, !facts.hasConflictingOtherWindow else { return nil }
        var verifiedTabName: String?
        for windowID in agreed.snapshotsByWindowID.keys {
            guard let fact = facts.candidateFactsByWindowID[windowID],
                  fact.hasValidUniqueCarrier,
                  let name = fact.carrierTabName else { return nil }
            if let verifiedTabName {
                guard verifiedTabName == name else { return nil }
            } else {
                verifiedTabName = name
            }
        }
        guard let finalTabName = verifiedTabName else { return nil }

        switch facts.writer {
        case let .unique(_, _, workspaceID, tabID, permitsBoundOperationAndSave):
            guard workspaceID == agreed.workspaceID,
                  tabID == agreed.tabID,
                  permitsBoundOperationAndSave,
                  let ownerID = facts.uniqueWriterOwnerWindowID,
                  let ownerSnap = agreed.snapshotsByWindowID[ownerID],
                  let ownerFact = facts.candidateFactsByWindowID[ownerID] else { return nil }
            guard ownerFact.hasOwnerValidatedMetadata else {
                windowsByID[ownerID]?.pendingMetadataSessionIDs.insert(sessionID)
                return nil
            }
            windowsByID[ownerID]?.loadedPublishedSessionIDs.insert(sessionID)
            return SpotlightRawAgentSnapshot(
                windowID: ownerSnap.windowID,
                sceneID: ownerSnap.sceneID,
                workspaceID: agreed.workspaceID,
                tabID: agreed.tabID,
                sessionID: sessionID,
                tabName: finalTabName,
                workspaceDisplayName: ownerSnap.workspaceDisplayName,
                workspaceBaseName: ownerSnap.workspaceBaseName
            )
        case .absent:
            guard agreed.snapshotsByWindowID.count == 1,
                  let (soleID, soleSnap) = agreed.snapshotsByWindowID.first,
                  let soleFact = facts.candidateFactsByWindowID[soleID],
                  !facts.hasManagerPreparedRuntime,
                  !soleFact.hasPreparedRuntime,
                  soleFact.allowsColdIndexing else { return nil }
            return SpotlightRawAgentSnapshot(
                windowID: soleSnap.windowID,
                sceneID: soleSnap.sceneID,
                workspaceID: agreed.workspaceID,
                tabID: agreed.tabID,
                sessionID: sessionID,
                tabName: finalTabName,
                workspaceDisplayName: soleSnap.workspaceDisplayName,
                workspaceBaseName: soleSnap.workspaceBaseName
            )
        case .unavailableUnscopedBinding, .unavailableBindingTransition, .conflicting:
            return nil
        }
    }

    private func removeWindow(_ windowID: Int, fromWorkspace workspaceID: UUID) {
        guard var members = windowIDsByActiveWorkspaceID[workspaceID] else { return }
        members.remove(windowID)
        windowIDsByActiveWorkspaceID[workspaceID] = members.isEmpty ? nil : members
    }

    private func removeWindow(_ windowID: Int, fromSession sessionID: UUID) {
        guard var members = windowIDsBySessionID[sessionID] else { return }
        members.remove(windowID)
        windowIDsBySessionID[sessionID] = members.isEmpty ? nil : members
    }

    private func syncMirrorsToPendingQueue(observedWriters: [UUID: SpotlightSessionCaptureFacts.WriterState]) {
        var next = SpotlightPendingDirtyQueue.Mirror(windowIDsBySessionID: windowIDsBySessionID)
        for (windowID, mirror) in windowsByID {
            if !mirror.trackedSessionIDs.isEmpty { next.trackedByWindow[windowID] = mirror.trackedSessionIDs }
            if let snap = mirror.lastWindowSnapshot {
                next.publishedWindows.insert(windowID)
                next.workspaceByWindow[windowID] = snap.workspaceID
                next.sceneByWindow[windowID] = snap.sceneID
            }
            if !mirror.pendingMetadataSessionIDs.isEmpty { next.pendingMetaByWindow[windowID] = mirror.pendingMetadataSessionIDs }
            if !mirror.loadedPublishedSessionIDs.isEmpty { next.loadedMetaByWindow[windowID] = mirror.loadedPublishedSessionIDs }
        }
        pendingQueue.syncMirror(next, observedWriters: observedWriters)
    }
}
