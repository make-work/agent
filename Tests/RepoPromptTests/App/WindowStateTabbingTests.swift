import AppKit
import Combine
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import SwiftUI
import XCTest

@MainActor
final class WindowStateTabbingTests: XCTestCase {
    func testShortcutReconciliationIgnoresWindowAndDetachedMenuChurnAndUsesLatestFileMenu() async {
        let center = NotificationCenter()
        let main = NSMenu(), windows = NSMenu(), file = NSMenu()
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windows
        let fileItem = main.addItem(withTitle: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        func closeItem(in menu: NSMenu) -> NSMenuItem {
            let item = menu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
            item.keyEquivalentModifierMask = .command
            return item
        }
        let native = closeItem(in: windows)
        let original = closeItem(in: file)
        var reads = 0
        let adapter = ManagedCloseMenuShortcut(notifications: center) {
            reads += 1
            return (main, windows)
        }
        defer { withExtendedLifetime(adapter) {} }
        center.post(name: NSMenu.didBeginTrackingNotification, object: windows)
        center.post(name: NSMenu.didChangeItemNotification, object: NSMenu())
        await nextMenuTurn()
        XCTAssertEqual(original.keyEquivalent, "w")

        reads = 0
        let replacement = NSMenu()
        let current = closeItem(in: replacement)
        for _ in 0 ..< 10 {
            center.post(name: NSMenu.didChangeItemNotification, object: replacement)
        }
        fileItem.submenu = replacement
        await nextMenuTurn()
        XCTAssertEqual(reads, 1, "One deferred lookup for the burst")
        XCTAssertEqual(current.keyEquivalent, "")
        XCTAssertEqual(original.keyEquivalent, "w")
        XCTAssertEqual(native.keyEquivalent, "w")
    }

    func testWindowCommandVisibilityPublishesOnlyEffectiveChanges() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Menu-\(UUID()).json")
        let settings = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        settings.setExperimentalCommandCenter(false, commit: false)
        let display = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay
        let item = CommandCenterMenuItem(settings: settings, display: display)
        var changes: [String?] = []
        let observation = item.$title.sink { changes.append($0) }
        defer { observation.cancel() }
        settings.setMCPAutoStart(!settings.mcpAutoStart(), commit: false)
        await nextMenuTurn()
        XCTAssertEqual(changes, [nil])
        settings.setExperimentalCommandCenter(true, commit: false)
        await nextMenuTurn()
        settings.setExperimentalCommandCenter(false, commit: false)
        await nextMenuTurn()
        XCTAssertEqual(changes, [nil, display.title("Command Center", for: .showCommandCenter), nil])
    }

    private func nextMenuTurn() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.default]) { continuation.resume() }
        }
    }

    func testAttachedMainWindowsShareAutomaticTabbingIdentity() async {
        let previousMCP = GlobalSettingsStore.shared.scalarPreferences.mcp
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.updateScalarPreferences(commit: false) { $0.mcp = previousMCP } }

        let firstState = WindowState()
        let secondState = WindowState()
        let firstWindow = makeTestWindow()
        let secondWindow = makeTestWindow()
        firstWindow.tabbingMode = .disallowed
        secondWindow.tabbingMode = .disallowed
        firstWindow.tabbingIdentifier = "test.first"
        secondWindow.tabbingIdentifier = "test.second"

        firstState.attachWindow(firstWindow)
        secondState.attachWindow(secondWindow)

        XCTAssertEqual(firstWindow.tabbingMode, .automatic)
        XCTAssertEqual(secondWindow.tabbingMode, .automatic)
        XCTAssertFalse(firstWindow.tabbingIdentifier.isEmpty)
        XCTAssertEqual(firstWindow.tabbingIdentifier, secondWindow.tabbingIdentifier)

        firstState.attachWindow(nil)
        secondState.attachWindow(nil)
        firstState.beginClose()
        secondState.beginClose()
        await firstState.tearDown()
        await secondState.tearDown()
    }

    func testAutoTabbedColdSiblingReconcilesOrderAndSelection() async throws {
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let host = WindowState(windowStatesManager: manager)
        let child = WindowState(openIntentOverride: .some(.restore(slotID: UUID())), windowStatesManager: manager)
        let first = makeTestWindow()
        let second = makeTestWindow()
        host.attachWindow(first)
        child.attachWindow(second)
        // Exercise placement after admission. An unrequested cold scene is discarded at registration.
        manager.allWindows = [host, child]
        host.restoredTabOrderIndex = 1
        first.addTabbedWindow(second, ordered: .above)
        let group = try XCTUnwrap(first.tabGroup)
        group.selectedWindow = second
        XCTAssertEqual(group.windows, [first, second])
        child.applyRestorePlacement(.init(tabHostWindowID: host.windowID, tabOrderIndex: 0))
        XCTAssertEqual(first.tabGroup?.windows, [second, first])
        XCTAssertTrue(first.tabGroup?.selectedWindow === first)
        manager.setTerminatingForTesting(true)
        for state in [child, host] {
            state.attachWindow(nil)
            state.beginClose()
            manager.unregisterWindowState(state)
            await state.tearDown()
        }
    }

    private func makeTestWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
    }
}

/// Guards the observation scope of the process-wide `WindowStatesManager`.
///
/// Every `objectWillChange` from the manager invalidates each view that observes it. Window roots
/// and menu commands only need the manager inside callbacks/actions, so observing it made every
/// window open/close re-evaluate all ~W window roots and the App commands.
@MainActor
final class WindowStatesManagerObservationScopeTests: XCTestCase {
    func testObservingWrapperDetectionFindsManagerSubscriptions() {
        // Positive control so the structural assertions below cannot pass vacuously.
        let probe = ObservingProbe(manager: WindowStatesManager.shared)
        XCTAssertEqual(observingManagerWrapperLabels(in: probe), ["_manager"])
    }

    func testWindowRootDoesNotObserveWindowStatesManager() {
        XCTAssertEqual(observingManagerWrapperLabels(in: WindowContentView()), [])
    }

    func testWorkspaceCommandsDoNotObserveWindowStatesManager() {
        let commands = WorkspaceCommands(windowStatesManager: WindowStatesManager.shared)
        XCTAssertEqual(observingManagerWrapperLabels(in: commands), [])
    }

    func testRegisteringWindowPublishesManagerChangeOnce() async throws {
        // Registration and unregistration persist the window session to Application Support. Only run
        // where the coordinated test runner has redirected HOME to a disposable sandbox, so a direct
        // `swift test` or Xcode run can never overwrite the user's real windowSessions.json.
        guard let sandboxRoot = ProcessInfo.processInfo.environment["REPOPROMPT_TEST_SANDBOX_ROOT"] else {
            throw XCTSkip("Requires the isolated test sandbox (run via ./conductor test)")
        }
        try XCTSkipUnless(
            WindowSessionStore.sessionFileURL().resolvingSymlinksInPath().path
                .hasPrefix(URL(fileURLWithPath: sandboxRoot).resolvingSymlinksInPath().path + "/"),
            "Window session storage is not redirected into the test sandbox"
        )

        let manager = WindowStatesManager.shared
        guard manager.pendingURLs.isEmpty else {
            return XCTFail("Precondition: no queued deep links to drain before registering")
        }

        let previousMCP = GlobalSettingsStore.shared.scalarPreferences.mcp
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = WindowState()
        let emissions = EmissionCounter()
        let subscription = manager.objectWillChange.sink { _ in emissions.count += 1 }

        manager.registerWindowState(window)

        subscription.cancel()
        GlobalSettingsStore.shared.updateScalarPreferences(commit: false) { $0.mcp = previousMCP }
        XCTAssertEqual(
            emissions.count,
            1,
            "Registering one window should publish exactly one manager change (the allWindows append)"
        )

        window.beginClose()
        await window.tearDown()
        manager.unregisterWindowState(window)
    }

    private func observingManagerWrapperLabels(in subject: Any) -> [String] {
        let observingPrefixes = ["SwiftUI.EnvironmentObject<", "SwiftUI.ObservedObject<", "SwiftUI.StateObject<"]
        return Mirror(reflecting: subject).children.compactMap { child in
            let typeName = String(reflecting: type(of: child.value))
            guard observingPrefixes.contains(where: { typeName.hasPrefix($0) }),
                  typeName.contains("WindowStatesManager")
            else { return nil }
            return child.label ?? typeName
        }
    }

    private struct ObservingProbe {
        @ObservedObject var manager: WindowStatesManager
    }

    private final class EmissionCounter {
        var count = 0
    }
}

/// #143 (chunk 3): the per-window "Enable MCP tools for this window" switch is part of the saved
/// window session. New windows still seed from the global default; restored windows use their own
/// saved value; neither path writes the global default.
@MainActor
final class WindowSessionMCPToolsPreferenceTests: XCTestCase {
    func testLegacySnapshotDecodesWithoutPreferenceAndExplicitValuesStayPerWindow() throws {
        let workspaceID = UUID()
        let legacy = """
        {"version":1,"windows":[
          {"windowKind":"standard","workspaceID":"\(workspaceID.uuidString)","isSystemWorkspace":false,"isEphemeral":false,"lastFocused":true}
        ]}
        """
        let decodedLegacy = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(legacy.utf8))
        XCTAssertNil(decodedLegacy.windows[0].mcpToolsEnabled)

        // Two windows on the same workspace may restore different values.
        let snapshot = WindowSessionSnapshot(version: 1, windows: [
            makeEntry(workspaceID: workspaceID, mcpToolsEnabled: true),
            makeEntry(workspaceID: workspaceID, mcpToolsEnabled: false),
            makeEntry(workspaceID: workspaceID, mcpToolsEnabled: nil)
        ])
        let roundTripped = try JSONDecoder().decode(WindowSessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(roundTripped.windows.map(\.mcpToolsEnabled), [true, false, nil])
    }

    func testRestoredEnabledPreferenceOverridesDisabledGlobalDefaultWithoutMutatingIt() async throws {
        let window = try await makeWindow(globalDefault: false)
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)

        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: true))
        try await waitUntil("restored preference enables tools") { window.mcpServer.windowToolsAreRequested }
        XCTAssertFalse(GlobalSettingsStore.shared.mcpAutoStart(), "Restoring a window never writes the global default")
    }

    func testRestoredDisabledPreferenceOverridesEnabledGlobalDefault() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileStore = GlobalSettingsFileStore(fileURL: directory.appendingPathComponent("globalSettings.json"))
        let window = try await makeWindow(globalDefault: GlobalSettingsStore(fileStore: fileStore).mcpAutoStart())
        try await waitUntil("global default seeds the new window") { window.mcpServer.windowToolsAreRequested }

        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: false))
        try await waitUntil("restored preference disables tools") { !window.mcpServer.windowToolsAreRequested }
        XCTAssertTrue(GlobalSettingsStore.shared.mcpAutoStart())
    }

    func testLegacyEntryWithoutPreferenceKeepsGlobalDefaultSeeding() async throws {
        let window = try await makeWindow(globalDefault: false)
        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: nil))
        // Give any (incorrect) transition a chance to run before asserting nothing changed.
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)
    }

    func testLiveSessionCaptureRecordsThisWindowsSwitch() async throws {
        let window = try await makeWindow(globalDefault: false)
        let workspace = WorkspaceModel(name: "Captured", repoPaths: [NSTemporaryDirectory()])
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.setWorkspaceInstanceAssignment(.init(workspaceID: workspace.id, number: 1))

        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, false)
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.sceneID, window.sceneID)

        _ = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, true)
        XCTAssertFalse(GlobalSettingsStore.shared.mcpAutoStart())
    }

    func testTerminationTeardownDoesNotOverwriteCapturedPreference() async throws {
        let window = try await makeWindow(globalDefault: false)
        let workspace = WorkspaceModel(name: "Captured", repoPaths: [NSTemporaryDirectory()])
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.setWorkspaceInstanceAssignment(.init(workspaceID: workspace.id, number: 1))
        _ = await window.mcpServer.setWindowToolsEnabled(true)

        // Same order as quit: the synchronous termination fence pins the preference, then
        // `stopAllServers()` disables every window's tools during async teardown.
        window.freezeMCPToolsPreferenceForTermination()
        await window.mcpServer.stopServer()
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)
        XCTAssertEqual(
            window.sessionCaptureCandidate().entry?.mcpToolsEnabled,
            true,
            "Quit teardown must not be persisted as the window's MCP tools choice"
        )

        // The `applicationWillTerminate` fallback re-signals termination; it must not re-pin.
        window.freezeMCPToolsPreferenceForTermination()
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, true)
    }

    // MARK: - Persistence follows the requested intent, not registration state

    func testEnablingPersistsIntentWhileRegistrationIsStillPending() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        let gate = RegistrationGate()
        defer { gate.release() }
        window.mcpServer.setAfterWindowToolRegistrationBeforeRetentionForTesting { [gate] in await gate.hold() }

        let enable = Task { await window.mcpServer.setWindowToolsEnabled(true) }
        try await waitUntil("registration is held") { gate.isHolding }
        XCTAssertFalse(window.mcpServer.windowToolsEnabled)
        XCTAssertEqual(captured.recorder.preferences, [true], "The intent change persists before registration completes")
        try await captured.waitForPersistedPreference(true)

        gate.release()
        _ = await enable.value
        XCTAssertEqual(captured.recorder.preferences, [true], "Registration completing is not a second user change")
    }

    func testFailedRegistrationStillPersistsTheRequestedSwitch() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        window.mcpServer.setWindowToolRegistrationFailureForTesting(TestRegistrationFailure())

        let registered = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertFalse(registered)
        XCTAssertFalse(window.mcpServer.windowToolsEnabled)
        XCTAssertTrue(window.mcpServer.windowToolsAreRequested)
        try await captured.waitForPersistedPreference(true)

        // Retrying the unchanged intent re-runs registration but is not a new change to persist.
        window.mcpServer.setWindowToolRegistrationFailureForTesting(nil)
        let retried = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertTrue(retried)
        XCTAssertEqual(captured.recorder.preferences, [true])
    }

    func testRapidOnThenOffWhileRegistrationIsGatedPersistsFinalIntent() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        let gate = RegistrationGate()
        defer { gate.release() }
        window.mcpServer.setAfterWindowToolRegistrationBeforeRetentionForTesting { [gate] in await gate.hold() }

        let enable = Task { await window.mcpServer.setWindowToolsEnabled(true) }
        try await waitUntil("registration is held") { gate.isHolding }
        // `windowToolsEnabled` stays false across both changes; the old sink saw nothing here.
        let disable = Task { await window.mcpServer.setWindowToolsEnabled(false) }
        try await waitUntil("disable intent recorded") { captured.recorder.preferences.count == 2 }
        XCTAssertEqual(captured.recorder.preferences, [true, false])
        // The debounced writer may coalesce both requests into one write of the final intent.
        try await captured.waitForPersistedPreference(false)

        gate.release()
        _ = await enable.value
        _ = await disable.value
        XCTAssertFalse(window.mcpServer.windowToolsEnabled)
        XCTAssertEqual(captured.recorder.preferences, [true, false])
    }

    func testRestoreAppliedBeforeAutoStartSeedingPersistsOnlyTheRestoredIntent() async throws {
        // No await between creating the window and applying the restore entry: the restore is
        // accepted before the auto-start seeding task runs.
        let window = try await makeWindow(globalDefault: true)
        let captured = try makeCapture(for: window)
        window.applyWindowRestoreEntry(makeEntry(workspaceID: UUID(), mcpToolsEnabled: false))

        try await waitUntil("the restored preference requested persistence") { !captured.recorder.preferences.isEmpty }
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        XCTAssertFalse(window.mcpServer.windowToolsAreRequested)
        XCTAssertEqual(captured.recorder.preferences, [false], "Global-default seeding is not a persisted per-window choice")
        try await captured.waitForPersistedPreference(false)
        XCTAssertTrue(GlobalSettingsStore.shared.mcpAutoStart(), "Restore never writes the global default")
    }

    func testTerminationTeardownDoesNotRequestPersistence() async throws {
        let captured = try await makeCapturedWindow()
        let window = captured.window
        _ = await window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertEqual(captured.recorder.preferences, [true])

        captured.manager.setTerminatingForTesting(true)
        defer { captured.manager.setTerminatingForTesting(false) }
        window.freezeMCPToolsPreferenceForTermination()
        await window.mcpServer.stopServer()
        XCTAssertEqual(captured.recorder.preferences, [true], "Quit teardown is not a user change")
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.mcpToolsEnabled, true)
    }

    func testClosingWindowDoesNotRequestPersistence() async throws {
        let captured = try await makeCapturedWindow()
        captured.window.beginClose()
        _ = await captured.window.mcpServer.setWindowToolsEnabled(true)
        XCTAssertEqual(captured.recorder.preferences, [], "A closing window's changes are not persisted")
    }

    // MARK: - Helpers

    @MainActor
    private final class PersistRequestRecorder {
        var entries: [WindowSessionEntry?] = []
        var preferences: [Bool?] {
            entries.map { $0?.mcpToolsEnabled }
        }
    }

    @MainActor
    private final class RegistrationGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isHolding = false

        func hold() async {
            guard !released else { return }
            isHolding = true
            await withCheckedContinuation { continuation = $0 }
            isHolding = false
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private struct TestRegistrationFailure: Error {}

    /// A window registered with a test-owned manager whose real `persistWindowSession` path writes
    /// to a temporary session file, plus a recorder of every persistence request.
    @MainActor
    private struct CapturedWindow {
        let window: WindowState
        let manager: WindowStatesManager
        let recorder: PersistRequestRecorder
        let sessionFileURL: URL

        func waitForPersistedPreference(_ expected: Bool, timeout: TimeInterval = 10) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            var last: Bool??
            while Date() < deadline {
                if let data = try? Data(contentsOf: sessionFileURL),
                   let snapshot = try? JSONDecoder().decode(WindowSessionSnapshot.self, from: data)
                {
                    last = snapshot.windows.first?.mcpToolsEnabled
                    if last == expected { return }
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTFail("Session file never recorded mcpToolsEnabled=\(expected); last=\(String(describing: last))")
        }
    }

    private var testOwnedManagers: [WindowStatesManager] = []

    private func makeCapture(for window: WindowState) throws -> CapturedWindow {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sessionFileURL = directory.appendingPathComponent("windowSessions.json")
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: sessionFileURL)
        testOwnedManagers.append(manager)
        window.windowStatesManager = manager
        manager.registerWindowState(window)
        let recorder = PersistRequestRecorder()
        window.mcpToolsPersistRequestObserverForTesting = { [recorder] in recorder.entries.append($0) }
        addTeardownBlock { @MainActor in
            window.mcpServer.setAfterWindowToolRegistrationBeforeRetentionForTesting(nil)
            window.mcpServer.setWindowToolRegistrationFailureForTesting(nil)
            manager.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: directory)
        }
        return CapturedWindow(window: window, manager: manager, recorder: recorder, sessionFileURL: sessionFileURL)
    }

    /// A window on a real (non-system) workspace, so session capture produces a live entry.
    private func makeCapturedWindow(globalDefault: Bool = false) async throws -> CapturedWindow {
        let window = try await makeWindow(globalDefault: globalDefault)
        let workspace = WorkspaceModel(name: "Captured", repoPaths: [NSTemporaryDirectory()])
        await window.workspaceManager.awaitInitialized()
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.setWorkspaceInstanceAssignment(.init(workspaceID: workspace.id, number: 1))
        return try makeCapture(for: window)
    }

    private func makeWindow(globalDefault: Bool) async throws -> WindowState {
        let previousMCP = GlobalSettingsStore.shared.scalarPreferences.mcp
        GlobalSettingsStore.shared.setMCPAutoStart(globalDefault, commit: false)
        let window = WindowState()
        addTeardownBlock { @MainActor in
            _ = await window.mcpServer.setWindowToolsEnabled(false)
            window.beginClose()
            await window.tearDown()
            GlobalSettingsStore.shared.updateScalarPreferences(commit: false) { $0.mcp = previousMCP }
        }
        return window
    }

    private func makeEntry(workspaceID: UUID, mcpToolsEnabled: Bool?) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: .standard,
            workspaceID: workspaceID,
            workspaceName: "Saved",
            isSystemWorkspace: false,
            isEphemeral: false,
            primaryRepoPath: nil,
            lastFocused: true,
            workspaceInstanceNumber: 1,
            mcpToolsEnabled: mcpToolsEnabled
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                return XCTFail("Timed out waiting for: \(description)")
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

@MainActor
final class WindowOperatorPresenceTests: XCTestCase {
    private let workspaceID = UUID()
    private let tabID = UUID()

    private func pane(_ sessionID: UUID, generation: UUID = UUID()) -> AgentTranscriptPaneTarget {
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: workspaceID, activationEpoch: 1)
        let binding = AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: sessionID, generation: generation, workspaceID: workspaceID)
        return .init(owner: .owner(owner), tabID: tabID, sessionActivationGeneration: 1, scope: .init(
            owner: owner, tabID: tabID, sessionIdentity: ObjectIdentifier(self), binding: binding, bindingTransitionGeneration: 1
        ))
    }

    func testClockReadsExpireAtRefreshedDeadlineWithoutWaitingForTimerDelivery() {
        var now = ContinuousClock.now
        let presence = WindowOperatorPresence(index: .init(), now: { now })
        presence.install(windowID: 1, pane: pane(UUID()))
        XCTAssertEqual(presence.state, "away")
        presence.setHere(true)
        let generation = presence.generation
        now += .seconds(60)
        presence.renewHere()
        XCTAssertEqual(presence.generation, generation, "Re-announcing must not cancel a reserved launch")
        now += .seconds(1499)
        XCTAssertEqual(presence.state, "here")
        presence.focusGained(userInitiated: true, autoHere: true, restoring: false, navigating: false)
        XCTAssertEqual(presence.generation, generation, "Refocus must not invalidate an in-flight Announce")
        now += .seconds(1499)
        XCTAssertEqual(presence.state, "here")
        now += .seconds(1)
        XCTAssertEqual(presence.state, "away")
        XCTAssertEqual(presence.generation, generation, "Inspection must not mutate the expired lease")
        presence.clear()
    }

    func testClearingPresentationCancelsTheScheduledExpiry() async {
        let now = ContinuousClock.now
        let cancelled = expectation(description: "Expiry cancelled on teardown")
        let presence = WindowOperatorPresence(index: .init(), now: { now }, sleep: { deadline in
            XCTAssertEqual(deadline, now + .seconds(1500))
            if Task.isCancelled { cancelled.fulfill() }
            try Task.checkCancellation()
        })
        presence.install(windowID: 1, pane: pane(UUID()))
        presence.setHere(true)
        // Both mutations are synchronous on the main actor, before the task gets its turn.
        presence.clear()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertNil(presence.target)
    }

    func testMinimizeRevokesTargetAndRestoreReindexesAway() {
        let index = WindowOperatorPresence.Index()
        let presence = WindowOperatorPresence(index: index)
        let session = UUID()
        let original = pane(session)
        presence.install(windowID: 1, pane: original)
        presence.setHere(true)
        let pending = presence.generation
        presence.miniaturizationChanged(NSWindow.didMiniaturizeNotification) { XCTFail("Minimize must not redisplay") }
        XCTAssertNil(index.uniqueWindow(for: session))
        XCTAssertNil(presence.target)
        XCTAssertEqual(presence.state, "away")
        presence.miniaturizationChanged(NSWindow.didDeminiaturizeNotification) {
            presence.install(windowID: 1, pane: original)
        }
        XCTAssertEqual(index.uniqueWindow(for: session), 1)
        presence.composerFinished(.submitted, manualGeneration: pending)
        XCTAssertEqual(presence.state, "away")
    }

    func testOnlyOptedInUserFocusRefreshesHere() {
        let presence = WindowOperatorPresence(index: .init())
        presence.install(windowID: 1, pane: pane(UUID()))
        let original = presence.generation
        presence.focusGained(userInitiated: true, autoHere: false, restoring: false, navigating: false)
        presence.focusGained(userInitiated: true, autoHere: true, restoring: true, navigating: false)
        presence.focusGained(userInitiated: true, autoHere: true, restoring: false, navigating: true)
        presence.focusGained(userInitiated: false, autoHere: true, restoring: false, navigating: false)
        XCTAssertEqual(presence.generation, original)
        XCTAssertEqual(presence.state, "away")
        presence.focusGained(userInitiated: true, autoHere: true, restoring: false, navigating: false)
        XCTAssertEqual(presence.state, "here")
        presence.clear()
    }

    func testNativeFocusRequiresTargetedPointerOrWindowCycleNotProgrammaticReveal() throws {
        XCTAssertFalse(WindowOperatorPresence.isUserFocus(nil, windowNumber: 1), "Remote/deep-link reveal has no user event")
        for type in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 1,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            XCTAssertTrue(WindowOperatorPresence.isUserFocus(click, windowNumber: 1))
            XCTAssertFalse(WindowOperatorPresence.isUserFocus(click, windowNumber: 2))
        }
        func key(_ text: String, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 2, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 50
            ))
        }
        XCTAssertTrue(try WindowOperatorPresence.isUserFocus(key("`", .command), windowNumber: 1))
        XCTAssertTrue(try WindowOperatorPresence.isUserFocus(key("~", [.command, .shift]), windowNumber: 1))
        XCTAssertFalse(try WindowOperatorPresence.isUserFocus(key("`", []), windowNumber: 1))
        XCTAssertFalse(try WindowOperatorPresence.isUserFocus(key("m", .command), windowNumber: 1))
        XCTAssertFalse(try WindowOperatorPresence.isUserFocus(key("`", .command), windowNumber: 2))
    }

    func testDuplicateDisplayIsAmbiguousUntilReplacementOrTeardown() {
        let index = WindowOperatorPresence.Index()
        let first = WindowOperatorPresence(index: index)
        let second = WindowOperatorPresence(index: index)
        let original = UUID(), replacement = UUID()
        first.install(windowID: 1, pane: pane(original))
        XCTAssertEqual(index.uniqueWindow(for: original), 1)
        second.indexDisplay(windowID: 2, sessionID: original)
        XCTAssertNil(second.target, "Shared readers are not interactive presence targets")
        XCTAssertNil(index.uniqueWindow(for: original))
        second.clear()
        XCTAssertEqual(index.uniqueWindow(for: original), 1)
        second.install(windowID: 2, pane: pane(original))
        XCTAssertNil(index.uniqueWindow(for: original))
        second.setHere(true)
        second.install(windowID: 2, pane: pane(replacement))
        XCTAssertEqual(second.state, "away")
        XCTAssertEqual(index.uniqueWindow(for: original), 1)
        XCTAssertEqual(index.uniqueWindow(for: replacement), 2)
        first.clear()
        second.install(windowID: 2, pane: .unresolved)
        XCTAssertNil(index.uniqueWindow(for: original))
        XCTAssertNil(index.uniqueWindow(for: replacement))
        XCTAssertNil(second.target)
    }

    func testOnlyAcceptedDirectInputRefreshesAndLateCompletionCannotUndoAwayOrRebind() {
        let presence = WindowOperatorPresence(index: .init())
        let session = UUID()
        let original = pane(session)
        presence.install(windowID: 1, pane: original)
        let initial = presence.generation
        presence.composerFinished(.submitted, manualGeneration: nil)
        presence.composerFinished(.blocked(message: "refused"), manualGeneration: initial)
        XCTAssertEqual(presence.state, "away")
        presence.composerFinished(.submitted, manualGeneration: initial)
        presence.install(windowID: 1, pane: original)
        XCTAssertEqual(presence.state, "here")
        let pending = presence.generation
        presence.setHere(false)
        presence.composerFinished(.submitted, manualGeneration: pending)
        XCTAssertEqual(presence.state, "away")
        let beforeRebind = presence.generation
        let previousTarget = presence.target
        presence.install(windowID: 1, pane: pane(session))
        XCTAssertNotEqual(presence.target?.presentationGeneration, previousTarget?.presentationGeneration)
        presence.composerFinished(.submitted, manualGeneration: beforeRebind)
        XCTAssertEqual(presence.state, "away")
        presence.clear()
        presence.setHere(true)
        XCTAssertNil(presence.target)
        XCTAssertEqual(presence.state, "away")
    }
}
