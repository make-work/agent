import AppKit
import Combine
@testable import RepoPromptApp
import SwiftUI
import XCTest

@MainActor
final class MainWindowSceneHostTests: XCTestCase {
    private func manager() -> WindowStatesManager {
        WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        return NSWindow(contentRect: .zero, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
    }

    func testResolutionPublishesOnceAndRetainsPresentationAcrossDetach() async throws {
        let owner = manager()
        let key = UUID()
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        let proxy = window.delegate
        XCTAssertEqual(owner.sceneHosts.map(\.windowID), [host.windowID])
        XCTAssertTrue(owner.allWindows.isEmpty)
        XCTAssertNil(host.state)
        host.receiveScene(.constant(key), attached: true)
        let state = try XCTUnwrap(host.presented)
        XCTAssertEqual(state.windowID, host.windowID)
        XCTAssertEqual(state.sceneID, key)
        XCTAssertTrue(window.delegate === proxy)
        host.attachWindow(nil)
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        XCTAssertTrue(host.presented === state)
        XCTAssertEqual(owner.allWindows.map(\.windowID), [host.windowID])
        owner.setTerminatingForTesting(true)
        window.delegate = nil
        host.attachWindow(nil)
        owner.unregisterWindowState(state)
        await state.tearDown()
    }

    private final class CloseDelegate: NSObject, NSWindowDelegate {
        var onApproval: () -> Void = {}

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            onApproval()
            return true
        }
    }

    func testMaterializedReattachmentRejectsForwardedAndStaleCloseCallbacks() async throws {
        let owner = manager()
        let entry = rows(1, visible: 1)[0]
        let key = entry.sceneID
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let old = makeWindow()
        let replacement = makeWindow()
        let original = CloseDelegate()
        let next = CloseDelegate()
        old.delegate = original
        replacement.delegate = next
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        host.attachWindow(old)
        host.receiveScene(.constant(key), attached: true)
        owner.restoreCoordinator.finishLoading(entries: [entry])
        let state = try XCTUnwrap(host.state)
        let proxy = try XCTUnwrap(old.delegate as? InterceptingWindowDelegateProxy)
        state.closeCoordinator.enqueueAuthorization(.init(source: .system, bypassConfirmation: true, bypassBackgroundPreservation: true))
        original.onApproval = { host.attachWindow(replacement) }
        XCTAssertFalse(proxy.windowShouldClose(old))
        XCTAssertTrue(old.delegate === original)
        XCTAssertTrue(replacement.delegate === proxy)
        XCTAssertFalse(state.isClosing)

        next.onApproval = { XCTFail("Stale close reached the replacement delegate") }
        XCTAssertFalse(proxy.windowShouldClose(old))
        proxy.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: old))
        XCTAssertFalse(state.isClosing)
        XCTAssertTrue(state.nsWindow === replacement)
        XCTAssertTrue(owner.allWindows.first === state)
        XCTAssertEqual(owner.captureCurrentSessionForTesting().windows.map(\.sceneID), [key])
        host.attachWindow(nil)
        XCTAssertTrue(replacement.delegate === next)
        await tearDown(owner, windows: [old, replacement])
    }

    func testStaleCloseAfterReattachmentKeepsShellRegistered() throws {
        let owner = manager()
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        defer { owner.restoreCoordinator.cancelForTermination() }
        let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        let old = makeWindow()
        let replacement = makeWindow()
        host.attachWindow(old)
        let delegate = try XCTUnwrap(old.delegate)
        host.attachWindow(replacement)
        delegate.windowWillClose?(Notification(name: NSWindow.willCloseNotification, object: old))
        XCTAssertFalse(host.isClosing)
        XCTAssertTrue(host.nsWindow === replacement)
        XCTAssertTrue(owner.sceneHosts.first === host)
        old.delegate = nil
        replacement.delegate = nil
        host.closeShell()
    }

    func testQueuedURLCanOpenAfterLastSceneClosesBeforeEagerDispatchReturns() async throws {
        let owner = manager()
        let coordinator = owner.restoreCoordinator
        let entry = rows(1, visible: 1)[0]
        let key = entry.sceneID
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = makeWindow()
        coordinator.beginLoading(awaitNativeRestoration: true)
        defer { coordinator.cancelForTermination() }
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        var finish: (@MainActor () -> Void)?
        coordinator.applyEntry = { _, _, _, completion in finish = completion }
        coordinator.finishLoading(entries: [entry])
        let state = try XCTUnwrap(host.state)
        let complete = try XCTUnwrap(finish)
        let admitted = await coordinator.acquireDispatch(windowID: state.windowID)
        XCTAssertTrue(admitted)
        XCTAssertTrue(coordinator.hasEagerDispatch)

        owner.unregisterWindowState(state)
        XCTAssertEqual(owner.routingSceneCount, 0)
        let opener = AppWindowOpener(commandCenter: CommandCenterWindowOpener(isEnabled: { true }))
        var requests: [UUID] = []
        opener.install { requests.append($0) }
        owner.pendingURLs = try [XCTUnwrap(URL(string: "repoprompt://open"))]
        opener.requestWindowForQueuedURLs(in: owner)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(opener.claimPendingIntent(for: requests.first), .empty)

        complete()
        coordinator.releaseDispatch(windowID: state.windowID)
        host.attachWindow(nil)
        await state.tearDown()
    }

    func testCloseDuringLoadingFencesDeferredAttachWithoutComposition() {
        let owner = manager()
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        host.receiveScene(.constant(nil), attached: true)
        host.closeShell()
        host.attachWindow(nil)
        host.attachWindow(window)
        host.receiveScene(.constant(UUID()), attached: true)
        XCTAssertNil(host.nsWindow)
        XCTAssertNil(host.state)
        XCTAssertTrue(owner.sceneHosts.isEmpty)
        owner.restoreCoordinator.cancelForTermination()
    }

    private func rows(_ count: Int, visible: Int) -> [WindowSessionEntry] {
        (0 ..< count).map { index in
            var entry = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: "Saved \(index)",
                isEphemeral: false, primaryRepoPath: nil, lastFocused: index == 0,
                workspaceInstanceNumber: 1, mcpToolsEnabled: false, isMiniaturized: index >= visible
            )
            entry.sceneID = UUID()
            return entry
        }
    }

    private func restore(_ entries: [WindowSessionEntry], owner: WindowStatesManager) -> [NSWindow] {
        let coordinator = owner.restoreCoordinator
        coordinator.beginLoading(awaitNativeRestoration: true)
        let windows = entries.map { entry in
            let key = entry.sceneID
            let host = MainWindowSceneHost(
                sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner, allowsDormancy: true
            )
            let window = makeWindow()
            host.attachWindow(window)
            host.receiveScene(.constant(key), attached: true)
            return window
        }
        XCTAssertTrue(owner.allWindows.isEmpty)
        coordinator.finishLoading(entries: entries)
        coordinator.nativeRestorationFinished()
        return windows
    }

    private func tearDown(_ owner: WindowStatesManager, windows: [NSWindow]) async {
        owner.restoreCoordinator.cancelForTermination()
        owner.setTerminatingForTesting(true)
        for window in windows {
            window.delegate = nil
        }
        for host in owner.sceneHosts {
            host.terminate()
            host.attachWindow(nil)
            if let state = host.state {
                owner.unregisterWindowState(state)
                await state.tearDown()
            }
        }
    }

    func testWindowContentViewEagerlyRestoresMinimizedScenesWithMCPDisabled() async {
        // Exercise both an entirely minimized launch and a minimized sibling of a visible window.
        for visible in [0, 1] {
            let owner = manager()
            let entries = rows(2, visible: visible)
            let coordinator = owner.restoreCoordinator
            coordinator.beginLoading(awaitNativeRestoration: true)
            let hosts = entries.map { entry in
                WindowContentView.makeSceneHost(
                    sceneSample: .init(initial: entry.sceneID, stateInitial: entry.sceneID),
                    windowStatesManager: owner
                )
            }
            let windows = hosts.map { _ in makeWindow() }
            for (index, host) in hosts.enumerated() {
                host.attachWindow(windows[index])
                host.receiveScene(.constant(entries[index].sceneID), attached: true)
            }
            XCTAssertTrue(owner.allWindows.isEmpty)

            // Seed a conflicting request before acceptance so the saved opt-out must actively
            // disable it. This avoids changing global settings or starting a real server.
            let disabled = expectation(description: "Saved preference overrides the initial MCP request")
            let apply = coordinator.applyEntry
            var observation: AnyCancellable?
            coordinator.applyEntry = { [weak owner] id, entry, index, completion in
                if entry.sceneID == entries.last?.sceneID, let server = owner?.window(withID: id)?.mcpServer {
                    server.windowToolsRequested = true
                    observation = server.windowToolsRequestSubject
                        .first(where: { !$0 })
                        .sink { _ in disabled.fulfill() }
                }
                apply?(id, entry, index, completion)
            }
            coordinator.finishLoading(entries: entries)
            coordinator.nativeRestorationFinished()
            coordinator.applyEntry = apply

            // Every saved scene must already be live before a Dock reveal.
            XCTAssertEqual(owner.allWindows.map(\.windowID), hosts.map(\.windowID))
            XCTAssertTrue(owner.dormantHosts.isEmpty)
            XCTAssertEqual(coordinator.dormantCount, 0)
            for (index, host) in hosts.enumerated() {
                let entry = entries[index]
                guard let state = host.readyState else {
                    XCTFail("Missing live state for saved scene \(index) with \(visible) visible")
                    continue
                }
                XCTAssertTrue(owner.window(withID: host.windowID) === state)
                XCTAssertTrue(host.presented === state)
                XCTAssertTrue(state.nsWindow === windows[index])
                XCTAssertEqual(state.sceneID, entry.sceneID)
                let saved = state.sessionCaptureCandidate().entry
                XCTAssertEqual(saved?.workspaceID, entry.workspaceID)
                XCTAssertEqual(saved?.mcpToolsEnabled, false)

                guard entry.isMiniaturized == true else { continue }
                NotificationCenter.default.post(
                    name: NSWindow.didDeminiaturizeNotification, object: windows[index]
                )
                host.receiveScene(.constant(entry.sceneID), attached: true)
                XCTAssertTrue(host.readyState === state)
                XCTAssertEqual(host.materializationCount, 1)
            }
            XCTAssertEqual(owner.captureCurrentSessionForTesting().windows.map(\.sceneID), entries.map(\.sceneID))
            await fulfillment(of: [disabled], timeout: 5)
            observation?.cancel()
            for state in owner.allWindows {
                _ = await state.mcpServer.windowToolTransitionTail?.value
                XCTAssertFalse(state.mcpServer.windowToolsAreRequested)
                XCTAssertNil(owner.mcpEnabledWindow(withID: state.windowID))
            }
            await tearDown(owner, windows: windows)
        }
    }

    func testNativeRestoreOnlyConstructsVisibleWorkspaces() async {
        for visible in [5, 2, 6, 0, 54] {
            let owner = manager()
            let entries = rows(54, visible: visible)
            let windows = restore(entries, owner: owner)
            XCTAssertEqual(owner.sceneHosts.count, 54)
            XCTAssertEqual(owner.sceneHosts.compactMap(\.state).count, visible)
            XCTAssertEqual(owner.sceneHosts.compactMap(\.presented).count, visible)
            XCTAssertEqual(owner.allWindows.count, visible)
            XCTAssertEqual(owner.restoreCoordinator.dormantCount, 54 - visible)
            XCTAssertEqual(owner.restoreCoordinator.persistenceGate.pendingRestoreEntryCount, 0)
            XCTAssertEqual(owner.sceneHosts.map(\.sceneID), entries.compactMap(\.sceneID))
            for host in owner.sceneHosts.dropFirst(visible) {
                XCTAssertTrue(host.isDormant)
                XCTAssertNil(host.state)
                XCTAssertNil(host.presented)
                XCTAssertEqual(host.title, host.savedEntry?.workspaceName)
            }
            await tearDown(owner, windows: windows)
        }
    }

    func testRevokedWakeDiscardsCompositionButKeepsSavedSceneForReveal() async throws {
        let owner = manager()
        let entries = rows(1, visible: 0)
        let windows = restore(entries, owner: owner)
        let host = try XCTUnwrap(owner.sceneHosts.first)
        let result = await host.wake(reveal: false) { host.state == nil }
        XCTAssertNil(result)
        XCTAssertEqual(host.materializationCount, 1)
        XCTAssertNil(host.state)
        XCTAssertTrue(host.isDormant)
        XCTAssertEqual(owner.captureCurrentSessionForTesting().windows.map(\.sceneID), entries.map(\.sceneID))
        _ = await host.wake(reveal: true)
        XCTAssertEqual(host.materializationCount, 2)
        XCTAssertTrue(host.presented?.nsWindow === windows.first)
        await tearDown(owner, windows: windows)
    }

    func testDeniedWakeAndClosePreserveOtherShells() async throws {
        let owner = manager()
        let entries = rows(54, visible: 0)
        let windows = restore(entries, owner: owner)
        let host = try XCTUnwrap(owner.sceneHosts.first)
        let expired = await host.wake(reveal: false, timeout: .zero)
        XCTAssertNil(expired)
        XCTAssertNil(host.state)
        let denied = await host.wake(reveal: false, authorized: { false })
        XCTAssertNil(denied)
        XCTAssertNil(host.state)
        host.closeShell()
        XCTAssertEqual(owner.sceneHosts.count, 53)
        XCTAssertEqual(owner.restoreCoordinator.dormantCount, 53)
        XCTAssertEqual(owner.sceneHosts.compactMap(\.savedEntry).map(\.sceneID), entries.dropFirst().map(\.sceneID))
        await tearDown(owner, windows: windows)
    }

    func testDockRevealCoalescesWithBackgroundDemandAndKeepsNativeIdentity() async throws {
        let owner = manager()
        let entries = rows(2, visible: 0)
        let windows = restore(entries, owner: owner)
        let host = try XCTUnwrap(owner.sceneHosts.first)
        let background = Task { await host.wake(reveal: false, interactive: false) }
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: windows[0])
        background.cancel()
        let result = await background.value
        XCTAssertNil(result)
        _ = await host.wake(reveal: true)
        let state = try XCTUnwrap(host.state)
        XCTAssertTrue(state.nsWindow === windows[0])
        XCTAssertEqual(state.windowID, host.windowID)
        XCTAssertEqual(state.sceneID, entries[0].sceneID)
        XCTAssertTrue(host.presented === state)
        XCTAssertNil(owner.sceneHosts.last?.state)
        for event in [NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.post(name: event, object: windows[0])
            XCTAssertTrue(host.presented === state)
        }
        await tearDown(owner, windows: windows)
    }

    func testRoutingInventoryAndRevocationDoNotActivateSavedWindows() async {
        let owner = manager()
        var entries = rows(54, visible: 1)
        entries[17].mcpToolsEnabled = true
        let windows = restore(entries, owner: owner)
        XCTAssertEqual(owner.routingSceneCount, 54)
        XCTAssertTrue(owner.windowCountAndMode().isMultiWindowActive)
        XCTAssertEqual(owner.dormantHosts.count, 53)
        let disabled = owner.sceneHosts[1]
        let denied = await disabled.wakeForMCP(authorized: { true })
        XCTAssertNil(denied)
        let allowed = owner.sceneHosts[17]
        XCTAssertTrue(allowed.allowsMCPTools)
        let revoked = await allowed.wakeForMCP(authorized: { false })
        XCTAssertNil(revoked)
        XCTAssertNil(owner.mcpEnabledWindow(withID: allowed.windowID))
        XCTAssertEqual(owner.sceneHosts.compactMap(\.state).count, 1)
        XCTAssertEqual(owner.restoreCoordinator.dormantCount, 53)
        await tearDown(owner, windows: windows)
    }
}
