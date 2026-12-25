import Combine
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// Off-main debounced atomic writer for `AgentsMap/live-state.json`.
/// Carries only structured status metadata for external observers (e.g. Atlas) — never transcript text.
actor AgentsMapLiveStateProjection {
    static let schemaVersion = 1
    static let defaultDebounceNanoseconds: UInt64 = 250_000_000
    static let maxCurrentStepBytes = 160

    static var defaultFileURL: URL {
        AppProfileLocations.current.applicationSupportRoot
            .appendingPathComponent("AgentsMap", isDirectory: true)
            .appendingPathComponent("live-state.json", isDirectory: false)
    }

    private struct ActiveState: Sendable {
        var projection: AgentsMapLiveStateProjection?
    }

    private static let activeState = OSAllocatedUnfairLock(initialState: ActiveState())

    /// O(1) hot-path notification hook invoked from session state observers.
    static func noteSessionStateChanged() {
        activeState.withLock { $0.projection }?.markDirty()
    }

    static func registerActive(_ projection: AgentsMapLiveStateProjection?) {
        activeState.withLock { $0.projection = projection }
    }

    // MARK: - Wire Schema

    struct WindowEntry: Equatable, Sendable, Encodable {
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

    struct SessionEntry: Equatable, Sendable, Encodable {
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
        }
    }

    /// Semantic projection payload compared off-main so unchanged ticks perform zero disk writes.
    struct Content: Equatable, Sendable {
        let windows: [WindowEntry]
        let sessions: [String: SessionEntry]
    }

    struct Document: Encodable, Sendable {
        let version: Int
        let appEpoch: String
        let pid: Int32
        let updatedAt: String
        let windows: [WindowEntry]
        let sessions: [String: SessionEntry]

        private enum CodingKeys: String, CodingKey {
            case version
            case appEpoch = "app_epoch"
            case pid
            case updatedAt = "updated_at"
            case windows
            case sessions
        }
    }

    // MARK: - Coalescing & Off-Main Atomic Writer State

    private struct GateState: Sendable {
        var isStarted = false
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
    private var writeCount = 0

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
        Task { await self.cancelPendingDebounce(throughGeneration: stoppedGeneration) }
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
    func flushNow() async -> Bool {
        let flushGeneration = gate.withLock { state -> UInt64? in
            guard !state.isFrozen else { return nil }
            state.generation &+= 1
            state.hasScheduledFlush = false
            state.dirtyDuringFlush = false
            return state.generation
        }
        guard let flushGeneration else { return false }
        cancelPendingDebounce(throughGeneration: flushGeneration)
        guard let content = await captureSnapshot() else { return false }
        guard gate.withLock({ !$0.isFrozen }) else { return false }
        return writeIfChanged(content)
    }

    @discardableResult
    func writeIfChanged(_ content: Content) -> Bool {
        guard gate.withLock({ !$0.isFrozen }) else { return false }
        guard content != lastWrittenContent else { return false }
        let document = Document(
            version: Self.schemaVersion,
            appEpoch: appEpochString,
            pid: pid,
            updatedAt: Self.formatISO8601UTC(now()),
            windows: content.windows,
            sessions: content.sessions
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
            lastWrittenContent = content
            writeCount += 1
            return true
        } catch {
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
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

extension WindowStatesManager {
    func observeAgentsMapLiveStateChanges(notify: @escaping @Sendable () -> Void) -> Set<AnyCancellable> {
        var cancellables: Set<AnyCancellable> = []
        objectWillChange
            .sink { _ in notify() }
            .store(in: &cancellables)
        agentRuntimeStore.writerRunStateChanges
            .sink { _ in notify() }
            .store(in: &cancellables)
        agentRuntimeStore.writerLiveStateChanges
            .sink { _ in notify() }
            .store(in: &cancellables)
        let center = NotificationCenter.default
        for name in [
            Notification.Name.windowCountDidChange,
            Notification.Name.repoPromptWindowInstanceNumberDidChange,
            Notification.Name.activeComposeTabChanged,
            Notification.Name.agentSessionBindingDidChange
        ] {
            center.publisher(for: name)
                .sink { _ in notify() }
                .store(in: &cancellables)
        }
        return cancellables
    }

    func captureAgentsMapLiveStateContent() -> AgentsMapLiveStateProjection.Content? {
        guard !isTerminating else { return nil }

        var windows: [AgentsMapLiveStateProjection.WindowEntry] = []
        var openWorkspaceIDs: Set<UUID> = []
        var sessions: [String: AgentsMapLiveStateProjection.SessionEntry] = [:]

        // 1. Open windows and their loaded sessions.
        for window in allWindows where !window.isClosing {
            guard let workspace = window.workspaceManager.activeWorkspace else { continue }
            openWorkspaceIDs.insert(workspace.id)

            let tabNamesByID = Dictionary(
                workspace.composeTabs.map { ($0.id, $0.name) },
                uniquingKeysWith: { first, _ in first }
            )
            let activeTabID = window.promptManager.activeComposeTabID
            let activeSessionID: UUID? = activeTabID.flatMap { tabID in
                window.agentModeViewModel.sessions[tabID]?.activeAgentSessionID
                    ?? window.workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id)
            }
            windows.append(.init(
                workspaceID: workspace.id.uuidString,
                workspaceName: workspace.name,
                primaryRepoPath: workspace.repoPaths.first.map { ($0 as NSString).expandingTildeInPath },
                isSystemWorkspace: workspace.isSystemWorkspace,
                isWindowless: false,
                activeTabID: activeTabID?.uuidString,
                activeSessionID: activeSessionID?.uuidString
            ))

            let vm = window.agentModeViewModel
            for session in vm.sessions.values {
                guard let sessionID = session.activeAgentSessionID else { continue }
                let key = sessionID.uuidString
                if sessions[key] != nil,
                   case let .unique(writer) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
                   writer.session !== session
                {
                    continue
                }
                let name = tabNamesByID[session.tabID]
                    ?? vm.ownerValidatedSessionIndex[sessionID]?.name
                    ?? "Untitled"
                sessions[key] = Self.makeAgentsMapLiveStateSessionEntry(
                    session: session,
                    workspaceID: workspace.id,
                    name: name
                )
            }
        }

        // 2. Windowless-loaded workspaces and retained execution hosts.
        var windowlessWorkspaceIDs: Set<UUID> = []
        for host in agentRuntimeStore.retainedExecutionHosts {
            guard host.route.identity.kind == .independent, !host.route.isClosing, !host.scope.isRetiring,
                  let activation = host.workspaceActivation, activation.isCurrent,
                  activation.owns(scope: host.scope, route: host.route),
                  let workspaceID = activation.key.owner.workspaceID
            else { continue }

            let boundSessions = host.scope.sessions.values.filter { $0.activeAgentSessionID != nil }
            let metadata = activation.workspaceLease?.snapshot.document.metadata
            if !openWorkspaceIDs.contains(workspaceID),
               !boundSessions.isEmpty,
               metadata?.isEphemeral != true,
               windowlessWorkspaceIDs.insert(workspaceID).inserted
            {
                let rawPrimaryRoot = activation.oversightPrimaryRoot
                    ?? metadata?.canonicalLoadableRepoPaths.first
                windows.append(.init(
                    workspaceID: workspaceID.uuidString,
                    workspaceName: activation.oversightWorkspaceName ?? metadata?.name ?? "Untitled Project",
                    primaryRepoPath: rawPrimaryRoot.map { ($0 as NSString).expandingTildeInPath },
                    isSystemWorkspace: metadata?.isSystemWorkspace ?? false,
                    isWindowless: true,
                    activeTabID: nil,
                    activeSessionID: nil
                ))
            }

            for session in boundSessions {
                guard let sessionID = session.activeAgentSessionID else { continue }
                let key = sessionID.uuidString
                if sessions[key] != nil,
                   case let .unique(writer) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
                   writer.session !== session
                {
                    continue
                }
                let name = activation.oversightTitle(tabID: session.tabID, sessionID: sessionID)
                    ?? activation.savedTitle
                    ?? "Agent Session"
                sessions[key] = Self.makeAgentsMapLiveStateSessionEntry(
                    session: session,
                    workspaceID: workspaceID,
                    name: name
                )
            }
        }

        return .init(windows: windows, sessions: sessions)
    }

    static func makeAgentsMapLiveStateSessionEntry(
        session: AgentTabSession,
        workspaceID: UUID,
        name: String
    ) -> AgentsMapLiveStateProjection.SessionEntry {
        let pendingKind: String? = if let kind = AgentModeViewModel.pendingInteractionKind(for: session) {
            kind.rawValue
        } else if session.pendingCodexHookReview != nil {
            DomainAgentSessionLinkPendingInteractionKind.review.rawValue
        } else {
            nil
        }
        let hasPendingInteraction = pendingKind != nil
            || session.waitingPrompt != nil
            || session.runState == .waitingForApproval
            || session.runState == .waitingForQuestion
            || session.runState == .waitingForUser

        let pendingInteractionID = AgentsMapDirectSendRouting.pendingInteractionID(for: session)?.uuidString
        let activeTurnID: String? = session.runState.isActive
            ? AgentsMapDirectSendRouting.currentTurnRequestID(for: session)?.uuidString
            : nil
        let currentStep: String? = session.runState.isActive
            ? AgentsMapLiveStateProjection.sanitizeCurrentStep(session.runningStatusText)
            : nil

        let contextUsed = session.contextUsageSnapshot?.used
        let contextLimit = session.contextUsageSnapshot?.window ?? session.identityValidContextWindowCapacity
        let lastTurnID = session.transcript.turns.last?.id.uuidString
        let lastReplyAt = agentsMapLastReplyTimestamp(for: session)
            .map(AgentsMapLiveStateProjection.formatISO8601UTC)

        return .init(
            workspaceID: workspaceID.uuidString,
            tabID: session.tabID.uuidString,
            name: name,
            runState: session.runState.rawValue,
            hasPendingInteraction: hasPendingInteraction,
            pendingKind: pendingKind,
            pendingInteractionID: pendingInteractionID,
            activeTurnID: activeTurnID,
            currentStep: currentStep,
            contextUsed: contextUsed,
            contextLimit: contextLimit,
            lastTurnID: lastTurnID,
            lastReplyAt: lastReplyAt,
            agentKind: session.selectedAgent.rawValue,
            agentModel: session.selectedModelRaw,
            agentReasoningEffort: session.persistedReasoningEffortRaw
        )
    }

    private static func agentsMapLastReplyTimestamp(for session: AgentTabSession) -> Date? {
        var latest: Date?
        if let lastTurn = session.transcript.turns.last,
           lastTurn.conclusionActivityID != nil || lastTurn.completedAt != nil || !lastTurn.responseSpans.isEmpty
        {
            latest = lastTurn.completedAt
                ?? lastTurn.responseSpans.last?.completedAt
                ?? lastTurn.responseSpans.last?.lastActivityAt
                ?? lastTurn.lastActivityAt
        }
        // Check only a small bounded tail of working items; never read message text.
        if let tailAssistantDate = session.items.reversed().prefix(32).first(where: { $0.kind == .assistant })?.timestamp {
            if let existing = latest {
                latest = max(existing, tailAssistantDate)
            } else {
                latest = tailAssistantDate
            }
        }
        return latest
    }
}
