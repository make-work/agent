import Cocoa
import Combine
import CoreSpotlight
import Darwin
import Logging
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptProcess
import RepoPromptSettingsCore
import Sparkle
import SwiftUI

private let appDelegateLog = Logger(label: "com.repoprompt.app.delegate")

#if DEBUG
    private var appDelegateDebugLoggingEnabled = false
    private func appDelegateDebugLog(_ message: @autoclosure () -> String) {
        guard appDelegateDebugLoggingEnabled else { return }
        print("[AppDelegate] \(message())")
    }
#else
    private func appDelegateDebugLog(_ message: @autoclosure () -> String) {}
#endif

@MainActor
class AppDelegate: NSObject, ObservableObject, NSApplicationDelegate {
    typealias GlobalMCPRegistrationOperation = @MainActor @Sendable () async throws -> Void
    typealias DomainRuntimeShutdownOperation = @Sendable () async -> Void
    private lazy var terminationCoordinator = AppTerminationCoordinator(
        freeze: { [unowned self] in freezeForTermination() },
        cleanup: { [unowned self] in await prepareForTermination() },
        requestTermination: {
            RunLoop.main.perform(inModes: [.common, .modalPanel]) { NSApp.terminate(nil) }
        }
    )
    private var remoteGatewayController: RemoteGatewayController?
    private var spotlightWindowIndexer: SpotlightWindowIndexer?
    private var spotlightRemoval: Task<Void, Never>?
    private var agentsMapLiveStateProjection: AgentsMapLiveStateProjection?
    private var agentsMapLiveStateObservations: Set<AnyCancellable> = []
    private lazy var optionalFeatures = OptionalFeatureReconciler(settings: .shared, manager: .shared, workers: [
        .mobileRemote: .init(start: { [unowned self] in startRemoteGateway() }, stop: { [unowned self] in
            remoteGatewayController?.stop()
        }),
        .spotlight: .init(start: { [unowned self] in startSpotlight() }, stop: { [unowned self] in stopSpotlight() }),
        .agentsMapLiveState: .init(start: { [unowned self] in
            guard !AppLaunchConfiguration.current.suppressesNonessentialLaunchSideEffects else { return }
            let manager = WindowStatesManager.shared
            let connection = AppDomainRuntimeComposition.agentsMapConnection
            let seed = Task { _ = await connection.state() }
            let writer = agentsMapLiveStateProjection ?? AgentsMapLiveStateProjection { [weak manager] in
                await seed.value
                var content = await manager?.captureAgentsMapLiveStateContent(observedOnly: true)
                content?.connectionTokenID = await connection.cachedTokenID
                return content
            }
            agentsMapLiveStateProjection = writer
            agentsMapLiveStateObservations = manager.observeAgentsMapLiveStateChanges { [weak writer] in
                writer?.markDirty()
            }
            writer.start()
        }, stop: { [unowned self] in
            agentsMapLiveStateObservations.removeAll()
            agentsMapLiveStateProjection?.stop()
        }),
        .operatorPresence: .init(start: { [unowned self] in
            WindowStatesManager.shared.operatorPresenceIndex.start(in: .shared)
            operatorPresenceMenu.start()
        }, stop: { [unowned self] in
            operatorPresenceMenu.stop()
            WindowStatesManager.shared.operatorPresenceIndex.stop()
        })
    ])
    private(set) lazy var backgroundProjects = BackgroundProjects(manager: .shared)
    private lazy var dockMenuController = DockMenuController(
        reopenBackgroundProject: { [unowned self] in backgroundProjects.reopen($0) }
    )
    private lazy var operatorPresenceMenu = OperatorPresenceMenuController(index: WindowStatesManager.shared.operatorPresenceIndex)
    /// The app delegate retains signal routing so its Dispatch sources remain active for the
    /// entire application lifetime.
    private lazy var terminationSignalRouter = AppTerminationSignalRouter(
        observer: DispatchTerminationSignalObserver()
    ) {
        // terminate: with .terminateLater spins a nested run loop. Run from a main-queue
        // callout it would hold the main queue, so the @MainActor work that replies never runs.
        RunLoop.main.perform(inModes: [.common]) {
            NSApp.terminate(nil)
        }
    }

    /// App startup owns one explicit registration attempt; readiness only observes it.
    private var domainRuntimeStartupTask: Task<Void, Never>?
    private(set) var domainRuntimeStartupFailureDescription: String?
    private var globalMCPRegistrationOperation: GlobalMCPRegistrationOperation = {
        try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
        try await WindowState.sharedMCPService.start()
    }

    private var domainRuntimeShutdownOperation: DomainRuntimeShutdownOperation = {
        _ = await AppDomainRuntimeComposition.shared.runtime.shutdown()
    }

    // MARK: - Global references

    let sparkleManager: SparkleUpdaterManager
    private let sparkleFeedDelegate: SparkleUpdateFeedDelegate
    private let sparkleVersionDisplay: SparkleVersionDisplay

    /// NEW: weak reference injected by `RepoPromptApp`
    weak var windowStatesManager: WindowStatesManager?

    /// Additional global toggles
    let debugMode: Bool = false

    static var appCounter = 0

    // MARK: - Init

    override init() {
        appDelegateDebugLog("Appcounter \(AppDelegate.appCounter)")
        AppDelegate.appCounter += 1

        // Evaluate Release admission before any preference write or updater setup.
        let admission = MakeWorkReleasePolicy.currentAdmission()
        SparkleUpdaterManager.cleanCorruptPreferences(admitted: admission.isAdmitted)

        // Initialize Sparkle updater (stopped until startUpdater() runs on admitted builds)
        let feedDelegate = SparkleUpdateFeedDelegate()
        sparkleFeedDelegate = feedDelegate
        let versionDisplay = SparkleVersionDisplay()
        sparkleVersionDisplay = versionDisplay
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: feedDelegate,
            userDriverDelegate: versionDisplay
        )
        sparkleManager = SparkleUpdaterManager(
            updaterController: updaterController,
            feedDelegate: feedDelegate,
            admission: admission
        )
        SparkleUpdaterManager.shared = sparkleManager

        // super.init
        super.init()
        feedDelegate.postponeInstallation = { [weak self] resume in
            self?.terminationCoordinator.postponeInstallation(resume: resume) ?? false
        }
    }

    // MARK: - Global MCP startup

    /// The production startup seam for process-owned application registrations.
    /// Repeated callers join the one app-lifetime attempt instead of retrying or logging.
    @discardableResult
    func startGlobalMCPServiceRegistration() -> Task<Void, Never> {
        if let domainRuntimeStartupTask { return domainRuntimeStartupTask }

        domainRuntimeStartupFailureDescription = nil
        let registrationOperation = globalMCPRegistrationOperation
        let task = Task { @MainActor [weak self, registrationOperation] in
            do {
                try await registrationOperation()
            } catch {
                let description = String(reflecting: error)
                self?.domainRuntimeStartupFailureDescription = description
                appDelegateLog.error("Global MCP domain service registration failed: \(description)")
            }
        }
        domainRuntimeStartupTask = task
        return task
    }

    // MARK: - NSApplicationDelegate

    private var activationTrace: WorkspaceRevealTrace?

    func applicationWillBecomeActive(_ notification: Notification) {
        let trace = WorkspaceRevealTrace()
        activationTrace = trace
        trace.mark(.willActivate)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        let trace = activationTrace ?? WorkspaceRevealTrace()
        activationTrace = nil
        trace.mark(.didActivate)
        trace.beforeWaiting(.activationBeforeWaiting)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let batch = WorkspaceRevealTrace()
        batch.mark(.delegate, fields: ["count": urls.count])
        let router = AppDeepLinkRouter.shared
        if !urls.isEmpty, MinibrainProfileBootstrap.pendingSetupTransaction != nil {
            AgentOnboardingPresentationCoordinator.shared.noteExplicitDestination()
        }
        let revealed = router.receiveOpenURLs(urls, trace: batch)
        batch.mark(.taskScheduled)
        Task(priority: revealed == nil ? .userInitiated : nil) { @MainActor in
            batch.mark(.taskEntry)
            var trace = batch
            let manager = WindowStatesManager.shared
            await Self.forwardOpenURLs(urls) { url in
                trace.mark(.itemStart)
                await router.route(url: url, preferredLegacyWindow: nil, trace: trace, revealed: revealed)
                trace.mark(.itemEnd)
                trace.advance()
            }
            AppWindowOpener.shared.requestWindowForQueuedURLs(in: manager)
        }
    }

    static func forwardOpenURLs(_ urls: [URL], route: (URL) async -> Void) async {
        for url in urls {
            await route(url)
        }
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        Self.handleSpotlightUserActivity(userActivity, router: AppDeepLinkRouter.shared)
    }

    @discardableResult
    static func handleSpotlightUserActivity(
        _ userActivity: NSUserActivity,
        router: AppDeepLinkRouter
    ) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              let itemID = SpotlightWindowItemID(rawValue: identifier)
        else {
            return false
        }
        if MinibrainProfileBootstrap.pendingSetupTransaction != nil {
            AgentOnboardingPresentationCoordinator.shared.noteExplicitDestination()
        }
        router.receiveSpotlightItem(itemID)
        return true
    }

    @objc private func finishedRestoringWindows(_ notification: Notification) {
        StartupPhaseLog.once(.nativeRestoreFinished)
        WindowStatesManager.shared.nativeRestorationFinished()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self, selector: #selector(finishedRestoringWindows(_:)),
            name: NSApplication.didFinishRestoringWindowsNotification, object: nil
        )
        #if DEBUG
            FontScalePerfDiagnostics.installDesignSystemHook()
            AgentTextDerivationPerfDiagnostics.installDesignSystemHook()
        #endif
        // The notification delegate must be installed before launch finishes so a click that launched
        // the app is delivered. This does not prompt for authorization (that stays in didFinishLaunching).
        NotificationService.shared.installDelegate()
        SettingsWindowCoordinator.shared.observePageRequests()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchConfiguration = AppLaunchConfiguration.current
        ProcessTermination.resetAppTerminationFastPath()
        terminationSignalRouter.install()

        if launchConfiguration.isUITestSession {
            NSApp.setActivationPolicy(.regular)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        // Prevent crashes from broken pipes when a peer closes unexpectedly
        signal(SIGPIPE, SIG_IGN)

        AppearanceController.shared.applyFromGlobalSettings()

        // ───────────────────────────────────────────────────
        // Start the runtime and publish both application-scoped MCP services before
        // any connection can report a complete catalog. Readiness is observation-only.
        startGlobalMCPServiceRegistration()
        optionalFeatures.start()
        if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
            // Request notification authorization
            Task {
                await NotificationService.shared.requestAuthorization()
            }

            // Validate Codex prompts on app launch (if previously installed)
            Task.detached(priority: .utility) {
                await MCPPromptValidationService.shared.validateCodexPromptsOnLaunch()
            }
        }

        #if DEBUG
            sparkleManager.startUpdater()
            if !launchConfiguration.suppressesNonessentialLaunchSideEffects {
                Task {
                    // Ensure the user-space CLI symlink is available for external tools
                    CLISymlinkManagerUserSpace.ensureLocalSymlink()
                }
            }
            return
        #else
            sparkleManager.startUpdater()

            ApplicationSecurity.startMonitoring()
            ApplicationSecurity.enableAntiDebugging()

            Task {
                CLISymlinkManagerUserSpace.ensureLocalSymlink()
            }
        #endif
    }

    // MARK: - Optional features

    private func startRemoteGateway() {
        WindowStatesManager.shared.configureRemoteGateway()
        let gateway = WindowStatesManager.shared.remoteGatewayController
        // Kept while the feature is off: a request that is still finishing can call back into it.
        remoteGatewayController = gateway
        // A failure stays on the Remote pane until the user retries.
        Task { try? await gateway.start() }
    }

    private func startSpotlight() {
        guard SpotlightWindowIndexer.isAvailable() else { return }
        let indexer = SpotlightWindowIndexer(windowStatesManager: .shared)
        spotlightWindowIndexer = indexer
        AppDeepLinkRouter.shared.onSpotlightStaleHit = { [weak indexer] itemID in
            indexer?.reconcileStaleHit(itemID)
        }
        indexer.start(after: spotlightRemoval)
    }

    private func stopSpotlight() {
        AppDeepLinkRouter.shared.onSpotlightStaleHit = nil
        guard let indexer = spotlightWindowIndexer else { return }
        spotlightWindowIndexer = nil
        spotlightRemoval = indexer.stop()
    }

    // MARK: - Application Lifecycle

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = dockMenuController.makeMenu()
        operatorPresenceMenu.addSubmenu(to: menu)
        return menu
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Self.shouldTerminateAfterLastWindowClosed(
            isBackgrounded: MCPBackgroundModeCoordinator.shared.isBackgrounded,
            internalHandoff: WindowStatesManager.shared.restoreCoordinator.internalHandoff
        )
    }

    /// Background projects keep the app alive even when idle. They also cover live session links:
    /// without a window, both endpoints of a link can only live in retained hosts.
    static func shouldTerminateAfterLastWindowClosed(
        isBackgrounded: Bool, internalHandoff: Bool = false, manager: WindowStatesManager? = nil
    ) -> Bool {
        let manager = manager ?? .shared
        return !internalHandoff && !isBackgrounded
            && !hasUnsettledAgentExecution(store: manager.agentRuntimeStore)
            && manager.backgroundProjects().isEmpty
    }

    /// Closing the last presenter is not Quit. A terminal run state does not acknowledge
    /// provider teardown, durable save, recovery, or release of the originating resources.
    static func hasUnsettledAgentExecution(store: AgentSessionRuntimeStore? = nil) -> Bool {
        if let store {
            return store.hasUnsettledAgentExecutionSnapshot
        }
        return AgentSessionRuntimeStore.sharedHasUnsettledAgentExecutionSnapshot()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return false }
        if MCPBackgroundModeCoordinator.shared.isBackgrounded {
            MCPBackgroundModeCoordinator.shared.restore()
            return true
        }
        backgroundProjects.reopenFromDock()
        // Handled here, so the system must not open a second window.
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationCoordinator.shouldTerminate {
            sender.reply(toApplicationShouldTerminate: true)
        }
    }

    private func freezeForTermination() {
        // A switch changed from here on must not start a worker that the steps below have stopped.
        optionalFeatures.freeze()
        // 1) Signal termination FIRST to prevent observation crashes.
        // This stops SwiftUI from trying to update views with deallocated objects
        // during the shutdown sequence (fixes EXC_BAD_ACCESS in ObservationRegistrar).
        WindowStatesManager.shared.signalTermination()
        GlobalSettingsStore.shared.freezeDeferredProfileSavesForTermination()
        ProcessTermination.beginAppTerminationFastPath()
        MCPBackgroundModeCoordinator.shared.resetForTermination()
        operatorPresenceMenu.stop()
        WindowStatesManager.shared.operatorPresenceIndex.stop()
        // Synchronous lock-backed oversight freeze, before any async teardown can run: quitting
        // closes every window, and an unfrozen bridge would treat that cascade as ordinary
        // lifecycle and delete exactly the saved oversight the next launch is supposed to restore.
        AgentSessionLinkRuntimeBridge.shared.freezeSendsForTermination()
        AppDeepLinkRouter.shared.cancelSpotlightNavigation()
        spotlightWindowIndexer?.freezeForTermination()
        agentsMapLiveStateObservations.removeAll()
        agentsMapLiveStateProjection?.freezeForTermination()
        remoteGatewayController?.stop()
    }

    private func prepareForTermination() async {
        async let profileSaveSettlement: Void = GlobalSettingsStore.shared.settleDeferredProfileSavesForTermination()
        async let unsentTextSettlement: Void = AgentUnsentTextStore.shared.flushAll()
        await WindowStatesManager.shared.persistFrozenWindowSession()

        // 2b) Bounded settlement of durable oversight transactions the user already started.
        // Bound settlement of admitted link decisions and their continuity outbox. Live Add/Stop
        // results are independent of saving; unacknowledged writes are not promised to survive quit.
        guard !Task.isCancelled else { return }
        await AgentSessionLinkRuntimeBridge.shared.settleIntentTransactions()
        // Scope authority was frozen synchronously above. Await its pending row saves, not a
        // final snapshot or clean-shutdown seal. Only acknowledged commits restore continuity.
        guard !Task.isCancelled else { return }
        let scopes = await AgentSessionLinkRuntimeBridge.shared.delegationScopes
        if await !(scopes.settleForTermination(timeout: 2)) {
            let status = await scopes.persistenceStatusMessage ?? "unacknowledged transactions remain"
            print("Overseer continuity unsettled at the two-second quit deadline: \(status)")
        }

        // 3) Shut down agent processes and MCP tools on the main actor WITHOUT blocking.
        // Kill Claude CLI and Codex app-server processes BEFORE stopping MCP servers,
        // so child processes are terminated and reaped rather than orphaned on quit.
        guard !Task.isCancelled else { return }
        await WindowStatesManager.shared.shutdownAllAgentSessions()
        guard !Task.isCancelled else { return }
        await WindowStatesManager.shared.stopAllServers()
        await shutdownDomainRuntimeForTermination()
        guard !Task.isCancelled else { return }
        await NotificationService.shared.prepareForTermination()
        await profileSaveSettlement
        await unsentTextSettlement
    }

    func applicationWillTerminate(_ notification: Notification) {
        print("Application is terminating...")

        optionalFeatures.freeze()
        // Repeat signals cannot recapture a session after teardown has begun.
        WindowStatesManager.shared.signalTermination()
        MCPBackgroundModeCoordinator.shared.resetForTermination()
        operatorPresenceMenu.stop()
        WindowStatesManager.shared.operatorPresenceIndex.stop()
        ProcessTermination.beginAppTerminationFastPath()
        // Idempotent and synchronous only. Correctness comes from the write-through store and the
        // bounded `.terminateLater` settlement above, never from work attempted here.
        AgentSessionLinkRuntimeBridge.shared.freezeSendsForTermination()
        AppDeepLinkRouter.shared.cancelSpotlightNavigation()
        spotlightWindowIndexer?.freezeForTermination()
        agentsMapLiveStateObservations.removeAll()
        agentsMapLiveStateProjection?.freezeForTermination()
        remoteGatewayController?.stop()
    }

    // MARK: - App Teardown

    private func shutdownDomainRuntimeForTermination() async {
        domainRuntimeStartupTask?.cancel()
        await domainRuntimeShutdownOperation()
    }

    func tearDown() async {
        // Put any global-level teardown logic here
        // e.g. flush analytics, etc.
        print("Application teardown completed")
    }
}

/// Operator presence in the menu bar and the Dock, so both actions work with no window open.
/// Building a menu reads no chats.
@MainActor
final class OperatorPresenceMenuController: NSObject {
    private let index: OperatorPresenceCoordinator
    private var statusItem: NSStatusItem?
    private var lastResult: String?
    /// Only the newest choice reports. A choice can still be reading hidden tabs when the next one settles.
    private var lastChoice: UInt64 = 0

    init(index: OperatorPresenceCoordinator) {
        self.index = index
        super.init()
    }

    func start() {
        setVisible(true)
    }

    func stop() {
        setVisible(false)
    }

    private func setVisible(_ isVisible: Bool) {
        lastResult = nil
        lastChoice += 1
        guard isVisible != (statusItem != nil) else { return }
        guard isVisible else {
            statusItem.map(NSStatusBar.system.removeStatusItem)
            statusItem = nil
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "person.wave.2", accessibilityDescription: "Operator Presence")
        item.button?.toolTip = "Operator Presence"
        item.menu = makeMenu()
        statusItem = item
    }

    func addSubmenu(to menu: NSMenu) {
        guard index.isActive else { return }
        let parent = NSMenuItem(title: "Operator Presence", action: nil, keyEquivalent: "")
        parent.submenu = makeMenu()
        menu.addItem(parent)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [("Set Here", #selector(back(_:))), ("Set Away", #selector(away(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if let lastResult {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: lastResult, action: nil, keyEquivalent: ""))
        }
        return menu
    }

    /// The Dock can send an action without its menu item.
    @objc private func back(_ sender: Any?) {
        perform(.here)
    }

    @objc private func away(_ sender: Any?) {
        perform(.away)
    }

    private func perform(_ state: OperatorPresenceState) {
        let action = index.performUIAction(state)
        lastChoice += 1
        Task { [choice = lastChoice] in
            let result = await action.value.summary(state)
            guard choice == lastChoice else { return }
            lastResult = result
            guard let statusItem else { return }
            statusItem.menu = makeMenu()
            statusItem.button?.toolTip = "Operator Presence: \(result)"
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: result])
        }
    }
}
