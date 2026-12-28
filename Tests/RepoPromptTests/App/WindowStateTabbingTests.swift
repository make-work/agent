import AppKit
import Combine
import CoreSpotlight
import KeyboardShortcuts
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared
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

    func testSpotlightAndWorkspaceURLOpenOnlyTheirOwnUndrawnWindow() async throws {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let router = AppDeepLinkRouter(windowStatesManager: manager)
        let spotlight = try agentDetailScene(in: manager)
        let url = try agentDetailScene(in: manager)
        let sibling = try agentDetailScene(in: manager)
        for scene in [spotlight, url] {
            let tab = ComposeTabState(name: "Keep this tab")
            let model = WorkspaceModel(name: "Target", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
            await seedAgentDetailWorkspace(model, in: scene.state)
            XCTAssertTrue(scene.state.workspaceManager.isWorkspaceAvailableForWindowRestoration(model.id))
            XCTAssertTrue(scene.host.awaitsFirstShow)
        }
        let before = spotlight.state.promptManager.activeComposeTabID
        let hit = try SpotlightWindowItemID.window(
            sceneID: spotlight.host.sceneID, workspaceID: XCTUnwrap(spotlight.state.workspaceManager.activeWorkspaceID)
        )
        let result = await router.routeSpotlightItem(hit)
        XCTAssertEqual(result, .revealed)
        XCTAssertEqual(spotlight.state.promptManager.activeComposeTabID, before)
        XCTAssertFalse(spotlight.host.awaitsFirstShow)
        XCTAssertTrue(url.host.awaitsFirstShow)
        let id = try XCTUnwrap(url.state.workspaceManager.activeWorkspaceID)
        let link = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://workspace/open?workspace_id=\(id)"))
        let target = router.receiveOpenURLs([link], trace: .init())
        if target != nil { manager.workspaceNavigation.end(id) }
        XCTAssertTrue(target === url.state)
        XCTAssertFalse(url.host.awaitsFirstShow)
        for scene in [spotlight, url] {
            XCTAssertEqual(scene.window.restores, 1)
            XCTAssertEqual(scene.window.fronts, 1)
            XCTAssertTrue(scene.host.readyState === scene.state && scene.host.presented === scene.state)
            XCTAssertEqual(scene.host.materializationCount, 1)
        }
        XCTAssertTrue(sibling.host.awaitsFirstShow)
        XCTAssertEqual(sibling.window.restores + sibling.window.fronts, 0)
        XCTAssertEqual(manager.allWindows.count, 3)
    }

    func testTargetedWorkspaceApprovalRevealsOnlyLiveDestinationAndRemainsPending() async throws {
        let broker = WorkspaceApprovalManager.shared
        let client = "deferred-\(UUID())"
        try XCTSkipIf(broker.settings.shouldAutoApprove(operation: .addFolder, clientID: client))
        let target = try agentDetailScene(in: .shared)
        let sibling = try agentDetailScene(in: .shared)
        XCTAssertTrue(target.host.awaitsFirstShow)
        let request = WorkspaceApprovalRequest(
            clientID: client, operation: .addFolder, workspaceName: "Target", workspaceID: UUID(),
            folderPath: "/fixture/folder", windowID: target.host.windowID
        )
        let presented = expectation(description: "Target received approval")
        let token = broker.$pendingRequest.first { $0?.id == request.id }.sink { _ in presented.fulfill() }
        defer {
            token.cancel()
            broker.cancelPending(requestID: request.id)
        }
        let pending = Task { await broker.requestApproval(for: request) }
        await fulfillment(of: [presented], timeout: 5)
        XCTAssertEqual(broker.presentedTargetWindowID, target.host.windowID)
        XCTAssertEqual(broker.pendingRequest?.id, request.id)
        XCTAssertFalse(target.host.awaitsFirstShow)
        XCTAssertEqual(target.window.restores, 1)
        XCTAssertEqual(target.window.fronts, 1)
        XCTAssertTrue(sibling.host.awaitsFirstShow)
        XCTAssertEqual(sibling.window.restores + sibling.window.fronts, 0)
        guard broker.pendingRequest?.id == request.id else { return }
        broker.resolveApproval(requestID: request.id, respondingWindowID: target.host.windowID, allow: false)
        let result = await pending.value
        XCTAssertFalse(result.isApproved)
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

    private let suite = "WindowOperatorPresenceTests"
    private var carriers: [UUID: OperatorPresenceCoordinator.Carrier] = [:]
    /// What a hidden writer's canonical open-tab read returns, and when.
    private var proof: (isOpen: Bool, revision: UInt64)? = (true, 1)
    private var proofIsHeld = false
    private var proofsRead = 0
    private var isStashed = false
    private var suspended: Set<UUID> = []

    override func tearDown() {
        proofIsHeld = false
        UserDefaults.standard.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// The newest pane for a session is also its live writer.
    private func pane(
        _ sessionID: UUID, generation: UUID = UUID(), workspaceID: UUID? = nil, tabID: UUID? = nil, tabs: [UUID] = []
    ) -> AgentTranscriptPaneTarget {
        let workspaceID = workspaceID ?? self.workspaceID, tabID = tabID ?? self.tabID
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: workspaceID, activationEpoch: 1)
        let binding = AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: sessionID, generation: generation, workspaceID: workspaceID)
        carriers[sessionID] = .init(
            writer: .init(
                scopeID: workspaceID, incarnationID: tabID, workspaceID: workspaceID,
                restoration: .init(bindingIdentity: binding, bindingTransitionGeneration: 1)
            ),
            endpoint: .init(
                windowID: 1, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID,
                persistentBindingGeneration: generation, bindingTransitionGeneration: 1
            ),
            openTab: { [weak self] in
                while self?.proofIsHeld == true {
                    await Task.yield()
                }
                self?.proofsRead += 1
                return self?.proof
            }, stillCarriesOpenTab: { [weak self] in $0 <= 1 && self?.isStashed == false }, projectTabs: { tabs }
        )
        return .init(owner: .owner(owner), tabID: tabID, sessionActivationGeneration: 1, scope: .init(
            owner: owner, tabID: tabID, sessionIdentity: ObjectIdentifier(self), binding: binding, bindingTransitionGeneration: 1
        ))
    }

    private func waitForProofs(_ count: Int) async throws {
        try await AsyncTestWait.waitUntil("the hidden tab is read") { @MainActor in self.proofsRead == count }
    }

    private func makeIndex(
        sharing sessions: UUID..., in owner: WindowStatesManager? = nil, now: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) },
        authority: DomainAgentSessionLinkAuthority? = nil
    ) throws -> OperatorPresenceCoordinator {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(Dictionary(uniqueKeysWithValues: sessions.map { ($0.uuidString, "on") }), forKey: OperatorPresencePreferences.sessionModesKey)
        let authority = authority ?? makeAuthority()
        let index = OperatorPresenceCoordinator(defaults: defaults, now: now, sleep: sleep, grantCommit: {
            await authority.outboundGrantCommit(observerEndpoint: $0)
        }) { [weak self] in
            self?.suspended.contains($0) == true ? .suspended : self?.carriers[$0].map(OperatorPresenceCoordinator.Resolution.live) ?? .gone
        }
        index.start(in: owner)
        return index
    }

    #if DEBUG
        func testQueuedPresenceRefreshFinishesOnceWhenQuitStarts() async throws {
            let owner = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            let index = try OperatorPresenceCoordinator(defaults: XCTUnwrap(UserDefaults(suiteName: suite)))
            index.start(in: owner)
            defer { index.stop() }
            let presence = WindowOperatorPresence(index: index)
            // Quit in the same turn, before the queued writer lookup can run.
            presence.install(windowID: 1, pane: pane(UUID()))
            owner.setTerminatingForTesting(true)
            let refreshed = XCTestExpectation(description: "Queued presence refresh settled")
            var refreshes = 0
            let observation = presence.objectWillChange.sink {
                refreshes += 1
                if refreshes == 1 { refreshed.fulfill() }
            }
            defer { observation.cancel() }
            let result = await XCTWaiter.fulfillment(of: [refreshed], timeout: 3)
            XCTAssertEqual(result, .completed)
            // A recursive refresh queues its successor before publishing to the pane.
            await Task { @MainActor in }.value
            XCTAssertEqual(refreshes, 1)
        }
    #endif

    func testSwitchingPresenceOffLeavesNoMonitorAndOnRestoresOne() throws {
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let index = try makeIndex(in: owner)
        defer { index.stop() }
        let running = index.observations.count
        XCTAssertNotNil(index.inputMonitor)
        XCTAssertGreaterThan(running, 0)
        index.start(in: owner)
        XCTAssertEqual(index.observations.count, running, "A second start must not observe twice")

        index.stop()
        XCTAssertNil(index.inputMonitor)
        XCTAssertTrue(index.observations.isEmpty)
        XCTAssertTrue(index.records.isEmpty)

        index.start(in: owner)
        XCTAssertNotNil(index.inputMonitor)
        XCTAssertEqual(index.observations.count, running)
    }

    func testStatusPillShowsAnExcludedChatAsOffAndRejectsStaleActions() throws {
        let session = UUID()
        let index = try makeIndex()
        let presence = WindowOperatorPresence(index: index)
        let pill = AgentOperatorPresencePill(presence: presence, tabID: tabID)
        var displayed: WindowOperatorPresence? = presence
        let lookup: @MainActor (Int) -> WindowOperatorPresence? = { $0 == 1 ? displayed : nil }
        XCTAssertNil(pill.presentation(lookup: lookup))
        presence.install(windowID: 1, pane: pane(session))
        XCTAssertNil(AgentOperatorPresencePill(presence: presence, tabID: UUID()).presentation(lookup: lookup))

        let excluded = try XCTUnwrap(pill.presentation(lookup: lookup))
        XCTAssertNil(presence.effectiveState)
        XCTAssertEqual(excluded.status, "Not shared")
        XCTAssertEqual(excluded.systemImage, "person.slash")
        excluded.perform { $0.setHere(true) }
        XCTAssertEqual(presence.state, "away")
        excluded.perform { $0.setMode(.on) }
        let shared = try XCTUnwrap(pill.presentation(lookup: lookup))
        XCTAssertEqual(shared.status, "Away")
        XCTAssertEqual(shared.systemImage, "person.fill")
        XCTAssertEqual(shared.indicator.label, "My presence · Away")
        XCTAssertTrue(shared.indicator.showsSleepBadge)
        shared.perform { _ in index.performUIAction(.here) }
        let here = try XCTUnwrap(pill.presentation(lookup: lookup))
        XCTAssertEqual(here.status, "Here")
        XCTAssertEqual(here.systemImage, "person.fill")
        XCTAssertEqual(here.indicator.label, "My presence · Here")
        XCTAssertFalse(here.indicator.showsSleepBadge)

        displayed = nil
        XCTAssertNil(pill.presentation(lookup: lookup))
        shared.perform { _ in index.performUIAction(.away) }
        XCTAssertEqual(presence.state, "here", "A disabled or hidden pill cannot act")
        displayed = presence
        presence.install(windowID: 1, pane: pane(session))
        XCTAssertEqual(presence.state, "here", "A replacement binding inherits global status")
        shared.perform { _ in index.performUIAction(.away) }
        XCTAssertEqual(presence.state, "here", "An old popover cannot change global status")
        carriers[session] = nil
        XCTAssertNil(pill.presentation(lookup: lookup), "No writer, no control")
    }

    func testClockReadsExpireAtRefreshedDeadlineWithoutWaitingForTimerDelivery() throws {
        var now = ContinuousClock.now
        let session = UUID()
        let presence = try WindowOperatorPresence(index: makeIndex(sharing: session, now: { now }))
        presence.install(windowID: 1, pane: pane(session))
        XCTAssertEqual(presence.state, "away")
        presence.setHere(true)
        let generation = presence.generation
        now += .seconds(60)
        presence.setHere(true)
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

    func testWindowListsFollowPresenceWithoutTheMainThread() async throws {
        var now = ContinuousClock.now
        let session = UUID()
        let index = try makeIndex(sharing: session, now: { now })
        let presence = WindowOperatorPresence(index: index), second = WindowOperatorPresence(index: index)
        let shown = pane(session), project = workspaceID, shownTab = tabID
        func listed(tab: UUID? = nil) -> String? {
            let tab = tab ?? shownTab, time = now, answer = OSAllocatedUnfairLock<String?>(initialState: nil)
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let state = index.listedState(windowID: 1, workspaceID: project, tabID: tab, at: time)
                answer.withLock { $0 = state }
                answered.signal()
            }
            XCTAssertEqual(answered.wait(timeout: .now() + 10), .success, "Listing waited for the main thread")
            return answer.withLock { $0 }
        }

        XCTAssertNil(listed())
        presence.install(windowID: 1, pane: shown)
        XCTAssertEqual(listed(), "away")
        XCTAssertNil(listed(tab: UUID()), "Another tab must not borrow this chat's state")
        presence.setHere(true)
        now += .seconds(60)
        presence.setHere(true)
        now += .seconds(1499)
        XCTAssertEqual(listed(), "here", "Later activity moves the listed deadline too")
        now += .seconds(1)
        XCTAssertEqual(listed(), "away", "An elapsed Here reads Away before its timer runs")

        presence.setHere(true)
        second.install(windowID: 2, pane: shown)
        XCTAssertNil(listed(), "Two windows showing one chat are ambiguous")
        second.clear()
        XCTAssertNil(listed(), "The second window may only be replacing its registration")
        second.install(windowID: 2, pane: shown)
        XCTAssertNil(listed())
        second.clear()
        try await AsyncTestWait.waitUntil("the only window left is listed") { @MainActor in listed() == "here" }
        presence.miniaturizationChanged(NSWindow.didMiniaturizeNotification) {}
        XCTAssertNil(listed())
        presence.install(windowID: 1, pane: shown)
        XCTAssertEqual(listed(), "here")
        presence.setMode(.off)
        XCTAssertNil(listed(), "A chat that stops sharing leaves the list")
        presence.setMode(.on)
        XCTAssertEqual(listed(), "away")
        index.stop()
        XCTAssertNil(listed(), "Switching Presence off empties the list")
    }

    /// A chat in window 1 that shares Here only through its one live link.
    private func hereThroughALink() async throws -> (
        index: OperatorPresenceCoordinator, presence: WindowOperatorPresence, observer: UUID,
        authority: DomainAgentSessionLinkAuthority, link: DomainAgentSessionLinkReference
    ) {
        let saved = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference }
        addTeardownBlock { await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved } }
        let observer = UUID(), peer = UUID(), authority = makeAuthority()
        let index = try makeIndex(authority: authority), presence = WindowOperatorPresence(index: index)
        presence.install(windowID: 1, pane: pane(observer))
        _ = pane(peer)
        let reference = try await link(observer, to: peer, scope: nil, revision: 1, in: authority, index: index)
        try await AsyncTestWait.waitUntil("the live grant is sampled") { @MainActor in presence.participates }
        presence.setHere(true)
        XCTAssertEqual(index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID), "here")
        return (index, presence, observer, authority, reference)
    }

    func testAStoredChoiceAppliesToWindowListsBeforeItsNotification() async throws {
        let shared = try await hereThroughALink()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (key, value) in [
            (OperatorPresencePreferences.scopeKey, "allAgents"), (OperatorPresencePreferences.inactivityKey, 5),
            (OperatorPresencePreferences.sessionModesKey, [shared.observer.uuidString: "off"])
        ] as [(String, Any)] {
            let old = defaults.object(forKey: key)
            defaults.set(value, forKey: key)
            XCTAssertNil(shared.index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID), key)
            defaults.set(old, forKey: key)
            XCTAssertEqual(shared.index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID), "here", key)
        }
        shared.presence.clear()
    }

    func testARevokedLinkLeavesWindowListsBeforeItsReplacementArrives() async throws {
        let shared = try await hereThroughALink()
        _ = await shared.authority.revoke(linkID: shared.link.linkID, generation: shared.link.generation, reason: .userRequested)
        XCTAssertNil(shared.index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID))
        shared.presence.clear()
    }

    func testAReplacedWriterLeavesWindowListsBeforePresenceIsTold() async throws {
        let store = AgentSessionRuntimeStore()
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            agentRuntimeStore: store
        )
        let session = UUID()
        let index = try makeIndex(sharing: session, in: owner)
        defer { index.stop() }
        let presence = WindowOperatorPresence(index: index)
        presence.install(windowID: 1, pane: pane(session))
        presence.setHere(true)
        XCTAssertEqual(index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID), "here")

        let replacement = pane(session)
        let tabID = tabID
        let workspaceID = workspaceID
        await AgentSessionActor.run {
            let scope = store.makeScope()
            let writer = scope.makeSession(tabID: tabID)
            writer.installPersistentSessionBinding(.init(tabID: tabID, sessionID: session, workspaceID: workspaceID))
            scope.replaceSessions([tabID: writer])
        }
        XCTAssertNil(index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID))
        presence.install(windowID: 1, pane: replacement)
        XCTAssertEqual(index.listedState(windowID: 1, workspaceID: workspaceID, tabID: tabID), "away", "A replacement starts Away")
        presence.clear()
    }

    func testActivityKeepsOneSleeperAndDisablingCancelsIt() async throws {
        let start = ContinuousClock.now
        var now = start
        let deadlines = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        let session = UUID()
        let index = try makeIndex(sharing: session, now: { now }) { deadline in
            deadlines.withLock { $0.append(deadline) }
            try await Task.sleep(for: .seconds(3600))
        }
        let presence = WindowOperatorPresence(index: index)
        presence.install(windowID: 1, pane: pane(session))
        presence.setHere(true)
        try await AsyncTestWait.waitUntil("the sleeper starts") { deadlines.withLock { $0 } == [start + .seconds(1500)] }
        now += .seconds(60)
        presence.setHere(true)
        XCTAssertEqual(presence.remaining, .seconds(1500))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(5, forKey: OperatorPresencePreferences.inactivityKey)
        index.preferencesChanged()
        try await AsyncTestWait.waitUntil("a shorter interval, from the last activity, replaces the sleeper") {
            deadlines.withLock { $0 } == [start + .seconds(1500), start + .seconds(360)]
        }
        now += .seconds(300)
        defaults.set(60, forKey: OperatorPresencePreferences.inactivityKey)
        index.preferencesChanged()
        XCTAssertEqual(presence.state, "away", "A longer interval cannot revive an elapsed Here")
        presence.setHere(true)
        defaults.set(0, forKey: OperatorPresencePreferences.inactivityKey)
        index.preferencesChanged()
        now += .seconds(86400)
        XCTAssertEqual(presence.state, "here", "Never keeps an unexpired Here")
        XCTAssertNil(presence.remaining)
        index.stop()
        XCTAssertTrue(index.records.isEmpty)
    }

    func testMinimizeAndDetachKeepHereForTheSameWriterOnly() async throws {
        var now = ContinuousClock.now
        let session = UUID()
        let index = try makeIndex(sharing: session, now: { now })
        let presence = WindowOperatorPresence(index: index)
        let original = pane(session)
        presence.install(windowID: 1, pane: original)
        presence.setHere(true)
        now += .seconds(60)
        presence.miniaturizationChanged(NSWindow.didMiniaturizeNotification) { XCTFail("Minimize must not redisplay") }
        XCTAssertNil(index.uniqueWindow(for: session), "The v1 mutation surface still reports minimized")
        XCTAssertEqual(presence.state, "here")
        presence.miniaturizationChanged(NSWindow.didDeminiaturizeNotification) {
            presence.install(windowID: 1, pane: original)
        }
        XCTAssertEqual(index.uniqueWindow(for: session), 1)
        XCTAssertEqual(presence.remaining, .seconds(1440))

        presence.clear()
        let record = try XCTUnwrap(index.records[session])
        try await waitForProofs(1)
        XCTAssertTrue(index.shares(record))
        XCTAssertEqual(record.state, "here")
        presence.install(windowID: 2, pane: original)
        XCTAssertEqual(presence.remaining, .seconds(1440))
        presence.install(windowID: 2, pane: pane(session))
        XCTAssertEqual(presence.state, "away")
        XCTAssertFalse(index.shares(record))
    }

    func testDetachHoldsOneWriterUntilItsFirstOpenTabProof() async throws {
        for outcome in [(true, 1), (false, 1), nil] as [(isOpen: Bool, revision: UInt64)?] {
            let session = UUID()
            let index = try makeIndex(sharing: session)
            let presence = WindowOperatorPresence(index: index)
            let original = pane(session)
            presence.install(windowID: 1, pane: original)
            presence.setHere(true)
            (proof, proofIsHeld, proofsRead) = (outcome, true, 0)
            presence.clear()
            let record = try XCTUnwrap(index.records[session])
            index.refresh(session)
            await Task.yield()
            XCTAssertTrue(index.shares(record), "A tab switch or window close is not evidence that the tab closed")
            let carrier = carriers.removeValue(forKey: session)
            XCTAssertFalse(index.shares(record), "A missing or contested writer is never held")
            carriers[session] = carrier

            proofIsHeld = false
            try await waitForProofs(2)
            XCTAssertEqual(index.shares(record), outcome?.isOpen == true, "\(String(describing: outcome))")
            XCTAssertEqual(record.state, outcome?.isOpen == false ? "away" : "here", "Unknown evidence only suppresses")
        }
    }

    func testACommittedStashEndsAHiddenHere() async throws {
        let session = UUID()
        let index = try makeIndex(sharing: session)
        let presence = WindowOperatorPresence(index: index)
        let original = pane(session)
        presence.install(windowID: 1, pane: original)
        presence.setHere(true)
        presence.clear()
        try await waitForProofs(1)
        index.committedTabsChanged(in: [workspaceID])
        XCTAssertEqual(index.records[session]?.state, "here", "An unrelated edit keeps it")
        isStashed = true
        index.committedTabsChanged(in: [workspaceID])
        isStashed = false
        presence.install(windowID: 1, pane: original)
        XCTAssertEqual(presence.state, "away", "Reopening the same binding must not revive Here")
        presence.setHere(true)
        (isStashed, proofIsHeld) = (true, true)
        presence.clear()
        XCTAssertFalse(try index.shares(XCTUnwrap(index.records[session])), "A disproven tab is not held while it is read again")
        proofIsHeld = false
        try await waitForProofs(2)
        isStashed = false
        presence.install(windowID: 1, pane: original)
        XCTAssertEqual(presence.state, "away", "A read that a newer stash overtook ends Here too")
    }

    func testACommittedStashEndsAHiddenHereWhoseTabWasNeverRead() async throws {
        let session = UUID()
        let index = try makeIndex(sharing: session)
        let presence = WindowOperatorPresence(index: index)
        let original = pane(session)
        presence.install(windowID: 1, pane: original)
        presence.setHere(true)
        proof = nil
        presence.clear()
        try await waitForProofs(1)
        index.committedTabsChanged(in: [workspaceID])
        XCTAssertEqual(index.records[session]?.state, "here", "An unrelated edit keeps it")
        isStashed = true
        index.committedTabsChanged(in: [workspaceID])
        isStashed = false
        presence.install(windowID: 1, pane: original)
        XCTAssertEqual(presence.state, "away")
    }

    /// One live link over the bridge's own records, as an approved session scope would create it.
    private func link(
        _ observer: UUID, to peer: UUID, scope: UUID?, revision: UInt64, in authority: DomainAgentSessionLinkAuthority,
        index: OperatorPresenceCoordinator, alongside others: [DomainAgentSessionLinkReference] = []
    ) async throws -> DomainAgentSessionLinkReference {
        let from = try XCTUnwrap(carriers[observer]).endpoint, to = try XCTUnwrap(carriers[peer]).endpoint
        guard case let .reserved(reservation, _) = await authority.reserveLink(observer: from, target: to),
              case let .activated(link) = await authority.activateLink(reservation: reservation, initialSnapshot: .init(
                  sessionID: peer, displayName: "Lane", providerDisplayName: nil, status: .idle, board: .empty, idleForSend: true,
                  pendingInteractionKind: nil, latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date()
              ), sourcePublicationSequence: 1)
        else { throw CocoaError(.featureUnsupported) }
        let reference = DomainAgentSessionLinkReference(linkID: link.grant.id, generation: link.grant.generation)
        let pair = AgentSessionOversightIntent(observerSessionID: observer, targetSessionID: peer, sourceScopeID: scope)
        let workspaceID = workspaceID
        await AgentSessionActor.run {
            AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference[reference] = .init(
                pair: pair, token: .init(storeProcessGeneration: workspaceID, pair: pair, pairRevision: revision),
                assertionGeneration: revision, observerEndpoint: from, targetEndpoint: to
            )
        }
        await project(others + [reference], observer, index)
        return reference
    }

    private func project(_ references: [DomainAgentSessionLinkReference], _ observer: UUID, _ index: OperatorPresenceCoordinator) async {
        guard let from = carriers[observer]?.endpoint else { return XCTFail("Missing writer") }
        let entries = await AgentSessionActor.run {
            references.compactMap { reference -> (DomainAgentSessionLinkReference, DomainAgentSessionLinkEndpointIdentity)? in
                AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference[reference].map { (reference, $0.targetEndpoint) }
            }
        }
        index.outboundLinksChanged(.init(sessionID: observer, outbound: entries.map { reference, targetEndpoint in .init(
            linkID: reference.linkID, generation: reference.generation, targetSessionID: targetEndpoint.sessionID,
            targetEndpoint: targetEndpoint, displayName: "Lane", providerDisplayName: nil, locationLabel: nil, status: .idle
        ) }, inbound: [], recentNotices: [], canAddReason: nil), endpoint: from)
    }

    private func approveScope(_ observer: UUID, over peer: UUID) async throws -> UUID {
        try await AgentSessionActor.run {
            let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
            let request = try scopes.requestScope(
                requesterSessionID: observer, requesterTabID: nil, kind: .session(targetSessionID: peer),
                capabilities: [.observe, .control, .restructure], guardrails: .init(), reason: "Presence", idempotencyKey: UUID().uuidString
            ).get()
            return try scopes.approve(requestID: request.id).get().id
        }
    }

    private func makeAuthority() -> DomainAgentSessionLinkAuthority {
        .init(identity: .init(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()))
    }

    func testScopeChangeWhileAwayRepublishesThePillBothWays() throws {
        let index = try makeIndex()
        let presence = WindowOperatorPresence(index: index)
        presence.install(windowID: 1, pane: pane(UUID()))
        XCTAssertFalse(presence.participates)
        var changes = 0
        let observation = presence.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for scope in [OperatorPresencePreferences.Scope.allAgents, .overseersAndOptedIn] {
            changes = 0
            defaults.set(scope.rawValue, forKey: OperatorPresencePreferences.scopeKey)
            XCTAssertEqual(presence.participates, scope == .allAgents, "The stored scope applies at once")
            index.preferencesChanged()
            XCTAssertGreaterThan(changes, 0)
            XCTAssertEqual(presence.state, "away")
        }
    }

    func testGlobalPresenceUsesOneSleeperAcross300Chats35WindowsAnd10Links() async throws {
        let saved = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference }
        addTeardownBlock { await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved } }
        let authority = makeAuthority()
        let sleeps = OSAllocatedUnfairLock(initialState: 0)
        let index = try makeIndex(sleep: { deadline in
            sleeps.withLock { $0 += 1 }
            try await ContinuousClock().sleep(until: deadline)
        }, authority: authority)
        defer { index.stop() }
        let sessions = (0 ..< 300).map { _ in UUID() }
        let windows = (0 ..< 35).map { _ in WindowOperatorPresence(index: index) }
        for (offset, session) in sessions.enumerated() {
            let target = pane(session, tabID: UUID())
            if offset < windows.count {
                windows[offset].install(windowID: offset + 1, pane: target)
            } else {
                index.refresh(session)
            }
        }
        try await waitForProofs(265)
        index.performUIAction(.here)
        XCTAssertFalse(windows[0].participates)
        for i in 0 ..< 10 {
            _ = try await link(sessions[i], to: sessions[i + 35], scope: nil, revision: 1, in: authority, index: index)
        }
        try await AsyncTestWait.waitUntil("new overseers inherit Here") { @MainActor in
            windows.prefix(10).allSatisfy { $0.participates && $0.state == "here" }
        }
        XCTAssertNil(index.presenceState(for: sessions[10]))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("allAgents", forKey: OperatorPresencePreferences.scopeKey)
        index.preferencesChanged()
        XCTAssertTrue(sessions.allSatisfy { index.presenceState(for: $0) == .here })
        windows[0].setHere(false)
        XCTAssertEqual(windows[0].state, "away")
        XCTAssertEqual(windows[1].state, "here")
        let start = ContinuousClock.now
        let result = index.performUIAction(.here)
        let elapsed = start.duration(to: .now)
        print("Presence global Here main actor (300 chats, 35 windows, 10 links) \(elapsed)")
        let outcome = await result.value
        XCTAssertEqual(outcome.wakes.count, 300)
        XCTAssertEqual(windows[0].state, "here")
        XCTAssertEqual(sleeps.withLock { $0 }, 1)
        XCTAssertEqual(proofsRead, 265)
        index.stop()
        index.start(in: nil)
        windows[0].install(windowID: 1, pane: pane(sessions[0]))
        XCTAssertTrue(windows[0].participates)
        XCTAssertEqual(windows[0].effectiveState, .away)
        XCTAssertEqual(index.presenceState(for: sessions[0]), .away)
    }

    func testReplacedStoredChoicesApplyAtOnceAndAreNeverOverwritten() throws {
        let session = UUID()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for stored in [[session.uuidString: "off"], [session.uuidString: 7], "malformed"] as [Any] {
            let index = try makeIndex(sharing: session)
            let presence = WindowOperatorPresence(index: index)
            let original = pane(session)
            presence.install(windowID: 1, pane: original)
            presence.setHere(true)
            defaults.set(stored, forKey: OperatorPresencePreferences.sessionModesKey)
            index.preferencesChanged()
            XCTAssertFalse(presence.participates, "\(stored)")
            XCTAssertEqual(presence.state, "away", "\(stored)")
            index.stop()
            index.start(in: nil)
            presence.install(windowID: 1, pane: original)
            presence.setHere(true)
            XCTAssertFalse(presence.participates, "\(stored) must survive turning the feature off and on")
            if !(stored is [String: String]) {
                XCTAssertNil(presence.mode)
                presence.setMode(.on)
            }
            XCTAssertEqual(defaults.object(forKey: OperatorPresencePreferences.sessionModesKey) as? NSObject, stored as? NSObject)
        }

        // A choice made here merges into the newest stored map, and that map applies to every chat.
        let other = UUID()
        let index = try makeIndex(sharing: session)
        let (first, second) = (WindowOperatorPresence(index: index), WindowOperatorPresence(index: index))
        first.install(windowID: 1, pane: pane(session))
        second.install(windowID: 2, pane: pane(other))
        first.setHere(true)
        defaults.set([session.uuidString: "off"], forKey: OperatorPresencePreferences.sessionModesKey)
        second.setMode(.on)
        XCTAssertEqual(first.state, "away")
        XCTAssertEqual(OperatorPresencePreferences.sessionModes(in: defaults), [session.uuidString: "off", other.uuidString: "on"])
    }

    func testAParkedOverseerStaysHereOnlyForTheSameConsentedLink() async throws {
        enum Ending: CaseIterable { case resumed, consentRevoked, relinked, peerClosed }
        let saved = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference }
        addTeardownBlock { await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved } }
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (ending, minutes) in Ending.allCases.flatMap({ [($0, 0), ($0, 25)] }) {
            let label = "\(ending), \(minutes) min"
            let observer = UUID(), peer = UUID()
            let authority = makeAuthority()
            defaults.set(minutes, forKey: OperatorPresencePreferences.inactivityKey)
            let index = try makeIndex(in: owner, authority: authority)
            defer { index.stop() }
            let (here, lane) = (WindowOperatorPresence(index: index), WindowOperatorPresence(index: index))
            here.install(windowID: 1, pane: pane(observer))
            lane.install(windowID: 2, pane: pane(peer))
            var scope = try await approveScope(observer, over: peer)
            let first = try await link(observer, to: peer, scope: scope, revision: 1, in: authority, index: index)
            try await AsyncTestWait.waitUntil("the live grant is sampled") { @MainActor in here.participates }
            here.setHere(true)

            // A window close parks the exact link, then revokes it.
            let parkedPair = try await AgentSessionActor.run {
                let bridge = AgentSessionLinkRuntimeBridge.shared
                let parked = try XCTUnwrap(bridge.bookkeepingByReference[first])
                let coordinator = bridge.launchCoordinatorIfNeeded()
                let token = try XCTUnwrap(parked.token)
                coordinator.noteWindowClose(pair: parked.pair, token: token, assertedAt: 1, reference: first)
                return parked.pair
            }
            addTeardownBlock {
                await AgentSessionActor.run {
                    AgentSessionLinkRuntimeBridge.shared.launchCoordinatorIfNeeded()
                        .noteInteractiveTokenChange(pair: parkedPair, token: nil, assertedAt: nil)
                }
            }
            _ = await authority.revoke(linkID: first.linkID, generation: first.generation, reason: .windowClosed)
            await project([], observer, index)
            (proof, proofIsHeld, proofsRead) = ((ending != .peerClosed, 1), true, 0)
            lane.clear()
            await Task.yield()
            XCTAssertTrue(here.participates, "\(label): a detaching peer is still open until proven otherwise")
            var redraws = 0
            let observation = here.objectWillChange.sink { redraws += 1 }
            defer { observation.cancel() }
            proofIsHeld = false
            try await waitForProofs(1)
            XCTAssertEqual(here.participates, ending != .peerClosed, label)
            XCTAssertGreaterThan(redraws, 0, "\(label): the overseer's pill follows its hidden peer")

            if ending == .consentRevoked {
                let revokedScope = scope
                await AgentSessionActor.run { _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: revokedScope) }
                XCTAssertFalse(here.participates, label)
                try await AsyncTestWait.waitUntil("\(label): withdrawn consent ends Here at once") { @MainActor in
                    here.state == "away"
                }
                scope = try await approveScope(observer, over: peer)
            }
            let finalScope = scope
            addTeardownBlock {
                await AgentSessionActor.run { _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: finalScope) }
            }
            // Between parking and resuming, an unrelated change must not end this Here.
            let unrelatedScope = try await approveScope(UUID(), over: UUID())
            await AgentSessionActor.run {
                let bridge = AgentSessionLinkRuntimeBridge.shared
                bridge.launchCoordinatorIfNeeded().noteInteractiveTokenChange(pair: parkedPair, token: nil, assertedAt: nil)
                _ = bridge.delegationScopes.revoke(scopeID: unrelatedScope)
            }
            defaults.set([UUID().uuidString: "on"], forKey: OperatorPresencePreferences.sessionModesKey)
            index.preferencesChanged()
            XCTAssertFalse(here.participates, label)
            _ = try await link(observer, to: peer, scope: scope, revision: ending == .resumed ? 1 : 2, in: authority, index: index)
            try await AsyncTestWait.waitUntil("the next grant is sampled") { @MainActor in here.participates }
            XCTAssertEqual(here.state, ending == .resumed ? "here" : "away", label)
            await AgentSessionActor.run { _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: finalScope) }
        }
    }

    func testLinksParkedOneAfterAnotherEachKeepHere() async throws {
        let saved = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference }
        addTeardownBlock { await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved } }
        let observer = UUID(), a = UUID(), b = UUID()
        let authority = makeAuthority()
        let index = try makeIndex(authority: authority)
        let here = WindowOperatorPresence(index: index)
        let laneA = WindowOperatorPresence(index: index), laneB = WindowOperatorPresence(index: index)
        here.install(windowID: 1, pane: pane(observer))
        laneA.install(windowID: 2, pane: pane(a))
        laneB.install(windowID: 3, pane: pane(b))
        var redraws = 0
        let observation = here.objectWillChange.sink { redraws += 1 }
        defer { observation.cancel() }
        func sampled() async throws {
            try await AsyncTestWait.waitUntil("the new links are sampled") { @MainActor in redraws > 0 }
            redraws = 0
        }
        func park(_ reference: DomainAgentSessionLinkReference, leaving live: [DomainAgentSessionLinkReference]) async throws {
            let pair = try await AgentSessionActor.run {
                let bridge = AgentSessionLinkRuntimeBridge.shared
                let coordinator = bridge.launchCoordinatorIfNeeded()
                let link = try XCTUnwrap(bridge.bookkeepingByReference[reference])
                try coordinator.noteWindowClose(pair: link.pair, token: XCTUnwrap(link.token), assertedAt: 1, reference: reference)
                return link.pair
            }
            addTeardownBlock {
                await AgentSessionActor.run {
                    AgentSessionLinkRuntimeBridge.shared.launchCoordinatorIfNeeded()
                        .noteInteractiveTokenChange(pair: pair, token: nil, assertedAt: nil)
                }
            }
            _ = await authority.revoke(linkID: reference.linkID, generation: reference.generation, reason: .windowClosed)
            await project(live, observer, index)
            try await sampled()
        }
        redraws = 0
        let first = try await link(observer, to: a, scope: nil, revision: 1, in: authority, index: index)
        try await sampled()
        let second = try await link(observer, to: b, scope: nil, revision: 1, in: authority, index: index, alongside: [first])
        try await sampled()
        here.setHere(true)
        redraws = 0
        try await park(first, leaving: [second])
        try await park(second, leaving: [])
        proof = (false, 1)
        laneB.clear()
        try await waitForProofs(1)
        XCTAssertTrue(here.participates, "The first parked link still counts after the second one's tab closes")
        try await AgentSessionActor.run {
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let pair = try XCTUnwrap(bridge.bookkeepingByReference[first]).pair
            bridge.launchCoordinatorIfNeeded().noteInteractiveTokenChange(pair: pair, token: nil, assertedAt: nil)
        }
        _ = try await link(observer, to: a, scope: nil, revision: 1, in: authority, index: index)
        try await AsyncTestWait.waitUntil("the first link resumes") { @MainActor in here.participates }
        XCTAssertEqual(here.state, "here")
    }

    func testOperatorPresenceClosedParkedPeerCannotCarryHereToALaterOptIn() async throws {
        let saved = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference }
        addTeardownBlock { await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved } }
        let observer = UUID(), revoked = UUID(), closed = UUID()
        let authority = makeAuthority()
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let index = try makeIndex(in: owner, authority: authority)
        defer { index.stop() }
        let here = WindowOperatorPresence(index: index), lanes = [WindowOperatorPresence(index: index), .init(index: index)]
        here.install(windowID: 1, pane: pane(observer))
        lanes[0].install(windowID: 2, pane: pane(revoked))
        lanes[1].install(windowID: 3, pane: pane(closed))
        let scope = try await approveScope(observer, over: revoked)
        let second = try await link(observer, to: closed, scope: nil, revision: 1, in: authority, index: index)
        try await AsyncTestWait.waitUntil("the first grant is sampled") { @MainActor in here.participates }
        let first = try await link(observer, to: revoked, scope: scope, revision: 1, in: authority, index: index, alongside: [second])
        let parkedPair = try await AgentSessionActor.run {
            let bridge = AgentSessionLinkRuntimeBridge.shared
            let parked = try XCTUnwrap(bridge.bookkeepingByReference[second])
            try bridge.launchCoordinatorIfNeeded().noteWindowClose(pair: parked.pair, token: XCTUnwrap(parked.token), assertedAt: 1, reference: second)
            return parked.pair
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.launchCoordinatorIfNeeded()
                    .noteInteractiveTokenChange(pair: parkedPair, token: nil, assertedAt: nil)
            }
        }
        _ = await authority.revoke(linkID: second.linkID, generation: second.generation, reason: .windowClosed)
        await project([first], observer, index)
        proof = (false, 1)
        lanes[1].clear()
        try await waitForProofs(1)
        try await AsyncTestWait.waitUntil("the remaining grant is sampled") { @MainActor in here.participates }
        here.setHere(true)
        XCTAssertEqual(here.state, "here")

        _ = await authority.revoke(linkID: first.linkID, generation: first.generation, reason: .userRequested)
        await AgentSessionActor.run { _ = AgentSessionLinkRuntimeBridge.shared.delegationScopes.revoke(scopeID: scope) }
        XCTAssertFalse(here.participates)
        here.setMode(.on)
        XCTAssertTrue(here.participates)
        XCTAssertEqual(here.state, "away", "A link to a closed chat cannot resume, so it keeps nothing")
    }

    func testOperatorPresenceAnUnknownParkedPeerKeepsHereUntilItIsKnown() async throws {
        enum Unknown: CaseIterable { case suspended, unread }
        let saved = await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference }
        addTeardownBlock { await AgentSessionActor.run { AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved } }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (unknown, closes) in Unknown.allCases.flatMap({ [($0, false), ($0, true)] }) {
            let label = "\(unknown), \(closes ? "closes" : "returns")"
            let observer = UUID(), peer = UUID()
            let authority = makeAuthority()
            let index = try makeIndex(authority: authority)
            let here = WindowOperatorPresence(index: index), lane = WindowOperatorPresence(index: index)
            defer { here.clear() }
            here.install(windowID: 1, pane: pane(observer))
            lane.install(windowID: 2, pane: pane(peer))
            let reference = try await link(observer, to: peer, scope: nil, revision: 1, in: authority, index: index)
            try await AsyncTestWait.waitUntil("the live grant is sampled") { @MainActor in here.participates }
            here.setHere(true)

            let parkedPair = try await AgentSessionActor.run {
                let bridge = AgentSessionLinkRuntimeBridge.shared
                let parked = try XCTUnwrap(bridge.bookkeepingByReference[reference])
                try bridge.launchCoordinatorIfNeeded().noteWindowClose(pair: parked.pair, token: XCTUnwrap(parked.token), assertedAt: 1, reference: reference)
                return parked.pair
            }
            addTeardownBlock {
                await AgentSessionActor.run {
                    AgentSessionLinkRuntimeBridge.shared.launchCoordinatorIfNeeded()
                        .noteInteractiveTokenChange(pair: parkedPair, token: nil, assertedAt: nil)
                }
            }
            (proof, proofsRead) = (unknown == .unread ? nil : (true, 1), 0)
            if unknown == .suspended { suspended = [peer] }
            lane.clear()
            try await waitForProofs(1)
            // The projection that removes the parked link can arrive while its peer is still unknown.
            _ = await authority.revoke(linkID: reference.linkID, generation: reference.generation, reason: .windowClosed)
            var redraws = 0
            let observation = here.objectWillChange.sink { redraws += 1 }
            defer { observation.cancel() }
            await project([], observer, index)
            try await AsyncTestWait.waitUntil("the parked link is sampled") { @MainActor in redraws > 0 }
            defaults.set([UUID().uuidString: "on"], forKey: OperatorPresencePreferences.sessionModesKey)
            index.preferencesChanged()
            XCTAssertFalse(here.participates, "\(label): an unknown peer only suppresses")
            XCTAssertEqual(here.state, "here", label)

            suspended = []
            (proof, proofsRead) = ((!closes, closes ? 2 : 1), 0)
            isStashed = closes
            index.refresh(peer)
            if closes, unknown == .suspended { index.committedTabsChanged(in: [workspaceID]) }
            try await waitForProofs(closes || unknown == .unread ? 1 : 0)
            XCTAssertEqual(here.participates, !closes, label)
            here.setMode(.on)
            XCTAssertEqual(here.state, closes ? "away" : "here", label)
            isStashed = false
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.launchCoordinatorIfNeeded()
                    .noteInteractiveTokenChange(pair: parkedPair, token: nil, assertedAt: nil)
            }
        }
    }

    private final class RaisedWindow: NSWindow {
        var record: (String) -> Void = { _ in }
        var minimized = false
        override var isMiniaturized: Bool {
            minimized
        }

        override func deminiaturize(_ sender: Any?) {
            minimized = false
            record("deminiaturize")
        }

        override func orderFront(_ sender: Any?) {
            record("front")
        }
    }

    func testOperatorPresenceBackRaisesWindowsOnceAndReopensEachHiddenProjectOnce() async throws {
        let key = UUID(), minimized = UUID(), blocked = UUID(), twice = UUID(), worker = UUID(), active = UUID(), waiting = UUID()
        let index = try makeIndex(sharing: key, minimized, blocked, twice, worker, active, waiting)
        let hiddenProject = UUID(), tabs = [UUID(), UUID()]
        var log: [String] = [], windows: [Int: RaisedWindow] = [:], presences: [WindowOperatorPresence] = []
        let shared = pane(twice)
        for (id, session) in [(1, key), (2, minimized), (3, blocked), (4, twice), (5, twice)] {
            let window = RaisedWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.minimized = id == 2
            window.record = { log.append("\($0) \(id)") }
            windows[id] = window
            let presence = WindowOperatorPresence(index: index)
            presence.install(windowID: id, pane: session == twice ? shared : pane(session), isVisible: id != 2)
            presences.append(presence)
        }
        // An aware tab behind another in an open window, then two aware tabs of a project no window shows.
        _ = pane(worker, tabID: UUID())
        _ = pane(waiting, workspaceID: hiddenProject, tabID: tabs[1], tabs: tabs)
        _ = pane(active, workspaceID: hiddenProject, tabID: tabs[0], tabs: tabs)
        [worker, waiting, active].forEach(index.refresh)

        var reopened: [WorkspaceDeepLinkRoute] = [], current: (@MainActor () -> Bool)?, isHeld = false, finished = 0
        let revealed = try XCTUnwrap(windows[5])
        index.presentation = .init(
            window: { $0.windowID == 3 ? nil : windows[$0.windowID] }, ordered: { [1, 2].compactMap { windows[$0] } },
            activate: { window in log.append("activate \(windows.first { $0.value === window }?.key ?? 0)") },
            backgroundProjects: { [hiddenProject] },
            reopen: { route, isCurrent, show in
                reopened.append(route)
                current = isCurrent
                if isCurrent() { show(.init(windowID: 5) { isCurrent() ? revealed : nil }) }
                while isHeld {
                    await Task.yield()
                }
                finished += 1
            }
        )
        let outcome = await index.perform(.here).value
        try await AsyncTestWait.waitUntil("the hidden project is shown") { @MainActor in log.last == "activate 1" }
        XCTAssertEqual(log, ["front 5", "deminiaturize 2", "front 2", "front 1", "activate 1"], "Back to front, one activation")
        XCTAssertEqual(reopened, [.init(workspaceID: hiddenProject, tabID: tabs[0], sessionID: active)], "One reopen, on the active tab")
        XCTAssertEqual(outcome.fronted, [key, minimized, active])
        XCTAssertEqual(Set(outcome.wakes.keys), [key, minimized, blocked, twice, worker, active, waiting], "Presentation never limits the state")
        XCTAssertEqual(Set(index.records.values.map(\.state)), ["here"])

        // Away also stops a reveal that has shown its window but not yet activated it, and touches no window itself.
        (log, isHeld) = ([], true)
        _ = await index.perform(.here, on: [active]).value
        try await AsyncTestWait.waitUntil("the reveal is opening") { @MainActor in reopened.count == 2 }
        XCTAssertEqual(current?(), true)
        index.presentation = .init(
            window: { _ in
                XCTFail("Away looks for no window")
                return nil
            }, ordered: {
                XCTFail("Away orders no window")
                return []
            }, activate: { _ in XCTFail("Away activates nothing") },
            backgroundProjects: {
                XCTFail("Away lists no project")
                return []
            }, reopen: { _, _, _ in XCTFail("Away opens nothing") }
        )
        let late = try XCTUnwrap(index.records[key]).generation
        let away = await index.perform(.away).value
        XCTAssertEqual(away.wakes.count, 7)
        XCTAssertTrue(away.fronted.isEmpty)
        XCTAssertEqual(current?(), false)
        presences[0].composerFinished(.submitted, manualGeneration: late)
        XCTAssertEqual(Set(index.records.values.map(\.state)), ["away"], "Not even a late composer mark returns")
        isHeld = false
        try await AsyncTestWait.waitUntil("the superseded reveal ends") { @MainActor in finished == 2 }
        await Task.yield()
        XCTAssertEqual(log, [])
        index.stop()
        let disabled = await index.perform(.here).value
        XCTAssertTrue(disabled.wakes.isEmpty)
        presences.forEach { $0.clear() }
    }

    func testOperatorPresenceBackActivatesOnceAndOnlyWhatStillShowsItsChat() async throws {
        let seen = UUID(), first = UUID(), second = UUID()
        let index = try makeIndex(sharing: seen, first, second)
        let projects = [UUID(), UUID()]
        var log: [String] = [], windows: [Int: RaisedWindow] = [:], shown: Set = [1, 2, 3]
        for id in 1 ... 3 {
            let window = RaisedWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.record = { log.append("\($0) \(id)") }
            windows[id] = window
        }
        let presence = WindowOperatorPresence(index: index)
        defer { presence.clear() }
        presence.install(windowID: 1, pane: pane(seen))
        _ = pane(first, workspaceID: projects[0], tabID: UUID())
        _ = pane(second, workspaceID: projects[1], tabID: UUID())
        [first, second].forEach(index.refresh)
        var arriving: [UUID: Int] = [first: 2, second: 3], opened: [UUID] = [], isHeld = false
        index.presentation = .init(
            window: { shown.contains($0.windowID) ? windows[$0.windowID] : nil }, ordered: { [1].compactMap { windows[$0] } },
            activate: { window in log.append("activate \(windows.first { $0.value === window }?.key ?? 0)") },
            backgroundProjects: { Set(projects) },
            reopen: { route, _, show in
                // The second project to open waits, and may never show its chat.
                if !opened.isEmpty {
                    while isHeld {
                        await Task.yield()
                    }
                }
                route.sessionID.flatMap { arriving[$0] }.map { id in
                    show(.init(windowID: id) { shown.contains(id) ? windows[id] : nil })
                }
                route.sessionID.map { opened.append($0) }
            }
        )
        func back(_ sessions: Set<UUID>? = nil, until count: Int, whileHeld change: () -> Void = {}) async throws {
            (log, opened, isHeld) = ([], [], true)
            _ = await index.perform(.here, on: sessions).value
            try await AsyncTestWait.waitUntil("the first project is open") { @MainActor in opened.count == 1 }
            change()
            isHeld = false
            try await AsyncTestWait.waitUntil("every project has settled") { @MainActor in opened.count == count }
            for _ in 0 ..< 5 {
                await Task.yield()
            }
        }
        try await back(until: 2)
        XCTAssertEqual(log.count { $0.hasPrefix("activate") }, 1, "\(log)")
        XCTAssertEqual(log.last, "activate 1", "The key window stays in front")
        XCTAssertEqual(Set(log), ["front 1", "front 2", "front 3", "activate 1"])

        // The visible window moves to an unrelated tab while the last project opens and fails.
        arriving = [:]
        try await back(until: 2) { shown.remove(1) }
        XCTAssertEqual(log, [], "Nothing shows its chat any more, so nothing is raised")

        // So does a window that Back itself reopened.
        (arriving, shown) = ([first: 2, second: 2], [1, 2, 3])
        presence.clear()
        try await back([first, second], until: 2) {
            shown.remove(2)
            arriving = [:]
        }
        XCTAssertEqual(log, [], "A reopened window can be switched away too")
    }

    func testOperatorPresenceBackAnswersWhileAnEarlierBackIsStillOpening() async throws {
        let seen = UUID(), behind = UUID(), first = UUID(), second = UUID(), other = UUID()
        let index = try makeIndex(sharing: seen, behind, first, second, other)
        let project = UUID(), otherProject = UUID(), tabs = [UUID(), UUID()]
        var log: [String] = [], windows: [Int: RaisedWindow] = [:]
        for id in 1 ... 3 {
            let window = RaisedWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.record = { log.append("\($0) \(id)") }
            windows[id] = window
        }
        let presence = WindowOperatorPresence(index: index)
        defer { presence.clear() }
        presence.install(windowID: 1, pane: pane(seen))
        _ = pane(behind, tabID: UUID())
        _ = pane(first, workspaceID: project, tabID: tabs[0], tabs: tabs)
        _ = pane(second, workspaceID: project, tabID: tabs[1], tabs: tabs)
        _ = pane(other, workspaceID: otherProject, tabID: UUID())
        [behind, first, second, other].forEach(index.refresh)
        // A window that is opening already holds its project, and gives it back if Away came first.
        var opened: [UUID] = [], holding: Set<UUID> = [], isHeld = true
        index.presentation = .init(
            window: { windows[$0.windowID] }, ordered: { [] },
            activate: { window in log.append("activate \(windows.first { $0.value === window }?.key ?? 0)") },
            backgroundProjects: { Set([project, otherProject]).subtracting(holding) },
            reopen: { route, isCurrent, show in
                route.sessionID.map { opened.append($0) }
                holding.insert(route.workspaceID)
                while isHeld {
                    await Task.yield()
                }
                guard isCurrent() else {
                    holding.remove(route.workspaceID)
                    return
                }
                let id = route.sessionID == other ? 3 : 2
                show(.init(windowID: id) { isCurrent() ? windows[id] : nil })
            }
        )
        /// Nil when the action does not answer while the first window is still opening.
        func back(_ session: UUID) async -> Set<UUID>? {
            var fronted: Set<UUID>?
            Task { fronted = await index.perform(.here, on: [session]).value.fronted }
            try? await AsyncTestWait.waitUntil("the action answers") { @MainActor in fronted != nil }
            return fronted
        }
        let opening = await back(first)
        XCTAssertEqual(opening, [first])
        try await AsyncTestWait.waitUntil("the first window is opening") { @MainActor in opened == [first] }
        for (session, expected, label) in [
            (seen, [seen], "an unrelated visible chat"), (behind, [], "a chat behind another tab"),
            (second, [], "a chat behind the one being opened"), (first, [first], "the chat being opened"),
            (other, [other], "another hidden project")
        ] as [(UUID, Set<UUID>, String)] {
            let fronted = await back(session)
            XCTAssertEqual(fronted, expected, label)
        }
        index.perform(.away, on: [first])
        let next = await back(second)
        XCTAssertEqual(next, [second], "The window being withdrawn frees its project")
        XCTAssertEqual(opened, [first], "Only one Back opens windows at a time")
        XCTAssertEqual(log, [])

        isHeld = false
        try? await AsyncTestWait.waitUntil("every Back has finished") { @MainActor in log.count == 6 }
        XCTAssertEqual(opened, [first, other, second])
        XCTAssertEqual(log, ["front 1", "activate 1", "front 3", "activate 3", "front 2", "activate 2"], "In the order asked")
    }

    func testOperatorPresenceLaterChoiceWinsWhicheverHiddenProofEndsFirst() async throws {
        for (choices, expected) in [([.away, .here], "here"), ([.here, .away], "away")] as [([OperatorPresenceState], String)] {
            let session = UUID()
            let index = try makeIndex(sharing: session)
            _ = pane(session)
            // Nothing is known about the tab, so neither choice can settle until its own read returns.
            var reads: [CheckedContinuation<Void, Never>] = [], isOpen = false
            carriers[session]?.openTab = {
                guard isOpen else { return nil }
                await withCheckedContinuation { reads.append($0) }
                return (true, 1)
            }
            index.refresh(session)
            try await AsyncTestWait.waitUntil("the tab is unknown") { @MainActor in index.records[session] != nil }
            for _ in 0 ..< 5 {
                await Task.yield()
            }
            var actions: [Task<OperatorPresenceCoordinator.Outcome, Never>] = []
            var own: [CheckedContinuation<Void, Never>] = []
            isOpen = true
            for choice in choices {
                actions.append(index.perform(choice, announces: false, presents: false, on: [session]))
                try await AsyncTestWait.waitUntil("the tab is read") { @MainActor in !reads.isEmpty }
                for _ in 0 ..< 5 {
                    await Task.yield()
                }
                // The refresh reads first; the action's own read is the last one.
                own.append(reads.removeLast())
                defer { reads = [] }
                reads.forEach { $0.resume() }
            }
            for (action, read) in zip(actions, own) {
                read.resume()
                _ = await action.value
            }
            XCTAssertEqual(index.records[session]?.state, expected)
        }
    }

    func testOperatorPresenceMenuShowsOnlyTheNewestResult() async throws {
        let displayed = UUID(), hidden = UUID()
        let index = try makeIndex(sharing: displayed, hidden)
        let presence = WindowOperatorPresence(index: index)
        defer { presence.clear() }
        presence.install(windowID: 1, pane: pane(displayed))
        let controller = OperatorPresenceMenuController(index: index)
        func items() -> [NSMenuItem] {
            let menu = NSMenu()
            controller.addSubmenu(to: menu)
            return menu.items.first?.submenu?.items ?? []
        }
        func choose(_ position: Int) throws {
            let item = items()[position]
            _ = try XCTUnwrap(item.target as? NSObject).perform(XCTUnwrap(item.action), with: item)
        }
        _ = pane(hidden, tabID: UUID())
        proofIsHeld = true
        index.refresh(hidden)
        try choose(0)
        XCTAssertEqual(presence.state, "here")
        try choose(1)
        XCTAssertEqual(presence.state, "away")
        try await AsyncTestWait.waitUntil("the newest result shows without awaiting proof") { @MainActor in items().last?.title == "Away" }
        controller.stop()
        proofIsHeld = false
        try await waitForProofs(1)
        XCTAssertEqual(items().last?.title, "Set Away")
    }

    func testOperatorPresenceSharingOverridesBothAudiences() async throws {
        let regular = UUID(), observer = UUID(), peer = UUID()
        let saved = await AgentSessionActor.run {
            AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.bookkeepingByReference = saved
            }
        }
        let authority = makeAuthority()
        let index = try makeIndex(authority: authority)
        let regularPresence = WindowOperatorPresence(index: index)
        let observerPresence = WindowOperatorPresence(index: index)
        defer {
            regularPresence.clear()
            observerPresence.clear()
        }
        regularPresence.install(windowID: 1, pane: pane(regular, tabID: UUID()))
        observerPresence.install(windowID: 2, pane: pane(observer, tabID: UUID()))
        _ = pane(peer, tabID: UUID())
        _ = try await link(observer, to: peer, scope: UUID(), revision: 1, in: authority, index: index)
        try await AsyncTestWait.waitUntil("the live grant is sampled") { @MainActor in observerPresence.participates }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

        XCTAssertFalse(regularPresence.participates)
        XCTAssertTrue(observerPresence.participates)
        regularPresence.setSharing(true)
        observerPresence.setSharing(false)
        for scope in [OperatorPresencePreferences.Scope.allAgents, .overseersAndOptedIn] {
            defaults.set(scope.rawValue, forKey: OperatorPresencePreferences.scopeKey)
            index.preferencesChanged()
            XCTAssertTrue(regularPresence.participates)
            XCTAssertFalse(observerPresence.participates)
        }
        regularPresence.setSharing(false)
        observerPresence.setSharing(true)
        XCTAssertEqual(regularPresence.mode, .off)
        XCTAssertEqual(observerPresence.mode, .on)
        defaults.set("allAgents", forKey: OperatorPresencePreferences.scopeKey)
        index.preferencesChanged()
        XCTAssertFalse(regularPresence.participates)
        XCTAssertTrue(observerPresence.participates)
        XCTAssertEqual(OperatorPresencePreferences.sessionModes(in: defaults)?[regular.uuidString], "off")
    }

    func testOperatorPresenceShortcutsYieldToAnyAssignment() throws {
        let previous = KeyboardShortcuts.getShortcut(for: .stopAgentRun)
        defer { KeyboardShortcuts.setShortcut(previous, for: .stopAgentRun) }
        let chord = try XCTUnwrap(OperatorPresenceShortcut.shortcut(for: .here))
        XCTAssertEqual(OperatorPresenceShortcut.title("Set Here", .here), "Set Here    \(chord)")
        KeyboardShortcuts.setShortcut(chord, for: .stopAgentRun)
        XCTAssertNil(OperatorPresenceShortcut.shortcut(for: .here))
        XCTAssertEqual(OperatorPresenceShortcut.title("Set Here", .here), "Set Here")
        XCTAssertNotNil(OperatorPresenceShortcut.shortcut(for: .away))
    }

    func testOnlyOptedInUserFocusRefreshesHere() throws {
        let session = UUID()
        let presence = try WindowOperatorPresence(index: makeIndex(sharing: session))
        presence.install(windowID: 1, pane: pane(session))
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

    func testDuplicateDisplayIsAmbiguousUntilReplacementOrTeardown() throws {
        let original = UUID(), replacement = UUID()
        let index = try makeIndex(sharing: original, replacement)
        let first = WindowOperatorPresence(index: index)
        let second = WindowOperatorPresence(index: index)
        let shared = pane(original)
        first.install(windowID: 1, pane: shared)
        XCTAssertEqual(index.uniqueWindow(for: original), 1)
        second.indexDisplay(windowID: 2, sessionID: original)
        XCTAssertNil(second.target, "Shared readers are not interactive presence targets")
        XCTAssertNil(index.uniqueWindow(for: original))
        second.clear()
        XCTAssertEqual(index.uniqueWindow(for: original), 1)
        second.install(windowID: 2, pane: shared)
        XCTAssertNil(index.uniqueWindow(for: original))
        second.setHere(true)
        XCTAssertEqual(first.state, "here", "Two windows on one writer share one state")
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

    func testOnlyAcceptedDirectInputRefreshesAndLateCompletionCannotUndoAwayOrRebind() throws {
        let session = UUID()
        let presence = try WindowOperatorPresence(index: makeIndex(sharing: session))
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
        let replacementGeneration = presence.generation
        presence.composerFinished(.submitted, manualGeneration: beforeRebind)
        XCTAssertEqual(presence.generation, replacementGeneration)
        XCTAssertEqual(presence.state, "here", "The new writer inherits global status, not a targeted Away")
        presence.clear()
        presence.setHere(true)
        XCTAssertNil(presence.target)
        XCTAssertEqual(presence.state, "away")
    }
}

// MARK: - Core Spotlight Test Support

private final class ManualSpotlightWindowScheduler: SpotlightWindowScheduler, @unchecked Sendable {
    private final class ScheduledToken: SpotlightScheduledWork, @unchecked Sendable {
        let id = UUID()
        let fireDate: Date
        let action: @Sendable () -> Void
        private weak var owner: ManualSpotlightWindowScheduler?
        var cancelled = false

        init(fireDate: Date, owner: ManualSpotlightWindowScheduler, action: @escaping @Sendable () -> Void) {
            self.fireDate = fireDate
            self.owner = owner
            self.action = action
        }

        func cancel() {
            owner?.cancel(id: id)
        }
    }

    private let lock = NSLock()
    private var currentDate: Date
    private var pending: [ScheduledToken] = []

    init(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        currentDate = start
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return currentDate
    }

    var pendingTimerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count { !$0.cancelled }
    }

    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SpotlightScheduledWork {
        lock.lock()
        let token = ScheduledToken(fireDate: currentDate.addingTimeInterval(max(0, delay)), owner: self, action: action)
        pending.append(token)
        lock.unlock()
        return token
    }

    private func cancel(id: UUID) {
        lock.lock()
        for token in pending where token.id == id {
            token.cancelled = true
        }
        pending.removeAll { $0.cancelled }
        lock.unlock()
    }

    /// Advances the manual clock without firing timers (simulates system sleep).
    func jumpWithoutFiring(by interval: TimeInterval) {
        lock.lock()
        currentDate = currentDate.addingTimeInterval(interval)
        lock.unlock()
    }

    /// Advances the manual clock and fires every due non-cancelled timer in chronological order.
    func advance(by interval: TimeInterval) {
        lock.lock()
        let targetDate = currentDate.addingTimeInterval(interval)
        currentDate = targetDate
        let due = pending
            .filter { !$0.cancelled && $0.fireDate <= targetDate }
            .sorted { $0.fireDate < $1.fireDate }
        let dueIDs = Set(due.map(\.id))
        pending.removeAll { $0.cancelled || dueIDs.contains($0.id) }
        lock.unlock()
        for token in due where !token.cancelled {
            token.action()
        }
    }
}

private final class RecordingSpotlightIndexAdapter: SpotlightSearchableIndexAdapter, @unchecked Sendable {
    enum Operation: Equatable {
        case deleteDomain([String])
        case deleteIDs([String])
        case upsert([SpotlightSearchableItemPayload])
    }

    final class HeldOperation: @unchecked Sendable {
        let operation: Operation
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?

        init(operation: Operation, continuation: CheckedContinuation<Void, Error>) {
            self.operation = operation
            self.continuation = continuation
        }

        func resume(throwing error: Error? = nil) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            if let error {
                cont?.resume(throwing: error)
            } else {
                cont?.resume()
            }
        }
    }

    private let lock = NSLock()
    private var _available = true
    private var _holdAll = false
    private var _nextError: Error?
    private var _inFlight = 0
    private var _maxInFlight = 0
    private var _operations: [Operation] = []
    private var _liveItems: [String: SpotlightSearchableItemPayload] = [:]
    private var _held: [HeldOperation] = []
    private var _heldWaiters: [CheckedContinuation<HeldOperation, Never>] = []

    var available: Bool {
        get { lock.withLock { _available } }
        set { lock.withLock { _available = newValue } }
    }

    var holdAllOperations: Bool {
        get { lock.withLock { _holdAll } }
        set { lock.withLock { _holdAll = newValue } }
    }

    var nextError: Error? {
        get { lock.withLock { _nextError } }
        set { lock.withLock { _nextError = newValue } }
    }

    var operations: [Operation] {
        lock.withLock { _operations }
    }

    var liveItems: [String: SpotlightSearchableItemPayload] {
        lock.withLock { _liveItems }
    }

    var maxConcurrentInFlight: Int {
        lock.withLock { _maxInFlight }
    }

    var inFlightCount: Int {
        lock.withLock { _inFlight }
    }

    var heldOperations: [HeldOperation] {
        lock.withLock { _held }
    }

    func resetLog() {
        lock.withLock {
            _operations.removeAll()
            _maxInFlight = _inFlight
        }
    }

    func popNextHeld() -> HeldOperation? {
        lock.withLock {
            _held.isEmpty ? nil : _held.removeFirst()
        }
    }

    func waitForHeldOperation() async -> HeldOperation {
        await withCheckedContinuation { continuation in
            let existing: HeldOperation? = lock.withLock {
                if !_held.isEmpty {
                    return _held.removeFirst()
                }
                _heldWaiters.append(continuation)
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
            }
        }
    }

    func isIndexingAvailable() -> Bool {
        lock.withLock { _available }
    }

    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
        try await execute(.deleteDomain(domainIdentifiers)) { [weak self] in
            self?.lock.withLock {
                let set = Set(domainIdentifiers)
                self?._liveItems = self?._liveItems.filter { !set.contains($0.value.domainIdentifier) } ?? [:]
            }
        }
    }

    func deleteSearchableItems(withIdentifiers identifiers: [String]) async throws {
        try await execute(.deleteIDs(identifiers)) { [weak self] in
            self?.lock.withLock {
                for id in identifiers {
                    self?._liveItems.removeValue(forKey: id)
                }
            }
        }
    }

    func indexSearchableItems(_ items: [SpotlightSearchableItemPayload]) async throws {
        try await execute(.upsert(items)) { [weak self] in
            self?.lock.withLock {
                for item in items {
                    self?._liveItems[item.record.id.rawValue] = item
                }
            }
        }
    }

    private func execute(_ op: Operation, apply: @escaping @Sendable () -> Void) async throws {
        let shouldHold: Bool = lock.withLock {
            _inFlight += 1
            _maxInFlight = max(_maxInFlight, _inFlight)
            _operations.append(op)
            return _holdAll
        }
        defer {
            lock.withLock { _inFlight -= 1 }
        }
        if shouldHold {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let held = HeldOperation(operation: op, continuation: continuation)
                let waiter: CheckedContinuation<HeldOperation, Never>? = lock.withLock {
                    if !_heldWaiters.isEmpty {
                        return _heldWaiters.removeFirst()
                    }
                    _held.append(held)
                    return nil
                }
                waiter?.resume(returning: held)
            }
            apply()
            return
        }
        let errorToThrow: Error? = lock.withLock {
            let err = _nextError
            _nextError = nil
            return err
        }
        if let errorToThrow { throw errorToThrow }
        apply()
    }
}

@MainActor
private enum SpotlightTestHelpers {
    static func settleAsync(turns: Int = 24) async {
        for _ in 0 ..< turns {
            await Task.yield()
        }
    }

    static func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    static func advanceAndDrain(
        indexer: SpotlightWindowIndexer,
        scheduler: ManualSpotlightWindowScheduler,
        by interval: TimeInterval = 0.25
    ) async {
        await drainMainQueue()
        scheduler.advance(by: interval)
        await drainMainQueue()
        await settleAsync(turns: 6)
        await indexer.test_drainWorker()
    }

    static func makeWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
    }

    static func makeManager(startupPolicy: WindowStartupRestorePolicy = .allSavedWindows) -> WindowStatesManager {
        WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("spotlight-test-\(UUID().uuidString).json"),
            startupRestorePolicy: startupPolicy
        )
    }

    @discardableResult
    static func registerEligibleWindow(
        manager: WindowStatesManager,
        workspace: WorkspaceModel,
        additionalWorkspaces: [WorkspaceModel] = [],
        attached: Bool = true,
        initialized: Bool = true
    ) -> (state: WindowState, host: MainWindowSceneHost, nsWindow: NSWindow) {
        let state = WindowState(windowStatesManager: manager)
        let nsWindow = makeWindow()
        let host = MainWindowSceneHost(state: state)
        if attached { state.attachWindow(nsWindow) }
        state.workspaceManager.workspaces = [workspace] + additionalWorkspaces
        state.workspaceManager.setActiveWorkspaceID(workspace.id)
        if initialized { state.workspaceManager.completeInitialization() }
        manager.registerWindowState(state, host: host)
        state.applyCoherentWindowTitle()
        return (state, host, nsWindow)
    }

    static func installLoadedWriter(
        in window: WindowState,
        workspace: WorkspaceModel,
        tab: ComposeTabState,
        sessionID: UUID,
        installMetadata: Bool = true
    ) async -> AgentTabSession {
        let vm = window.agentModeViewModel
        await vm.test_ensureRuntimeBootstrapped()
        let session = await AgentSessionActor.run { AgentTabSession(tabID: tab.id) }
        await vm.test_installLiveSession(session)
        _ = await vm.test_installPersistentSessionBinding(sessionID: sessionID, on: session)
        await AgentSessionActor.run {
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.markCurrentBindingHydrated()
            session.hasLoadedPersistedState = true
        }
        let runtimeHost = vm.runtimeHost
        _ = await AgentSessionActor.run {
            runtimeHost.w25_refreshAllSnapshotCaches()
        }
        vm.w25_applyAllTabSessionSnapshots()
        if installMetadata {
            let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
            let entry = AgentSessionIndexEntry(
                id: sessionID,
                tabID: tab.id,
                name: tab.name,
                savedAt: Date(),
                itemCount: 1,
                autoEditEnabled: false,
                hasUnknownConversationContent: false,
                isMCPOriginated: false,
                worktreeBindingSummaries: [],
                activeWorktreeMergeSummaries: []
            )
            vm.test_installSessionIndexSnapshot([sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        }
        return session
    }

    static func tearDown(manager: WindowStatesManager, windows: [WindowState]) async {
        manager.setTerminatingForTesting(true)
        for window in windows {
            window.attachWindow(nil)
            window.beginClose()
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
    }
}

// MARK: - SpotlightWindowIndexerTests

@MainActor
final class SpotlightWindowIndexerTests: XCTestCase {
    func testItemIDRoundTripAndStrictRejection() {
        let prefix = SpotlightWindowItemID.prefix
        let scene = UUID()
        let workspace = UUID()
        let tab = UUID()
        let session = UUID()

        let windowID = SpotlightWindowItemID.window(sceneID: scene, workspaceID: workspace)
        XCTAssertEqual(windowID.rawValue, "\(prefix)w.\(scene.uuidString).\(workspace.uuidString)")
        XCTAssertEqual(SpotlightWindowItemID(rawValue: windowID.rawValue), windowID)

        let agentID = SpotlightWindowItemID.agent(sceneID: scene, workspaceID: workspace, tabID: tab, sessionID: session)
        XCTAssertEqual(
            agentID.rawValue,
            "\(prefix)s.\(scene.uuidString).\(workspace.uuidString).\(tab.uuidString).\(session.uuidString)"
        )
        XCTAssertEqual(SpotlightWindowItemID(rawValue: agentID.rawValue), agentID)
        XCTAssertEqual(SpotlightWindowItemID.domainIdentifier(bundleIdentifier: "dev.minibrain.agent"), "dev.minibrain.agent.\(MCPFilesystemIdentity.current.spotlightDomainSuffix)")

        let malformed = [
            "",
            "foreign.id",
            "\(prefix.replacingOccurrences(of: ".v1.", with: ".v2."))w.\(scene.uuidString).\(workspace.uuidString)",
            "\(prefix)x.\(scene.uuidString).\(workspace.uuidString)",
            "\(prefix)w.\(scene.uuidString)",
            "\(prefix)w.\(scene.uuidString).\(workspace.uuidString).extra",
            "\(prefix)w..\(workspace.uuidString)",
            "\(prefix)w.\(scene.uuidString.lowercased()).\(workspace.uuidString)",
            "\(prefix)s.\(scene.uuidString).\(workspace.uuidString).\(tab.uuidString)",
            "\(prefix)s.\(scene.uuidString).\(workspace.uuidString).not-a-uuid.\(session.uuidString)",
            "\(prefix)s.\(scene.uuidString).\(workspace.uuidString).\(tab.uuidString).\(session.uuidString)."
        ]
        for raw in malformed {
            XCTAssertNil(SpotlightWindowItemID(rawValue: raw), "Expected rejection for: \(raw)")
        }
    }

    func testLabelValidationPrivacyCanariesAndUnsafeWorkspaceChildWithdrawal() async {
        let fakeHome = "/Users/spotlighttester"
        XCTAssertEqual(SpotlightLabelValidator.validate("make-work/agent", homeDirectory: fakeHome), "make-work/agent")
        XCTAssertEqual(SpotlightLabelValidator.validate("org/repo (2)", homeDirectory: fakeHome), "org/repo (2)")
        XCTAssertEqual(SpotlightLabelValidator.validate("feat/makework-spotlight", homeDirectory: fakeHome), "feat/makework-spotlight")
        XCTAssertEqual(SpotlightLabelValidator.validate("Frontend / Backend", homeDirectory: fakeHome), "Frontend / Backend")
        XCTAssertEqual(SpotlightLabelValidator.validate("  Planner  ", homeDirectory: fakeHome), "Planner")

        let rejectedLabels = [
            "",
            "   ",
            "line1\nline2",
            "tab\there",
            "ctrl\u{0007}bell",
            String(repeating: "a", count: 129),
            "/etc/passwd",
            "Inspect /tmp/private.env",
            "Fix \"/etc/hosts\"",
            "Fix \u{201C}/etc/hosts\u{201D}",
            "Fix \u{2018}/etc/hosts\u{2019}",
            "see //etc/passwd",
            "run >/etc/hosts",
            "cmd 2>>/var/log/err",
            "cat </etc/passwd",
            "a|/etc/hosts",
            "a&/tmp/secret",
            "Check (/etc/passwd)",
            "path=/var/log/app.log",
            "Inspect `/tmp/private.env`",
            "~/secrets",
            "Open ~/secret.txt",
            "./local",
            "Read ./config.env",
            "../parent",
            "Check ../.env",
            "\\server\\share",
            "Share \\\\corp\\files",
            "C:\\Users\\alice",
            "Edit C:\\Users\\alice\\file",
            "Open D:/private/key",
            "https://example.com/secret",
            "file:///tmp/x",
            "repoprompt-ce://agent/session",
            "www.example.com/path",
            "mailto:ops@example.com",
            "sk-1234567890abcdef123456",
            "ghp_1234567890abcdef123456",
            "api_key=supersecretvalue",
            "Authorization: Bearer abcdef1234567890",
            "AKIAIOSFODNN7EXAMPLE",
            "repo at \(fakeHome)/private"
        ]
        for label in rejectedLabels {
            XCTAssertNil(SpotlightLabelValidator.validate(label, homeDirectory: fakeHome), "Expected rejection for: \(label)")
        }

        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let deletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        let indexer = SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: deletionRegistry,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows",
            homeDirectory: fakeHome
        )

        let sessionA = UUID()
        let sessionB = UUID()
        let promotedName = ComposeTabState.taskTitle(from: "<taskname=Planner/> CANARY_PROMPT_BODY sk-1234567890abcdef123456") ?? "Planner"
        let tabA = ComposeTabState(
            name: promotedName,
            activeAgentSessionID: sessionA,
            promptText: "CANARY_PROMPT_BODY /Users/secret/file.swift sk-1234567890abcdef123456"
        )
        let tabB = ComposeTabState(name: "Reviewer", activeAgentSessionID: sessionB)
        var workspace = WorkspaceModel(name: "make-work/agent", repoPaths: ["/Users/secret/private-repo"])
        workspace.composeTabs = [tabA, tabB]
        workspace.activeComposeTabID = tabA.id

        let registered = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: workspace)

        indexer.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)

        let expectedWindowID = SpotlightWindowItemID.window(sceneID: registered.state.sceneID, workspaceID: workspace.id).rawValue
        let expectedAgentAID = SpotlightWindowItemID.agent(
            sceneID: registered.state.sceneID, workspaceID: workspace.id, tabID: tabA.id, sessionID: sessionA
        ).rawValue
        let expectedAgentBID = SpotlightWindowItemID.agent(
            sceneID: registered.state.sceneID, workspaceID: workspace.id, tabID: tabB.id, sessionID: sessionB
        ).rawValue
        XCTAssertEqual(Set(adapter.liveItems.keys), [expectedWindowID, expectedAgentAID, expectedAgentBID])

        let agentPayload = try? XCTUnwrap(adapter.liveItems[expectedAgentAID])
        XCTAssertEqual(agentPayload?.record.title, "Planner")
        XCTAssertEqual(agentPayload?.record.contentDescription, "make-work/agent")
        XCTAssertEqual(agentPayload?.record.keywords, ["make-work/agent"])
        for payload in adapter.liveItems.values {
            let joined = [payload.record.title, payload.record.displayName, payload.record.contentDescription ?? ""]
                + (payload.record.keywords ?? [])
            for field in joined {
                XCTAssertFalse(field.contains("CANARY_PROMPT_BODY"))
                XCTAssertFalse(field.contains("private-repo"))
                XCTAssertFalse(field.contains("sk-1234567890"))
            }
        }

        // Rename workspace to an unsafe label -> withdraws window AND all child agents.
        var unsafeWorkspace = workspace
        unsafeWorkspace.name = "https://internal.example.com/secret"
        registered.state.workspaceManager.workspaces = [unsafeWorkspace]
        registered.state.applyCoherentWindowTitle()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertTrue(adapter.liveItems.isEmpty, "Unsafe workspace label must withdraw window and every child agent")

        indexer.freezeForTermination()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [registered.state])
    }

    func testScale54Windows300AgentsZeroChatterAndO1InactiveRename() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let deletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        let indexer = SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: deletionRegistry,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows"
        )

        var windows: [WindowState] = []
        var targetWindow: WindowState?
        var targetWorkspace: WorkspaceModel?
        var targetWorkspaceID: UUID?
        var targetStreamingTab: ComposeTabState?
        var targetStreamingSessionID: UUID?
        var targetInactiveTabID: UUID?
        var targetInactiveSessionID: UUID?

        var remainingAgents = 300
        for index in 0 ..< 54 {
            let countForWindow = min(remainingAgents, index < 30 ? 6 : 5)
            remainingAgents -= countForWindow
            var tabs: [ComposeTabState] = [
                ComposeTabState(name: "T1", activeAgentSessionID: UUID()),
                ComposeTabState(name: "New Session", activeAgentSessionID: UUID()),
                ComposeTabState(name: "Unbound Draft", activeAgentSessionID: nil)
            ]
            for agentIndex in 0 ..< countForWindow {
                let sessionID = UUID()
                let tab = ComposeTabState(name: "Agent-\(index)-\(agentIndex)", activeAgentSessionID: sessionID)
                tabs.append(tab)
                if index == 17, agentIndex == 0 {
                    targetStreamingTab = tab
                    targetStreamingSessionID = sessionID
                }
                if index == 17, agentIndex == countForWindow - 1 {
                    targetInactiveTabID = tab.id
                    targetInactiveSessionID = sessionID
                }
            }
            var workspace = WorkspaceModel(name: "Workspace-\(index)", repoPaths: [])
            workspace.composeTabs = tabs
            workspace.activeComposeTabID = tabs.first?.id
            workspace.stashedTabs = [StashedTab(tab: ComposeTabState(name: "Stashed-\(index)", activeAgentSessionID: UUID()))]
            let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: workspace)
            windows.append(entry.state)
            if index == 17 {
                targetWindow = entry.state
                targetWorkspace = workspace
                targetWorkspaceID = workspace.id
            }
        }
        XCTAssertEqual(remainingAgents, 0)

        if let targetWindow, let targetWorkspace, let targetStreamingTab, let targetStreamingSessionID {
            _ = await SpotlightTestHelpers.installLoadedWriter(
                in: targetWindow,
                workspace: targetWorkspace,
                tab: targetStreamingTab,
                sessionID: targetStreamingSessionID,
                installMetadata: true
            )
        }

        // Also register an ephemeral workspace window that must be excluded.
        var ephemeral = WorkspaceModel(name: "Scratch", repoPaths: [])
        ephemeral.isEphemeral = true
        let ephemeralEntry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ephemeral)
        windows.append(ephemeralEntry.state)

        indexer.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)

        XCTAssertEqual(adapter.liveItems.count, 354, "Expected 54 eligible windows + 300 named bound tabs")
        XCTAssertEqual(adapter.operations.first, .deleteDomain(["dev.minibrain.agent.open-windows"]))

        // Verify real streaming metadata updates, typing, and focus changes produce zero scans or writes.
        indexer.test_resetCounters()
        adapter.resetLog()
        if let targetWindow, let targetWorkspaceID,
           let targetStreamingTab, let targetStreamingSessionID,
           var activeTab = targetWindow.workspaceManager.activeWorkspace?.composeTabs.first
        {
            for step in 1 ... 5 {
                let updatedEntry = AgentSessionIndexEntry(
                    id: targetStreamingSessionID,
                    tabID: targetStreamingTab.id,
                    name: targetStreamingTab.name,
                    savedAt: Date().addingTimeInterval(TimeInterval(step)),
                    itemCount: step + 1,
                    autoEditEnabled: false,
                    hasUnknownConversationContent: false,
                    isMCPOriginated: false,
                    worktreeBindingSummaries: [],
                    activeWorktreeMergeSummaries: []
                )
                targetWindow.agentModeViewModel.sessionIndexStore.applyLocalUpsert(updatedEntry)
            }
            activeTab.promptText = "User is typing a long prompt..."
            _ = targetWindow.workspaceManager.updateStoredComposeTabSnapshot(activeTab, workspaceID: targetWorkspaceID)
            targetWindow.applyFocus(true)
            targetWindow.applyFocus(false)
        }
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler, by: 0.5)
        XCTAssertEqual(indexer.test_flushCount, 0)
        XCTAssertEqual(indexer.test_windowsVisitedCount, 0)
        XCTAssertEqual(indexer.test_tabRowsVisitedCount, 0)
        XCTAssertEqual(indexer.test_sessionsEvaluatedCount, 0)
        XCTAssertEqual(indexer.test_bindingLookupsCount, 0)
        XCTAssertEqual(indexer.test_metadataMembershipEventsCount, 0)
        XCTAssertTrue(adapter.operations.isEmpty)

        // Inactive rename replaces only one ID with O(1) binding lookups and without visiting unrelated windows.
        if let targetWindow, let targetWorkspaceID, let targetInactiveTabID, let targetInactiveSessionID {
            _ = targetWindow.workspaceManager.updateComposeTabPresentation(
                workspaceID: targetWorkspaceID,
                tabIDs: [targetInactiveTabID]
            ) { _, presentation in
                presentation.name = "Builder"
            }
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)

            XCTAssertEqual(indexer.test_windowsVisitedCount, 1)
            XCTAssertEqual(indexer.test_tabRowsVisitedCount, 1)
            XCTAssertEqual(indexer.test_sessionsEvaluatedCount, 1)
            XCTAssertEqual(indexer.test_bindingLookupsCount, 2, "Expected O(1) reverse lookup in reconcile + candidate check")
            XCTAssertEqual(adapter.operations.count, 1)
            if case let .upsert(payloads) = adapter.operations.first {
                XCTAssertEqual(payloads.count, 1)
                XCTAssertEqual(payloads[0].record.title, "Builder")
                XCTAssertEqual(
                    payloads[0].record.id,
                    .agent(
                        sceneID: targetWindow.sceneID,
                        workspaceID: targetWorkspaceID,
                        tabID: targetInactiveTabID,
                        sessionID: targetInactiveSessionID
                    )
                )
            } else {
                XCTFail("Expected single upsert for inactive rename")
            }
        } else {
            XCTFail("Missing target window fixture")
        }

        // The feature switch: off leaves no entry, timer or observer, and on rebuilds the same index.
        let indexed = Set(adapter.liveItems.keys)
        adapter.resetLog()
        await indexer.stop().value
        XCTAssertEqual(adapter.operations, [.deleteDomain(["dev.minibrain.agent.open-windows"])])
        XCTAssertTrue(adapter.liveItems.isEmpty)
        XCTAssertEqual(scheduler.pendingTimerCount, 0)
        XCTAssertNil(manager.spotlightObserver)
        windows.forEach { $0.applyCoherentWindowTitle() }
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertEqual(adapter.operations.count, 1, "Nothing is read or written while it is off")

        let replacement = SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: deletionRegistry,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows"
        )
        replacement.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: replacement, scheduler: scheduler)
        XCTAssertEqual(Set(adapter.liveItems.keys), indexed)

        replacement.freezeForTermination()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: windows)
    }

    func testSwitchingBackOnWaitsForTheOldRemoval() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let registered = SpotlightTestHelpers.registerEligibleWindow(
            manager: manager, workspace: WorkspaceModel(name: "Core", repoPaths: [])
        )
        func makeIndexer() async -> SpotlightWindowIndexer {
            await SpotlightWindowIndexer(
                windowStatesManager: manager, adapter: adapter, scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
        }
        let first = await makeIndexer()
        first.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: first, scheduler: scheduler)
        XCTAssertEqual(adapter.liveItems.count, 1)

        adapter.resetLog()
        adapter.holdAllOperations = true
        let removal = first.stop()
        let held = await adapter.waitForHeldOperation()
        let second = await makeIndexer()
        second.start(after: removal)
        await SpotlightTestHelpers.settleAsync()
        XCTAssertEqual(adapter.operations.count, 1, "The new indexer must not write while the old removal is under way")

        adapter.holdAllOperations = false
        held.resume()
        await SpotlightTestHelpers.advanceAndDrain(indexer: second, scheduler: scheduler)
        XCTAssertEqual(adapter.liveItems.count, 1)
        second.freezeForTermination()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [registered.state])
    }

    func testOnlyThePackagedAppIndexes() {
        let app = URL(fileURLWithPath: "/Applications/Minibrain.app"), tool = URL(fileURLWithPath: "/tmp/RepoPrompt")
        XCTAssertTrue(SpotlightWindowIndexer.isAvailable(bundleURL: app, isUnitTest: false))
        XCTAssertFalse(SpotlightWindowIndexer.isAvailable(bundleURL: tool, isUnitTest: false))
        XCTAssertFalse(SpotlightWindowIndexer.isAvailable(bundleURL: app, isUnitTest: true))
    }

    func testLifecycleConflictsWritersRekeyAndDeletionRollbackCommit() async throws {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let deletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        let indexer = SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: deletionRegistry,
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows"
        )

        let sessionID = UUID()
        let tab = ComposeTabState(name: "Coordinator", activeAgentSessionID: sessionID)
        var workspace = WorkspaceModel(name: "Core", repoPaths: [])
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id

        // The first window is indexed with its uncontested cold tab.
        let first = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: workspace)
        indexer.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        let firstWindowKey = SpotlightWindowItemID.window(sceneID: first.state.sceneID, workspaceID: workspace.id).rawValue
        let firstAgentKey = SpotlightWindowItemID.agent(
            sceneID: first.state.sceneID, workspaceID: workspace.id, tabID: tab.id, sessionID: sessionID
        ).rawValue
        XCTAssertEqual(Set(adapter.liveItems.keys), [firstWindowKey, firstAgentKey])

        // Opening a second window on the same workspace makes the cold tab contested -> agent suppressed!
        let second = SpotlightTestHelpers.registerEligibleWindow(
            manager: manager, workspace: workspace
        )
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        let secondWindowKey = SpotlightWindowItemID.window(sceneID: second.state.sceneID, workspaceID: workspace.id).rawValue
        let secondAgentKey = SpotlightWindowItemID.agent(
            sceneID: second.state.sceneID, workspaceID: workspace.id, tabID: tab.id, sessionID: sessionID
        ).rawValue
        XCTAssertEqual(Set(adapter.liveItems.keys), [firstWindowKey, secondWindowKey])

        // First window acquires idle loaded writer WITHOUT metadata -> stays suppressed (pending metadata).
        let firstSession = await SpotlightTestHelpers.installLoadedWriter(
            in: first.state, workspace: workspace, tab: tab, sessionID: sessionID, installMetadata: false
        )
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertEqual(Set(adapter.liveItems.keys), [firstWindowKey, secondWindowKey])

        // Owner-validated metadata arrives on first window -> publishes ONLY first window's scene.
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        let entry = AgentSessionIndexEntry(
            id: sessionID, tabID: tab.id, name: tab.name, savedAt: Date(), itemCount: 1,
            autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        first.state.agentModeViewModel.test_installSessionIndexSnapshot(
            [sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace
        )
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertEqual(Set(adapter.liveItems.keys), [firstWindowKey, secondWindowKey, firstAgentKey])

        // Conflicting stash added via .carriers while open tab names stay identical -> withdrawn!
        _ = first.state.workspaceManager.replaceComposeTabCarriers(
            workspaceID: workspace.id,
            composeTabs: [tab],
            stashedTabs: [StashedTab(tab: ComposeTabState(name: "Coordinator", activeAgentSessionID: sessionID))]
        )
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNil(adapter.liveItems[firstAgentKey])

        // Remove conflicting stash -> re-indexed!
        _ = first.state.workspaceManager.replaceComposeTabCarriers(
            workspaceID: workspace.id, composeTabs: [tab], stashedTabs: []
        )
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNotNil(adapter.liveItems[firstAgentKey])

        // Rekey first window's sceneID -> old keys withdrawn, new scene keys published.
        let newSceneID = UUID()
        first.state.commitRestoredKey(newSceneID)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        let rekeyedWindowKey = SpotlightWindowItemID.window(sceneID: newSceneID, workspaceID: workspace.id).rawValue
        let rekeyedAgentKey = SpotlightWindowItemID.agent(
            sceneID: newSceneID, workspaceID: workspace.id, tabID: tab.id, sessionID: sessionID
        ).rawValue
        XCTAssertNil(adapter.liveItems[firstWindowKey])
        XCTAssertNil(adapter.liveItems[firstAgentKey])
        XCTAssertNotNil(adapter.liveItems[rekeyedWindowKey])
        XCTAssertNotNil(adapter.liveItems[rekeyedAgentKey])

        // Writer transfer from first window to second window moves the scene key.
        _ = await first.state.agentModeViewModel.test_installPersistentSessionBinding(sessionID: nil, on: firstSession)
        _ = await SpotlightTestHelpers.installLoadedWriter(
            in: second.state, workspace: workspace, tab: tab, sessionID: sessionID, installMetadata: true
        )
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNil(adapter.liveItems[rekeyedAgentKey])
        XCTAssertNotNil(adapter.liveItems[secondAgentKey])

        // Deletion attempt + rollback keeps item; deletion commit withdraws it immediately.
        let attempt = try await AgentSessionActor.run {
            try deletionRegistry.beginDurableDeletion(sessionID: sessionID)
        }
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNotNil(adapter.liveItems[secondAgentKey])

        await AgentSessionActor.run {
            deletionRegistry.didFailDurableDeletion(attempt)
        }
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNotNil(adapter.liveItems[secondAgentKey])

        let commitAttempt = try await AgentSessionActor.run {
            try deletionRegistry.beginDurableDeletion(sessionID: sessionID)
        }
        await deletionRegistry.didCommitDurableDeletion(commitAttempt)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNil(adapter.liveItems[secondAgentKey])

        indexer.freezeForTermination()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [first.state, second.state])
    }

    func testInFlightRacesRecoveryEmptyRestartReindexDelegateExpiryAndTermination() async throws {
        // 1. Empty restart still awaits domain reset.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.beginLoading()
            manager.restoreCoordinator.finishLoading(entries: [])
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            indexer.start()
            await indexer.test_drainWorker()
            XCTAssertEqual(adapter.operations, [.deleteDomain(["dev.minibrain.agent.open-windows"])])
            indexer.freezeForTermination()
            await indexer.test_drainWorker()
        }

        // 2. Recovery after unavailable -> single 5s retry -> parks -> recovers on activation; permanent error does not spin.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            adapter.available = false
            let appNC = NotificationCenter()
            let wsNC = NotificationCenter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: appNC,
                workspaceNotificationCenter: wsNC,
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            let ws = WorkspaceModel(name: "Recoverable", repoPaths: [])
            let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)

            indexer.start()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            XCTAssertTrue(adapter.operations.isEmpty)
            XCTAssertEqual(scheduler.pendingTimerCount, 1, "Single 5s retry timer should be armed")

            // 5s retry fires while still unavailable -> parks with 0 timers (no spin).
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler, by: 5.0)
            XCTAssertEqual(scheduler.pendingTimerCount, 0)
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler, by: 30.0)
            XCTAssertTrue(adapter.operations.isEmpty)

            // Becomes available + app activation -> completes reset then upserts!
            let initialNow = scheduler.now()
            adapter.available = true
            appNC.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            await SpotlightTestHelpers.drainMainQueue()
            await indexer.test_drainWorker()
            XCTAssertEqual(adapter.liveItems.count, 1)

            // Expiry is an independent 24h interval; 12h renewal and wake shift expiry forward by 24h from each write.
            let expectedExpirySeconds: TimeInterval = 24 * 60 * 60
            let expectedRenewalSeconds: TimeInterval = 12 * 60 * 60
            let initialPayload = try XCTUnwrap(adapter.liveItems.values.first)
            XCTAssertEqual(
                initialPayload.expirationDate.timeIntervalSince(initialNow),
                expectedExpirySeconds,
                accuracy: 1.0
            )
            adapter.resetLog()
            await SpotlightTestHelpers.advanceAndDrain(
                indexer: indexer, scheduler: scheduler, by: expectedRenewalSeconds
            )
            let renewedNow = scheduler.now()
            let renewedPayload = try XCTUnwrap(adapter.liveItems.values.first)
            XCTAssertEqual(adapter.operations.count, 1)
            XCTAssertEqual(
                renewedPayload.expirationDate.timeIntervalSince(renewedNow),
                expectedExpirySeconds,
                accuracy: 1.0
            )
            XCTAssertEqual(
                renewedPayload.expirationDate.timeIntervalSince(initialPayload.expirationDate),
                expectedRenewalSeconds,
                accuracy: 1.0
            )

            adapter.resetLog()
            let wakeJump = expectedRenewalSeconds + 60
            scheduler.jumpWithoutFiring(by: wakeJump)
            let wakeNow = scheduler.now()
            wsNC.post(name: NSWorkspace.didWakeNotification, object: nil)
            await SpotlightTestHelpers.drainMainQueue()
            await indexer.test_drainWorker()
            let wakePayload = try XCTUnwrap(adapter.liveItems.values.first)
            XCTAssertEqual(adapter.operations.count, 1)
            XCTAssertEqual(
                wakePayload.expirationDate.timeIntervalSince(wakeNow),
                expectedExpirySeconds,
                accuracy: 1.0
            )
            XCTAssertEqual(
                wakePayload.expirationDate.timeIntervalSince(renewedPayload.expirationDate),
                wakeJump,
                accuracy: 1.0
            )

            // Reindex delegate: identifiers (supplied adapter, vanished delete, present upsert, foreign ignored, ack once).
            let suppliedAdapter = RecordingSpotlightIndexAdapter()
            let vanishedID = SpotlightWindowItemID.window(sceneID: UUID(), workspaceID: UUID()).rawValue
            let presentID = try XCTUnwrap(adapter.liveItems.keys.first)
            let ackCounter = LockCounter()
            await indexer.test_handleReindexIdentifiers(
                [presentID, vanishedID, "foreign.unrelated.id"],
                adapter: suppliedAdapter
            ) { ackCounter.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(ackCounter.value, 1)
            XCTAssertEqual(suppliedAdapter.operations.count, 2)
            XCTAssertEqual(suppliedAdapter.operations[0], .deleteIDs([vanishedID]))
            XCTAssertNotNil(suppliedAdapter.liveItems[presentID])

            // Reindex all replays current items on supplied adapter and acks once.
            let allAdapter = RecordingSpotlightIndexAdapter()
            let allAck = LockCounter()
            await indexer.test_handleReindexAll(adapter: allAdapter) { allAck.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(allAck.value, 1)
            XCTAssertNotNil(allAdapter.liveItems[presentID])
            indexer.freezeForTermination()
            await indexer.test_drainWorker()
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [entry.state])
        }

        // 3. Held writes across rename, failed add + close, delete + reopen, and termination cleanup (1 op in flight).
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )

            let sessionID = UUID()
            let tab = ComposeTabState(name: "Primary", activeAgentSessionID: sessionID)
            var ws = WorkspaceModel(name: "RaceWS", repoPaths: [])
            ws.composeTabs = [tab]
            ws.activeComposeTabID = tab.id
            let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)

            indexer.start()
            await indexer.test_drainWorker() // finishes startup domain reset

            // Hold upsert across rename.
            adapter.holdAllOperations = true
            scheduler.advance(by: 0.25)
            let heldInitial = await adapter.waitForHeldOperation()
            XCTAssertEqual(adapter.maxConcurrentInFlight, 1)

            // Rename while initial upsert is in flight.
            _ = entry.state.workspaceManager.updateComposeTabPresentation(workspaceID: ws.id, tabIDs: [tab.id]) { _, p in
                p.name = "Secondary"
            }
            scheduler.advance(by: 0.25)
            await SpotlightTestHelpers.drainMainQueue()
            await SpotlightTestHelpers.settleAsync()
            XCTAssertEqual(adapter.inFlightCount, 1, "Must keep strictly one operation in flight")

            // Release initial upsert -> follow-up upsert for "Secondary" starts immediately.
            heldInitial.resume()
            let heldRename = await adapter.waitForHeldOperation()
            XCTAssertEqual(adapter.maxConcurrentInFlight, 1)
            if case let .upsert(payloads) = heldRename.operation {
                XCTAssertEqual(payloads.map(\.record.title), ["Secondary"])
            } else {
                XCTFail("Expected follow-up upsert for renamed title")
            }

            // Fail the in-flight upsert AND close the last window -> uncertain ID preserved and deleted on recovery!
            entry.state.beginClose()
            manager.unregisterWindowState(entry.state)
            scheduler.advance(by: 0.25)
            await SpotlightTestHelpers.drainMainQueue()
            await SpotlightTestHelpers.settleAsync()
            heldRename.resume(throwing: NSError(domain: CSIndexError.errorDomain, code: CSIndexError.Code.indexUnavailableError.rawValue))
            await indexer.test_drainWorker()

            let snapshotAfterFailure = await indexer.test_workerSnapshot()
            XCTAssertFalse(snapshotAfterFailure.uncertain.isEmpty, "Uncertain ID must survive failed add + last-window close")

            // Recover on 5s retry -> holds delete; call freezeForTermination() synchronously while delete is in flight.
            scheduler.advance(by: 5.0)
            let heldCleanupDelete = await adapter.waitForHeldOperation()
            if case .deleteIDs = heldCleanupDelete.operation {
                // expected repair delete
            } else {
                XCTFail("Expected deleteIDs repair after failed add + close")
            }

            indexer.freezeForTermination()
            let frozenSnap = await indexer.test_workerSnapshot()
            XCTAssertTrue(frozenSnap.isFrozen)
            heldCleanupDelete.resume()

            let heldTerminationReset = await adapter.waitForHeldOperation()
            XCTAssertEqual(heldTerminationReset.operation, .deleteDomain(["dev.minibrain.agent.open-windows"]))
            heldTerminationReset.resume()
            await indexer.test_drainWorker()
            XCTAssertEqual(adapter.maxConcurrentInFlight, 1)
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [entry.state])
        }

        // 4. Permanent failure never spins.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            adapter.nextError = NSError(
                domain: CSIndexError.errorDomain,
                code: CSIndexError.Code.indexingUnsupported.rawValue
            )
            let appNC = NotificationCenter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: appNC,
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            indexer.start()
            await indexer.test_drainWorker()
            XCTAssertEqual(adapter.operations.count, 1)
            XCTAssertEqual(scheduler.pendingTimerCount, 0)
            appNC.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler, by: 60)
            XCTAssertEqual(adapter.operations.count, 1, "Permanent failure must never spin")
            indexer.freezeForTermination()
            await indexer.test_drainWorker()
        }
    }

    func testPermanentUpsertErrorStillAllowsDeletionsAndStaleReconcile() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let indexer = await SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows"
        )

        let ws1 = WorkspaceModel(name: "WS-One", repoPaths: [])
        let ws2 = WorkspaceModel(name: "WS-Two", repoPaths: [])
        let w1 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws1)
        let w2 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws2)
        let w1Key = SpotlightWindowItemID.window(sceneID: w1.state.sceneID, workspaceID: ws1.id).rawValue
        let w2Key = SpotlightWindowItemID.window(sceneID: w2.state.sceneID, workspaceID: ws2.id).rawValue

        indexer.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertEqual(Set(adapter.liveItems.keys), [w1Key, w2Key])

        // Permanent upsert error parks future upserts without disabling deletions or stale reconciliation.
        adapter.resetLog()
        adapter.nextError = NSError(domain: CSIndexError.errorDomain, code: CSIndexError.Code.quotaExceeded.rawValue)
        let ws3 = WorkspaceModel(name: "WS-Three", repoPaths: [])
        let w3 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws3)
        let w3Key = SpotlightWindowItemID.window(sceneID: w3.state.sceneID, workspaceID: ws3.id).rawValue
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        let snap = await indexer.test_workerSnapshot()
        XCTAssertTrue(snap.hasPermanentUpsertFailure)
        XCTAssertFalse(snap.hasPermanentFailure)
        XCTAssertEqual(scheduler.pendingTimerCount, 0)

        // Opening another window must NOT spin upserts.
        adapter.resetLog()
        let ws4 = WorkspaceModel(name: "WS-Four", repoPaths: [])
        let w4 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws4)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler, by: 10.0)
        XCTAssertTrue(adapter.operations.isEmpty, "Permanent upsert failure must not spin on new windows")

        // Closing W1 (journaled) and W3 (uncertain from failed upsert) MUST still issue deletes.
        w1.state.beginClose()
        manager.unregisterWindowState(w1.state)
        w3.state.beginClose()
        manager.unregisterWindowState(w3.state)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNil(adapter.liveItems[w1Key], "Journaled closed window must still be deleted after permanent upsert error")
        XCTAssertNotNil(adapter.liveItems[w2Key])
        let deletedIDs = adapter.operations.flatMap { op -> [String] in
            if case let .deleteIDs(ids) = op { return ids }
            return []
        }
        XCTAssertTrue(deletedIDs.contains(w1Key))
        XCTAssertTrue(deletedIDs.contains(w3Key))

        // Stale-hit reconciliation must also still delete.
        adapter.resetLog()
        let staleID = SpotlightWindowItemID.window(sceneID: UUID(), workspaceID: UUID())
        indexer.reconcileStaleHit(staleID)
        await indexer.test_drainWorker()
        XCTAssertEqual(adapter.operations, [.deleteIDs([staleID.rawValue])])

        indexer.freezeForTermination()
        await indexer.test_drainWorker()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [w1.state, w2.state, w3.state, w4.state])
    }

    func testReindexRecoveryPreservesPendingDeletesAndMixedIDAtomicity() async {
        // Part A: Unavailable reindexAll must preserve pending deletions until recovery.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let appNC = NotificationCenter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: appNC,
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            let ws1 = WorkspaceModel(name: "Keep-WS", repoPaths: [])
            let ws2 = WorkspaceModel(name: "Drop-WS", repoPaths: [])
            let w1 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws1)
            let w2 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws2)
            let w1Key = SpotlightWindowItemID.window(sceneID: w1.state.sceneID, workspaceID: ws1.id).rawValue
            let w2Key = SpotlightWindowItemID.window(sceneID: w2.state.sceneID, workspaceID: ws2.id).rawValue

            indexer.start()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            XCTAssertEqual(Set(adapter.liveItems.keys), [w1Key, w2Key])

            // Index becomes unavailable, W2 closes, and reindexAll arrives while unavailable.
            adapter.available = false
            w2.state.beginClose()
            manager.unregisterWindowState(w2.state)
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            let ack = LockCounter()
            await indexer.test_handleReindexAll { ack.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(ack.value, 1)
            XCTAssertNotNil(adapter.liveItems[w2Key], "Still unavailable so delete has not run yet")

            // Recovery MUST delete W2 and re-upsert W1.
            adapter.resetLog()
            adapter.available = true
            appNC.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            await SpotlightTestHelpers.drainMainQueue()
            await indexer.test_drainWorker()
            XCTAssertEqual(Set(adapter.liveItems.keys), [w1Key], "Pending deletion of W2 must survive unavailable reindexAll")
            XCTAssertTrue(adapter.operations.contains(.deleteIDs([w2Key])))

            // Available reindexAll with needsStartupReset == false must ALSO preserve pending deletions.
            let ws3 = WorkspaceModel(name: "PendingDrop-WS", repoPaths: [])
            let ws4 = WorkspaceModel(name: "HoldTrigger-WS", repoPaths: [])
            let w3 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws3)
            let w4 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws4)
            let w3Key = SpotlightWindowItemID.window(sceneID: w3.state.sceneID, workspaceID: ws3.id).rawValue
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            XCTAssertNotNil(adapter.liveItems[w3Key])

            adapter.resetLog()
            adapter.holdAllOperations = true
            w4.state.beginClose()
            manager.unregisterWindowState(w4.state)
            scheduler.advance(by: 0.25)
            await SpotlightTestHelpers.drainMainQueue()
            let heldW4Delete = await adapter.waitForHeldOperation()

            // While W4's delete is held, close W3 (pending deletion) and enqueue available reindexAll.
            w3.state.beginClose()
            manager.unregisterWindowState(w3.state)
            scheduler.advance(by: 0.25)
            await SpotlightTestHelpers.drainMainQueue()
            await indexer.test_flushWorkerDispatches()
            let availAllAck = LockCounter()
            await indexer.test_handleReindexAll { availAllAck.increment() }

            adapter.holdAllOperations = false
            heldW4Delete.resume()
            await indexer.test_drainWorker()
            XCTAssertEqual(availAllAck.value, 1)
            XCTAssertEqual(Set(adapter.liveItems.keys), [w1Key], "Available reindexAll must delete W3 instead of discarding pending deletes")

            indexer.freezeForTermination()
            await indexer.test_drainWorker()
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [w1.state, w2.state, w3.state, w4.state])
        }

        // Part B: Mixed-ID delete failure must preserve requested upserts; delayed delete must not replay withdrawn metadata.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            let ws1 = WorkspaceModel(name: "Live-WS", repoPaths: [])
            let w1 = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws1)
            let w1Key = SpotlightWindowItemID.window(sceneID: w1.state.sceneID, workspaceID: ws1.id).rawValue
            let vanishedKey = SpotlightWindowItemID.window(sceneID: UUID(), workspaceID: UUID()).rawValue

            indexer.start()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            XCTAssertEqual(Set(adapter.liveItems.keys), [w1Key])

            // 1. Delete fails transiently on mixed-ID reindex -> retry must both delete vanishedKey AND upsert w1Key.
            adapter.resetLog()
            adapter.nextError = NSError(domain: CSIndexError.errorDomain, code: CSIndexError.Code.indexUnavailableError.rawValue)
            let failedMixAck = LockCounter()
            await indexer.test_handleReindexIdentifiers([vanishedKey, w1Key]) { failedMixAck.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(failedMixAck.value, 1)

            adapter.resetLog()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler, by: 5.0)
            XCTAssertTrue(adapter.operations.contains(.deleteIDs([vanishedKey])))
            let reupsertedIDs = adapter.operations.flatMap { op -> [String] in
                if case let .upsert(payloads) = op { return payloads.map(\.record.id.rawValue) }
                return []
            }
            XCTAssertTrue(reupsertedIDs.contains(w1Key), "Requested upsert must not be lost when mixed-ID delete fails")

            // 2. Delayed delete during mixed-ID reindex must recompute fresh desired state after suspension.
            adapter.resetLog()
            adapter.holdAllOperations = true
            let delayedAck = LockCounter()
            let reindexTask = Task {
                await indexer.test_handleReindexIdentifiers([vanishedKey, w1Key]) { delayedAck.increment() }
            }
            let heldDelete = await adapter.waitForHeldOperation()
            XCTAssertEqual(heldDelete.operation, .deleteIDs([vanishedKey]))

            // While delete is suspended, rename W1 to an unsafe embedded-path label -> withdrawn from desired!
            var unsafeWS = ws1
            unsafeWS.name = "Inspect /tmp/private.env"
            w1.state.workspaceManager.workspaces = [unsafeWS]
            w1.state.applyCoherentWindowTitle()
            scheduler.advance(by: 0.25)
            await SpotlightTestHelpers.drainMainQueue()
            await indexer.test_flushWorkerDispatches()

            // Release the delayed delete; worker must delete W1 and NEVER upsert the withdrawn record!
            adapter.holdAllOperations = false
            heldDelete.resume()
            await reindexTask.value
            await indexer.test_drainWorker()

            XCTAssertEqual(delayedAck.value, 1)
            XCTAssertNil(adapter.liveItems[w1Key], "Withdrawn item must be deleted after delayed mixed-ID delete")
            let postSuspensionUpserts = adapter.operations.filter {
                if case .upsert = $0 { return true }
                return false
            }
            XCTAssertTrue(postSuspensionUpserts.isEmpty, "Delayed delete must never replay withdrawn metadata")

            indexer.freezeForTermination()
            await indexer.test_drainWorker()
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [w1.state])
        }
    }

    func testDelegateReindexArrivingDuringFailingRetryAcknowledgesOnceAndRecovers() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let appNC = NotificationCenter()
        let indexer = await SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            notificationCenter: appNC,
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows"
        )

        let ws = WorkspaceModel(name: "RetryWS", repoPaths: [])
        let w = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
        let wKey = SpotlightWindowItemID.window(sceneID: w.state.sceneID, workspaceID: ws.id).rawValue
        let vanishedKey = SpotlightWindowItemID.window(sceneID: UUID(), workspaceID: UUID()).rawValue

        // Initial startup reset + window delta fail transiently (unavailable) -> arms single 5s retry.
        adapter.available = false
        indexer.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertEqual(scheduler.pendingTimerCount, 1)

        // Advance 5s so single retry is actively in flight and hold it.
        adapter.available = true
        adapter.holdAllOperations = true
        scheduler.advance(by: 5.0)
        let heldRetry = await adapter.waitForHeldOperation()
        XCTAssertEqual(heldRetry.operation, .deleteDomain(["dev.minibrain.agent.open-windows"]))

        // Delegate requests arrive WHILE the failing single retry is in flight.
        let allAck = LockCounter()
        let idsAck = LockCounter()
        let allTask = Task {
            await indexer.test_handleReindexAll { allAck.increment() }
        }
        let idsTask = Task {
            await indexer.test_handleReindexIdentifiers([vanishedKey, wKey]) { idsAck.increment() }
        }
        await allTask.value
        await idsTask.value

        // Fail the single retry so the worker exhausts retry and parks -> both delegate requests MUST ack once!
        adapter.holdAllOperations = false
        heldRetry.resume(
            throwing: NSError(domain: CSIndexError.errorDomain, code: CSIndexError.Code.indexUnavailableError.rawValue)
        )
        await indexer.test_drainWorker()
        XCTAssertEqual(allAck.value, 1, "Reindex-all arriving during failing retry must be acknowledged once before parking")
        XCTAssertEqual(idsAck.value, 1, "Reindex-identifiers arriving during failing retry must be acknowledged once before parking")
        XCTAssertEqual(scheduler.pendingTimerCount, 0, "Worker should be parked after exhausting single retry")

        // Subsequent activation recovers and reconciles all desired items cleanly.
        appNC.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await SpotlightTestHelpers.drainMainQueue()
        await indexer.test_drainWorker()
        XCTAssertEqual(Set(adapter.liveItems.keys), [wKey])
        XCTAssertEqual(allAck.value, 1)
        XCTAssertEqual(idsAck.value, 1)

        indexer.freezeForTermination()
        await indexer.test_drainWorker()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [w.state])
    }

    func testMetadataMembershipTransitionsAddUpdateAndRemove() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let scheduler = ManualSpotlightWindowScheduler()
        let adapter = RecordingSpotlightIndexAdapter()
        let indexer = await SpotlightWindowIndexer(
            windowStatesManager: manager,
            adapter: adapter,
            scheduler: scheduler,
            deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: NotificationCenter(),
            domainIdentifier: "dev.minibrain.agent.open-windows"
        )

        let sessionID = UUID()
        let tab = ComposeTabState(name: "Inspector", activeAgentSessionID: sessionID)
        var ws = WorkspaceModel(name: "MetaWS", repoPaths: [])
        ws.composeTabs = [tab]
        ws.activeComposeTabID = tab.id
        let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: ws.id, activationEpoch: 1)
        entry.state.agentModeViewModel.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: ws)
        _ = await SpotlightTestHelpers.installLoadedWriter(
            in: entry.state, workspace: ws, tab: tab, sessionID: sessionID, installMetadata: false
        )

        let agentKey = SpotlightWindowItemID.agent(
            sceneID: entry.state.sceneID, workspaceID: ws.id, tabID: tab.id, sessionID: sessionID
        ).rawValue

        indexer.start()
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNil(adapter.liveItems[agentKey], "Loaded writer without metadata entry must remain suppressed")

        // Adding metadata entry publishes only this session.
        indexer.test_resetCounters()
        let initialEntry = AgentSessionIndexEntry(
            id: sessionID, tabID: tab.id, name: tab.name, savedAt: Date(), itemCount: 1,
            autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        entry.state.agentModeViewModel.sessionIndexStore.applyLocalUpsert(initialEntry)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNotNil(adapter.liveItems[agentKey])
        XCTAssertEqual(indexer.test_sessionsEvaluatedCount, 1)
        XCTAssertEqual(indexer.test_bindingLookupsCount, 1)

        // Updating existing metadata entry (streaming) triggers zero work.
        indexer.test_resetCounters()
        adapter.resetLog()
        let updatedEntry = AgentSessionIndexEntry(
            id: sessionID, tabID: tab.id, name: tab.name, savedAt: Date().addingTimeInterval(5), itemCount: 9,
            autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        entry.state.agentModeViewModel.sessionIndexStore.applyLocalUpsert(updatedEntry)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertEqual(indexer.test_metadataMembershipEventsCount, 0)
        XCTAssertEqual(indexer.test_flushCount, 0)
        XCTAssertEqual(indexer.test_sessionsEvaluatedCount, 0)
        XCTAssertEqual(indexer.test_bindingLookupsCount, 0)
        XCTAssertTrue(adapter.operations.isEmpty)

        // Removing metadata entry withdraws the published agent.
        indexer.test_resetCounters()
        entry.state.agentModeViewModel.sessionIndexStore.applyLocalRemoval(sessionID: sessionID)
        await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
        XCTAssertNil(adapter.liveItems[agentKey])
        XCTAssertEqual(indexer.test_sessionsEvaluatedCount, 1)

        indexer.freezeForTermination()
        await indexer.test_drainWorker()
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [entry.state])
    }

    func testOfflineReindexAllABARepairStartupResetBarrierAndQuitCleanupDuringDelegateDelete() async {
        // 1. Offline reindexAll + A -> B -> A edit still replays on recovery.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let appNC = NotificationCenter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: appNC,
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            var ws = WorkspaceModel(name: "Primary", repoPaths: [])
            let wsDrop = WorkspaceModel(name: "PendingDeleteBarrier", repoPaths: [])
            let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
            let dropEntry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: wsDrop)
            let windowItemID = SpotlightWindowItemID.window(sceneID: entry.state.sceneID, workspaceID: ws.id)
            let windowKey = windowItemID.rawValue
            let dropKey = SpotlightWindowItemID.window(sceneID: dropEntry.state.sceneID, workspaceID: wsDrop.id).rawValue

            indexer.start()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            XCTAssertEqual(adapter.liveItems[windowKey]?.record.title, "Primary")
            XCTAssertNotNil(adapter.liveItems[dropKey])

            // Go offline, queue a pending delete ahead of upserts so Secondary is never drained into uncertainIDs, and receive reindexAll.
            adapter.resetLog()
            adapter.available = false
            dropEntry.state.beginClose()
            manager.unregisterWindowState(dropEntry.state)
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            let ack = LockCounter()
            await indexer.test_handleReindexAll { ack.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(ack.value, 1)

            // Rename Primary -> Secondary -> Primary while still offline; verify windowItemID is NOT in uncertainIDs (isolating needsFullReindex).
            ws.name = "Secondary"
            entry.state.workspaceManager.workspaces = [ws]
            entry.state.applyCoherentWindowTitle()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)

            ws.name = "Primary"
            entry.state.workspaceManager.workspaces = [ws]
            entry.state.applyCoherentWindowTitle()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)

            let snapBeforeRecovery = await indexer.test_workerSnapshot()
            XCTAssertFalse(
                snapBeforeRecovery.uncertain.contains(windowItemID),
                "Pending delete must prevent Secondary from entering uncertainIDs so needsFullReindex is directly tested"
            )

            // Recovery MUST delete PendingDeleteBarrier AND still replay Primary even though journal matches Primary.
            adapter.resetLog()
            adapter.available = true
            appNC.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            await SpotlightTestHelpers.drainMainQueue()
            await indexer.test_drainWorker()
            XCTAssertNil(adapter.liveItems[dropKey])
            let upsertedTitles = adapter.operations.flatMap { op -> [String] in
                if case let .upsert(payloads) = op { return payloads.map(\.record.title) }
                return []
            }
            XCTAssertEqual(upsertedTitles, ["Primary"], "Offline reindexAll repair must survive A->B->A edits")

            indexer.freezeForTermination()
            await indexer.test_drainWorker()
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [entry.state, dropEntry.state])
        }

        // 2. Delegate reindexIdentifiers enforces the needsStartupReset barrier before upserting.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            let ws = WorkspaceModel(name: "BarrierWS", repoPaths: [])
            let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
            let windowKey = SpotlightWindowItemID.window(sceneID: entry.state.sceneID, workspaceID: ws.id).rawValue

            adapter.available = false
            indexer.start()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            let snapBefore = await indexer.test_workerSnapshot()
            XCTAssertTrue(snapBefore.needsStartupReset)

            // When reset fails transiently during reindexIdentifiers, upsert must NOT bypass the reset barrier.
            adapter.resetLog()
            adapter.available = true
            adapter.nextError = NSError(domain: CSIndexError.errorDomain, code: CSIndexError.Code.indexUnavailableError.rawValue)
            let failedAck = LockCounter()
            await indexer.test_handleReindexIdentifiers([windowKey]) { failedAck.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(failedAck.value, 1)
            XCTAssertEqual(adapter.operations, [.deleteDomain(["dev.minibrain.agent.open-windows"])])
            XCTAssertTrue(adapter.liveItems.isEmpty, "Delegate reindex must never upsert before startup reset succeeds")

            // Once reset succeeds, deleteDomain runs BEFORE upsert.
            adapter.resetLog()
            let okAck = LockCounter()
            await indexer.test_handleReindexIdentifiers([windowKey]) { okAck.increment() }
            await indexer.test_drainWorker()
            XCTAssertEqual(okAck.value, 1)
            XCTAssertEqual(adapter.operations.count, 2)
            XCTAssertEqual(adapter.operations[0], .deleteDomain(["dev.minibrain.agent.open-windows"]))
            XCTAssertNotNil(adapter.liveItems[windowKey])

            indexer.freezeForTermination()
            await indexer.test_drainWorker()
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [entry.state])
        }

        // 3. freezeForTermination() during an in-flight delegate delete re-pumps quit domain cleanup.
        do {
            let manager = SpotlightTestHelpers.makeManager()
            manager.restoreCoordinator.disable()
            let scheduler = ManualSpotlightWindowScheduler()
            let adapter = RecordingSpotlightIndexAdapter()
            let indexer = await SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: scheduler,
                deletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: "dev.minibrain.agent.open-windows"
            )
            let ws = WorkspaceModel(name: "QuitCleanupWS", repoPaths: [])
            let entry = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
            let windowKey = SpotlightWindowItemID.window(sceneID: entry.state.sceneID, workspaceID: ws.id).rawValue
            let vanishedKey = SpotlightWindowItemID.window(sceneID: UUID(), workspaceID: UUID()).rawValue

            indexer.start()
            await SpotlightTestHelpers.advanceAndDrain(indexer: indexer, scheduler: scheduler)
            XCTAssertNotNil(adapter.liveItems[windowKey])

            adapter.resetLog()
            adapter.holdAllOperations = true
            let ack = LockCounter()
            let reindexTask = Task {
                await indexer.test_handleReindexIdentifiers([vanishedKey, windowKey]) { ack.increment() }
            }
            let heldDelete = await adapter.waitForHeldOperation()
            XCTAssertEqual(heldDelete.operation, .deleteIDs([vanishedKey]))

            // Trigger termination freeze while delegate delete is suspended in flight.
            indexer.freezeForTermination()
            await indexer.test_flushWorkerDispatches()

            // Release delegate delete -> quit domain cleanup MUST re-pump and run (not be stranded), with zero upserts!
            heldDelete.resume()
            await reindexTask.value
            let heldTerminationReset = await adapter.waitForHeldOperation()
            XCTAssertEqual(heldTerminationReset.operation, .deleteDomain(["dev.minibrain.agent.open-windows"]))
            adapter.holdAllOperations = false
            heldTerminationReset.resume()
            await indexer.test_drainWorker()

            XCTAssertEqual(ack.value, 1)
            XCTAssertTrue(adapter.liveItems.isEmpty)
            let postFreezeUpserts = adapter.operations.filter {
                if case .upsert = $0 { return true }
                return false
            }
            XCTAssertTrue(postFreezeUpserts.isEmpty)
            await SpotlightTestHelpers.tearDown(manager: manager, windows: [entry.state])
        }
    }
}

@MainActor
private final class DeterministicSuspensionGate {
    private var entered = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndSuspend() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        guard !released else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if released || Task.isCancelled {
                    continuation.resume()
                    return
                }
                releaseWaiter = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.release()
            }
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            enterWaiter = continuation
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class LockCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int {
        lock.withLock { _value }
    }

    func increment() {
        lock.withLock { _value += 1 }
    }
}

// MARK: - SpotlightWindowRoutingTests

@MainActor
final class SpotlightWindowRoutingTests: XCTestCase {
    func testUserActivityValidationDeclinesForeignAndMalformed() async {
        let manager = SpotlightTestHelpers.makeManager()
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        let router = await AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            spotlightNotificationCenter: NotificationCenter(),
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) }
        )

        let foreign = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        XCTAssertFalse(AppDelegate.handleSpotlightUserActivity(foreign, router: router))

        let missingID = NSUserActivity(activityType: CSSearchableItemActionType)
        XCTAssertFalse(AppDelegate.handleSpotlightUserActivity(missingID, router: router))

        let malformed = NSUserActivity(activityType: CSSearchableItemActionType)
        malformed.userInfo = [CSSearchableItemActivityIdentifier: "\(SpotlightWindowItemID.prefix)w.not-a-uuid"]
        XCTAssertFalse(AppDelegate.handleSpotlightUserActivity(malformed, router: router))

        XCTAssertTrue(revealed.isEmpty)
        XCTAssertTrue(manager.pendingURLs.isEmpty)
    }

    func testWindowHitRevealsExactScenePreservesTabAndReconcilesStale() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        var staleHits: [SpotlightWindowItemID] = []
        let router = await AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            spotlightNotificationCenter: NotificationCenter(),
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) }
        )
        router.onSpotlightStaleHit = { staleHits.append($0) }

        let tab1 = ComposeTabState(name: "Tab1")
        let tab2 = ComposeTabState(name: "Tab2")
        var ws = WorkspaceModel(name: "SharedWS", repoPaths: [])
        ws.composeTabs = [tab1, tab2]
        ws.activeComposeTabID = tab1.id

        let sceneA = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
        var wsB = ws
        wsB.activeComposeTabID = tab2.id
        let sceneB = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: wsB)
        sceneB.state.promptManager.setActiveComposeTabID(tab2.id)

        let targetHit = SpotlightWindowItemID.window(sceneID: sceneB.state.sceneID, workspaceID: ws.id)
        let outcome = await router.routeSpotlightItem(targetHit)
        XCTAssertEqual(outcome, .revealed)
        XCTAssertEqual(revealed.count, 1)
        XCTAssertEqual(revealed.first?.windowID, sceneB.state.windowID)
        XCTAssertEqual(revealed.first?.sceneID, sceneB.state.sceneID)
        XCTAssertNil(revealed.first?.tabID)
        XCTAssertEqual(sceneB.state.promptManager.activeComposeTabID, tab2.id, "Window hit must preserve selected tab")
        XCTAssertEqual(manager.allWindows.count, 2, "Must never open extra windows")

        // Stale scene hit reconciles stale and reveals nothing.
        let staleHit = SpotlightWindowItemID.window(sceneID: UUID(), workspaceID: ws.id)
        let staleOutcome = await router.routeSpotlightItem(staleHit)
        XCTAssertEqual(staleOutcome, .stale)
        XCTAssertEqual(staleHits, [staleHit])
        XCTAssertEqual(revealed.count, 1)
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [sceneA.state, sceneB.state])
    }

    func testAgentHitSameNameTwoScenesPreservesLiveTextAndRejectsReplica() async {
        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        var staleHits: [SpotlightWindowItemID] = []
        var composerActivations = 0
        let activationObserver = NotificationCenter.default.addObserver(
            forName: .composerActivationRequested, object: nil, queue: nil
        ) { _ in composerActivations += 1 }
        defer { NotificationCenter.default.removeObserver(activationObserver) }

        let router = await AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            spotlightNotificationCenter: NotificationCenter(),
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) }
        )
        router.onSpotlightStaleHit = { staleHits.append($0) }

        let session1 = UUID()
        let session2 = UUID()
        let tab1 = ComposeTabState(name: "Reviewer", activeAgentSessionID: session1)
        let tab2 = ComposeTabState(name: "Reviewer", activeAgentSessionID: session2)
        var ws = WorkspaceModel(name: "Agents", repoPaths: [])
        ws.composeTabs = [tab1, tab2]
        ws.activeComposeTabID = tab1.id

        let replicaScene = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
        let ownerScene = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
        ownerScene.state.promptManager.setActiveComposeTabID(tab1.id)
        _ = await SpotlightTestHelpers.installLoadedWriter(
            in: ownerScene.state, workspace: ws, tab: tab2, sessionID: session2, installMetadata: true
        )

        // Hit targeting the ownerless replica scene must be rejected as stale (never reveal replica or owner).
        let replicaHit = SpotlightWindowItemID.agent(
            sceneID: replicaScene.state.sceneID, workspaceID: ws.id, tabID: tab2.id, sessionID: session2
        )
        let replicaOutcome = await router.routeSpotlightItem(replicaHit)
        XCTAssertEqual(replicaOutcome, .stale)
        XCTAssertEqual(staleHits, [replicaHit])
        XCTAssertTrue(revealed.isEmpty)

        // Hit targeting the exact loaded writer scene switches to tab2 without early composer activation.
        let ownerHit = SpotlightWindowItemID.agent(
            sceneID: ownerScene.state.sceneID, workspaceID: ws.id, tabID: tab2.id, sessionID: session2
        )
        let ownerOutcome = await router.routeSpotlightItem(ownerHit)
        XCTAssertEqual(ownerOutcome, .revealed)
        XCTAssertEqual(revealed.count, 1)
        XCTAssertEqual(revealed.first?.windowID, ownerScene.state.windowID)
        XCTAssertEqual(revealed.first?.tabID, tab2.id)
        XCTAssertEqual(ownerScene.state.promptManager.activeComposeTabID, tab2.id)
        XCTAssertEqual(composerActivations, 0, "Spotlight tab switch must pass .preservesLiveText")
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [replicaScene.state, ownerScene.state])
    }

    func testAgentHitColdOpenTabHydratesRejectsStashCompetingHydrationAndDeletion() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotlight-cold-hydration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let deletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        var staleHits: [SpotlightWindowItemID] = []
        var composerActivations = 0
        let activationObserver = NotificationCenter.default.addObserver(
            forName: .composerActivationRequested, object: nil, queue: nil
        ) { _ in composerActivations += 1 }
        defer { NotificationCenter.default.removeObserver(activationObserver) }

        let router = AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: deletionRegistry,
            spotlightNotificationCenter: NotificationCenter(),
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) }
        )
        router.onSpotlightStaleHit = { staleHits.append($0) }

        let coldSessionID = UUID()
        let stashedSessionID = UUID()
        let activeTab = ComposeTabState(name: "Active")
        let coldTab = ComposeTabState(name: "Builder", activeAgentSessionID: coldSessionID)
        let stashedTab = ComposeTabState(name: "Archived", activeAgentSessionID: stashedSessionID)
        var ws = WorkspaceModel(name: "ColdWS", repoPaths: [])
        ws.customStoragePath = tempDir
        ws.composeTabs = [activeTab, coldTab]
        ws.stashedTabs = [StashedTab(tab: stashedTab)]
        ws.activeComposeTabID = activeTab.id

        _ = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(
                id: coldSessionID,
                workspaceID: ws.id,
                composeTabID: coldTab.id,
                name: coldTab.name,
                items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Hello", sequenceIndex: 0))]
            ),
            for: ws
        )

        let scene = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: ws)
        scene.state.promptManager.setActiveComposeTabID(activeTab.id)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: ws.id, activationEpoch: 1)
        let coldEntry = AgentSessionIndexEntry(
            id: coldSessionID, tabID: coldTab.id, name: coldTab.name, savedAt: Date(), itemCount: 1,
            autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        scene.state.agentModeViewModel.test_installSessionIndexSnapshot(
            [coldSessionID: coldEntry], owner: owner, latestOwner: owner, activeWorkspace: ws
        )

        // Stashed tab is never unstashed.
        let stashHit = SpotlightWindowItemID.agent(
            sceneID: scene.state.sceneID, workspaceID: ws.id, tabID: stashedTab.id, sessionID: stashedSessionID
        )
        let stashOutcome = await router.routeSpotlightItem(stashHit)
        XCTAssertEqual(stashOutcome, .stale)
        XCTAssertEqual(scene.state.workspaceManager.activeWorkspace?.stashedTabs.count, 1)
        XCTAssertEqual(staleHits, [stashHit])

        // Deletion attempt blocks cold hydration without reconciling stale.
        let attempt = try await AgentSessionActor.run {
            try deletionRegistry.beginDurableDeletion(sessionID: coldSessionID)
        }
        let coldHit = SpotlightWindowItemID.agent(
            sceneID: scene.state.sceneID, workspaceID: ws.id, tabID: coldTab.id, sessionID: coldSessionID
        )
        let blockedOutcome = await router.routeSpotlightItem(coldHit)
        XCTAssertEqual(blockedOutcome, .blockedByDeletion)
        XCTAssertTrue(revealed.isEmpty)
        XCTAssertEqual(staleHits, [stashHit])

        // Rollback allows cold open tab hydration!
        await AgentSessionActor.run {
            deletionRegistry.didFailDurableDeletion(attempt)
        }
        let coldOutcome = await router.routeSpotlightItem(coldHit)
        XCTAssertEqual(coldOutcome, .revealed)
        XCTAssertEqual(revealed.count, 1)
        XCTAssertEqual(revealed.first?.windowID, scene.state.windowID)
        XCTAssertEqual(revealed.first?.tabID, coldTab.id)
        XCTAssertEqual(scene.state.promptManager.activeComposeTabID, coldTab.id)
        XCTAssertEqual(composerActivations, 0)

        // Competing bindingTransition refuses routing.
        let coldVM = scene.state.agentModeViewModel
        let hydratedSession = await AgentSessionActor.run { coldVM.test_sessions[coldTab.id] }
        if let hydratedSession {
            let gen = await AgentSessionActor.run { hydratedSession.beginPersistentBindingTransition() }
            let competingOutcome = await router.routeSpotlightItem(coldHit)
            XCTAssertEqual(competingOutcome, .unavailable)
            XCTAssertEqual(revealed.count, 1)
            await AgentSessionActor.run { hydratedSession.finishPersistentBindingTransition(generation: gen) }
        }

        // Committed deletion reconciles stale.
        let commitAttempt = try await AgentSessionActor.run {
            try deletionRegistry.beginDurableDeletion(sessionID: coldSessionID)
        }
        await deletionRegistry.didCommitDurableDeletion(commitAttempt)
        let deletedOutcome = await router.routeSpotlightItem(coldHit)
        XCTAssertEqual(deletedOutcome, .stale)
        XCTAssertEqual(staleHits.last, coldHit)
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [scene.state])
    }

    func testSupersedingWindowHitAndDeactivationCancelPendingReveal() async {
        let manager = SpotlightTestHelpers.makeManager()
        let appNC = NotificationCenter()
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        let router = await AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            spotlightNotificationCenter: appNC,
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) }
        )

        let sessionID = UUID()
        let tab1 = ComposeTabState(name: "One")
        let tab2 = ComposeTabState(name: "Two", activeAgentSessionID: sessionID)
        var wsA = WorkspaceModel(name: "WS-A", repoPaths: [])
        wsA.composeTabs = [tab1, tab2]
        wsA.activeComposeTabID = tab1.id
        let wsB = WorkspaceModel(name: "WS-B", repoPaths: [])

        let sceneA = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: wsA)
        let sceneB = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: wsB)
        sceneA.state.promptManager.setActiveComposeTabID(tab1.id)
        _ = await SpotlightTestHelpers.installLoadedWriter(
            in: sceneA.state, workspace: wsA, tab: tab2, sessionID: sessionID, installMetadata: true
        )

        // Hold restore loading so the first request suspends cleanly, then deactivate app -> cancels.
        manager.restoreCoordinator.beginLoading()
        let pendingTask = Task { @MainActor in
            await router.routeSpotlightItem(
                .window(sceneID: sceneA.state.sceneID, workspaceID: wsA.id)
            )
        }
        await SpotlightTestHelpers.settleAsync(turns: 6)
        appNC.post(name: NSApplication.didResignActiveNotification, object: nil)
        let cancelledOutcome = await pendingTask.value
        XCTAssertEqual(cancelledOutcome, .cancelled)
        XCTAssertTrue(revealed.isEmpty)

        // Superseding window hit cancels an in-flight agent hit at an explicit deterministic suspension gate.
        manager.restoreCoordinator.finishLoading(entries: [])
        let agentHit = SpotlightWindowItemID.agent(
            sceneID: sceneA.state.sceneID, workspaceID: wsA.id, tabID: tab2.id, sessionID: sessionID
        )
        let windowHit = SpotlightWindowItemID.window(sceneID: sceneB.state.sceneID, workspaceID: wsB.id)
        let tabSwitchGate = DeterministicSuspensionGate()
        router.test_spotlightBeforeTabSwitchHook = { _ in
            await tabSwitchGate.enterAndSuspend()
        }
        let agentTask = Task { @MainActor in
            await router.routeSpotlightItem(agentHit)
        }
        await tabSwitchGate.waitUntilEntered()
        router.test_spotlightBeforeTabSwitchHook = nil
        let windowOutcome = await router.routeSpotlightItem(windowHit)
        tabSwitchGate.release()
        let agentOutcome = await agentTask.value
        XCTAssertEqual(windowOutcome, .revealed)
        XCTAssertEqual(agentOutcome, .cancelled)
        XCTAssertEqual(revealed.count, 1)
        XCTAssertEqual(revealed.first?.windowID, sceneB.state.windowID)
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [sceneA.state, sceneB.state])
    }

    func testManualUserNavigationDuringHydrationCancelsPendingSpotlightReveal() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotlight-manual-nav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = SpotlightTestHelpers.makeManager()
        manager.restoreCoordinator.disable()
        let appNC = NotificationCenter()
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        var simulatedUserFocus = false
        let router = await AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            spotlightNotificationCenter: appNC,
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) },
            spotlightUserFocusCheck: { _ in simulatedUserFocus }
        )

        let coldSessionID = UUID()
        let tab1 = ComposeTabState(name: "One")
        let tab2 = ComposeTabState(name: "HydrateTarget", activeAgentSessionID: coldSessionID)
        let tab3 = ComposeTabState(name: "ManualTab")
        var wsA = WorkspaceModel(name: "WS-Hydrate", repoPaths: [])
        wsA.customStoragePath = tempDir
        wsA.composeTabs = [tab1, tab2, tab3]
        wsA.activeComposeTabID = tab1.id
        let wsB = WorkspaceModel(name: "WS-Other", repoPaths: [])
        let wsC = WorkspaceModel(name: "WS-Switched", repoPaths: [])

        _ = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(
                id: coldSessionID,
                workspaceID: wsA.id,
                composeTabID: tab2.id,
                name: tab2.name,
                items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Hello", sequenceIndex: 0))]
            ),
            for: wsA
        )

        let sceneA = SpotlightTestHelpers.registerEligibleWindow(manager: manager, workspace: wsA)
        let sceneB = SpotlightTestHelpers.registerEligibleWindow(
            manager: manager, workspace: wsB, additionalWorkspaces: [wsC]
        )
        sceneA.state.promptManager.setActiveComposeTabID(tab1.id)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: wsA.id, activationEpoch: 1)
        let coldEntry = AgentSessionIndexEntry(
            id: coldSessionID, tabID: tab2.id, name: tab2.name, savedAt: Date(), itemCount: 1,
            autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
            worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        sceneA.state.agentModeViewModel.test_installSessionIndexSnapshot(
            [coldSessionID: coldEntry], owner: owner, latestOwner: owner, activeWorkspace: wsA
        )
        let coldHit = SpotlightWindowItemID.agent(
            sceneID: sceneA.state.sceneID, workspaceID: wsA.id, tabID: tab2.id, sessionID: coldSessionID
        )

        // 1. Manual compose tab switch during cold hydration cancels Spotlight and keeps user's tab.
        do {
            let gate = DeterministicSuspensionGate()
            router.test_spotlightBeforeHydrationHook = { _ in await gate.enterAndSuspend() }
            let task = Task { @MainActor in await router.routeSpotlightItem(coldHit) }
            await gate.waitUntilEntered()
            await sceneA.state.promptManager.switchComposeTab(tab3.id)
            gate.release()
            let outcome = await task.value
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertTrue(revealed.isEmpty)
            XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, tab3.id)
        }

        // 2. Manual workspace switch on another window during hydration cancels Spotlight.
        do {
            sceneA.state.promptManager.setActiveComposeTabID(tab1.id)
            let gate = DeterministicSuspensionGate()
            router.test_spotlightBeforeHydrationHook = { _ in await gate.enterAndSuspend() }
            let task = Task { @MainActor in await router.routeSpotlightItem(coldHit) }
            await gate.waitUntilEntered()
            let opID = try XCTUnwrap(
                sceneB.state.workspaceManager.beginWorkspaceSwitchOperation(to: wsC, reason: "user")
            )
            gate.release()
            let outcome = await task.value
            _ = await sceneB.state.workspaceManager.completeWorkspaceSwitchOperation(opID, originalResult: .switched)
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertTrue(revealed.isEmpty)
            XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, tab1.id)
        }

        // 3. Manual user-initiated window focus during hydration cancels Spotlight.
        do {
            simulatedUserFocus = true
            let gate = DeterministicSuspensionGate()
            router.test_spotlightBeforeHydrationHook = { _ in await gate.enterAndSuspend() }
            let task = Task { @MainActor in await router.routeSpotlightItem(coldHit) }
            await gate.waitUntilEntered()
            appNC.post(name: NSWindow.didBecomeKeyNotification, object: sceneB.nsWindow)
            gate.release()
            let outcome = await task.value
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertTrue(revealed.isEmpty)
            XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, tab1.id)
        }

        // 4. Non-user key-window activation (e.g. macOS activating app from Spotlight) must NOT cancel reveal.
        do {
            simulatedUserFocus = false
            let gate = DeterministicSuspensionGate()
            router.test_spotlightBeforeHydrationHook = { _ in await gate.enterAndSuspend() }
            let task = Task { @MainActor in await router.routeSpotlightItem(coldHit) }
            await gate.waitUntilEntered()
            appNC.post(name: NSWindow.didBecomeKeyNotification, object: sceneB.nsWindow)
            gate.release()
            let outcome = await task.value
            XCTAssertEqual(outcome, .revealed)
            XCTAssertEqual(revealed.count, 1)
            XCTAssertEqual(revealed.first?.windowID, sceneA.state.windowID)
            XCTAssertEqual(revealed.first?.tabID, tab2.id)
            XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, tab2.id)
            // Sub-case 5 suspends on the loaded-agent tab-switch hook; exit early if cold hydration failed.
            guard outcome == .revealed else { return }
        }

        // 5. Manual tab switch while loaded Spotlight agent is suspended before tab switch also cancels.
        do {
            sceneA.state.promptManager.setActiveComposeTabID(tab1.id)
            router.test_spotlightBeforeHydrationHook = nil
            let gate = DeterministicSuspensionGate()
            router.test_spotlightBeforeTabSwitchHook = { _ in await gate.enterAndSuspend() }
            let task = Task { @MainActor in await router.routeSpotlightItem(coldHit) }
            await gate.waitUntilEntered()
            await sceneA.state.promptManager.switchComposeTab(tab3.id)
            gate.release()
            let outcome = await task.value
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertEqual(revealed.count, 1)
            XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, tab3.id)
        }

        // 6. Foreground New Session cancels a pending Spotlight reveal synchronously BEFORE apply yields.
        do {
            sceneA.state.promptManager.setActiveComposeTabID(tab1.id)
            router.test_spotlightBeforeHydrationHook = nil
            let spotlightGate = DeterministicSuspensionGate()
            let applyGate = DeterministicSuspensionGate()
            router.test_spotlightBeforeTabSwitchHook = { _ in await spotlightGate.enterAndSuspend() }
            sceneA.state.workspaceManager.setComposeTabFastStateDidApplyHandlerForTesting { _ in
                await applyGate.enterAndSuspend()
            }
            defer { sceneA.state.workspaceManager.setComposeTabFastStateDidApplyHandlerForTesting(nil) }

            let spotlightTask = Task { @MainActor in await router.routeSpotlightItem(coldHit) }
            await spotlightGate.waitUntilEntered()

            let newDraftTask = Task { @MainActor in
                await sceneA.state.promptManager.createBlankComposeTab(
                    schedulesWorkspaceSave: false,
                    onAgentDraftCreated: { _ in true }
                )
            }
            // Wait until foreground New Session is suspended inside applyComposeTabState (before requestUserComposerActivation).
            await applyGate.waitUntilEntered()

            // Release the pending Spotlight reveal while New Session is still mid-apply -> must already be cancelled.
            spotlightGate.release()
            let spotlightOutcome = await spotlightTask.value
            XCTAssertEqual(spotlightOutcome, .cancelled)
            XCTAssertEqual(revealed.count, 1)

            applyGate.release()
            let creationResult = await newDraftTask.value
            if case let .created(newDraftTab) = creationResult {
                XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, newDraftTab.id)
            } else {
                XCTFail("Expected foreground draft tab to be created and retained")
            }
        }

        router.test_spotlightBeforeHydrationHook = nil
        router.test_spotlightBeforeTabSwitchHook = nil
        await SpotlightTestHelpers.tearDown(manager: manager, windows: [sceneA.state, sceneB.state])
    }

    func testAutomaticRestoreAndProgrammaticTabPublicationDoNotCancelPendingSpotlightReveal() async throws {
        let manager = SpotlightTestHelpers.makeManager()
        let appNC = NotificationCenter()
        var revealed: [AppDeepLinkRouter.SpotlightRevealContext] = []
        let router = await AppDeepLinkRouter(
            windowStatesManager: manager,
            spotlightDeletionRegistry: .test_instance(scopePersistenceMode: .ephemeral),
            spotlightNotificationCenter: appNC,
            spotlightRevealOverride: { _, ctx in revealed.append(ctx) },
            spotlightUserFocusCheck: { _ in false }
        )

        let sessionID = UUID()
        let tab1 = ComposeTabState(name: "RestoredTab1")
        let tab2 = ComposeTabState(name: "RestoredAgent", activeAgentSessionID: sessionID)
        var wsA = WorkspaceModel(name: "RestoreWS-A", repoPaths: [])
        wsA.composeTabs = [tab1, tab2]
        wsA.activeComposeTabID = tab1.id
        let wsB = WorkspaceModel(name: "RestoreWS-B", repoPaths: [])

        let sceneA = SpotlightTestHelpers.registerEligibleWindow(
            manager: manager, workspace: wsB, additionalWorkspaces: [wsA]
        )

        // Hold restore loading and wait on the explicit restore-waiter installed signal.
        manager.restoreCoordinator.beginLoading()
        var waiterInstalledContinuation: CheckedContinuation<Void, Never>?
        var waiterInstalled = false
        manager.test_onWorkspaceLinkRestoreWaiterInstalled = { workspaceID in
            guard workspaceID == wsA.id else { return }
            waiterInstalled = true
            waiterInstalledContinuation?.resume()
            waiterInstalledContinuation = nil
        }
        defer { manager.test_onWorkspaceLinkRestoreWaiterInstalled = nil }

        let agentHit = SpotlightWindowItemID.agent(
            sceneID: sceneA.state.sceneID, workspaceID: wsA.id, tabID: tab2.id, sessionID: sessionID
        )
        let pendingTask = Task { @MainActor in
            await router.routeSpotlightItem(agentHit)
        }
        if !waiterInstalled {
            await withCheckedContinuation { continuation in
                if waiterInstalled {
                    continuation.resume()
                } else {
                    waiterInstalledContinuation = continuation
                }
            }
        }

        // Simulate automatic "restore" workspace switch and programmatic compose-tab load while Spotlight awaits restore.
        let restoreOpID = try XCTUnwrap(
            sceneA.state.workspaceManager.beginWorkspaceSwitchOperation(to: wsA, reason: "restore")
        )
        sceneA.state.workspaceManager.setActiveWorkspaceID(wsA.id)
        sceneA.state.promptManager.loadComposeTabsFromWorkspace(wsA)
        _ = await sceneA.state.workspaceManager.completeWorkspaceSwitchOperation(restoreOpID, originalResult: .switched)
        sceneA.state.applyCoherentWindowTitle()
        _ = await SpotlightTestHelpers.installLoadedWriter(
            in: sceneA.state, workspace: wsA, tab: tab2, sessionID: sessionID, installMetadata: true
        )

        // Finish restore -> Spotlight reveal MUST succeed instead of being cancelled by restore publications.
        manager.restoreCoordinator.finishLoading(entries: [])
        let outcome = await pendingTask.value
        XCTAssertEqual(outcome, .revealed)
        XCTAssertEqual(revealed.count, 1)
        XCTAssertEqual(revealed.first?.windowID, sceneA.state.windowID)
        XCTAssertEqual(revealed.first?.workspaceID, wsA.id)
        XCTAssertEqual(revealed.first?.tabID, tab2.id)
        XCTAssertEqual(sceneA.state.promptManager.activeComposeTabID, tab2.id)

        await SpotlightTestHelpers.tearDown(manager: manager, windows: [sceneA.state])
    }
}

// MARK: - SpotlightOffMainTests

private func spotlightOffMainCurrentThreadIsMain() -> Bool {
    Thread.isMainThread
}

private final class OffMainSignalingSpotlightAdapter: SpotlightSearchableIndexAdapter, @unchecked Sendable {
    enum Operation: Equatable {
        case deleteDomain([String])
        case deleteIDs([String])
        case upsert([SpotlightSearchableItemPayload])
    }

    private let lock = NSLock()
    private var _operations: [Operation] = []
    private var _liveItems: [String: SpotlightSearchableItemPayload] = [:]
    private var _upsertSignal: DispatchSemaphore?

    var operations: [Operation] {
        lock.withLock { _operations }
    }

    var liveItems: [String: SpotlightSearchableItemPayload] {
        lock.withLock { _liveItems }
    }

    func setUpsertSignal(_ semaphore: DispatchSemaphore?) {
        lock.withLock { _upsertSignal = semaphore }
    }

    func isIndexingAvailable() -> Bool {
        true
    }

    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
        lock.withLock {
            _operations.append(.deleteDomain(domainIdentifiers))
            _liveItems.removeAll()
        }
    }

    func deleteSearchableItems(withIdentifiers identifiers: [String]) async throws {
        lock.withLock {
            _operations.append(.deleteIDs(identifiers))
            for id in identifiers {
                _liveItems.removeValue(forKey: id)
            }
        }
    }

    func indexSearchableItems(_ items: [SpotlightSearchableItemPayload]) async throws {
        let signal: DispatchSemaphore? = lock.withLock {
            _operations.append(.upsert(items))
            for item in items {
                _liveItems[item.record.id.rawValue] = item
            }
            return _upsertSignal
        }
        signal?.signal()
    }
}

private final class OffMainStubSpotlightCaptureSource: SpotlightCaptureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var windowSnapshot: SpotlightRawWindowSnapshot?
    private var tabEntry: SpotlightWindowTabCaptureResult.TabEntry?
    private var sessionFactsByID: [UUID: SpotlightSessionCaptureFacts] = [:]
    private var _windowMainFlags: [Bool] = []
    private var _sessionMainFlags: [Bool] = []

    var windowCaptureMainThreadFlags: [Bool] {
        lock.withLock { _windowMainFlags }
    }

    var sessionCaptureMainThreadFlags: [Bool] {
        lock.withLock { _sessionMainFlags }
    }

    func configure(
        window: SpotlightRawWindowSnapshot?,
        tab: SpotlightWindowTabCaptureResult.TabEntry?,
        sessionFacts: [UUID: SpotlightSessionCaptureFacts]
    ) {
        lock.withLock {
            windowSnapshot = window
            tabEntry = tab
            sessionFactsByID = sessionFacts
        }
    }

    func captureWindowAndTabFacts(request: SpotlightWindowTabCaptureRequest) async -> SpotlightWindowTabCaptureResult {
        let onMain = spotlightOffMainCurrentThreadIsMain()
        let (window, tab) = lock.withLock {
            _windowMainFlags.append(onMain)
            return (windowSnapshot, tabEntry)
        }
        var refreshed: [Int: SpotlightWindowTabCaptureResult.RefreshedWindowState] = [:]
        for id in request.windowsToRefresh {
            refreshed[id] = .init(snapshot: window?.windowID == id ? window : nil)
        }
        var fullScans: [Int: SpotlightWindowTabCaptureResult.WindowFullScan] = [:]
        for id in request.windowsToFullScan where window?.windowID == id {
            let bound = tab.map { [$0] } ?? []
            fullScans[id] = .init(composeTabsDecodeWasLossy: false, workspaceMatchesSnapshot: true, totalTabCount: bound.count, boundTabs: bound)
        }
        return .init(refreshedWindowSnapshots: refreshed, fullScansByWindowID: fullScans, specificScansByWindowID: [:])
    }

    func captureSessionFacts(requests: [SpotlightSessionCaptureRequest]) async -> [UUID: SpotlightSessionCaptureFacts] {
        let onMain = spotlightOffMainCurrentThreadIsMain()
        return lock.withLock {
            _sessionMainFlags.append(onMain)
            return Dictionary(uniqueKeysWithValues: requests.compactMap { req in
                sessionFactsByID[req.sessionID].map { (req.sessionID, $0) }
            })
        }
    }

    func syncTrackedSessionObservations(added _: Set<UUID>, removed _: Set<UUID>) async {}
}

final class SpotlightOffMainTests: XCTestCase {
    func testOffMainTimerAndCaptureIndexWindowAndSessionWhileMainActorIsBlocked() async {
        let sceneID = UUID(), workspaceID = UUID(), tabID = UUID(), sessionID = UUID()
        let domain = "dev.minibrain.agent.open-windows.offmain-test"
        let adapter = OffMainSignalingSpotlightAdapter()
        let captureSource = OffMainStubSpotlightCaptureSource()
        captureSource.configure(
            window: SpotlightRawWindowSnapshot(
                windowID: 1, sceneID: sceneID, workspaceID: workspaceID,
                workspaceDisplayName: "OffMainWorkspace", workspaceBaseName: "OffMainWorkspace"
            ),
            tab: .init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID, tabName: "Background Worker"),
            sessionFacts: [sessionID: SpotlightSessionCaptureFacts(
                isPermanentlyDeleted: false, isTerminating: false,
                hasManagerPreparedRuntime: false, hasConflictingOtherWindow: false,
                writer: .unique(scopeID: UUID(), incarnationID: UUID(), workspaceID: workspaceID, tabID: tabID, permitsBoundOperationAndSave: true),
                uniqueWriterOwnerWindowID: 1,
                candidateFactsByWindowID: [1: .init(
                    hasValidUniqueCarrier: true, carrierTabName: "Background Worker",
                    hasOwnerValidatedMetadata: true, allowsColdIndexing: false, hasPreparedRuntime: false
                )]
            )]
        )

        let deletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        let (manager, indexer): (WindowStatesManager, SpotlightWindowIndexer) = await MainActor.run {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("spotlight-offmain-\(UUID().uuidString).json"),
                startupRestorePolicy: .allSavedWindows
            )
            manager.restoreCoordinator.disable()
            let indexer = SpotlightWindowIndexer(
                windowStatesManager: manager,
                adapter: adapter,
                scheduler: LiveSpotlightWindowScheduler(label: "test.repoprompt.spotlight.offmain"),
                deletionRegistry: deletionRegistry,
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: domain,
                captureSource: captureSource
            )
            indexer.start()
            return (manager, indexer)
        }
        await indexer.test_drainWorker()
        XCTAssertEqual(adapter.operations, [.deleteDomain([domain])])

        let mainEntered = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        let upsertDone = DispatchSemaphore(value: 0)
        adapter.setUpsertSignal(upsertDone)
        DispatchQueue.main.async {
            mainEntered.signal()
            _ = releaseMain.wait(timeout: .now() + 5)
        }
        defer {
            releaseMain.signal()
            adapter.setUpsertSignal(nil)
        }

        XCTAssertEqual(mainEntered.wait(timeout: .now() + 2), .success, "Main thread must enter blocked state")

        indexer.noteOffMainWindowDirty(1, sceneID: sceneID, fullSessionScan: true)
        XCTAssertEqual(upsertDone.wait(timeout: .now() + 3), .success, "Spotlight timer and capture must complete while main is blocked")
        await indexer.test_drainWorker()

        let expectedWindowKey = SpotlightWindowItemID.window(sceneID: sceneID, workspaceID: workspaceID).rawValue
        let expectedAgentKey = SpotlightWindowItemID.agent(sceneID: sceneID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID).rawValue
        XCTAssertEqual(Set(adapter.liveItems.keys), [expectedWindowKey, expectedAgentKey])
        XCTAssertEqual(adapter.liveItems[expectedAgentKey]?.record.title, "Background Worker")
        XCTAssertFalse(captureSource.windowCaptureMainThreadFlags.isEmpty)
        XCTAssertTrue(captureSource.windowCaptureMainThreadFlags.allSatisfy { !$0 })
        XCTAssertFalse(captureSource.sessionCaptureMainThreadFlags.isEmpty)
        XCTAssertTrue(captureSource.sessionCaptureMainThreadFlags.allSatisfy { !$0 })
        XCTAssertEqual(indexer.test_flushCount, 1)
        XCTAssertEqual(indexer.test_windowsVisitedCount, 1)
        XCTAssertEqual(indexer.test_sessionsEvaluatedCount, 1)

        releaseMain.signal()
        let removal = await MainActor.run { indexer.stop() }
        await removal.value
        await MainActor.run { manager.setTerminatingForTesting(true) }
    }

    func testOffMainSpotlightKillSwitchStopsTimerCaptureAndDeletesDomain() async {
        let sceneID = UUID(), workspaceID = UUID()
        let domain = "dev.minibrain.agent.open-windows.killswitch-test"
        let adapter = OffMainSignalingSpotlightAdapter()
        let scheduler = ManualSpotlightWindowScheduler()
        let captureSource = OffMainStubSpotlightCaptureSource()
        captureSource.configure(
            window: SpotlightRawWindowSnapshot(
                windowID: 7, sceneID: sceneID, workspaceID: workspaceID,
                workspaceDisplayName: "KillSwitchWS", workspaceBaseName: "KillSwitchWS"
            ),
            tab: nil, sessionFacts: [:]
        )

        let manager = await MainActor.run {
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("spotlight-killswitch-\(UUID().uuidString).json"),
                startupRestorePolicy: .allSavedWindows
            )
            manager.restoreCoordinator.disable()
            return manager
        }
        let firstDeletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        let first = await MainActor.run {
            let indexer = SpotlightWindowIndexer(
                windowStatesManager: manager, adapter: adapter, scheduler: scheduler,
                deletionRegistry: firstDeletionRegistry,
                notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: domain, captureSource: captureSource
            )
            indexer.start()
            return indexer
        }
        await first.test_drainWorker()
        first.noteOffMainWindowDirty(7, sceneID: sceneID, fullSessionScan: true)
        XCTAssertTrue(first.test_hasPendingDebounceTimer)
        XCTAssertEqual(scheduler.pendingTimerCount, 1)
        scheduler.advance(by: 0.25)
        await first.test_drainWorker()
        XCTAssertEqual(adapter.liveItems.count, 1)
        XCTAssertFalse(first.test_hasPendingDebounceTimer)
        XCTAssertEqual(scheduler.pendingTimerCount, 1, "Worker arms its renewal timer once an item is indexed")

        first.noteOffMainWindowDirty(7, sceneID: sceneID, fullSessionScan: true)
        XCTAssertTrue(first.test_hasPendingDebounceTimer)
        XCTAssertEqual(scheduler.pendingTimerCount, 2, "Pending off-main debounce timer plus worker renewal timer")
        let removal = await MainActor.run { first.stop() }
        XCTAssertFalse(first.test_hasPendingDebounceTimer, "stop() must cancel pending off-main debounce timer synchronously")
        let observerCleared = await MainActor.run { manager.spotlightObserver == nil }
        XCTAssertTrue(observerCleared)
        await removal.value
        XCTAssertEqual(scheduler.pendingTimerCount, 0, "stop() teardown must also cancel worker renewal timer")
        XCTAssertTrue(adapter.liveItems.isEmpty)
        XCTAssertEqual(adapter.operations.last, .deleteDomain([domain]))

        let opCountAfterStop = adapter.operations.count
        first.noteOffMainWindowDirty(7, sceneID: sceneID, fullSessionScan: true)
        XCTAssertEqual(scheduler.pendingTimerCount, 0)
        scheduler.advance(by: 1.0)
        await first.test_drainWorker()
        XCTAssertEqual(adapter.operations.count, opCountAfterStop)

        let secondDeletionRegistry = await AgentSessionDeletionRegistry.test_instance(scopePersistenceMode: .ephemeral)
        let second = await MainActor.run {
            let indexer = SpotlightWindowIndexer(
                windowStatesManager: manager, adapter: adapter, scheduler: scheduler,
                deletionRegistry: secondDeletionRegistry,
                notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
                domainIdentifier: domain, captureSource: captureSource
            )
            indexer.start(after: removal)
            return indexer
        }
        await second.test_drainWorker()
        second.noteOffMainWindowDirty(7, sceneID: sceneID, fullSessionScan: true)
        scheduler.advance(by: 0.25)
        await second.test_drainWorker()
        XCTAssertEqual(adapter.liveItems.count, 1)

        let cleanup = await MainActor.run { second.stop() }
        await cleanup.value
        await MainActor.run { manager.setTerminatingForTesting(true) }
    }
}
