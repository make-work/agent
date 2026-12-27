import Combine
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// Off-main debounced atomic writer for `AgentsMap/live-state.json`.
/// Carries only structured status metadata for external observers (e.g. Atlas) — never transcript text.
actor AgentsMapLiveStateProjection {
    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "AgentsMapLiveState")
    static let schemaVersion = 1
    static let defaultDebounceNanoseconds: UInt64 = 250_000_000
    static let maxCurrentStepBytes = 160

    static var defaultFileURL: URL {
        AppProfileLocations.current.applicationSupportRoot
            .appendingPathComponent("AgentsMap", isDirectory: true)
            .appendingPathComponent("live-state.json", isDirectory: false)
    }

    private struct ActiveState {
        var projection: AgentsMapLiveStateProjection?
    }

    private static let activeState = OSAllocatedUnfairLock(initialState: ActiveState())

    /// O(1) hot-path notification hook invoked from session state observers.
    static func noteSessionStateChanged() {
        activeState.withLock { $0.projection }?.markDirty()
    }

    static func flushConnectionChange() async {
        guard let active = activeState.withLock({ $0.projection }) else { return }
        if await !active.flushNow(onlyIfStarted: true) { active.markDirty() }
    }

    static func registerActive(_ projection: AgentsMapLiveStateProjection?) {
        activeState.withLock { $0.projection = projection }
    }

    // MARK: - Wire Schema

    struct WindowEntry: Equatable, Encodable {
        let workspaceID: String
        let workspaceName: String
        let primaryRepoPath: String?
        let isSystemWorkspace: Bool
        let isWindowless: Bool
        let activeTabID: String?
        let activeSessionID: String?

        private enum CodingKeys: String, CodingKey {
            case workspaceID = "workspace_id"
            case workspaceName = "workspace_name"
            case primaryRepoPath = "primary_repo_path"
            case isSystemWorkspace = "is_system_workspace"
            case isWindowless = "is_windowless"
            case activeTabID = "active_tab_id"
            case activeSessionID = "active_session_id"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(workspaceID, forKey: .workspaceID)
            try container.encode(workspaceName, forKey: .workspaceName)
            try container.encode(primaryRepoPath, forKey: .primaryRepoPath)
            try container.encode(isSystemWorkspace, forKey: .isSystemWorkspace)
            try container.encode(isWindowless, forKey: .isWindowless)
            try container.encode(activeTabID, forKey: .activeTabID)
            try container.encode(activeSessionID, forKey: .activeSessionID)
        }
    }

    struct SessionEntry: Equatable, Encodable {
        let workspaceID: String
        let tabID: String
        let name: String
        let runState: String
        let hasPendingInteraction: Bool
        let pendingKind: String?
        let pendingInteractionID: String?
        let activeTurnID: String?
        let currentStep: String?
        let contextUsed: Int?
        let contextLimit: Int?
        let lastTurnID: String?
        let lastReplyAt: String?
        let agentKind: String
        let agentModel: String
        let agentReasoningEffort: String?
        var settled: Bool?
        var lastOutcome: String?
        var settledAt: String?
        /// Distinguish two turns ending inside one debounce interval. Never serialized.
        var terminalID: UUID?

        private enum CodingKeys: String, CodingKey {
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
            case name
            case runState = "run_state"
            case hasPendingInteraction = "has_pending_interaction"
            case pendingKind = "pending_kind"
            case pendingInteractionID = "pending_interaction_id"
            case activeTurnID = "active_turn_id"
            case currentStep = "current_step"
            case contextUsed = "context_used"
            case contextLimit = "context_limit"
            case lastTurnID = "last_turn_id"
            case lastReplyAt = "last_reply_at"
            case agentKind = "agent_kind"
            case agentModel = "agent_model"
            case agentReasoningEffort = "agent_reasoning_effort"
            case settled
            case lastOutcome = "last_outcome"
            case settledAt = "settled_at"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(workspaceID, forKey: .workspaceID)
            try container.encode(tabID, forKey: .tabID)
            try container.encode(name, forKey: .name)
            try container.encode(runState, forKey: .runState)
            try container.encode(hasPendingInteraction, forKey: .hasPendingInteraction)
            try container.encode(pendingKind, forKey: .pendingKind)
            try container.encode(pendingInteractionID, forKey: .pendingInteractionID)
            try container.encode(activeTurnID, forKey: .activeTurnID)
            try container.encode(currentStep, forKey: .currentStep)
            try container.encode(contextUsed, forKey: .contextUsed)
            try container.encode(contextLimit, forKey: .contextLimit)
            try container.encode(lastTurnID, forKey: .lastTurnID)
            try container.encode(lastReplyAt, forKey: .lastReplyAt)
            try container.encode(agentKind, forKey: .agentKind)
            try container.encode(agentModel, forKey: .agentModel)
            try container.encode(agentReasoningEffort, forKey: .agentReasoningEffort)
            try container.encodeIfPresent(settled, forKey: .settled)
            try container.encodeIfPresent(lastOutcome, forKey: .lastOutcome)
            try container.encodeIfPresent(settledAt, forKey: .settledAt)
        }
    }

    /// Semantic projection payload compared off-main so unchanged ticks perform zero disk writes.
    struct Content: Equatable {
        var connectionTokenID: String?
        let windows: [WindowEntry]
        let sessions: [String: SessionEntry]
    }

    struct Document: Encodable {
        let connectionTokenID: String?
        let version: Int
        let appEpoch: String
        let pid: Int32
        let updatedAt: String
        let windows: [WindowEntry]
        let sessions: [String: SessionEntry]

        private enum CodingKeys: String, CodingKey {
            case version
            case connectionTokenID = "connection_token_id"
            case appEpoch = "app_epoch"
            case pid
            case updatedAt = "updated_at"
            case windows
            case sessions
        }

        func encode(to encoder: Encoder) throws {
            var box = encoder.container(keyedBy: CodingKeys.self)
            try box.encode(connectionTokenID, forKey: .connectionTokenID)
            try box.encode(version, forKey: .version)
            try box.encode(appEpoch, forKey: .appEpoch)
            try box.encode(pid, forKey: .pid)
            try box.encode(updatedAt, forKey: .updatedAt)
            try box.encode(windows, forKey: .windows)
            try box.encode(sessions, forKey: .sessions)
        }
    }

    // MARK: - Coalescing & Off-Main Atomic Writer State

    private struct GateState {
        var isStarted = false
        var needsInitialWrite = false
        var isFrozen = false
        var hasScheduledFlush = false
        var dirtyDuringFlush = false
        var generation: UInt64 = 0
    }

    nonisolated let appEpoch: UUID
    let fileURL: URL
    private let appEpochString: String
    private let pid: Int32
    private let debounceNanoseconds: UInt64
    private let profileLocations: AppProfileLocations
    private let now: @Sendable () -> Date
    private let captureSnapshot: @Sendable () async -> Content?
    private let registerAsActive: Bool
    private let gate = OSAllocatedUnfairLock(initialState: GateState())
    private var debounceTask: Task<Void, Never>?
    private var debounceGeneration: UInt64 = 0
    private var lastWrittenContent: Content?
    private var settledSince: [String: String] = [:]
    private var writeCount = 0
    private struct WriteFailure: Hashable {
        let domain: String
        let code: Int
    }

    private var reportedFailures: Set<WriteFailure> = []
    #if DEBUG
        private(set) var writeFailureLogCount = 0
    #endif

    init(
        fileURL: URL = AgentsMapLiveStateProjection.defaultFileURL,
        appEpoch: UUID = AppDomainRuntimeComposition.appEpoch,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        debounceNanoseconds: UInt64 = AgentsMapLiveStateProjection.defaultDebounceNanoseconds,
        profileLocations: AppProfileLocations = .current,
        now: @escaping @Sendable () -> Date = { Date() },
        registerAsActive: Bool = true,
        captureSnapshot: @escaping @Sendable () async -> Content?
    ) {
        self.fileURL = fileURL
        self.appEpoch = appEpoch
        appEpochString = appEpoch.uuidString
        self.pid = pid
        self.debounceNanoseconds = debounceNanoseconds
        self.profileLocations = profileLocations
        self.now = now
        self.registerAsActive = registerAsActive
        self.captureSnapshot = captureSnapshot
    }

    nonisolated func start() {
        let shouldStart = gate.withLock { state -> Bool in
            guard !state.isStarted, !state.isFrozen else { return false }
            state.isStarted = true
            state.needsInitialWrite = true
            state.hasScheduledFlush = false
            state.dirtyDuringFlush = false
            state.generation &+= 1
            return true
        }
        guard shouldStart else { return }
        if registerAsActive {
            Self.registerActive(self)
        }
        markDirty()
    }

    nonisolated func stop() {
        let stoppedGeneration = gate.withLock { state -> UInt64? in
            guard state.isStarted else { return nil }
            state.isStarted = false
            state.hasScheduledFlush = false
            state.dirtyDuringFlush = false
            state.generation &+= 1
            return state.generation
        }
        if registerAsActive {
            Self.activeState.withLock { active in
                if active.projection === self { active.projection = nil }
            }
        }
        guard let stoppedGeneration else { return }
        Task { await self.finishStop(throughGeneration: stoppedGeneration) }
    }

    nonisolated func freezeForTermination() {
        let frozenGeneration = gate.withLock { state -> UInt64 in
            state.isFrozen = true
            state.isStarted = false
            state.hasScheduledFlush = false
            state.dirtyDuringFlush = false
            state.generation &+= 1
            return state.generation
        }
        if registerAsActive {
            Self.activeState.withLock { active in
                if active.projection === self { active.projection = nil }
            }
        }
        Task { await self.cancelPendingDebounce(throughGeneration: frozenGeneration) }
    }

    /// O(1) hot-path coalescer: performs zero allocations when a flush is already scheduled or stopped.
    nonisolated func markDirty() {
        let scheduledGeneration = gate.withLock { state -> UInt64? in
            guard state.isStarted, !state.isFrozen else { return nil }
            if state.hasScheduledFlush {
                state.dirtyDuringFlush = true
                return nil
            }
            state.hasScheduledFlush = true
            state.dirtyDuringFlush = false
            return state.generation
        }
        guard let scheduledGeneration else { return }
        Task { await self.scheduleDebouncedFlush(generation: scheduledGeneration) }
    }

    private func cancelPendingDebounce(throughGeneration generation: UInt64) {
        guard debounceGeneration <= generation else { return }
        debounceTask?.cancel()
        debounceTask = nil
    }

    /// Runs after any write still under way. A restarted writer owns the file again, so a late call leaves it alone.
    func finishStop(throughGeneration generation: UInt64) {
        cancelPendingDebounce(throughGeneration: generation)
        guard gate.withLock({ !$0.isStarted }) else { return }
        do {
            try profileLocations.validateMetadataFile(fileURL)
            // Removes a file only, never a directory. Often nothing was written yet.
            guard unlink(fileURL.path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            Self.logger.error("Live state was not removed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func scheduleDebouncedFlush(generation: UInt64) {
        let isCurrent = gate.withLock { state in
            state.isStarted && !state.isFrozen && state.generation == generation
        }
        guard isCurrent else { return }
        debounceTask?.cancel()
        debounceGeneration = generation
        let delay = debounceNanoseconds
        debounceTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            await runDebouncedFlush(generation: generation)
        }
    }

    private func runDebouncedFlush(generation: UInt64) async {
        if debounceGeneration == generation {
            debounceTask = nil
        }
        let canCapture = gate.withLock { state -> Bool in
            guard state.isStarted, !state.isFrozen, state.generation == generation else {
                return false
            }
            state.dirtyDuringFlush = false
            return true
        }
        guard canCapture else { return }

        if let content = await captureSnapshot() {
            let stillCurrent = gate.withLock { state in
                state.isStarted && !state.isFrozen && state.generation == generation
            }
            if stillCurrent {
                _ = writeIfChanged(content)
            }
        }

        let shouldReschedule = gate.withLock { state -> Bool in
            guard state.isStarted, !state.isFrozen, state.generation == generation else {
                return false
            }
            if state.dirtyDuringFlush {
                state.dirtyDuringFlush = false
                return true
            }
            state.hasScheduledFlush = false
            return false
        }
        if shouldReschedule {
            scheduleDebouncedFlush(generation: generation)
        }
    }

    /// Captures and writes immediately off-main if content changed. Returns true iff disk was written.
    @discardableResult
    func flushNow(onlyIfStarted: Bool = false) async -> Bool {
        let flushGeneration = gate.withLock { state -> UInt64? in
            guard !state.isFrozen, !onlyIfStarted || state.isStarted else { return nil }
            state.generation &+= 1
            state.hasScheduledFlush = false
            state.dirtyDuringFlush = false
            return state.generation
        }
        guard let flushGeneration else { return false }
        cancelPendingDebounce(throughGeneration: flushGeneration)
        guard let content = await captureSnapshot() else { return false }
        guard gate.withLock({ !$0.isFrozen && $0.generation == flushGeneration }) else { return false }
        return writeIfChanged(content)
    }

    @discardableResult
    func writeIfChanged(_ content: Content) -> Bool {
        // Recreate the file after a restart without forgetting when quiet chats settled.
        let state = gate.withLock { $0 }
        guard !state.isFrozen, state.needsInitialWrite || content != lastWrittenContent else { return false }
        // Timestamp the observed transition, including a helper finishing after the parent turn.
        let updatedAt = Self.formatISO8601UTC(now())
        var timestamps: [String: String] = [:]
        var rows = content.sessions
        for (key, row) in content.sessions where row.settled == true {
            let prior = lastWrittenContent?.sessions[key]
            let unchanged = prior?.settled == true && prior?.terminalID == row.terminalID
            let existing = unchanged ? settledSince[key] : nil
            guard row.terminalID != nil || prior?.settled == false || existing != nil else { continue }
            let stamp = existing ?? updatedAt
            timestamps[key] = stamp
            rows[key]?.settledAt = stamp
        }
        let document = Document(
            connectionTokenID: content.connectionTokenID,
            version: Self.schemaVersion,
            appEpoch: appEpochString,
            pid: pid,
            updatedAt: updatedAt,
            windows: content.windows,
            sessions: rows
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try profileLocations.validateMetadataFile(fileURL)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(document)
            try data.write(to: fileURL, options: .atomic)
            gate.withLock { current in
                if current.generation == state.generation { current.needsInitialWrite = false }
            }
            lastWrittenContent = content
            settledSince = timestamps
            writeCount += 1
            reportedFailures.removeAll()
            return true
        } catch {
            let failure = error as NSError
            if reportedFailures.insert(.init(domain: failure.domain, code: failure.code)).inserted {
                // Never log the payload, user info or paths from the error description.
                Self.logger.error("Live state write failed (\(failure.domain, privacy: .public) \(failure.code, privacy: .public))")
                #if DEBUG
                    writeFailureLogCount += 1
                #endif
            }
            return false
        }
    }

    func recordedWriteCount() -> Int {
        writeCount
    }

    // MARK: - Formatting & Sanitization

    /// Collapses control characters/newlines to a single line and bounds length. Never reads transcript body text.
    static func sanitizeCurrentStep(_ raw: String?) -> String? {
        DomainAgentSessionLinkTextBudget.normalized(raw, maxBytes: maxCurrentStepBytes)
    }

    static func formatISO8601UTC(_ date: Date) -> String {
        AgentMCPToolHelpers.timestamp(date)
    }
}

extension WindowStatesManager {
    private nonisolated static func subscribeNotificationCenter(
        _ name: Notification.Name,
        notify: @escaping @Sendable () -> Void
    ) -> AnyCancellable {
        NotificationCenter.default.publisher(for: name)
            .sink { _ in notify() }
    }

    func observeAgentsMapLiveStateChanges(notify: @escaping @Sendable () -> Void) -> Set<AnyCancellable> {
        var cancellables: Set<AnyCancellable> = []
        let cache = AgentsMapWindowCache(notify: notify)
        agentsMapWindowCache = cache
        observeAgentsMapWindows(cache).store(in: &cancellables)
        let directoryChanges = agentRuntimeStore.directory.observeChanges()
        let directoryTask = Task {
            for await _ in directoryChanges {
                notify()
            }
        }
        AnyCancellable { directoryTask.cancel() }
            .store(in: &cancellables)
        agentRuntimeStore.addWriterLiveStateObserver(notify)
            .store(in: &cancellables)
        for name in [
            AgentsMapConnection.didChange,
            Notification.Name.windowCountDidChange,
            Notification.Name.repoPromptWindowInstanceNumberDidChange,
            Notification.Name.activeComposeTabChanged,
            Notification.Name.agentSessionBindingDidChange
        ] {
            Self.subscribeNotificationCenter(name, notify: notify)
                .store(in: &cancellables)
        }
        return cancellables
    }

    func captureAgentsMapLiveStateContent(observedOnly: Bool = false) async -> AgentsMapLiveStateProjection.Content? {
        guard !isTerminating, !observedOnly || agentsMapWindowCache != nil else { return nil }
        let windows = agentsMapWindowSnapshot()
        return await AgentsMapDirectSendRouting.captureLiveStateContent(openWindows: windows, runtimeStore: agentRuntimeStore)
    }
}

/// The membership subscription owns this cache and its per-window observations only while enabled.
final class AgentsMapWindowCache {
    fileprivate let notify: @Sendable () -> Void
    fileprivate var observations: [ObjectIdentifier: Set<AnyCancellable>] = [:]
    fileprivate var positions: [ObjectIdentifier: Int] = [:]
    fileprivate var dirty: [ObjectIdentifier: WindowState] = [:]
    fileprivate var slots: [AgentsMapDirectSendRouting.OpenWindowLiveStateDescriptor?] = []
    #if DEBUG
        fileprivate(set) var refreshCount = 0
    #endif

    init(notify: @escaping @Sendable () -> Void) {
        self.notify = notify
    }
}

extension WindowStatesManager {
    func replaceAgentsMapWindows(_ windows: [WindowState], in cache: AgentsMapWindowCache) {
        let previous = cache.positions
        let oldSlots = cache.slots
        cache.slots.removeAll()
        cache.positions.removeAll(keepingCapacity: true)
        for window in windows {
            let key = ObjectIdentifier(window)
            cache.positions[key] = cache.slots.count
            cache.slots.append(previous[key].flatMap { oldSlots[$0] })
            guard cache.observations[key] == nil else { continue }
            cache.dirty[key] = window
            let changed = { [weak self, weak window] in
                if let window { self?.invalidateAgentsMapWindow(window) }
            }
            cache.observations[key] = [
                window.workspaceManager.$workspaces.dropFirst().sink { _ in changed() },
                window.workspaceManager.$activeWorkspaceID.dropFirst().sink { _ in changed() },
                window.promptManager.$activeComposeTabID.dropFirst().sink { _ in changed() },
                window.agentModeViewModel.workspaceHostBinding.sessionDescriptorChanged.sink { changed() }
            ]
        }
        cache.observations = cache.observations.filter { cache.positions[$0.key] != nil }
        cache.dirty = cache.dirty.filter { cache.positions[$0.key] != nil }
        cache.notify()
    }

    func invalidateAgentsMapWindow(_ window: WindowState) {
        let key = ObjectIdentifier(window)
        guard let cache = agentsMapWindowCache, cache.positions[key] != nil, cache.dirty[key] == nil else { return }
        cache.dirty[key] = window
        cache.notify()
    }

    func agentsMapWindowSnapshot() -> [AgentsMapDirectSendRouting.OpenWindowLiveStateDescriptor?] {
        guard let cache = agentsMapWindowCache else { return allWindows.map { agentsMapDescriptor($0) } }
        for (key, window) in cache.dirty {
            guard let offset = cache.positions[key] else { continue }
            cache.slots[offset] = agentsMapDescriptor(window)
            #if DEBUG
                cache.refreshCount += 1
            #endif
        }
        cache.dirty.removeAll(keepingCapacity: true)
        return cache.slots
    }

    private func agentsMapDescriptor(_ window: WindowState) -> AgentsMapDirectSendRouting.OpenWindowLiveStateDescriptor? {
        guard !window.isClosing, let workspace = window.workspaceManager.activeWorkspace else { return nil }
        // Capture copy-on-write snapshots. Only the session actor knows which rows will be emitted.
        let workspaceIndex = window.workspaceManager.workspaceIndexMap[workspace.id]
        let positions = window.workspaceManager.sessionCarrierPositionsByTabID
        let tabs = workspace.composeTabs
        let activeTabID = window.promptManager.activeComposeTabID
        let fallbackActiveSessionID = activeTabID.flatMap { tabID in
            window.workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
        }
        let vm = window.agentModeViewModel
        let index = vm.ownerValidatedSessionIndex
        return .init(
            scope: vm.runtimeSessionStore,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            primaryRepoPath: workspace.repoPaths.first.map { ($0 as NSString).expandingTildeInPath },
            isSystemWorkspace: workspace.isSystemWorkspace,
            activeTabID: activeTabID,
            fallbackActiveSessionID: fallbackActiveSessionID,
            tabName: { tabID in
                // Preserve first-in-array order for duplicate IDs and exclude stashes.
                guard let offset = positions[tabID]?.lazy
                    .filter({ !$0.isStashed && $0.workspace == workspaceIndex })
                    .map(\.tab).min(), tabs.indices.contains(offset), tabs[offset].id == tabID else { return nil }
                return tabs[offset].name
            },
            savedName: { index[$0]?.name }
        )
    }
}
