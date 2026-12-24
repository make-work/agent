import AppKit
import Darwin
import Foundation
import Logging
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptProcess
import RepoPromptProviderQuota
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceCore
import Sparkle
import SwiftUI

struct RepoPromptFileLogHandler: LogHandler {
    private let stream: FileHandle
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .info

    init(label: String) {
        stream = FileHandle.standardError
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level,
        message: Logger.Message,
        metadata explicitMetadata: Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        guard level >= logLevel else { return }
        let text = renderMessage(message, metadata: explicitMetadata)
        if let data = (text + "\n").data(using: .utf8) {
            try? stream.write(contentsOf: data)
        }
    }

    private func renderMessage(_ message: Logger.Message, metadata explicitMetadata: Logger.Metadata?) -> String {
        var parts = [message.description]
        let merged = mergedMetadata(explicitMetadata)
        if !merged.isEmpty {
            parts.append(merged)
        }
        return parts.joined(separator: " ")
    }

    private func mergedMetadata(_ explicit: Logger.Metadata?) -> String {
        let combined = metadata.merging(explicit ?? [:]) { _, new in new }
        guard !combined.isEmpty else { return "" }
        return combined
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: " ")
    }
}

struct RepoPromptSwiftUIApp: App {
    init() {
        let appInitSpan = StartupPhaseLog.begin(.appInit)
        defer { appInitSpan.end() }
        LoggingSystem.bootstrap { label in
            var handler = RepoPromptFileLogHandler(label: label)
            #if DEBUG
                handler.logLevel = .debug
            #else
                handler.logLevel = .notice
            #endif
            return handler
        }
        // Do not initialize settings-backed references before the state boundary
        // check (stored-property default initializers run before this init body).
        versionManager = VersionManager()
        fontScale = FontScaleManager.shared
        // Avoid process-killing SIGPIPE when the child closes stdin while we're still writing.
        signal(SIGPIPE, SIG_IGN)

        // Pre-warm date formatter cache on a background thread to avoid blocking the main
        // thread with ICU locale processing (ulocimp_addLikelySubtags) on first render.
        Task.detached(priority: .utility) {
            MessageTimestampFormatter.warmUp()
        }

        // Start decoding the canonical MCP tool catalog early, off the main thread.
        MCPCanonicalToolSchemaCache.startPreparing()

        SentryTelemetryBootstrap.start()

        AgentSessionDataServiceAppIntegration.installHooks()
        AgentSessionDataService.shared.installRestorePerfRecorder(AppWorkspaceRestorePerfRecorder())
        AgentSessionDataService.shared.installPerfRecorder(AppAgentModePerfRecorder())
        AgentRunCoordinator.shared.installPerfRecorder(AppAgentModePerfRecorder())
        AIProviderFactory.installPerfRecorder(AppAgentModePerfRecorder())
        AgentSessionDeletionRegistry.shared.installRestorePerfRecorder(AppWorkspaceRestorePerfRecorder())
        AgentSessionLinkRuntimeBridge.shared.installRestorePerfRecorder(AppWorkspaceRestorePerfRecorder())

        ProcessDebugLogging.log(
            prefix: "MCPStartup",
            "RepoPromptApp.init scheduling ServerNetworkManager.start",
            flushStdout: true
        )
        Task.detached {
            SentryTelemetryBootstrap.addBreadcrumb(.appLifecycle, action: .appInitialized)
            ProcessDebugLogging.log(
                prefix: "MCPStartup",
                "RepoPromptApp.init start task running",
                flushStdout: true
            )
            do {
                await ServerNetworkManager.shared.installPerfRecorder(AppAgentModePerfRecorder())
                await ServerNetworkManager.shared.installCatalogDiagnosticsSink(AppAgentSessionLinkCatalogEventSink())
                await ServerNetworkManager.shared.installExecutionDiagnosticsSink(AppMCPToolExecutionEventSink())
                await ServerNetworkManager.shared.installPhaseRecorderFactory(AppMCPToolExecutionHandlerPhaseRecorderFactory())
                try await ServerController.shared.startServer()
                SentryTelemetryBootstrap.addBreadcrumb(.mcpBootstrap, action: .mcpServerStarted)
            } catch {
                ProcessDebugLogging.log(
                    prefix: "MCPStartup",
                    "MCP server startup failed before listener activation: \(String(reflecting: error))",
                    flushStdout: true
                )
            }
        }

        if !WindowStatesManager.shared.usesNativeWindowRestoration {
            UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        }

        if !AppLaunchConfiguration.current.suppressesWindowRestore {
            WindowStatesManager.shared.loadWindowRestoreSessionIfNeeded()
        }
    }

    /// Make sure we define AppDelegate first, so it's available in init
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    /// Global version manager for the entire app. Deliberately not observed on the root `App`
    /// struct so version updates never re-evaluate scenes or rebuild the menu bar.
    private let versionManager: VersionManager

    /// Tracks all WindowState objects across multiple windows (singleton).
    /// Deliberately not observed: the scene and commands only read it inside actions, and observing
    /// it here re-evaluated the whole App scene body on every window open/close. Computed rather than
    /// stored so the singleton is still first created after `init()` bootstraps logging/telemetry.
    private var windowStatesManager: WindowStatesManager {
        WindowStatesManager.shared
    }

    /// Root font scaling source passed into scene roots (observed inside window roots, not `App`).
    private let fontScale: FontScaleManager

    // MARK: - Body

    var body: some Scene {
        WindowGroup(id: "main", for: UUID.self) { requestID in
            // IMPORTANT: Each time a new SwiftUI window/scene is created,
            // we instantiate a fresh WindowContentView (and thus a new WindowState)
            MainWindowRoot(
                content: WindowContentView(sceneID: requestID),
                versionManager: versionManager,
                sparkleManager: appDelegate.sparkleManager,
                fontScale: fontScale
            )
        }
        .handlesExternalEvents(matching: [])
        // .windowStyle(.hiddenTitleBar)
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .commands {
            UpdateMenu(sparkleManager: appDelegate.sparkleManager)
            WindowMenuCommands(background: appDelegate.backgroundProjects)

            // Replace SwiftUI's automatic Cmd-N; otherwise it keeps reserving the key after a remap.
            MainWindowCommands()

            // macOS standard "Settings…" (⌘,) menu item
            AppSettingsCommands()
            OperatorPresenceCommands()

            // ➜ New File-menu commands (Save Workspace / Exit Workspace)
            WorkspaceCommands(windowStatesManager: windowStatesManager)

            CloseWindowCommands()

            CommandGroup(replacing: .help) {
                HelpMenu()
                    .environmentObject(versionManager)
            }
        }

        Window("Command Center", id: "command-center") {
            CommandCenterSceneRootView(fontScale: fontScale)
        }
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 1050, height: 700)
        // WindowMenuCommands supplies the remappable menu entry.
        .commandsRemoved()
    }
}

private struct AppSettingsCommands: Commands {
    @ObservedObject private var shortcutDisplay = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(shortcutDisplay.title("Settings…", for: .showAppSettings)) {
                GlobalKeyboardShortcutsCoordinator.shared.openSettings()
            }
        }
    }
}

private struct OperatorPresenceCommands: Commands {
    @AppStorage(SettingKeys.agentModeOperatorPresenceEnabled) private var isEnabled = false
    /// Redraws the hints when an assignment changes.
    @ObservedObject private var shortcutDisplay = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            if isEnabled {
                Menu("Operator Presence") {
                    Button(OperatorPresenceShortcut.title("I'm Back", .here)) { WindowStatesManager.shared.operatorPresenceIndex.perform(.here) }
                    Button(OperatorPresenceShortcut.title("I'm Away", .away)) { WindowStatesManager.shared.operatorPresenceIndex.perform(.away) }
                }
            }
        }
    }
}

private struct CloseWindowCommands: Commands {
    @ObservedObject private var shortcutDisplay = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    var body: some Commands {
        CommandGroup(before: .saveItem) {
            Button(shortcutDisplay.title("Close Window", for: .closeAppWindow)) {
                NSApplication.shared.keyWindow?.performClose(nil)
            }
        }
    }
}

private struct CommandCenterSceneRootView: View {
    @ObservedObject var fontScale: FontScaleManager

    var body: some View {
        CommandCenterRootView()
            .background { WindowAccessor { $0?.isRestorable = false } }
            .environmentObject(fontScale)
            .environment(\.font, fontScale.preset.font)
            .handlesExternalEvents(preferring: [], allowing: [])
    }
}

@MainActor
public enum RepoPromptApplication {
    enum MakeWorkImportRecoveryChoice: Equatable {
        case retry
        case continueWithoutImport
        case quit
    }

    private static var pendingWindowSessionLaunchMigration: WindowSessionLaunchMigration = .normal

    static func takeWindowSessionLaunchMigration() -> WindowSessionLaunchMigration {
        let disposition = pendingWindowSessionLaunchMigration
        pendingWindowSessionLaunchMigration = .normal
        return disposition
    }

    /// Opens the workspace chooser instead of saved windows, and keeps the saved windows that are not opened.
    static func protectSavedWindowsForThisLaunch() {
        pendingWindowSessionLaunchMigration = .protectedChooser
    }

    /// RepoPrompt CE's key. Only the import from its domain reads it here.
    private nonisolated static let customStorageImportKey = MCPFilesystemIdentity.repoPromptCE(.release).customStoragePreferenceKey

    nonisolated static let makeWorkImportKeys: [String] = [
        customStorageImportKey,
        AgentOnboardingGate.hasSeenOnboardingKey,
        SettingKeys.agentModeShowComposeTabsWithoutAgentSessions,
        WindowStatesManager.startupRestorePolicyDefaultsKey,
        WindowStatesManager.autoRestoreDefaultsKey
    ]

    nonisolated static func normalizeMakeWorkImportValues(
        _ raw: [String: Any]
    ) -> [String: MakeWorkDefaultsMigration.PreferenceValue] {
        var normalized: [String: MakeWorkDefaultsMigration.PreferenceValue] = [:]

        if let path = normalizedAbsoluteFilesystemPath(raw[customStorageImportKey]) {
            normalized[customStorageImportKey] = .string(path)
        }
        if let onboardingSeen = MakeWorkDefaultsMigration.exactBool(raw[AgentOnboardingGate.hasSeenOnboardingKey]) {
            normalized[AgentOnboardingGate.hasSeenOnboardingKey] = .bool(onboardingSeen)
        }
        if let showComposeTabs = MakeWorkDefaultsMigration.exactBool(raw[SettingKeys.agentModeShowComposeTabsWithoutAgentSessions]) {
            normalized[SettingKeys.agentModeShowComposeTabsWithoutAgentSessions] = .bool(showComposeTabs)
        }

        if let policy = WindowStatesManager.resolveStartupRestorePolicy(
            policyRawValue: raw[WindowStatesManager.startupRestorePolicyDefaultsKey] as? String,
            legacyAutoRestoreEnabled: MakeWorkDefaultsMigration.exactBool(raw[WindowStatesManager.autoRestoreDefaultsKey])
        ) {
            normalized[WindowStatesManager.startupRestorePolicyDefaultsKey] = .string(policy.rawValue)
            normalized[WindowStatesManager.autoRestoreDefaultsKey] = .bool(policy.restoresSavedWindows)
        }

        return normalized
    }

    nonisolated static func hasCoherentMakeWorkLocalRestorePair(_ domain: [String: Any]) -> Bool {
        let rawPolicy = domain[WindowStatesManager.startupRestorePolicyDefaultsKey]
        let rawLegacy = domain[WindowStatesManager.autoRestoreDefaultsKey]
        if rawPolicy == nil, rawLegacy == nil {
            return true
        }
        guard let policyRaw = rawPolicy as? String,
              let policy = WindowStartupRestorePolicy(rawValue: policyRaw),
              let legacyEnabled = MakeWorkDefaultsMigration.exactBool(rawLegacy)
        else {
            return false
        }
        return policy.restoresSavedWindows == legacyEnabled
    }

    private nonisolated static func normalizedAbsoluteFilesystemPath(_ raw: Any?) -> String? {
        guard let path = raw as? String,
              !path.isEmpty,
              path.hasPrefix("/"),
              !path.hasPrefix("//"),
              !path.utf8.contains(0)
        else {
            return nil
        }
        return path
    }

    private static var isAdmittedMakeWorkMigrationLaunch: Bool {
        #if DEBUG
            let isDebugBuild = true
        #else
            let isDebugBuild = false
        #endif
        let launch = AppLaunchConfiguration.current
        let isTestRun = AppLaunchConfiguration.isUnitTestProcess
            || Bundle.main.bundleURL.pathExtension == "xctest"
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCInjectBundleInto"] != nil
            || ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("-XCTest") })
            || NSClassFromString("XCTestCase") != nil
        return !isDebugBuild
            && !isTestRun
            && !launch.isUITestSession
            && !launch.suppressesWindowRestore
            && !launch.suppressesWindowPersistence
            && !launch.suppressesNonessentialLaunchSideEffects
    }

    static func runMakeWorkMigrationLoop(
        prepare: (_ isRetry: Bool) -> MakeWorkDefaultsMigration.PreparationResult,
        promptRecovery: (MakeWorkDefaultsMigration.Failure) -> MakeWorkImportRecoveryChoice,
        notifyRunOnlyDecline: () -> Void,
        terminate: () -> Void
    ) -> WindowSessionLaunchMigration? {
        var isRetry = false
        while true {
            switch prepare(isRetry) {
            case .normal:
                return .normal
            case let .inspectionDue(acknowledge):
                return .firstInspection(acknowledge: acknowledge)
            case .protectedChooser:
                return .protectedChooser
            case let .failed(failure, decline):
                switch promptRecovery(failure) {
                case .retry:
                    isRetry = true
                case .continueWithoutImport:
                    if !decline() {
                        notifyRunOnlyDecline()
                    }
                    return .protectedChooser
                case .quit:
                    terminate()
                    return nil
                }
            }
        }
    }

    private static func presentMakeWorkImportFailureAlert(
        _ failure: MakeWorkDefaultsMigration.Failure
    ) -> MakeWorkImportRecoveryChoice {
        let alert = NSAlert()
        alert.messageText = "Could not import RepoPrompt CE launch settings"
        let keySummary = failure.keys.isEmpty ? MakeWorkDefaultsMigration.markerKey : failure.keys.joined(separator: ", ")
        alert.informativeText = """
        Transfer stopped during stage “\(failure.stage.rawValue)” for keys: \(keySummary).
        Your RepoPrompt CE settings and saved window layout were not modified.

        Retry reloads preferences and attempts the transfer again.
        Continue Without Import opens the workspace chooser while keeping your saved window layout protected for this run.
        Quit closes the app without touching saved windows.
        """
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Continue Without Import")
        alert.addButton(withTitle: "Quit")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .retry
        case .alertSecondButtonReturn:
            return .continueWithoutImport
        default:
            return .quit
        }
    }

    private static func presentMakeWorkRunOnlyDeclineAlert() {
        let alert = NSAlert()
        alert.messageText = "Import opt-out applies to this run only"
        alert.informativeText = """
        Preferences could not be saved right now, so this choice applies only to this launch.
        Your saved window layout remains protected, and the next launch will check preferences again.
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func prepareMakeWorkDefaultsMigration() {
        let retryState = MakeWorkDefaultsMigration.RetryState()
        guard let disposition = runMakeWorkMigrationLoop(
            prepare: { isRetry in
                MakeWorkDefaultsMigration.prepare(
                    bundleIdentifier: Bundle.main.bundleIdentifier,
                    isAdmittedBuild: isAdmittedMakeWorkMigrationLaunch,
                    isMakeWorkSigned: { SecureKeyValueStorageFactory.isMakeWorkDeveloperIDSigned },
                    eligibleKeys: makeWorkImportKeys,
                    normalize: normalizeMakeWorkImportValues,
                    isLocalRestorePairCoherent: hasCoherentMakeWorkLocalRestorePair,
                    isRetry: isRetry,
                    retryState: retryState
                )
            },
            promptRecovery: presentMakeWorkImportFailureAlert,
            notifyRunOnlyDecline: presentMakeWorkRunOnlyDeclineAlert,
            terminate: { exit(EXIT_FAILURE) }
        ) else {
            return
        }
        pendingWindowSessionLaunchMigration = disposition
    }

    /// Reuse initialized debug state, importing production only into an empty profile.
    /// Failed preparation never opens app stores over a partial profile.
    private static func checkDebugStateBoundary() {
        var startEmpty = false
        while true {
            do {
                try DebugStateBootstrap.runIfNeeded(forceCleanSlate: startEmpty)
                return
            } catch {
                let cleanRequested = startEmpty || ProcessInfo.processInfo.arguments.contains(DebugStateBootstrap.cleanSlateArgument)
                let offerStartEmpty = !cleanRequested && DebugStateBootstrap.startEmptyCanRecover(from: error)
                let alert = NSAlert()
                alert.messageText = "Debug profile could not be opened"
                var details = "\(error.localizedDescription)\nProduction and prior debug state were preserved."
                if offerStartEmpty {
                    details += "\n\nRetry attempts another capture. If production changed during capture, a retry may succeed once its writes pause briefly."
                        + "\n\nStart Empty opens this launch with an isolated, empty debug profile. The current debug profile and"
                        + " its preferences are archived, not deleted, under “\(MCPFilesystemIdentity.current.debugRecoveryDirectoryName)”. Production state is"
                        + " never modified. Later launches keep this independent debug profile and any changes you make."
                }
                alert.informativeText = details
                alert.addButton(withTitle: "Quit")
                alert.addButton(withTitle: "Retry")
                if offerStartEmpty { alert.addButton(withTitle: "Start Empty") }
                switch alert.runModal() {
                case .alertSecondButtonReturn: continue
                case .alertThirdButtonReturn where offerStartEmpty: startEmpty = true
                default: exit(EXIT_FAILURE)
                }
            }
        }
    }

    private static func raiseDescriptorLimitAtLaunch() {
        var limits = rlimit()
        var maximum: Int32 = 0
        var size = MemoryLayout.size(ofValue: maximum)
        guard getrlimit(RLIMIT_NOFILE, &limits) == 0 else {
            NSLog("Unable to read RLIMIT_NOFILE (errno %d)", errno)
            return
        }
        guard sysctlbyname("kern.maxfilesperproc", &maximum, &size, nil, 0) == 0 else {
            NSLog("Unable to read kern.maxfilesperproc (errno %d)", errno)
            return
        }
        guard size == MemoryLayout<Int32>.size, maximum > 0 else {
            NSLog("Invalid kern.maxfilesperproc value. Keeping the current descriptor limit.")
            return
        }

        raiseDescriptorLimit(limits, kernelMaximum: maximum) { proposed in
            let status = setrlimit(RLIMIT_NOFILE, &proposed)
            if status != 0 { NSLog("Unable to raise RLIMIT_NOFILE (errno %d)", errno) }
            return status
        }
    }

    @discardableResult
    package nonisolated static func raiseDescriptorLimit(
        _ limits: rlimit,
        kernelMaximum: Int32,
        set: (inout rlimit) -> Int32
    ) -> Bool {
        guard kernelMaximum > 0 else { return false }
        let target = min(16384, limits.rlim_max, rlim_t(kernelMaximum))
        guard target > limits.rlim_cur else { return false }
        var proposed = limits
        proposed.rlim_cur = target
        return set(&proposed) == 0
    }

    private static func migrateEarlierDefaults() {
        let defaultsReport = BundleIdentityDefaultsMigration.migrateIfNeeded()
        let defaultsOutcome: IdentityTransitionDiagnosticEvent.Outcome = switch defaultsReport.outcome {
        case .skipped: .skipped
        case .alreadyCompleted: .alreadyCompleted
        case .migrated: .succeeded
        case .verificationFailed: .failed
        }
        IdentityTransitionDiagnostics.shared.record(
            subsystem: .defaultsMigration,
            stage: "pre-bootstrap",
            outcome: defaultsOutcome,
            recordStateCounts: [
                "copied": defaultsReport.copiedKeyCount,
                "preserved": defaultsReport.preservedKeyCount
            ]
        )

        prepareMakeWorkDefaultsMigration()
    }

    public static func main() {
        if let code = ClaudeCLIUsageCollector.runIfInvoked(arguments: ProcessInfo.processInfo.arguments) { exit(code) }
        if let code = AntigravityCLIUsageCollector.runIfInvoked(arguments: ProcessInfo.processInfo.arguments) { exit(code) }
        // Set the app's soft limit before the first HostResourceCapacity.baseline sample.
        raiseDescriptorLimitAtLaunch()
        // Before defaults migration, provider launch snapshots, property wrappers,
        // or any settings/session singleton can observe or normalize this profile.
        switch MCPFilesystemIdentity.current.product {
        case .repoPromptCE: Self.checkDebugStateBoundary()
        case .minibrainAgent: MinibrainProfileBootstrap.admitOrExit()
        }
        // A launch that is refused, or that waits for the user, is not a startup to time.
        let bootstrapSpan = StartupPhaseLog.begin(.bootstrap)
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        switch MCPFilesystemIdentity.current.product {
        case .repoPromptCE: Self.migrateEarlierDefaults()
        // Minibrain never reads another product's preferences at launch.
        case .minibrainAgent: break
        }

        // Capture after the defaults migration attempt because it may copy a persisted Codex
        // selection, but before bootstrap can create Settings or provider clients.
        CodexRuntimeAuthority.initializeLaunchSnapshot()

        SecureStorageIdentityMigrationBootstrap.prepareIfConfigured()
        GlobalSettingsStore.installProcessApplicationEventBridge()
        FileSystemAppIntegration.installHooks()
        VCSAppIntegration.installHooks()
        bootstrapSpan.end()
        RepoPromptSwiftUIApp.main()
    }
}
