import AppKit
@testable import RepoPromptApp
import RepoPromptSettingsCore
import SwiftUI
import XCTest

@MainActor
final class WindowCloseCoordinatorPolicyTests: XCTestCase {
    func testLastPresenterHandoffEndsOnRefusalOrTermination() {
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.finishLoading(entries: [
            WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: nil,
                isEphemeral: false, primaryRepoPath: nil, lastFocused: false
            )
        ])
        coordinator.beginRetirement(2)
        XCTAssertFalse(coordinator.internalHandoff)
        coordinator.beginRetirement(3, lastPresenter: true)
        XCTAssertTrue(coordinator.internalHandoff)
        XCTAssertFalse(AppDelegate.shouldTerminateAfterLastWindowClosed(
            isBackgrounded: false, internalHandoff: coordinator.internalHandoff
        ))
        coordinator.noteCloseRefusal(3)
        XCTAssertFalse(coordinator.internalHandoff)
        coordinator.beginRetirement(4, lastPresenter: true)
        coordinator.cancelForTermination()
        XCTAssertFalse(coordinator.internalHandoff)
    }

    func testTerminationAndAuthorizationAllowDespiteOtherwiseBlockingImpact() {
        let otherwiseBlockingSnapshot = makeSnapshot(
            isLastAppWindow: true,
            isLastMCPEnabledWindow: true,
            activeItems: [activity(id: "workspace-session", count: 1, singular: "active workspace session", plural: "active workspace sessions")],
            mcp: mcp(toolsEnabled: true, liveConnectionCount: 2, activeExecutionCount: 1, hasIdleLiveConnections: true)
        )
        let cases: [(name: String, snapshot: WindowCloseImpactSnapshot, authorization: WindowCloseAuthorization?)] = [
            (
                "termination",
                makeSnapshot(
                    isTerminating: true,
                    isLastAppWindow: true,
                    isLastMCPEnabledWindow: true,
                    activeItems: otherwiseBlockingSnapshot.activeItems,
                    mcp: otherwiseBlockingSnapshot.mcp
                ),
                nil
            ),
            ("user confirmation", otherwiseBlockingSnapshot, authorization(source: .userConfirmed)),
            ("workspace deletion", otherwiseBlockingSnapshot, authorization(source: .workspaceDelete)),
            ("system", otherwiseBlockingSnapshot, authorization(source: .system))
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(snapshot: testCase.snapshot, authorization: testCase.authorization),
                .allow,
                testCase.name
            )
        }
    }

    func testActiveWorkConfirmationPrecedesMCPContinuityAndFormatsDeterministically() {
        let cases: [(name: String, snapshot: WindowCloseImpactSnapshot, expected: WindowCloseDecision)] = [
            (
                "workspace activity",
                makeSnapshot(activeItems: [activity(id: "workspace-session", count: 1, singular: "active workspace session", plural: "active workspace sessions")]),
                .confirm(activeWorkConfirmation("1 active workspace session"))
            ),
            (
                "zero count is ignored",
                makeSnapshot(activeItems: [activity(id: "workspace-session", count: 0, singular: "active workspace session", plural: "active workspace sessions")]),
                .allow
            ),
            (
                "MCP execution precedes MCP continuity",
                makeSnapshot(
                    isLastAppWindow: true,
                    isLastMCPEnabledWindow: true,
                    mcp: mcp(toolsEnabled: true, liveConnectionCount: 2, activeExecutionCount: 1, hasIdleLiveConnections: true)
                ),
                .confirm(activeWorkConfirmation("1 active MCP tool execution"))
            ),
            (
                "mixed activity is sorted and pluralized",
                makeSnapshot(
                    activeItems: [
                        activity(id: "z-search", count: 2, singular: "active search", plural: "active searches"),
                        activity(id: "a-session", count: 1, singular: "active agent session", plural: "active agent sessions")
                    ],
                    mcp: mcp(activeExecutionCount: 3)
                ),
                .confirm(activeWorkConfirmation("1 active agent session and 3 active MCP tool executions and 2 active searches"))
            )
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(snapshot: testCase.snapshot, authorization: nil),
                testCase.expected,
                testCase.name
            )
        }
    }

    func testMCPContinuityConfirmationAndOrdinaryAllowCases() {
        let cases: [(name: String, snapshot: WindowCloseImpactSnapshot, expected: WindowCloseDecision)] = [
            (
                "last tools-enabled window without connections",
                makeSnapshot(isLastAppWindow: true, isLastMCPEnabledWindow: true, mcp: mcp(toolsEnabled: true)),
                .confirm(lastWindowMCPConfirmation(connectionCount: 0))
            ),
            (
                "last tools-enabled window with connections",
                makeSnapshot(
                    isLastAppWindow: true,
                    isLastMCPEnabledWindow: true,
                    mcp: mcp(toolsEnabled: true, liveConnectionCount: 2, hasIdleLiveConnections: true)
                ),
                .confirm(lastWindowMCPConfirmation(connectionCount: 2))
            ),
            (
                "last MCP-enabled window with idle connection",
                makeSnapshot(isLastMCPEnabledWindow: true, mcp: mcp(liveConnectionCount: 1, hasIdleLiveConnections: true)),
                .confirm(disconnectMCPConfirmation(connectionCount: 1))
            ),
            ("non-last MCP-enabled window with idle connection", makeSnapshot(mcp: mcp(liveConnectionCount: 1, hasIdleLiveConnections: true)), .allow),
            ("ordinary close", makeSnapshot(), .allow)
        ]

        for testCase in cases {
            XCTAssertEqual(
                WindowCloseCoordinator.decide(snapshot: testCase.snapshot, authorization: nil),
                testCase.expected,
                testCase.name
            )
        }
    }

    func testRetainedAgentRunDoesNotMaskWorkThatCloseEnds() {
        let agent = activity(
            id: AgentModeWorkspaceSwitchSessionProvider.activityID, count: 1,
            singular: "active agent session", plural: "active agent sessions"
        )
        let agentOnly = makeSnapshot(
            isLastAppWindow: true, isLastMCPEnabledWindow: true,
            activeItems: [agent], mcp: mcp(toolsEnabled: true)
        )
        XCTAssertEqual(
            WindowCloseCoordinator.decide(
                snapshot: agentOnly, authorization: nil,
                preservesAgentExecution: true, keepsProcessAliveForAgentExecution: true
            ),
            .allow
        )
        XCTAssertEqual(
            WindowCloseCoordinator.decide(snapshot: agentOnly, authorization: nil),
            .confirm(activeWorkConfirmation("1 active agent session"))
        )
        let mixed = makeSnapshot(activeItems: [agent], mcp: mcp(activeExecutionCount: 1))
        XCTAssertEqual(
            WindowCloseCoordinator.decide(snapshot: mixed, authorization: nil, preservesAgentExecution: true),
            .confirm(activeWorkConfirmation("1 active MCP tool execution"))
        )
    }

    private func authorization(source: WindowCloseAuthorization.Source) -> WindowCloseAuthorization {
        WindowCloseAuthorization(
            source: source,
            bypassConfirmation: true,
            bypassBackgroundPreservation: true
        )
    }

    private func activity(id: String, count: Int, singular: String, plural: String) -> WindowCloseActivityItem {
        WindowCloseActivityItem(id: id, count: count, singularLabel: singular, pluralLabel: plural)
    }

    private func makeSnapshot(
        isTerminating: Bool = false,
        isLastAppWindow: Bool = false,
        isLastMCPEnabledWindow: Bool = false,
        activeItems: [WindowCloseActivityItem] = [],
        mcp: WindowMCPCloseSafetyState = .inactive
    ) -> WindowCloseImpactSnapshot {
        WindowCloseImpactSnapshot(
            isTerminating: isTerminating,
            isLastAppWindow: isLastAppWindow,
            isLastMCPEnabledWindow: isLastMCPEnabledWindow,
            activeItems: activeItems,
            mcp: mcp
        )
    }

    private func mcp(
        toolsEnabled: Bool = false,
        liveConnectionCount: Int = 0,
        activeExecutionCount: Int = 0,
        hasIdleLiveConnections: Bool = false
    ) -> WindowMCPCloseSafetyState {
        WindowMCPCloseSafetyState(
            toolsEnabled: toolsEnabled,
            liveConnectionCount: liveConnectionCount,
            activeExecutionCount: activeExecutionCount,
            hasIdleLiveConnections: hasIdleLiveConnections,
            activeToolName: nil
        )
    }

    private func activeWorkConfirmation(_ summary: String) -> WindowCloseConfirmation {
        WindowCloseConfirmation(
            title: "Close Window?",
            message: "Closing this window will terminate \(summary). Do you want to continue?",
            confirmButtonTitle: "Close and End Sessions",
            secondaryButtonTitle: nil,
            secondaryAction: nil
        )
    }

    private func disconnectMCPConfirmation(connectionCount: Int) -> WindowCloseConfirmation {
        let label = connectionCount == 1 ? "client" : "clients"
        return WindowCloseConfirmation(
            title: "Disconnect MCP?",
            message: "Closing this window will disconnect \(connectionCount) MCP \(label).",
            confirmButtonTitle: "Close and Disconnect",
            secondaryButtonTitle: nil,
            secondaryAction: nil
        )
    }

    private func lastWindowMCPConfirmation(connectionCount: Int) -> WindowCloseConfirmation {
        let message: String
        if connectionCount > 0 {
            let label = connectionCount == 1 ? "client" : "clients"
            message = "This is the last MCP-enabled window. Close to disconnect \(connectionCount) \(label) and stop MCP, or hide it to keep MCP running from the menu bar."
        } else {
            message = "This is the last MCP-enabled window. Close to stop MCP, or hide it to keep MCP running from the menu bar."
        }
        return WindowCloseConfirmation(
            title: "Keep MCP running?",
            message: message,
            confirmButtonTitle: "Close and Stop MCP",
            secondaryButtonTitle: "Hide and Keep Running",
            secondaryAction: .backgroundWindow
        )
    }
}

@MainActor
final class WindowStateAttachmentAdmissionTests: XCTestCase {
    private final class Forwarder: NSObject, NSWindowDelegate {
        var onClose: () -> Bool = { true }
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            onClose()
        }
    }

    func testRetirementRevalidatesAfterForwardingAndRejectsAChangedAttachment() async {
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let state = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        let forwarder = Forwarder()
        let proxy = InterceptingWindowDelegateProxy(host: state, forwardedDelegate: forwarder)
        state.nsWindow = window
        state.sceneBinding = .constant(nil)
        state.retiringWindow = window
        XCTAssertTrue(state.canRetireScene)
        forwarder.onClose = { false }
        XCTAssertFalse(proxy.windowShouldClose(window))
        XCTAssertFalse(state.isClosing)
        forwarder.onClose = {
            state.sceneBinding = .constant(UUID())
            return true
        }
        XCTAssertFalse(proxy.windowShouldClose(window))
        XCTAssertFalse(state.retirementCommitted)
        state.sceneBinding = .constant(nil)
        state.sceneInteracted = true
        XCTAssertFalse(state.canRetireScene)
        state.sceneInteracted = false
        state.nsWindow = nil
        XCTAssertFalse(state.canRetireScene)
        state.nsWindow = window
        forwarder.onClose = { true }
        XCTAssertTrue(proxy.windowShouldClose(window))
        XCTAssertTrue(state.retirementCommitted)
        state.receiveScene(.constant(UUID()), attached: true)
        XCTAssertFalse(state.sceneReady)
        state.nsWindow = nil
        await state.state?.tearDown()
    }

    func testConflictingFirstAttachmentClosedDuringLoadPreservesSavedRow() async {
        _ = NSApplication.shared
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let coordinator = owner.restoreCoordinator
        coordinator.beginLoading(awaitNativeRestoration: true)
        let initial = UUID()
        let attached = UUID()
        let sample = WindowRestoreCoordinator.SceneSample(initial: initial, stateInitial: initial)
        let state = MainWindowSceneHost(sceneSample: sample, windowStatesManager: owner)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        state.observeSceneMove(window)
        state.nsWindow = window
        state.receiveScene(.constant(attached), attached: true)
        XCTAssertTrue(sample.changed)
        XCTAssertTrue(state.sceneBlocked)
        coordinator.windowUnregistered(windowID: state.windowID)
        var row = WindowSessionEntry(
            windowKind: .standard, workspaceID: UUID(), workspaceName: nil,
            isEphemeral: false, primaryRepoPath: nil, lastFocused: true
        )
        row.sceneID = attached
        coordinator.finishLoading(entries: [row])
        XCTAssertEqual(coordinator.unclaimedEntries, [row])
        XCTAssertEqual(coordinator.persistenceGate.pendingRestoreEntryCount, 1)
        coordinator.cancelForTermination()
        window.delegate = nil
        state.nsWindow = nil
        await state.state?.tearDown()
    }

    func testForwardedCloseCannotRetireAfterBindingChangesAndReturnsToOriginalKey() async {
        _ = NSApplication.shared
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let key = UUID()
        let state = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        let forwarder = Forwarder()
        let proxy = InterceptingWindowDelegateProxy(host: state, forwardedDelegate: forwarder)
        state.nsWindow = window
        state.sceneSample?.attached = true
        state.sceneSample?.retirementIdentity = key
        state.retiringWindow = window
        state.sceneBinding = .constant(nil)
        XCTAssertTrue(state.canRetireScene)
        state.sceneBinding = .constant(key)
        state.retirementKey = key
        XCTAssertTrue(state.canRetireScene)
        forwarder.onClose = {
            state.receiveScene(.constant(UUID()))
            state.receiveScene(.constant(key))
            return true
        }
        XCTAssertFalse(proxy.windowShouldClose(window))
        XCTAssertEqual(state.sceneBinding?.wrappedValue, key)
        XCTAssertTrue(state.sceneSample?.changed == true)
        XCTAssertTrue(state.sceneBlocked)
        XCTAssertFalse(state.retirementCommitted)
        XCTAssertFalse(state.isClosing)
        state.nsWindow = nil
        await state.state?.tearDown()
    }

    func testLateExplicitNewAfterGraceCannotBeConsumedAsNative() async {
        await verifyBlockedSceneRecovery(deadlineBeforeNativeCompletion: false)
    }

    func testDeadlineBeforeNativeCompletionLeavesAnonymousSceneAdoptable() async {
        await verifyBlockedSceneRecovery(deadlineBeforeNativeCompletion: true)
    }

    private func verifyBlockedSceneRecovery(deadlineBeforeNativeCompletion: Bool) async {
        _ = NSApplication.shared
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        defer { opener.resetForTesting() }
        var key: UUID?
        opener.install { key = $0 }
        if !deadlineBeforeNativeCompletion { opener.requestEmptyMainWindow() }
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            restoreConfiguration: .init(launchWindowGrace: .zero, settleDeadline: deadlineBeforeNativeCompletion ? .zero : .seconds(3))
        )
        let coordinator = owner.restoreCoordinator
        let blocked = expectation(description: "unidentified binding protected")
        coordinator.onPhaseChange = { if case .settled = $0 { blocked.fulfill() } }
        coordinator.beginLoading(awaitNativeRestoration: true)
        let state = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        state.observeSceneMove(window)
        state.nsWindow = window
        state.receiveScene(.constant(nil), attached: true)
        coordinator.finishLoading(entries: [
            WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: nil,
                isEphemeral: false, primaryRepoPath: nil, lastFocused: true
            )
        ])
        if !deadlineBeforeNativeCompletion { coordinator.nativeRestorationFinished() }
        await fulfillment(of: [blocked], timeout: 3)
        XCTAssertEqual(coordinator.deadlineExpired, deadlineBeforeNativeCompletion)
        XCTAssertTrue(state.sceneBlocked)
        XCTAssertFalse(state.isClosing)
        XCTAssertTrue(owner.allWindows.isEmpty)
        if deadlineBeforeNativeCompletion {
            state.reconcileScene(adopt: true)
        } else {
            state.receiveScene(.constant(key))
        }
        XCTAssertEqual(state.openIntent, .empty)
        XCTAssertTrue(state.sceneReady)
        XCTAssertEqual(owner.allWindows.map(\.windowID), [state.windowID])
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["nativeAttached"], deadlineBeforeNativeCompletion ? 1 : 0)
        XCTAssertEqual(coordinator.preservedEntries.count, 1)
        XCTAssertFalse(state.state?.restoreLifetime.hasAcceptedRestore ?? true)
        coordinator.cancelForTermination()
        owner.setTerminatingForTesting(true)
        window.delegate = nil
        state.nsWindow = nil
        if let live = state.state { owner.unregisterWindowState(live) }
        await state.state?.tearDown()
    }

    func testBindingReplayAtOrAfterAttachRegistersExactlyOnce() async {
        _ = NSApplication.shared
        for atAttach in [true, false] {
            let owner = WindowStatesManager.makeForTesting(
                windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
            let coordinator = owner.restoreCoordinator
            coordinator.beginLoading(awaitNativeRestoration: true)
            var row = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: nil,
                isEphemeral: false, primaryRepoPath: nil, lastFocused: false, mcpToolsEnabled: false
            )
            let key = UUID()
            row.sceneID = key
            let sample = WindowRestoreCoordinator.SceneSample(initial: nil, stateInitial: nil)
            let state = MainWindowSceneHost(sceneSample: sample, windowStatesManager: owner)
            let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
            state.observeSceneMove(window)
            state.nsWindow = window
            state.receiveScene(.constant(atAttach ? key : nil), attached: true)
            XCTAssertTrue(owner.allWindows.isEmpty)
            coordinator.finishLoading(entries: [row])
            coordinator.nativeRestorationFinished()
            if !atAttach { XCTAssertTrue(owner.allWindows.isEmpty) }
            state.receiveScene(.constant(key))
            state.receiveScene(.constant(key), attached: true)
            XCTAssertEqual(owner.allWindows.map(\.windowID), [state.windowID])
            XCTAssertEqual(coordinator.ownerWindowID(for: key), state.windowID)
            XCTAssertEqual(coordinator.identityFields(checkpoint: 2)["exactMatches"], 1)
            XCTAssertEqual(coordinator.identityFields(checkpoint: 2)["lateExact"], atAttach ? 0 : 1)
            XCTAssertFalse(state.state?.mcpServer.windowToolsAreRequested ?? true)
            state.receiveScene(.constant(UUID()))
            XCTAssertEqual(state.sceneID, key)
            XCTAssertEqual(state.state?.protectedRestoreEntryForTesting?.workspaceID, row.workspaceID)
            coordinator.cancelForTermination()
            owner.setTerminatingForTesting(true)
            window.delegate = nil
            state.nsWindow = nil
            if let live = state.state { owner.unregisterWindowState(live) }
            await state.state?.tearDown()
        }
    }

    func testClosingRefusesLateAttachmentButStillAllowsDetachCleanup() async {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }

        let state = WindowState()
        let window = NSObject()
        var updates: [String] = []
        state.performWindowAttachment(window) { _ in updates.append("attach") }
        XCTAssertEqual(updates, ["attach"])

        state.beginClose()
        state.performWindowAttachment(window) { _ in updates.append("late attach") }
        state.performWindowAttachment(nil as NSObject?) { _ in updates.append("detach cleanup") }
        state.beginClose()
        state.performWindowAttachment(window) { _ in updates.append("attach after repeated close") }

        XCTAssertEqual(updates, ["attach", "detach cleanup"])
        await state.tearDown()
    }
}
