import os
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptPersistence
import RepoPromptSettingsCore
import RepoPromptShared

//
//  WindowStateManager.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2025-03-24.
//

import Combine
import Foundation
import KeyboardShortcuts
import RepoPromptDomainRuntime
import SwiftUI

/// Guards `windowSessions.json` writes while the startup restore session is still
/// loading from disk or being applied to windows.
///
/// After a crash, the last persisted snapshot is the only surviving record of the
/// user's session. Early-launch persistence requests (window registration, focus
/// changes, initial workspace activation) would otherwise capture the transient
/// default/system-workspace state and overwrite that snapshot before restore runs,
/// permanently losing the session — and with it the workspace whose agent/oracle
/// settings the user expects to come back. Requests that arrive during restore are
/// deferred and flushed once restore is idle.
struct WindowSessionRestorePersistenceGate {
    private(set) var isRestoreSessionLoadPending = false
    private(set) var pendingRestoreEntryCount = 0
    private(set) var restoringWindowIDs: Set<Int> = []
    private(set) var deferredPersistReason: String?

    var isRestoreInProgress: Bool {
        isRestoreSessionLoadPending || pendingRestoreEntryCount > 0 || !restoringWindowIDs.isEmpty
    }

    /// A failed catalog can release persistence before its accepted restore entry executes.
    /// Absence requires both the persistence gate and every accepted restore execution to finish.
    func oversightTopologyState(hasPendingWindowExecution: Bool, abandonedEntryCount: Int) -> AgentSessionOversightRestoreTopologyState {
        guard !isRestoreInProgress, !hasPendingWindowExecution else { return .pending }
        guard abandonedEntryCount == 0 else { return .incompleteLeftoversAbandoned(count: abandonedEntryCount) }
        return .completeAllEntriesConsumed
    }

    mutating func beginRestoreSessionLoad() {
        isRestoreSessionLoadPending = true
    }

    /// Marks the snapshot load complete while counting every loaded restore entry as
    /// in-progress — including entries whose windows have not registered yet. Those
    /// leftover entries keep the gate held so a persist from an already-restored
    /// window cannot write a partial (e.g. one-window) snapshot over the
    /// crash-surviving multi-window session.
    mutating func finishRestoreSessionLoad(pendingEntryCount: Int) {
        isRestoreSessionLoadPending = false
        pendingRestoreEntryCount = max(0, pendingEntryCount)
    }

    /// Marks one pending restore entry as handed to a window. Pair with
    /// `beginRestoringWindow(_:)` so the entry stays accounted for while it applies.
    mutating func consumePendingRestoreEntry() {
        pendingRestoreEntryCount = max(0, pendingRestoreEntryCount - 1)
    }

    /// Gives up waiting for windows that never registered to claim their leftover
    /// entries, reopening persistence so it is not disabled for the rest of the run.
    mutating func abandonPendingRestoreEntries() {
        pendingRestoreEntryCount = 0
    }

    mutating func beginRestoringWindow(_ windowID: Int) {
        restoringWindowIDs.insert(windowID)
    }

    mutating func finishRestoringWindow(_ windowID: Int) {
        restoringWindowIDs.remove(windowID)
    }

    /// Returns true when a persist may proceed immediately. Otherwise the request
    /// is recorded (latest reason wins) so it can be flushed after restore.
    mutating func shouldPersistNow(reason: String) -> Bool {
        guard isRestoreInProgress else { return true }
        deferredPersistReason = reason
        return false
    }

    /// Returns the deferred persist reason exactly once, and only when restore is idle.
    mutating func takeFlushableDeferredReason() -> String? {
        guard !isRestoreInProgress, let reason = deferredPersistReason else { return nil }
        deferredPersistReason = nil
        return reason
    }
}

enum WindowSessionStore {
    static func sessionFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
        return base.appendingPathComponent("windowSessions.json")
    }
}

/// Manages all the open WindowState objects, letting you easily
/// find the "latest" one or broadcast to all windows if needed.
@MainActor
class WindowStatesManager: ObservableObject {
    private final class WeakWindowState {
        weak var value: WindowState?

        init(_ value: WindowState) {
            self.value = value
        }
    }

    /// 🚀 Single, shared instance for the entire app
    static let shared: WindowStatesManager = {
        let manager = WindowStatesManager(launchMigration: RepoPromptApplication.takeWindowSessionLaunchMigration())
        WorkspaceWindowRegistryAccess.currentProvider = { manager }
        SettingsProviderRuntimeAccess.currentProvider = { manager }
        return manager
    }()

    /// One gateway per application window catalog. Lazy ownership keeps Remote
    /// credentials and availability services out of ordinary window/test setup.
    lazy var remoteGatewayController = RemoteGatewayController()

    let claudeAccountProbe = ClaudeAccountProbe()

    /// One key cache for every window. Weak, so keys leave memory with the last window.
    private weak var sharedKeyManager: KeyManager?
    var keyManager: KeyManager {
        if let sharedKeyManager { return sharedKeyManager }
        let created = KeyManager()
        sharedKeyManager = created
        return created
    }

    /// Serializes workspace activation and deletion claims across every app window.
    let workspaceActivityCoordinator = WorkspaceActivityCoordinator()

    /// Flag indicating the app is terminating. When true, observation-triggering
    /// operations should be skipped to prevent EXC_BAD_ACCESS crashes during shutdown.
    /// This is checked by views and view models before triggering updates.
    private(set) var isTerminating = false {
        didSet { publishRoutingInventory() }
    }

    nonisolated var isTerminatingSnapshot: Bool {
        routingInventory.snapshot.isTerminating
    }

    /// Prevent accidental secondary instances
    let agentRuntimeStore: AgentSessionRuntimeStore
    let linkCensuses = NSMapTable<NSUUID, AgentSessionLinkCensusStore>.strongToWeakObjects()
    weak var spotlightObserver: (any WindowStatesSpotlightObserving)?

    private init(
        windowSessionFileURL: URL = WindowSessionStore.sessionFileURL(),
        windowSessionReadBytes: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) },
        agentRuntimeStore: AgentSessionRuntimeStore? = nil,
        touchesProcessWideState: Bool = true,
        startupRestorePolicyOverride: WindowStartupRestorePolicy? = nil,
        launchMigration: WindowSessionLaunchMigration = .normal,
        restoreConfiguration: WindowRestoreCoordinator.Configuration = WindowRestoreCoordinator.Configuration(),
        openMainWindow: ((MainWindowOpenIntent) throws -> Void)? = nil,
        discardPendingIntent: ((MainWindowOpenIntent) -> Void)? = nil,
        isOpenerAvailable: (() -> Bool)? = nil,
        openMainWindowTimeout: Duration = AppWindowOpener.pendingIntentLifetime
    ) {
        self.agentRuntimeStore = agentRuntimeStore ?? .shared
        self.touchesProcessWideState = touchesProcessWideState
        routingInventory = touchesProcessWideState ? .shared : MCPRoutingInventory()
        customOpenMainWindow = openMainWindow
        customDiscardPendingIntent = discardPendingIntent
        customIsOpenerAvailable = isOpenerAvailable
        self.openMainWindowTimeout = openMainWindowTimeout
        windowSessionWriter = WindowSessionDiskWriter(fileURL: windowSessionFileURL, readBytes: windowSessionReadBytes)
        restoreCoordinator = WindowRestoreCoordinator(configuration: restoreConfiguration)
        self.launchMigration = launchMigration
        // Until the load starts, nothing else keeps a save from replacing the saved windows.
        if launchMigration.isProtectedChooser { suppressSessionWritesForRun = true }

        let initialPolicy = (launchMigration.isProtectedChooser ? .workspaceChooser : startupRestorePolicyOverride)
            ?? Self.loadStoredStartupRestorePolicy()
        isSyncingRestorePreference = true
        startupRestorePolicy = initialPolicy
        autoRestoreWorkspacesEnabled = initialPolicy.restoresSavedWindows
        isSyncingRestorePreference = false

        configureRestoreCoordinator()
        restoreCoordinator.onDispatchStateChange = { [weak self] in self?.publishRoutingInventory() }
        publishRoutingInventory()

        if touchesProcessWideState {
            GlobalSettingsStore.shared.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self, !self.isTerminating else { return }
                    updateKeyboardShortcutsState()
                }
                .store(in: &focusCancellables)
            for name in [
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification,
                UserDefaults.didChangeNotification
            ] {
                NotificationCenter.default.publisher(for: name)
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.updateKeyboardShortcutsState() }
                    .store(in: &focusCancellables)
            }
            for name in WindowPresentationVisibility.windowNotifications + WindowPresentationVisibility.applicationNotifications + [
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification
            ] {
                NotificationCenter.default.publisher(for: name)
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.scheduleMCPApprovalHostUpdate() }
                    .store(in: &focusCancellables)
            }
            updateKeyboardShortcutsState()
        }
    }

    // ──────────────────────────────────────────────────────────────
    // Existing stored properties follow (unchanged)
    // ──────────────────────────────────────────────────────────────

    /// Native scenes retain their registration order even when activated out of order.
    private(set) var sceneHosts: [MainWindowSceneHost] = [] {
        didSet { publishRoutingInventory() }
    }

    var attachedSceneCount: Int {
        sceneHosts.count { !$0.isClosing && $0.placementOwner.nsWindow != nil }
    }

    #if DEBUG
        var allWindows: [WindowState] {
            get { materializedWindows }
            set {
                sceneHosts = newValue.map { MainWindowSceneHost(state: $0) }
                materializedWindows = newValue
            }
        }
    #else
        var allWindows: [WindowState] {
            materializedWindows
        }
    #endif

    private final class WeakWindowBox: @unchecked Sendable {
        weak var window: WindowState?
        init(_ window: WindowState) {
            self.window = window
        }
    }

    private nonisolated static let sharedLiveWindowsLock = OSAllocatedUnfairLock<[WeakWindowBox]>(initialState: [])

    nonisolated static func liveWindowsSnapshot() -> [WindowState] {
        sharedLiveWindowsLock.withLock { $0.compactMap(\.window) }
    }

    weak var agentsMapWindowCache: AgentsMapWindowCache?

    func observeAgentsMapWindows(_ cache: AgentsMapWindowCache) -> AnyCancellable {
        $materializedWindows.sink { [weak self] in self?.replaceAgentsMapWindows($0, in: cache) }
    }

    @Published private var materializedWindows: [WindowState] = [] {
        didSet {
            if self === WindowStatesManager.shared {
                let boxes = materializedWindows.map(WeakWindowBox.init)
                Self.sharedLiveWindowsLock.withLock { $0 = boxes }
            }
            modelRoutingWindowIndexes = Dictionary(
                materializedWindows.enumerated().map { ($1.windowID, $0) },
                uniquingKeysWith: { _, _ in -1 }
            )
            publishRoutingInventory()
            scheduleMCPApprovalHostUpdate()
        }
    }

    @Published private(set) var mcpApprovalHostWindowID: Int?
    private var mcpApprovalHostUpdateScheduled = false
    // The same request can outlive its overlay. Carry only the opt-out to its next host.
    @Published private(set) var mcpApprovalSessionOnlyGeneration: UInt64?
    private var lastAnnouncedMCPApprovalGeneration: UInt64 = 0
    var mcpApprovalReveal = MCPApprovalReveal()

    func setMCPApprovalAlwaysAllow(_ alwaysAllow: Bool, generation: UInt64) {
        if alwaysAllow {
            if mcpApprovalSessionOnlyGeneration == generation {
                mcpApprovalSessionOnlyGeneration = nil
            }
        } else if mcpApprovalSessionOnlyGeneration.map({ $0 < generation }) ?? true {
            mcpApprovalSessionOnlyGeneration = generation
        }
    }

    func updateMCPApprovalAttention(
        service: MCPService,
        isAppActive: Bool,
        requestAttention: () -> Void
    ) {
        // AppKit ignores attention requests while active, even if every window is minimized.
        guard !isTerminating, !isAppActive else { return }
        service.withPendingApprovalForAttention { generation in
            guard generation > lastAnnouncedMCPApprovalGeneration else { return }
            requestAttention()
            lastAnnouncedMCPApprovalGeneration = generation
        }
    }

    func scheduleMCPApprovalHostUpdate() {
        guard touchesProcessWideState, !isTerminating, !mcpApprovalHostUpdateScheduled else { return }
        mcpApprovalHostUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            mcpApprovalHostUpdateScheduled = false
            guard !isTerminating else { return }
            let host = currentMCPApprovalHostWindowID()
            if mcpApprovalHostWindowID != host {
                mcpApprovalHostWindowID = host
            }
            updateLiveMCPApprovalReveal(hasVisibleHost: host != nil)
            guard let app = NSApp, !app.isActive else { return }
            updateMCPApprovalAttention(
                service: WindowState.sharedMCPService,
                isAppActive: app.isActive,
                requestAttention: { app.requestUserAttention(.criticalRequest) }
            )
        }
    }

    private func currentMCPApprovalHostWindowID() -> Int? {
        guard let app = NSApp, !app.isHidden else { return nil }
        let candidates = allWindows.compactMap { state -> (id: Int, window: NSWindow)? in
            guard !state.isClosing, let window = state.nsWindow,
                  window.isVisible, !window.isMiniaturized else { return nil }
            return (state.windowID, window)
        }
        return Self.selectMCPApprovalHost(
            eligibleWindowIDs: candidates.map(\.id),
            keyWindowID: candidates.first { $0.window === app.keyWindow }?.id,
            mainWindowID: candidates.first { $0.window === app.mainWindow }?.id
        )
    }

    static func selectMCPApprovalHost(eligibleWindowIDs: [Int], keyWindowID: Int?, mainWindowID: Int?) -> Int? {
        if let keyWindowID, eligibleWindowIDs.contains(keyWindowID) { return keyWindowID }
        if let mainWindowID, eligibleWindowIDs.contains(mainWindowID) { return mainWindowID }
        return eligibleWindowIDs.last
    }

    // Admission/visit bookkeeping only. Exact saved execution is retained by the runtime store.
    var preparedOversightPreparationInFlight: [UUID: Int] = [:]
    var preparedOversightUIVisits: Set<UUID> = []
    var preparedOversightCleanupTask: Task<Void, Never>?
    var preparedOversightCleanupDirty = false
    var preparedOversightConsentPairs: [UUID: Set<AgentSessionOversightIntent>] = [:]
    var preparedOversightRunObservations: [UUID: AgentSessionLinkObservationToken] = [:]
    var preparedOversightPendingVisits: [UUID: @MainActor () async -> Void] = [:]
    var canonicalDeferredVisitTickets: [UUID: UUID] = [:]
    #if DEBUG
        var test_scheduleCanonicalVisitResume: ((@escaping @MainActor () async -> Void) -> Void)?
    #endif

    #if DEBUG
        var test_savedHostProviderEnvironments: [UUID: AppSavedAgentSessionExecution.ProviderEnvironment] = [:]
        var test_savedHostRootProbeCheckpoint: WorkspaceRootDirectoryProbe.Checkpoint?
    #endif

    let operatorPresenceIndex = OperatorPresenceCoordinator()
    private var modelRoutingWindowIndexes: [Int: Int] = [:]

    /// Read-only exact lookup for configuration-only routing. Never falls back to discovery.
    func modelRoutingWindow(withID id: Int) -> WindowState? {
        guard !isTerminating else { return nil }
        return indexedRegisteredWindow(withID: id)
    }

    func indexedRegisteredWindow(withID id: Int) -> WindowState? {
        guard !isTerminating, let index = modelRoutingWindowIndexes[id],
              allWindows.indices.contains(index), allWindows[index].windowID == id,
              !allWindows[index].isClosing else { return nil }
        return allWindows[index]
    }

    func agentsMapVisualWindow(withID id: Int) -> WindowState? {
        guard let window = indexedRegisteredWindow(withID: id),
              window.nsWindow != nil else { return nil }
        return window
    }

    /// Any incoming URLs that arrived before a window was ready
    @Published var pendingURLs: [URL] = []
    @Published var startupRestorePolicy: WindowStartupRestorePolicy = .workspaceChooser {
        didSet {
            guard !isSyncingRestorePreference else { return }
            isSyncingRestorePreference = true
            defer { isSyncingRestorePreference = false }
            let enabled = startupRestorePolicy.restoresSavedWindows
            if autoRestoreWorkspacesEnabled != enabled {
                autoRestoreWorkspacesEnabled = enabled
            }
            if touchesProcessWideState {
                UserDefaults.standard.set(startupRestorePolicy.rawValue, forKey: WindowStatesManager.startupRestorePolicyDefaultsKey)
                UserDefaults.standard.set(enabled, forKey: WindowStatesManager.autoRestoreDefaultsKey)
            }
        }
    }

    @Published var autoRestoreWorkspacesEnabled: Bool = false {
        didSet {
            guard !isSyncingRestorePreference else { return }
            isSyncingRestorePreference = true
            defer { isSyncingRestorePreference = false }
            let nextPolicy: WindowStartupRestorePolicy = if autoRestoreWorkspacesEnabled {
                startupRestorePolicy == .lastActiveWindow ? .lastActiveWindow : .allSavedWindows
            } else {
                .workspaceChooser
            }
            if startupRestorePolicy != nextPolicy {
                startupRestorePolicy = nextPolicy
            }
            if touchesProcessWideState {
                UserDefaults.standard.set(nextPolicy.rawValue, forKey: WindowStatesManager.startupRestorePolicyDefaultsKey)
                UserDefaults.standard.set(autoRestoreWorkspacesEnabled, forKey: WindowStatesManager.autoRestoreDefaultsKey)
            }
        }
    }

    private var isSyncingRestorePreference = false

    /// We keep references to the focus-change cancellables (if we needed direct Combine usage),
    /// but in this example we rely on a callback approach from each WindowState.
    private var focusCancellables = Set<AnyCancellable>()

    nonisolated static let autoRestoreDefaultsKey = "autoRestoreWorkspacesEnabled_v2"
    nonisolated static let startupRestorePolicyDefaultsKey = "startupRestorePolicy_v1"

    nonisolated static func resolveStartupRestorePolicy(policyRawValue: String?, legacyAutoRestoreEnabled: Bool?) -> WindowStartupRestorePolicy? {
        if let policyRawValue, let parsed = WindowStartupRestorePolicy(rawValue: policyRawValue) { return parsed }
        return legacyAutoRestoreEnabled.map { $0 ? .allSavedWindows : .workspaceChooser }
    }

    private static func loadStoredStartupRestorePolicy() -> WindowStartupRestorePolicy {
        resolveStartupRestorePolicy(
            policyRawValue: UserDefaults.standard.string(forKey: startupRestorePolicyDefaultsKey),
            legacyAutoRestoreEnabled: UserDefaults.standard.object(forKey: autoRestoreDefaultsKey) as? Bool
        ) ?? .workspaceChooser
    }

    /// Promotes the Pro default for auto-restore only when the user has never
    /// explicitly picked a value for this setting.
    static func applyProAutoRestoreDefaultIfUnset() {
        guard !shared.launchMigration.isProtectedChooser,
              UserDefaults.standard.object(forKey: startupRestorePolicyDefaultsKey) == nil,
              UserDefaults.standard.object(forKey: autoRestoreDefaultsKey) == nil
        else { return }
        shared.startupRestorePolicy = .allSavedWindows
    }

    /// Monotonically-increasing "next instance number" per workspace ID.
    /// This value only ever increases within the app lifetime; we do not reuse numbers.
    private var nextInstanceNumberByWorkspace: [UUID: Int] = [:]

    /// Current assigned instance number per window ID.
    /// Tuple stores the workspace ID and the assigned instance number for that window.
    private var assignedInstanceByWindowID: [Int: (workspaceID: UUID, number: Int)] = [:]

    /// Remembers a window's previously assigned number per workspace
    /// to support reclaiming the same number when it returns.
    private var windowWorkspaceNumberHistory: [Int: [UUID: Int]] = [:]

    /// Saved numbers not yet reserved by a specific restored window.
    private var restoredInstanceNumbersByWorkspace: [UUID: [Int]] = [:]

    /// An exact saved workspace and number belongs to its receiving window, even while a
    /// different window finishes activation first.
    private var restoredInstanceClaimsByWindowID: [Int: WorkspaceInstanceAssignment] = [:]

    let workspaceNavigation = WorkspaceWindowNavigation()

    /// Waiters for programmatic window creation.
    /// Each waiter is waiting for a new window to be registered that wasn't in the excluded set.
    private struct WindowOpenWaiter {
        let id: UUID
        let intentRequestID: UUID
        let excludeWindowIDs: Set<Int>
        let restoreWorkspaceID: UUID?
        let timeoutTask: Task<Void, Never>?
        let continuation: CheckedContinuation<WindowState, Error>
    }

    private var windowOpenWaiters: [WindowOpenWaiter] = []

    private let windowSessionWriter: WindowSessionDiskWriter
    let restoreCoordinator: WindowRestoreCoordinator
    private let touchesProcessWideState: Bool
    let routingInventory: MCPRoutingInventory
    private let customOpenMainWindow: ((MainWindowOpenIntent) throws -> Void)?
    private let customDiscardPendingIntent: ((MainWindowOpenIntent) -> Void)?
    private let customIsOpenerAvailable: (() -> Bool)?
    private let openMainWindowTimeout: Duration
    private var placementPlanner = WindowRestorePlacementPlanner()
    private var immediateSessionWriteSequence: UInt64 = 0
    private var suppressSessionWritesForRun = false
    private var launchMigration: WindowSessionLaunchMigration = .normal
    private var lastUserFocusedWindowID: Int?
    private var lastUserFocusedAtByWindowID: [Int: Date] = [:]
    #if DEBUG
        private var legacyTestUnclaimedRestoreEntries: [WindowSessionEntry]?
        var test_onWorkspaceLinkRestoreWaiterInstalled: (@MainActor (UUID) -> Void)?
    #endif
    private var explicitlyClosingWindowIDs: Set<Int> = []
    /// A closing window may leave `allWindows` before app termination starts. Weak retention
    /// lets termination join any still-live teardown without extending the window's lifetime.
    private var closingWindowReferences: [WeakWindowState] = []
    // AppKit can unregister and release windows before the asynchronous termination task starts.
    // Capture participants at the synchronous termination fence so their process owners survive
    // until Context Builder and Agent Mode teardown have both joined.
    private var terminationWindowSnapshot: [WindowState] = []
    private var frozenSession: WindowSessionSnapshot?
    private var hasLoadedRestoreSession = false
    private struct WorkspaceLinkRestoreWaiter {
        let workspaceID: UUID
        let openedWindowID: Int?
        let continuation: CheckedContinuation<Void, Never>
    }

    private var workspaceLinkRestoreWaiters: [UUID: WorkspaceLinkRestoreWaiter] = [:]

    var isLoadingWindowRestoreSnapshot: Bool {
        restoreCoordinator.isLoadingSnapshot
    }

    private var effectiveUnclaimedRestoreEntries: [WindowSessionEntry] {
        #if DEBUG
            if let legacyTestUnclaimedRestoreEntries {
                return legacyTestUnclaimedRestoreEntries
            }
        #endif
        return restoreCoordinator.unclaimedEntries
    }

    func isWindowDurablyLastFocused(_ windowID: Int) -> Bool? {
        guard let lastUserFocusedWindowID,
              allWindows.contains(where: { $0.windowID == lastUserFocusedWindowID && !$0.isClosing })
        else { return nil }
        return lastUserFocusedWindowID == windowID
    }

    func lastUserFocusedAt(forWindowID windowID: Int) -> Date? {
        lastUserFocusedAtByWindowID[windowID]
    }

    func reconcilePendingTabAttachments() {
        for host in sceneHosts where !host.isClosing {
            host.placementOwner.applyPendingRestorePlacementIfPossible()
        }
    }

    func awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: UUID) async {
        guard !isTerminating, !Task.isCancelled else { return }
        let windows = allWindows.filter { !$0.isClosing }
        guard !windows.contains(where: { $0.workspaceManager.workspace(withID: workspaceID) != nil }),
              let window = windows.first(where: { !$0.workspaceManager.hasAcceptedDomainCatalogForRestoration })
        else { return }
        await window.awaitWorkspaceRoutingReadiness()
    }

    private func isWaitingForWindowRestore(workspaceID: UUID, openedWindowID: Int?) -> Bool {
        if let openedWindowID {
            // A late returning scene may have reclaimed this destination while the
            // navigation shell was opening. Its caller rechecks live owners after waiting.
            return allWindows.contains {
                !$0.isClosing && $0.hasUnfinishedRestoreExecution
                    && ($0.windowID == openedWindowID || $0.restoreLifetime.protectedEntry?.workspaceID == workspaceID)
            }
        }
        // A legacy entry without a UUID can still resolve by name or path. Entries with another
        // UUID cannot supply this workspace, so they need not hold the route through restore.
        return isLoadingWindowRestoreSnapshot
            || restoreCoordinator.hasPendingSlotPotentiallyMatching(workspaceID: workspaceID)
            || allWindows.contains { window in
                guard !window.isClosing, window.hasUnfinishedRestoreExecution else { return false }
                return window.restoreLifetime.protectedEntry?.workspaceID.map { $0 == workspaceID } ?? true
            }
    }

    /// Waits only if startup restore can still provide a window. Uses the same grace and failure
    /// transitions as restore itself, so an entry whose window never registers does not block links.
    @discardableResult
    func waitForWindowRestoreBeforeWorkspaceLink(workspaceID: UUID, openedWindowID: Int? = nil) async -> Bool {
        guard !isTerminating, !Task.isCancelled, isWaitingForWindowRestore(workspaceID: workspaceID, openedWindowID: openedWindowID) else { return false }
        let id = UUID()
        await withTaskCancellationHandler {
            while !isTerminating, !Task.isCancelled, isWaitingForWindowRestore(workspaceID: workspaceID, openedWindowID: openedWindowID) {
                await withCheckedContinuation { continuation in
                    workspaceLinkRestoreWaiters[id] = WorkspaceLinkRestoreWaiter(
                        workspaceID: workspaceID, openedWindowID: openedWindowID, continuation: continuation
                    )
                    #if DEBUG
                        test_onWorkspaceLinkRestoreWaiterInstalled?(workspaceID)
                    #endif
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.workspaceLinkRestoreWaiters.removeValue(forKey: id)?.continuation.resume()
            }
        }
        return true
    }

    private func resumeWorkspaceLinkRestoreWaitersIfReady() {
        for (id, waiter) in workspaceLinkRestoreWaiters where isTerminating || !isWaitingForWindowRestore(workspaceID: waiter.workspaceID, openedWindowID: waiter.openedWindowID) {
            workspaceLinkRestoreWaiters.removeValue(forKey: id)
            waiter.continuation.resume()
        }
    }

    /// Why the restore gate became idle, published for automatic oversight restoration.
    ///
    /// The gate itself is unchanged; this only *explains* its idle edge. "All entries consumed" means
    /// the expected window topology was actually observed, so a saved session that is nowhere to be
    /// found is genuinely gone. "Leftovers abandoned" means windows never came back, and absence
    /// proves nothing — an oversight intent in that state must survive rather than be deleted.
    private(set) var agentSessionOversightRestoreTopologyState: AgentSessionOversightRestoreTopologyState = .pending
    private var didBootstrapAgentSessionOversightIntentStore = false

    /// Installs the durable oversight store for this launch.
    ///
    /// Deliberately independent of `loadWindowRestoreSessionIfNeeded()` and its
    /// `autoRestoreWorkspacesEnabled` early return: turning window restoration off must leave saved
    /// oversight dormant, not unread and therefore at risk of being overwritten by the next explicit
    /// Add. Suppressed launches construct the store too — it refuses every filesystem call itself,
    /// which is a stronger guarantee than each call site remembering to check a flag.
    func bootstrapAgentSessionOversightIntentStoreIfNeeded() {
        guard !didBootstrapAgentSessionOversightIntentStore else { return }
        didBootstrapAgentSessionOversightIntentStore = true
        let mode = AppLaunchConfiguration.current.agentSessionOversightPersistenceMode(
            autoRestoreWorkspacesEnabled: autoRestoreWorkspacesEnabled
        )
        let store = AgentSessionOversightIntentStore.production(mode: mode, restorePerfRecorder: AppWorkspaceRestorePerfRecorder())
        // Delegation scopes share the oversight persistence mode: suppressed launches touch no file.
        let scopeStore = DelegationScopeStore.production(mode: mode)
        let activityRecorder: AgentSessionLinkActivityRecorder? = if mode != .suppressed {
            {
                let directory = OverseerContinuityRepository.production().databaseURL.deletingLastPathComponent()
                return AgentSessionLinkActivityRecorder(databaseURL: directory.appendingPathComponent("link-activity.sqlite"))
            }()
        } else {
            nil
        }
        Task { @MainActor in
            if let activityRecorder {
                await AgentSessionLinkRuntimeBridge.shared.installActivityRecorder(activityRecorder)
            }
            await AgentSessionLinkRuntimeBridge.shared.bootstrapContinuity(scopeStore: scopeStore, intentStore: store)
            await AgentSessionLinkRuntimeBridge.shared.worktreeOwnership.bootstrapProduction(mode: mode)
        }
    }

    var hasLinkDestination: Bool {
        allWindows.contains { !$0.isClosing }
    }

    private func drainPendingLinks() {
        guard !pendingURLs.isEmpty, !isTerminating, !isLoadingWindowRestoreSnapshot else { return }
        guard hasLinkDestination else {
            if touchesProcessWideState { AppWindowOpener.shared.requestWindowForQueuedURLs(in: self) }
            return
        }
        let urls = pendingURLs
        pendingURLs.removeAll()
        let router = touchesProcessWideState ? AppDeepLinkRouter.shared : AppDeepLinkRouter(windowStatesManager: self)
        Task { @MainActor in
            for url in urls where !isTerminating {
                await router.route(url: url)
            }
        }
    }

    /// Recomputes and republishes the reason-aware topology state.
    private func updateWindowRestoreConsumers() {
        resumeWorkspaceLinkRestoreWaitersIfReady()
        drainPendingLinks()
        scheduleMCPApprovalHostUpdate()
        let state = computeAgentSessionOversightTopologyState()
        guard state != agentSessionOversightRestoreTopologyState else {
            notifyAgentSessionLinkTopologyChanged()
            return
        }
        agentSessionOversightRestoreTopologyState = state
        notifyAgentSessionLinkTopologyChanged()
    }

    private func computeAgentSessionOversightTopologyState() -> AgentSessionOversightRestoreTopologyState {
        if AppLaunchConfiguration.current.suppressesAgentSessionOversightPersistence { return .suppressed }
        guard autoRestoreWorkspacesEnabled else { return .dormantAutoRestoreDisabled }
        guard hasLoadedRestoreSession else { return .pending }
        let restoringWindows = sceneHosts.compactMap(\.readyState).filter { !$0.isClosing }
        return restoreCoordinator.oversightTopologyState(
            hasPendingWindowExecution: restoringWindows.contains { $0.hasUnfinishedRestoreExecution },
            windowAbandonedCount: restoringWindows.reduce(0) { $0 + $1.abandonedRestoreCount }
        )
    }

    private var restoreInteractionMonitor: Any?

    private func stopRestoreInteractionMonitoring() {
        if touchesProcessWideState { AppWindowOpener.shared.retainingLaunchIntents = false }
        if let restoreInteractionMonitor {
            NSEvent.removeMonitor(restoreInteractionMonitor)
            self.restoreInteractionMonitor = nil
        }
    }

    private func restorePlacement(_ entry: WindowSessionEntry, windowID: Int, snapshotIndex: Int) -> WindowRestorePlacementPlanner.Placement {
        placementPlanner.placement(for: entry, windowID: windowID, tabOrderIndex: snapshotIndex) { [weak self] id in
            self?.sceneHosts.contains { $0.windowID == id && !$0.isClosing } == true
        }
    }

    private func configureRestoreCoordinator() {
        workspaceActivityCoordinator.windowOpenIsReserved = { [weak self] id, owner in
            guard let self else { return false }
            let pending = windowOpenWaiters.contains { $0.restoreWorkspaceID == id }
            return hasReservedRestore(for: id, excluding: owner, pendingOpen: pending)
        }
        restoreCoordinator.retireDuplicateWindow = { [weak self] id in
            guard let state = self?.window(withID: id), state.openIntent == .nativeRestored else { return }
            state.unusedNavigationRequest = state.sceneID
            state.finishNavigationCleanup()
        }
        restoreCoordinator.canUseLaunchWindow = { [weak self] id in
            guard let state = self?.window(withID: id), !state.isClosing, !state.supersededStartupRestore else { return false }
            return state.workspaceManager.activeWorkspaceID == nil && !state.workspaceManager.isSwitchingWorkspace
                && state.workspaceManager.activeWorkspaceSwitch == nil && !state.restoreLifetime.hasAcceptedRestore
        }
        restoreCoordinator.openWindow = { [weak self] slotID in
            guard let self else { return }
            guard customOpenMainWindow != nil || AppWindowOpener.shared.isAvailable else {
                throw WindowOpenError.openerUnavailable
            }
            try triggerMainWindowOpen(intent: .restore(slotID: slotID))
        }
        restoreCoordinator.onDispatchDeadline = { [weak self] in
            guard let self, !isTerminating else { return }
            for window in allWindows {
                window.abandonOverdueRestore()
            }
        }
        restoreCoordinator.applyEntry = { [weak self] windowID, entry, snapshotIndex, completion in
            guard let self, !isTerminating, let host = sceneHosts.first(where: { $0.windowID == windowID }) else {
                completion()
                return
            }
            guard let state = window(withID: windowID), !state.isClosing else {
                completion()
                return
            }
            if state.supersededStartupRestore {
                if state.workspaceManager.activeWorkspaceID == nil {
                    reserveRestoredInstanceNumber(windowID: windowID, entry: entry)
                    state.restoreLifetime.protectSupersededEntry(entry)
                }
                completion()
                return
            }
            #if DEBUG
                WorkspaceRestorePerfLog.log(
                    "restore.entry assign windowID=\(state.windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID)) workspaceName=\(entry.workspaceName ?? "nil") isSystem=\(entry.isSystemWorkspace) registeredWindows=\(allWindows.count)"
                )
            #endif
            var placement = restorePlacement(entry, windowID: windowID, snapshotIndex: snapshotIndex)
            if case let .restore(slotID) = state.openIntent, slotID == restoreCoordinator.preferredSlotID {
                placement.isLaunchFallback = attachedSceneCount == 1
            }
            reserveRestoredInstanceNumber(windowID: windowID, entry: entry)
            // A returning scene already owns its frame, tab selection and Dock state.
            if state.openIntent == .nativeRestored {
                host.restoreNativeTabs(entry, placement: placement)
            } else {
                state.applyRestorePlacement(placement)
            }
            var accepted = entry
            if let key = entry.sceneID, restoreCoordinator.isOriginalKey(key) {
                state.commitRestoredKey(key)
            }
            accepted.sceneID = state.sceneID
            state.applyWindowRestoreEntry(accepted, completion: completion)
        }
        restoreCoordinator.isOpenerAvailable = { [weak self] in
            guard let self else { return false }
            if let customIsOpenerAvailable {
                return customIsOpenerAvailable()
            }
            if customOpenMainWindow != nil {
                return true
            }
            return AppWindowOpener.shared.isAvailable
        }
        restoreCoordinator.hasPendingMainWindowRequest = { AppWindowOpener.shared.hasPendingMainWindowRequest }
        restoreCoordinator.onRestoreProgress = { [weak self] in
            guard let self else { return }
            flushDeferredWindowSessionPersistIfRestoreIdle()
            updateWindowRestoreConsumers()
        }
        restoreCoordinator.onPhaseChange = { [weak self] newPhase in
            guard let self else { return }
            if case let .settled(outcome) = newPhase {
                stopRestoreInteractionMonitoring()
                let outcomeCode = switch outcome {
                case .disabled: 0
                case .nothingToRestore: 1
                case .complete: 2
                case .incomplete: 3
                }
                StartupPhaseLog.mark(
                    .restoreCoordinatorSettle,
                    fields: [
                        "outcome": outcomeCode,
                        "slots": restoreCoordinator.slots.count,
                        "failed": restoreCoordinator.failedSlotCount - restoreCoordinator.blockedSlotCount,
                        "blocked": restoreCoordinator.blockedSlotCount
                    ]
                )
                flushDeferredWindowSessionPersistIfRestoreIdle()
                spotlightObserver?.windowStatesManagerDidSettleRestore(outcome)
            }
            updateWindowRestoreConsumers()
        }
    }

    private func triggerMainWindowOpen(intent: MainWindowOpenIntent) throws {
        guard !isTerminating else { throw CancellationError() }
        if let customOpenMainWindow {
            try customOpenMainWindow(intent)
        } else {
            try AppWindowOpener.shared.openMainWindow(intent: intent)
        }
    }

    private func discardMainWindowOpenIntent(_ intent: MainWindowOpenIntent) {
        if let customDiscardPendingIntent {
            customDiscardPendingIntent(intent)
        } else if customOpenMainWindow == nil {
            AppWindowOpener.shared.discardPendingIntent(intent)
        }
    }

    func windowRestoreExecutionDidChange() {
        guard !isTerminating else { return }
        updateWindowRestoreConsumers()
    }

    /// Returns the *most recently added* window if it exists
    var latestWindowState: WindowState? {
        allWindows.last
    }

    /// Returns whether multi-window routing should be enforced (multiple windows are open).
    /// Use this for behavior/error messages, not for UI binding.
    var isMultiWindowModeEffectivelyActive: Bool {
        !routingInventoryComplete || routingSceneCount > 1
    }

    /// Finds a window that's showing a specific workspace
    func findWindowState(showing workspaceId: UUID) -> WindowState? {
        allWindows.first { !$0.isClosing && $0.workspaceManager.activeWorkspaceID == workspaceId }
    }

    /// Counts how many windows are showing a specific workspace
    func countWindowsShowing(workspaceId: UUID) -> Int {
        allWindows.count(where: { $0.workspaceManager.activeWorkspace?.id == workspaceId })
    }

    var usesNativeWindowRestoration: Bool {
        startupRestorePolicy == .allSavedWindows && !AppLaunchConfiguration.current.suppressesWindowRestore && !MinibrainProfileBootstrap.blocksNativeWindowRestoration
    }

    func nativeRestorationFinished() {
        restoreCoordinator.nativeRestorationFinished()
    }

    func loadWindowRestoreSessionIfNeeded() {
        loadWindowRestoreSessionIfNeeded(awaitNativeRestoration: touchesProcessWideState && usesNativeWindowRestoration)
    }

    private func loadWindowRestoreSessionIfNeeded(awaitNativeRestoration: Bool) {
        guard !hasLoadedRestoreSession else { return }
        hasLoadedRestoreSession = true
        // Even the chooser launch persists its live windows. Inspect the existing file before
        // allowing any writes so it can be preserved or backed up without restoring windows.
        let policy = startupRestorePolicy
        let firstInspectionAcknowledge = launchMigration.firstInspectionAcknowledge
        if firstInspectionAcknowledge != nil { launchMigration = .normal }
        let holdsSavedWindows = launchMigration.isProtectedChooser
        // The restore gate defers saves from here until the saved windows are held.
        if holdsSavedWindows { suppressSessionWritesForRun = false }

        #if DEBUG
            let loadStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let loadSpan = StartupPhaseLog.begin(.restoreSessionLoad)
        restoreCoordinator.beginLoading(awaitNativeRestoration: awaitNativeRestoration)
        if touchesProcessWideState, awaitNativeRestoration {
            AppWindowOpener.shared.retainingLaunchIntents = true
            restoreInteractionMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
                MainActor.assumeIsolated {
                    if let proxy = event.window?.delegate as? InterceptingWindowDelegateProxy {
                        proxy.host?.sceneInteracted = true
                    }
                }
                return event
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let loadResult = await windowSessionWriter.loadResult(
                quarantineUnreadable: firstInspectionAcknowledge == nil && !holdsSavedWindows
            )
            await MainActor.run {
                guard !self.isTerminating else {
                    loadSpan.end()
                    return
                }
                let snapshot = loadResult.snapshot
                let loadStatusCode = switch loadResult {
                case .missing: 0
                case .loaded: 1
                case .unreadable: 2
                case .unsupportedVersion: 3
                }
                if loadResult.suppressesSessionWrites { self.suppressSessionWritesForRun = true }
                let entries = snapshot?.windows ?? []
                if firstInspectionAcknowledge != nil, policy == .workspaceChooser, !entries.isEmpty { self.suppressSessionWritesForRun = true }
                if let firstInspectionAcknowledge, loadResult.acknowledgesFirstInspection, !firstInspectionAcknowledge() { self.suppressSessionWritesForRun = true }
                #if DEBUG
                    if let loadStartMS {
                        WorkspaceRestorePerfLog.log(
                            "restore.session loaded status=\(loadStatusCode) policy=\(policy.rawValue) snapshotEntries=\(entries.count) registeredWindows=\(self.allWindows.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: loadStartMS))"
                        )
                    }
                #endif

                if policy.restoresSavedWindows {
                    self.preseedInstanceNumberState(from: snapshot)
                }
                if holdsSavedWindows {
                    // Before finishLoading: settling flushes deferred saves, which must not repeat a window opened since.
                    self.restoreCoordinator.holdEntries(entries)
                    var shown = self.windowWorkspaceNumberHistory.mapValues { Set($0.keys) }
                    for (windowID, assigned) in self.assignedInstanceByWindowID {
                        shown[windowID, default: []].insert(assigned.workspaceID)
                    }
                    for workspaceID in shown.values.joined() {
                        self.restoreCoordinator.releaseHeldEntry(workspaceID: workspaceID)
                    }
                }
                self.restoreCoordinator.finishLoading(
                    entries: entries,
                    policy: policy,
                    snapshotInventoryUnknown: holdsSavedWindows || loadResult.isInventoryUnknown
                )
                loadSpan.end(extraFields: [
                    "status": loadStatusCode,
                    "entries": entries.count,
                    "slots": self.restoreCoordinator.slots.count
                ])
                self.flushDeferredWindowSessionPersistIfRestoreIdle()
                self.updateWindowRestoreConsumers()
            }
        }
    }

    /// Pre-seeds instance number state from a loaded session snapshot.
    /// This ensures that restored windows get the same instance numbers they had before.
    private func preseedInstanceNumberState(from snapshot: WindowSessionSnapshot?) {
        restoredInstanceNumbersByWorkspace.removeAll()
        guard let snapshot else { return }

        let eligible = snapshot.windows.filter { !$0.isEphemeral && !$0.isSystemWorkspace }
        // A discarded window's number may still be referenced by a saved client binding.
        // Only the surviving identity is reusable, but new numbers must clear every row.
        for entry in eligible {
            guard let id = entry.workspaceID, let number = entry.workspaceInstanceNumber, number > 0, number < Int.max else { continue }
            nextInstanceNumberByWorkspace[id] = max(nextInstanceNumberByWorkspace[id] ?? 1, number + 1)
        }
        for entry in WindowRestoreCoordinator.uniqueRestoreEntries(eligible) {
            guard let id = entry.workspaceID, let number = entry.workspaceInstanceNumber, number > 0, number < Int.max else { continue }
            restoredInstanceNumbersByWorkspace[id] = [number]
        }
    }

    // MARK: - Programmatic Window Creation

    /// Opens a new main window and waits for it to be registered.
    ///
    /// The SwiftUI scene carries this request's identity back to registration. Unrelated
    /// windows cannot fulfill it.
    ///
    /// - Returns: The newly created `WindowState`
    /// - Throws: `WindowOpenError.openerUnavailable` if no opener is installed
    func openNewMainWindow(
        matchingRestoreWorkspaceID: UUID? = nil,
        requestID: UUID = UUID(),
        admitDispatch: (@MainActor () -> Bool)? = nil
    ) async throws -> WindowState {
        try Task.checkCancellation()
        // Capture existing window IDs to identify the new one
        let excludeWindowIDs = Set(allWindows.map(\.windowID))
        let waiterID = UUID()
        let intent = MainWindowOpenIntent.mcp(requestID: requestID)

        // Wait for the new window to be registered
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = self.openMainWindowTimeout
                let timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.cancelWindowOpenWaiter(id: waiterID, error: WindowOpenError.timedOut)
                }

                // Add waiter
                windowOpenWaiters.append(WindowOpenWaiter(
                    id: waiterID,
                    intentRequestID: requestID,
                    excludeWindowIDs: excludeWindowIDs,
                    restoreWorkspaceID: matchingRestoreWorkspaceID,
                    timeoutTask: timeoutTask,
                    continuation: continuation
                ))

                // Trigger window creation via SwiftUI
                do {
                    guard admitDispatch?() != false else {
                        cancelWindowOpenWaiter(id: waiterID, error: CancellationError())
                        return
                    }
                    try triggerMainWindowOpen(intent: intent)
                } catch {
                    self.cancelWindowOpenWaiter(id: waiterID, error: error)
                    return
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelWindowOpenWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    private func cancelWindowOpenWaiter(id waiterID: UUID, error: Error) {
        guard let index = windowOpenWaiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = windowOpenWaiters.remove(at: index)
        waiter.timeoutTask?.cancel()
        discardMainWindowOpenIntent(.mcp(requestID: waiter.intentRequestID))
        waiter.continuation.resume(throwing: error)
    }

    // MARK: - Programmatic Window Close

    func requestCloseWindow(windowID: Int, authorization: WindowCloseAuthorization? = nil) throws {
        guard let state = allWindows.first(where: { $0.windowID == windowID }) else {
            throw NSError(
                domain: "WindowStatesManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown window_id \(windowID)"]
            )
        }
        state.requestClose(authorization: authorization)
    }

    /// Notifies waiters when a new window is registered.
    private func notifyWindowOpenWaiters(newState: WindowState) -> UUID? {
        guard let index = windowOpenWaiterIndex(for: newState) else { return nil }

        let waiter = windowOpenWaiters.remove(at: index)
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(returning: newState)
        return waiter.restoreWorkspaceID
    }

    private func windowOpenWaiterIndex(for newState: WindowState) -> Int? {
        guard let requestID = newState.mcpOpenRequestID else { return nil }
        return windowOpenWaiters.firstIndex { waiter in
            waiter.intentRequestID == requestID && !waiter.excludeWindowIDs.contains(newState.windowID)
        }
    }

    func registerHost(_ host: MainWindowSceneHost) {
        guard !isTerminating, !host.isClosing, !sceneHosts.contains(where: { $0 === host }) else { return }
        sceneHosts.append(host)
        if touchesProcessWideState, !didBootstrapAgentSessionOversightIntentStore {
            attachAgentSessionLinkBridge()
            bootstrapAgentSessionOversightIntentStoreIfNeeded()
        }
    }

    func unregisterHost(_ host: MainWindowSceneHost) {
        guard host.state == nil, let index = sceneHosts.firstIndex(where: { $0 === host }) else { return }
        sceneHosts.remove(at: index)
        explicitlyClosingWindowIDs.remove(host.windowID)
        restoreCoordinator.windowUnregistered(windowID: host.windowID, retired: host.retirementCommitted)
        guard !isTerminating else { return }
        reconcilePendingTabAttachments()
        updateWindowRestoreConsumers()
        clearInstanceAssignment(forWindowID: host.windowID)
        if !host.retirementCommitted {
            scheduleImmediateWindowCloseFlush(reason: "unregisterHost:\(host.windowID)")
        }
    }

    func registerWindowState(_ state: WindowState, host: MainWindowSceneHost? = nil, verifiedLaunch: Bool = false) {
        guard !isTerminating else {
            state.beginClose()
            return
        }
        closingWindowReferences.removeAll { $0.value == nil || $0.value === state }
        // Prevent duplicate registration
        guard !allWindows.contains(where: { $0 === state }) else { return }

        #if DEBUG
            let registerStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        let scene = host ?? MainWindowSceneHost(state: state)
        guard !scene.isClosing, scene.readyState === state else { return }
        registerHost(scene)
        guard !isTerminating, !scene.isClosing, sceneHosts.contains(where: { $0 === scene }) else { return }
        materializedWindows = sceneHosts.compactMap(\.readyState)
        #if DEBUG
            WorkspaceRestorePerfLog.log(
                "restore.window registered windowID=\(state.windowID) registeredWindows=\(allWindows.count) unclaimedRestoreEntries=\(effectiveUnclaimedRestoreEntries.count)"
            )
        #endif

        if touchesProcessWideState {
            // Notify that window count changed
            NotificationCenter.default.post(name: .windowCountDidChange, object: nil)
        }

        // Notify any waiters for programmatic window creation
        let restoreWorkspaceID = notifyWindowOpenWaiters(newState: state)

        // Listen for focus changes in the window state:
        state.onFocusChanged = { [weak self, weak state] isFocused in
            guard let self, let state else { return }
            if isFocused {
                lastUserFocusedWindowID = state.windowID
                lastUserFocusedAtByWindowID[state.windowID] = Date()
            }
            if touchesProcessWideState {
                updateKeyboardShortcutsState()
            }
            persistWindowSession(reason: "focusChanged:\(isFocused)")
        }

        if state.isCurrentlyFocused, lastUserFocusedWindowID == nil {
            lastUserFocusedWindowID = state.windowID
            lastUserFocusedAtByWindowID[state.windowID] = Date()
        }

        // Hook into workspace switches for this window and assign a sticky instance number
        state.workspaceManager.addWorkspaceDidSwitchListener(label: "windowStateManager") { [weak self, weak state] newWorkspace in
            guard let self, let state else { return }
            let number = recordWorkspaceSwitch(forWindowID: state.windowID, to: newWorkspace)
            // Publish the workspace-qualified pair; the window refreshes its coherent title.
            state.setWorkspaceInstanceAssignment(newWorkspace.flatMap { workspace in
                number.map { WorkspaceInstanceAssignment(workspaceID: workspace.id, number: $0) }
            })
            persistWindowSession(reason: "workspaceSwitch")
        }

        state.workspaceManager.onSettledProjectedWorkspaceSelection = { [weak self, weak state] workspace in
            guard let self, let state else { return }
            @MainActor func canInstall() -> Bool {
                !isTerminating && !state.isClosing
                    && allWindows.contains(where: { $0 === state })
                    && !state.workspaceManager.isSwitchingWorkspace
                    && state.workspaceManager.activeWorkspaceSwitch == nil
                    && state.workspaceManager.activeWorkspaceID == workspace?.id
            }
            guard canInstall() else { return }
            let number = recordWorkspaceSwitch(
                forWindowID: state.windowID, to: workspace, consumeRestoredNumbers: false
            )
            // Allocation posts synchronously: a notification may close or change this window.
            guard canInstall(),
                  assignedInstanceByWindowID[state.windowID]?.workspaceID == workspace?.id,
                  assignedInstanceByWindowID[state.windowID]?.number == number
            else { return }
            state.setWorkspaceInstanceAssignment(workspace.flatMap { workspace in
                number.map { WorkspaceInstanceAssignment(workspaceID: workspace.id, number: $0) }
            })
            persistWindowSession(reason: "settledProjectedWorkspaceSelection")
        }

        let claimed = restoreCoordinator.windowRegistered(
            windowID: state.windowID,
            intent: state.openIntent,
            matchingRestoreWorkspaceID: restoreWorkspaceID,
            sceneID: state.sceneID,
            verifiedLaunch: verifiedLaunch
        )

        if !claimed {
            switch state.openIntent {
            case .restore:
                state.unusedNavigationRequest = state.sceneID
            case .nativeRestored:
                // A delayed native scene is redundant only if its exact cold replacement won.
                if restoreCoordinator.discardedSceneIDs.contains(state.sceneID) {
                    state.unusedNavigationRequest = state.sceneID
                } else if let ownerID = restoreCoordinator.ownerWindowID(for: state.sceneID),
                          let owner = window(withID: ownerID), !owner.isClosing,
                          owner.openIntent == .restore(slotID: state.sceneID)
                {
                    state.unusedNavigationRequest = state.sceneID
                }
            default: break
            }
            if state.unusedNavigationRequest != nil { state.finishNavigationCleanup() }
        }

        // Assign an initial instance number if the workspace is already set
        if let ws = state.workspaceManager.activeWorkspace {
            let n = recordWorkspaceSwitch(forWindowID: state.windowID, to: ws)
            state.setWorkspaceInstanceAssignment(n.map { WorkspaceInstanceAssignment(workspaceID: ws.id, number: $0) })
        }

        if touchesProcessWideState {
            updateKeyboardShortcutsState()
        }
        updateWindowRestoreConsumers()
        spotlightObserver?.windowStatesManagerDidRegisterWindow(state, host: scene)
        persistWindowSession(reason: "registerWindow")
        #if DEBUG
            if let registerStartMS {
                WorkspaceRestorePerfLog.log(
                    "restore.window registerComplete windowID=\(state.windowID) registeredWindows=\(allWindows.count) unclaimedRestoreEntries=\(effectiveUnclaimedRestoreEntries.count) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: registerStartMS))"
                )
            }
        #endif
    }

    func unregisterWindowState(_ state: WindowState) {
        state.workspaceManager.onSettledProjectedWorkspaceSelection = nil
        state.beginClose()
        if let idx = sceneHosts.firstIndex(where: { $0.state === state }) {
            sceneHosts.remove(at: idx)
            materializedWindows = sceneHosts.compactMap(\.readyState)
            closingWindowReferences.removeAll { $0.value == nil || $0.value === state }
            closingWindowReferences.append(WeakWindowState(state))
        }
        lastUserFocusedAtByWindowID.removeValue(forKey: state.windowID)
        if lastUserFocusedWindowID == state.windowID {
            lastUserFocusedWindowID = allWindows
                .filter { !$0.isClosing }
                .compactMap { window -> (Int, Date)? in
                    guard let date = lastUserFocusedAtByWindowID[window.windowID] else { return nil }
                    return (window.windowID, date)
                }
                .max(by: { $0.1 < $1.1 })?.0
        }
        if touchesProcessWideState {
            // Eager revocation for both endpoints of every link this window held. Operation-time identity
            // revalidation still catches a missed hook, but the surviving endpoint should learn now.
            invalidateAgentSessionLinks(forClosedWindowID: state.windowID)
            // Retract every attention notification this window owned; its sessions are gone.
            NotificationService.shared.agentNotifications.removeWindow(state.windowID)
        }
        explicitlyClosingWindowIDs.remove(state.windowID)
        // A window that closes mid-restore must not leave the coordinator or persistence gate held.
        restoreCoordinator.windowUnregistered(windowID: state.windowID, retired: false)

        // Skip notifications and updates during termination to prevent observation crashes
        guard !isTerminating else { return }
        spotlightObserver?.windowStatesManagerDidUnregisterWindow(state)
        reconcilePendingTabAttachments()
        updateWindowRestoreConsumers()

        if touchesProcessWideState {
            // Notify that window count changed
            NotificationCenter.default.post(name: .windowCountDidChange, object: nil)

            // Inform the network manager that this window is gone
            Task { await ServerNetworkManager.shared.clearWindowSelectionIfClosed(state.windowID) }

            // Then update shortcuts in case we lost a focused window
            updateKeyboardShortcutsState()
        }

        // Clear instance assignment for this window without reusing numbers
        clearInstanceAssignment(forWindowID: state.windowID)

        scheduleImmediateWindowCloseFlush(reason: "unregisterWindow:\(state.windowID)")
    }

    func markWindowAsExplicitlyClosing(windowID: Int) {
        guard !isTerminating else { return }
        guard let closing = sceneHosts.first(where: { $0.windowID == windowID })?.placementOwner else { return }
        guard explicitlyClosingWindowIDs.insert(windowID).inserted else { return }

        // Capture native membership before AppKit removes the closing window.
        let others = sceneHosts.filter { !$0.isClosing && $0.windowID != windowID }.map(\.placementOwner)
        let siblings = closing.tabGroupPosition.map { position in
            others.filter { $0.tabGroupPosition?.group == position.group }
        } ?? []
        let waiting = others.filter { $0.pendingRestorePlacement?.tabHostWindowID == windowID }
        let replacement = placementPlanner.close(windowID: windowID, survivingTabs: (siblings + waiting).map(\.windowID))
        for child in waiting {
            child.pendingRestorePlacement?.tabHostWindowID = replacement == child.windowID ? nil : replacement
        }

        scheduleImmediateWindowCloseFlush(reason: "explicitClose:\(windowID)")
    }

    func persistWindowSession(reason: String = "unspecified") {
        guard !isTerminating, !suppressSessionWritesForRun else { return }
        guard !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard restoreCoordinator.shouldPersistNow(reason: reason) else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferred reason=\(reason)")
            #endif
            return
        }
        let snapshot = captureCurrentSession()
        Task { await windowSessionWriter.scheduleWrite(snapshot) }
    }

    func persistWindowSessionImmediately(reason: String = "unspecified", flushDuringActiveRestore: Bool = false) async {
        if isTerminating {
            await persistFrozenWindowSession()
            return
        }
        guard !suppressSessionWritesForRun, !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard let (snapshot, sequence) = prepareImmediateSnapshot(
            reason: reason,
            flushDuringActiveRestore: flushDuringActiveRestore
        ) else {
            // Preserve the on-disk snapshot: it is still the authoritative record of
            // the previous session while restore has not finished loading/applying it.
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferredImmediate reason=\(reason)")
            #endif
            return
        }
        await windowSessionWriter.writeImmediately(snapshot, orderingSequence: sequence)
    }

    private func scheduleImmediateWindowCloseFlush(reason: String) {
        guard !isTerminating, !suppressSessionWritesForRun,
              !AppLaunchConfiguration.current.suppressesWindowPersistence else { return }
        guard let (snapshot, sequence) = prepareImmediateSnapshot(
            reason: reason,
            flushDuringActiveRestore: true
        ) else {
            #if DEBUG
                WorkspaceRestorePerfLog.log("restore.persist deferredClose reason=\(reason)")
            #endif
            return
        }
        Task { await windowSessionWriter.writeImmediately(snapshot, orderingSequence: sequence) }
    }

    private func prepareImmediateSnapshot(
        reason: String,
        flushDuringActiveRestore: Bool
    ) -> (WindowSessionSnapshot, UInt64)? {
        let interrupted: Bool
        if restoreCoordinator.shouldPersistNow(reason: reason) {
            interrupted = false
        } else if flushDuringActiveRestore, !restoreCoordinator.isLoadingSnapshot {
            interrupted = true
        } else {
            return nil
        }
        immediateSessionWriteSequence &+= 1
        return (captureCurrentSession(interrupted: interrupted), immediateSessionWriteSequence)
    }

    func persistFrozenWindowSession() async {
        guard isTerminating else { return }
        await windowSessionWriter.finish(frozenSession)
    }

    private func flushDeferredWindowSessionPersistIfRestoreIdle() {
        guard !suppressSessionWritesForRun else { return }
        guard let reason = restoreCoordinator.takeFlushableDeferredReason() else { return }
        if reason.hasPrefix("explicitClose:")
            || reason.hasPrefix("unregisterWindow:")
            || reason.hasPrefix("unregisterHost:")
        {
            scheduleImmediateWindowCloseFlush(reason: "deferredDuringRestore:\(reason)")
        } else {
            persistWindowSession(reason: "deferredDuringRestore:\(reason)")
        }
    }

    /// Captures all live windows (keeping native tab groups contiguous in on-screen tab order)
    /// plus any unopened/failed restore slots so a partial restore never shrinks the saved session.
    private func captureCurrentSession(interrupted: Bool = false) -> WindowSessionSnapshot {
        var tabGroupIndices: [ObjectIdentifier: Int] = [:]
        func tabGroupIndex(for window: any MainWindowPlacement) -> Int? {
            guard let identity = window.tabGroupPosition?.group else { return nil }
            if let existing = tabGroupIndices[identity] { return existing }
            let next = tabGroupIndices.count
            tabGroupIndices[identity] = next
            return next
        }

        let orderedWindows = WindowSessionSnapshotBuilder.orderedByTabGroup(
            sceneHosts,
            group: { $0.placementOwner.tabGroupPosition?.group },
            tabIndex: { $0.placementOwner.tabGroupPosition?.index }
        )

        let candidates = orderedWindows.map { host -> WindowSessionCaptureCandidate in
            let window = host.placementOwner
            let capture = host.readyState?.sessionCaptureCandidate()
            var entry = capture?.entry
            let awaitingTabs = window.pendingRestorePlacement?.tabOrderIndex != nil
                || (host.awaitingNativeTabs && window.tabGroupPosition == nil)
                || (window.nsWindow == nil && window.restoredTabOrderIndex != nil)
            // Saved group numbers are snapshot-local. Only interruptedSnapshot maps them to live groups.
            entry?.tabGroup = tabGroupIndex(for: window)
            entry?.isSelectedTab = window.tabGroupPosition?.selected
            return WindowSessionCaptureCandidate(
                windowID: host.windowID, entry: entry, awaitingTabPlacement: awaitingTabs,
                preservesRestore: capture?.preservesRestore == true
            )
        }

        // SwiftUI can attach the launch window after its workspace has finished loading.
        let mergeSlots = interrupted || restoreCoordinator.hasFailedTabGroup
        if mergeSlots || candidates.contains(where: \.awaitingTabPlacement) {
            return restoreCoordinator.interruptedSnapshot(
                candidates: candidates,
                excluding: explicitlyClosingWindowIDs,
                tabHosts: placementPlanner.tabHostByGroup,
                settledLeftovers: mergeSlots ? nil : effectiveUnclaimedRestoreEntries
            )
        }
        return WindowSessionSnapshotBuilder.build(
            version: WindowSessionSnapshotBuilder.currentVersion,
            candidates: candidates,
            excludedWindowIDs: explicitlyClosingWindowIDs,
            unclaimedRestoreEntries: effectiveUnclaimedRestoreEntries
        )
    }

    // MARK: - Keyboard Shortcuts Enabling/Disabling

    /// Application commands remain available in Settings and after the last main window closes.
    /// Individual workspace/session handlers additionally require a key main window.
    private func updateKeyboardShortcutsState() {
        // Skip during termination to prevent observation crashes
        guard !isTerminating else { return }

        let shortcutsEnabled = GlobalSettingsStore.shared.enableKeyboardShortcuts()

        let shouldEnable = NSApplication.shared.isActive && shortcutsEnabled
        if shouldEnable {
            // Register handlers lazily to avoid installing Carbon hotkeys during background/inactive launch.
            GlobalKeyboardShortcutsCoordinator.shared.ensureHandlersRegistered()
        }
        KeyboardShortcuts.isEnabled = shouldEnable
        // Resolve from self: this also runs during singleton initialization, before `.shared`
        // is safe for the coordinator to look up recursively.
        let keyWindow = NSApplication.shared.keyWindow
        let eligible = keyWindow != nil && NSApplication.shared.modalWindow == nil
            && keyWindow?.attachedSheet == nil
            && allWindows.contains { $0.nsWindow === keyWindow && !$0.isClosing }
        GlobalKeyboardShortcutsCoordinator.shared.updateRegistrationContext(hasEligibleMainWindow: eligible)
    }

    // MARK: - Window Lookup Helpers (for MCP routing)

    var routingSceneCount: Int {
        sceneHosts.count { !$0.isClosing }
    }

    /// A pending claim can duplicate a workspace even when several windows are already live.
    var routingInventoryComplete: Bool {
        !restoreCoordinator.persistenceGate.isRestoreInProgress
            && !restoreCoordinator.hasEagerDispatch
            && !materializedWindows.contains {
                !$0.isClosing && ($0.hasUnfinishedRestoreExecution || $0.restoreLifetime.hasPendingEntry)
            }
    }

    var hasSoleRoutingScene: Bool {
        routingInventoryComplete && routingSceneCount == 1
    }

    /// Lookup a window by its ID.
    func window(withID id: Int) -> WindowState? {
        allWindows.first { $0.windowID == id }
    }

    /// Check if a window with the given ID exists.
    func hasWindow(id: Int) -> Bool {
        allWindows.contains { $0.windowID == id }
    }

    /// Get all window IDs that have MCP tools enabled.
    func mcpEnabledWindowIDs() -> [Int] {
        allWindows.filter(\.mcpServer.windowToolsEnabled).map(\.windowID)
    }

    /// What tool calls route by. Every change to one of these facts must republish before its
    /// main-actor turn ends: scenes, closing, focus, restore progress, workspaces and the tools switch.
    func publishRoutingInventory() {
        routingInventory.publish(.init(
            windows: materializedWindows.map { window in
                let workspaceID = window.workspaceManager.activeWorkspaceID
                return .init(
                    windowID: window.windowID,
                    windowIdentity: ObjectIdentifier(window),
                    serverIdentity: ObjectIdentifier(window.mcpServer),
                    workspaces: window.workspaceManager.workspaces,
                    workspaceID: workspaceID,
                    workspaceInstanceNumber: workspaceID.flatMap { window.workspaceInstanceNumber(for: $0) },
                    toolsEnabled: window.mcpServer.windowToolsEnabled,
                    toolsRequested: window.mcpServer.windowToolsRequested,
                    isClosing: window.isClosing,
                    isFocused: window.isCurrentlyFocused,
                    route: window.mcpServer.routeResources
                )
            },
            sceneCount: routingSceneCount,
            isComplete: routingInventoryComplete,
            isTerminating: isTerminating
        ))
    }

    // MARK: - App Termination

    /// Signals that the app is terminating. Call this at the START of applicationWillTerminate
    /// to prevent SwiftUI observation crashes during shutdown.
    nonisolated func signalTermination(oracleInvocations: OracleBackgroundInvocationRegistry? = nil) {
        // Use MainActor.assumeIsolated since this is called from applicationWillTerminate
        // which runs on the main thread, but Swift doesn't know that statically.
        MainActor.assumeIsolated {
            guard !self.isTerminating else { return }
            self.isTerminating = true
            self.windowSessionWriter.seal()
            self.terminationWindowSnapshot = self.deduplicatedWindows(
                self.sceneHosts.compactMap(\.state) + self.closingWindowReferences.compactMap(\.value)
            )
            // Before any async teardown: `stopAllServers()` clears each window's MCP tools request,
            // and the final session writes must still record the user's per-window switch (#143).
            for window in self.terminationWindowSnapshot {
                window.freezeMCPToolsPreferenceForTermination()
                // The unsent-text store is written next, before any window closes.
                window.agentModeViewModel.ui.sharedSession.saveDrafts()
            }
            if !self.suppressSessionWritesForRun, !AppLaunchConfiguration.current.suppressesWindowPersistence,
               !self.restoreCoordinator.isLoadingSnapshot
            {
                let interrupted = self.restoreCoordinator.phase == .opening || self.restoreCoordinator.persistenceGate.isRestoreInProgress
                self.frozenSession = self.captureCurrentSession(interrupted: interrupted)
            }
            self.stopRestoreInteractionMonitoring()
            self.restoreCoordinator.cancelForTermination()
            for host in self.sceneHosts {
                host.terminate()
            }
            self.resumeWorkspaceLinkRestoreWaitersIfReady()
            let registry = oracleInvocations ?? .shared
            Task { _ = await registry.beginShutdown() }
            self.preparedOversightCleanupTask?.cancel()
            // Cancel any pending focus/workspace change notifications that might trigger updates
            self.cancellablesDuringTermination()
        }
    }

    #if DEBUG
        /// A test-owned manager whose session snapshots go to `windowSessionFileURL`, never to the
        /// shared Application Support session file. Isolated from process-wide notifications/hooks.
        static func makeForTesting(
            windowSessionFileURL: URL,
            windowSessionReadBytes: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) },
            agentRuntimeStore: AgentSessionRuntimeStore? = nil,
            startupRestorePolicy: WindowStartupRestorePolicy = .allSavedWindows,
            launchMigration: WindowSessionLaunchMigration = .normal,
            restoreConfiguration: WindowRestoreCoordinator.Configuration = WindowRestoreCoordinator.Configuration(),
            openMainWindow: ((MainWindowOpenIntent) throws -> Void)? = nil,
            discardPendingIntent: ((MainWindowOpenIntent) -> Void)? = nil,
            isOpenerAvailable: (() -> Bool)? = nil,
            openMainWindowTimeout: Duration = AppWindowOpener.pendingIntentLifetime
        ) -> WindowStatesManager {
            WindowStatesManager(
                windowSessionFileURL: windowSessionFileURL,
                windowSessionReadBytes: windowSessionReadBytes,
                agentRuntimeStore: agentRuntimeStore,
                touchesProcessWideState: false,
                startupRestorePolicyOverride: startupRestorePolicy,
                launchMigration: launchMigration,
                restoreConfiguration: restoreConfiguration,
                openMainWindow: openMainWindow,
                discardPendingIntent: discardPendingIntent,
                isOpenerAvailable: isOpenerAvailable,
                openMainWindowTimeout: openMainWindowTimeout
            )
        }

        var restoreCoordinatorPhaseForTesting: WindowRestoreCoordinator.Phase {
            restoreCoordinator.phase
        }

        func loadNativeWindowRestoreSessionForTesting() {
            loadWindowRestoreSessionIfNeeded(awaitNativeRestoration: !touchesProcessWideState && startupRestorePolicy == .allSavedWindows)
        }

        var restoreCoordinatorSlotsForTesting: [WindowRestoreCoordinator.Slot] {
            restoreCoordinator.slots
        }

        var isSessionWritesSuppressedForTesting: Bool {
            suppressSessionWritesForRun
        }

        func captureCurrentSessionForTesting() -> WindowSessionSnapshot {
            captureCurrentSession()
        }

        func recordUserFocusForTesting(windowID: Int, at date: Date = Date()) {
            lastUserFocusedWindowID = windowID
            lastUserFocusedAtByWindowID[windowID] = date
        }

        func setTerminatingForTesting(_ isTerminating: Bool) {
            self.isTerminating = isTerminating
            if !isTerminating {
                restoreCoordinator.resumeDispatchForTesting()
                terminationWindowSnapshot.removeAll()
            }
        }

        /// Opaque instance-allocator state, so a test can seed exact numbering from an empty
        /// allocator and then restore the process-wide history. Allocation policy is unchanged.
        struct InstanceAllocatorStateForTesting {
            fileprivate var next: [UUID: Int] = [:]
            fileprivate var assigned: [Int: (workspaceID: UUID, number: Int)] = [:]
            fileprivate var history: [Int: [UUID: Int]] = [:]
            fileprivate var restored: [UUID: [Int]] = [:]
            fileprivate var claims: [Int: WorkspaceInstanceAssignment] = [:]

            init() {}
        }

        /// Seeds instance numbers from `snapshot` exactly as session restore does.
        func preseedInstanceNumberStateForTesting(from snapshot: WindowSessionSnapshot?) {
            preseedInstanceNumberState(from: snapshot)
        }

        func setUnclaimedRestoreEntriesForTesting(_ entries: [WindowSessionEntry]) {
            legacyTestUnclaimedRestoreEntries = entries.isEmpty ? nil : entries
        }

        /// Installs `state` (empty by default) and returns the state it replaced.
        @discardableResult
        func replaceInstanceAllocatorStateForTesting(
            _ state: InstanceAllocatorStateForTesting = InstanceAllocatorStateForTesting()
        ) -> InstanceAllocatorStateForTesting {
            var previous = InstanceAllocatorStateForTesting()
            previous.next = nextInstanceNumberByWorkspace
            previous.assigned = assignedInstanceByWindowID
            previous.history = windowWorkspaceNumberHistory
            previous.restored = restoredInstanceNumbersByWorkspace
            previous.claims = restoredInstanceClaimsByWindowID
            nextInstanceNumberByWorkspace = state.next
            assignedInstanceByWindowID = state.assigned
            windowWorkspaceNumberHistory = state.history
            restoredInstanceNumbersByWorkspace = state.restored
            restoredInstanceClaimsByWindowID = state.claims
            return previous
        }
    #endif

    /// Cancels Combine subscriptions and clears state that could trigger updates during shutdown.
    private func cancellablesDuringTermination() {
        focusCancellables.removeAll()
        // Clear callbacks that might trigger view updates
        for window in allWindows {
            window.onFocusChanged = nil
        }
    }

    // MARK: - MCP Server Coordination

    /// Stops MCP servers in **all** windows (unconditionally).
    /// During teardown, "running" state can be stale; we just want tools off.
    func stopAllServers() async {
        let windows = isTerminating ? sceneHosts.compactMap(\.state) : allWindows
        await withTaskGroup(of: Void.self) { group in
            for window in windows {
                group.addTask { @MainActor in
                    await window.mcpServer.stopServer()
                }
            }
        }
    }

    /// Snapshot the existing host census before logout fences/auth teardown begin. A presented
    /// retained host participates once through its runtime owner, never through both adapters.
    static func managedCodexLogoutParticipants(
        presenters: [AgentModeViewModel], retainedHosts: [AgentSessionRuntimeHost]
    ) -> [any CodexManagedSessionShutdownParticipant] {
        let retainedIDs = Set(retainedHosts.map(ObjectIdentifier.init))
        var seen: Set<ObjectIdentifier> = []
        var participants: [any CodexManagedSessionShutdownParticipant] = []
        for host in retainedHosts where seen.insert(ObjectIdentifier(host)).inserted {
            participants.append(host)
        }
        for presenter in presenters where !retainedIDs.contains(ObjectIdentifier(presenter.runtimeHost)) {
            if seen.insert(ObjectIdentifier(presenter.runtimeHost)).inserted { participants.append(presenter) }
        }
        return participants
    }

    func stopCodexSessionsAndSignOut() async -> CodexManagedAuthLogoutResult {
        let participants = await Self.managedCodexLogoutParticipants(
            presenters: allWindows.map(\.agentModeViewModel),
            retainedHosts: AgentSessionRuntimeStore.shared.w25RetainedExecutionHosts()
        )
        return await CodexManagedLogoutCoordinator.shared.stopSessionsAndSignOut(
            participants: participants,
            additionalTeardown: {
                await CodexModelPollingService.shared.suspendForManagedSignOut()
            },
            failedLogoutRecovery: {
                await CodexModelPollingService.shared.resumeAfterManagedAuthentication()
            }
        )
    }

    /// Shuts down all agent processes (Claude CLI, Codex app-server) across every window.
    /// Called during app termination to prevent orphaned child processes.
    /// Safe to call after `signalTermination()` — fences new work and joins provider/process
    /// teardown before MCP servers stop.
    func shutdownAllAgentSessions(oracleInvocations: OracleBackgroundInvocationRegistry? = nil) async {
        // Snapshot executable owners before any presenter close can clear membership. These
        // hosts include detached epochs that no longer occur in the presentation census.
        canonicalDeferredVisitTickets.removeAll()
        let store = agentRuntimeStore
        let shutdownPlan = await store.w25BeginFinalShutdownOfRetainedHosts()
        let retainedHostIDs = shutdownPlan.retainedHostIDs
        let hostShutdown = shutdownPlan.hostShutdown
        let oracleDrain = await (oracleInvocations ?? .shared).beginShutdown()
        _ = await OracleBackgroundInvocationRegistry.awaitDrain(oracleDrain, timeout: 2)
        closingWindowReferences.removeAll { $0.value == nil }
        let windows = deduplicatedWindows(
            terminationWindowSnapshot + allWindows + closingWindowReferences.compactMap(\.value)
        )
        defer {
            terminationWindowSnapshot.removeAll()
            preparedOversightConsentPairs.removeAll()
            let observations = Array(preparedOversightRunObservations.values)
            preparedOversightRunObservations.removeAll()
            if !observations.isEmpty {
                Task { for observation in observations {
                    await observation.invalidate()
                } }
            }
            preparedOversightPendingVisits.removeAll()
            preparedOversightPreparationInFlight.removeAll()
            preparedOversightUIVisits.removeAll()
            preparedOversightCleanupTask?.cancel()
            preparedOversightCleanupTask = nil
        }
        let participatingWindowIdentities = Set(windows.map(ObjectIdentifier.init))

        // The strong snapshot owns every participant until both shutdown paths have joined.
        await withTaskGroup(of: Void.self) { group in
            for window in windows {
                group.addTask { @MainActor [window] in
                    await window.contextBuilderAgentViewModel.shutdownForAppTermination()
                    if !retainedHostIDs.contains(ObjectIdentifier(window.agentModeViewModel.runtimeHost)) {
                        await window.agentModeViewModel.retireRuntimeForClosingOrQuit()
                    }
                }
            }
        }
        // One shared two-second host deadline, not a fresh budget for each controller/window.
        // Timed-out producers and their original hosts remain retained by the canonical store.
        _ = await hostShutdown.value
        // Providers get no longer than that. Unfinished saves do, up to the quit deadline.
        await store.w25FinishRetainedDrainSavesForQuit()
        // Quit's first write started before this. It can miss the last edit and text returned since.
        await AgentUnsentTextStore.shared.flushAll()
        closingWindowReferences.removeAll { reference in
            guard let window = reference.value else { return true }
            return participatingWindowIdentities.contains(ObjectIdentifier(window))
        }
        // Stop dedicated CLI model polling so background refreshes cannot race shutdown.
        await CodexModelPollingService.shared.shutdown()
        await OpenCodeACPModelPollingService.shared.shutdown()
        await CursorACPModelPollingService.shared.shutdown()
        await GrokBuildACPModelPollingService.shared.shutdown()
    }

    private func deduplicatedWindows(_ windows: [WindowState]) -> [WindowState] {
        var seenWindowIdentities: Set<ObjectIdentifier> = []
        return windows.filter { window in
            seenWindowIdentities.insert(ObjectIdentifier(window)).inserted
        }
    }

    // MARK: - Instance Number Management

    private func reserveRestoredInstanceNumber(windowID: Int, entry: WindowSessionEntry) {
        guard let workspaceID = entry.workspaceID,
              let number = entry.workspaceInstanceNumber,
              var available = restoredInstanceNumbersByWorkspace[workspaceID],
              let index = available.firstIndex(of: number)
        else { return }
        available.remove(at: index)
        restoredInstanceNumbersByWorkspace[workspaceID] = available
        restoredInstanceClaimsByWindowID[windowID] = WorkspaceInstanceAssignment(workspaceID: workspaceID, number: number)

        // If the window already activated the matching workspace before the session entry
        // arrived, reconcile its claimed instance number now (no new switch callback will fire).
        guard let state = window(withID: windowID), !state.isClosing,
              let workspace = state.workspaceManager.activeWorkspace, workspace.id == workspaceID,
              let previous = assignedInstanceByWindowID[windowID], previous.workspaceID == workspaceID,
              previous.number != number, !state.workspaceManager.isSwitchingWorkspace,
              state.workspaceManager.activeWorkspaceSwitch == nil,
              let assigned = recordWorkspaceSwitch(forWindowID: windowID, to: workspace),
              !state.isClosing, window(withID: windowID) === state
        else { return }
        state.setWorkspaceInstanceAssignment(.init(workspaceID: workspaceID, number: assigned))
    }

    /// Records that a window switched to a given workspace and assigns a new sticky instance number.
    /// Returns the assigned number, or nil if workspace is nil.
    @discardableResult
    func recordWorkspaceSwitch(
        forWindowID windowID: Int,
        to workspace: WorkspaceModel?,
        consumeRestoredNumbers: Bool = true
    ) -> Int? {
        // Skip during termination to prevent observation crashes
        guard !isTerminating else { return nil }

        // Preserve previous assignment in history (for reclaim) and clear current assignment
        if let prev = assignedInstanceByWindowID[windowID] {
            var perWS = windowWorkspaceNumberHistory[windowID] ?? [:]
            perWS[prev.workspaceID] = prev.number
            windowWorkspaceNumberHistory[windowID] = perWS
            assignedInstanceByWindowID.removeValue(forKey: windowID)
            // Switching away ends this window's live bindings for the previous workspace. Scope the
            // revocation to this window so another window still on that workspace keeps its links.
            if prev.workspaceID != workspace?.id {
                invalidateAgentSessionLinks(forWindowID: windowID, leavingWorkspaceID: prev.workspaceID)
            }
        }

        guard let ws = workspace else {
            NotificationCenter.default.post(
                name: .repoPromptWindowInstanceNumberDidChange,
                object: nil,
                userInfo: ["windowID": windowID, "number": NSNull()]
            )
            return nil
        }

        let wsID = ws.id
        // Release before reserving numbers, and only on this window's first visit to the workspace.
        if windowWorkspaceNumberHistory[windowID]?[wsID] == nil {
            restoreCoordinator.releaseHeldEntry(workspaceID: wsID)
        }
        let occupiedNumbers = Set(assignedInstanceByWindowID.values.lazy.filter { $0.workspaceID == wsID }.map(\.number))
        var reservedNumbers = Set(
            effectiveUnclaimedRestoreEntries.lazy.filter { $0.workspaceID == wsID }.compactMap(\.workspaceInstanceNumber)
        )
        reservedNumbers.formUnion(
            restoredInstanceClaimsByWindowID.values.lazy.filter { $0.workspaceID == wsID }.map(\.number)
        )
        let unavailableNumbers = occupiedNumbers.union(reservedNumbers)

        let assignedNumber: Int
        if let claim = restoredInstanceClaimsByWindowID[windowID], claim.workspaceID == wsID,
           !occupiedNumbers.contains(claim.number)
        {
            assignedNumber = claim.number
        } else if let remembered = windowWorkspaceNumberHistory[windowID]?[wsID],
                  !unavailableNumbers.contains(remembered),
                  consumeRestoredNumbers || restoredInstanceNumbersByWorkspace[wsID]?.contains(remembered) != true
        {
            assignedNumber = remembered
        } else if consumeRestoredNumbers,
                  var restored = restoredInstanceNumbersByWorkspace[wsID],
                  let availableIndex = restored.firstIndex(where: { !unavailableNumbers.contains($0) })
        {
            assignedNumber = restored.remove(at: availableIndex)
            restoredInstanceNumbersByWorkspace[wsID] = restored
        } else {
            var next = nextInstanceNumberByWorkspace[wsID] ?? 1
            while unavailableNumbers.contains(next) {
                guard next < Int.max else { return nil }
                next += 1
            }
            assignedNumber = next
        }

        let successor = assignedNumber < Int.max ? assignedNumber + 1 : Int.max
        nextInstanceNumberByWorkspace[wsID] = max(nextInstanceNumberByWorkspace[wsID] ?? 1, successor)
        assignedInstanceByWindowID[windowID] = (workspaceID: wsID, number: assignedNumber)

        NotificationCenter.default.post(
            name: .repoPromptWindowInstanceNumberDidChange,
            object: nil,
            userInfo: ["windowID": windowID, "number": assignedNumber]
        )
        return assignedNumber
    }

    /// Current assigned instance number for a given window ID, if any.
    func currentInstanceNumber(forWindowID windowID: Int) -> Int? {
        assignedInstanceByWindowID[windowID]?.number
    }

    /// Clears the instance assignment for a given window.
    func clearInstanceAssignment(forWindowID windowID: Int) {
        restoredInstanceClaimsByWindowID.removeValue(forKey: windowID)
        if let prev = assignedInstanceByWindowID.removeValue(forKey: windowID) {
            // Remember last number for reclaim (within this window's lifetime)
            var perWS = windowWorkspaceNumberHistory[windowID] ?? [:]
            perWS[prev.workspaceID] = prev.number
            windowWorkspaceNumberHistory[windowID] = perWS

            // Skip notifications during termination to prevent observation crashes
            guard !isTerminating else { return }

            NotificationCenter.default.post(
                name: .repoPromptWindowInstanceNumberDidChange,
                object: nil,
                userInfo: ["windowID": windowID, "number": NSNull()]
            )
        }
    }

    /// Computes a display name for the specified window, appending " (N)" when N ≥ 2.
    func displayName(for window: WindowState) -> String {
        guard let ws = window.workspaceManager.activeWorkspace else {
            return WindowTitleFormatter.defaultTitle
        }

        let base = ws.name
        if let n = currentInstanceNumber(forWindowID: window.windowID), n >= 2 {
            return "\(base) (\(n))"
        } else {
            return base
        }
    }
}

extension Notification.Name {
    /// Posted when a window's sticky instance number changes.
    /// userInfo: ["windowID": Int, "number": Int or NSNull()]
    static let repoPromptWindowInstanceNumberDidChange = Notification.Name("repoPromptWindowInstanceNumberDidChange")
}

extension WindowStatesManager: WorkspaceWindowRegistry {
    var workspaceWindowHosts: [any WorkspaceWindowHost] {
        allWindows
    }

    var registryWillChange: AnyPublisher<Void, Never> {
        objectWillChange.eraseToAnyPublisher()
    }
}

extension WindowStatesManager: SettingsProviderRuntimeHost {
    func configureRemoteGateway() {
        remoteGatewayController.configure(windowStatesManager: self)
    }
}
