import AppKit
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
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

    func testLastWindowCloseQuitsOnlyWithoutBackgroundWork() {
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            agentRuntimeStore: AgentSessionRuntimeStore()
        )
        XCTAssertTrue(AppDelegate.shouldTerminateAfterLastWindowClosed(isBackgrounded: false, manager: manager))
        XCTAssertFalse(AppDelegate.shouldTerminateAfterLastWindowClosed(isBackgrounded: true, manager: manager))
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

    private final class SheetWindow: NSWindow {
        var stubAttachedSheet: NSWindow?
        override var attachedSheet: NSWindow? {
            stubAttachedSheet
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

    func testUndecodedLaunchProtectsAmbiguousScenes() async throws {
        _ = NSApplication.shared
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer {
            opener.resetForTesting()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }

        enum AmbiguousCase: CaseIterable {
            case twoUnknowns
            case mismatchedKey
            case conflictingKeys
            case appearanceKey
            case decodeOnReplacedWindow
            case replacedDelegate
            case interaction
            case attachedSheet
            case queuedDock
            case queuedURL
            case outstandingMCPToken
            case discardedMCPToken
        }

        for testCase in AmbiguousCase.allCases {
            opener.resetForTesting()
            let sessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("AmbiguousLaunch-\(UUID().uuidString).json")
            defer {
                opener.resetForTesting()
                try? FileManager.default.removeItem(at: sessionURL)
            }

            var savedRow = WindowSessionEntry(
                windowKind: .standard,
                workspaceID: UUID(),
                workspaceName: "Protected",
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: true,
                mcpToolsEnabled: false,
                restoreFailureCount: 2
            )
            savedRow.sceneID = UUID()
            let initialBytes = try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [savedRow]))
            try initialBytes.write(to: sessionURL, options: .atomic)

            let owner = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: .init(launchWindowGrace: .zero, settleDeadline: .seconds(3), pollInterval: .milliseconds(5)),
                openMainWindow: { _ in XCTFail("Ambiguous scene must fence cold opens: \(testCase)") },
                isOpenerAvailable: { true }
            )
            let coordinator = owner.restoreCoordinator
            let settled = expectation(description: "ambiguous \(testCase) settled")
            let priorOnPhaseChange = coordinator.onPhaseChange
            coordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if case .settled = phase { settled.fulfill() }
            }

            owner.loadNativeWindowRestoreSessionForTesting()

            let initialKey: UUID? = switch testCase {
            case .mismatchedKey, .conflictingKeys: UUID()
            default: nil
            }
            let primarySample = WindowRestoreCoordinator.SceneSample(initial: initialKey, stateInitial: initialKey)
            if testCase == .appearanceKey {
                primarySample.appearance = UUID()
            }
            let primaryHost = MainWindowSceneHost(sceneSample: primarySample, windowStatesManager: owner)
            primaryHost.automaticProviderModelDiscoveryEnabledForTesting = false

            var retainedWindows: [NSWindow] = []
            var retainedDelegates: [NSWindowDelegate] = []
            var hosts: [MainWindowSceneHost] = [primaryHost]

            let primaryWindow: NSWindow
            if testCase == .attachedSheet {
                let sheetHostWindow = SheetWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
                let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
                sheetHostWindow.stubAttachedSheet = sheet
                retainedWindows.append(sheet)
                primaryWindow = sheetHostWindow
            } else {
                primaryWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            }
            retainedWindows.append(primaryWindow)

            if testCase == .decodeOnReplacedWindow {
                let priorWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
                retainedWindows.append(priorWindow)
                primaryHost.observeSceneMove(priorWindow)
                primaryHost.attachWindow(priorWindow)
                let proxy = try XCTUnwrap(priorWindow.delegate as? InterceptingWindowDelegateProxy)
                proxy.window(priorWindow, didDecodeRestorableState: NSKeyedArchiver(requiringSecureCoding: false))
                primaryHost.attachWindow(primaryWindow)
            } else {
                primaryHost.observeSceneMove(primaryWindow)
                primaryHost.attachWindow(primaryWindow)
            }

            if testCase == .replacedDelegate {
                let replacement = Forwarder()
                retainedDelegates.append(replacement)
                primaryWindow.delegate = replacement
            }
            if testCase == .interaction {
                primaryHost.sceneInteracted = true
            }

            let startingBindingKey: UUID? = switch testCase {
            case .mismatchedKey: initialKey
            case .conflictingKeys: UUID()
            default: nil
            }
            var primaryBindingKey = startingBindingKey
            let primaryBinding = Binding<UUID?>(get: { primaryBindingKey }, set: { primaryBindingKey = $0 })
            primaryHost.receiveScene(primaryBinding, attached: true)

            if testCase == .twoUnknowns {
                let secondHost = MainWindowSceneHost(
                    sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner
                )
                secondHost.automaticProviderModelDiscoveryEnabledForTesting = false
                let secondWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
                var secondBindingKey: UUID?
                let secondBinding = Binding<UUID?>(get: { secondBindingKey }, set: { secondBindingKey = $0 })
                secondHost.observeSceneMove(secondWindow)
                secondHost.attachWindow(secondWindow)
                secondHost.receiveScene(secondBinding, attached: true)
                hosts.append(secondHost)
                retainedWindows.append(secondWindow)
            }

            switch testCase {
            case .queuedDock:
                opener.requestEmptyMainWindow()
            case .queuedURL:
                opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
            case .outstandingMCPToken:
                opener.install { _ in }
                try opener.openMainWindow(intent: .mcp(requestID: UUID()))
            case .discardedMCPToken:
                opener.install { _ in }
                let requestID = UUID()
                try opener.openMainWindow(intent: .mcp(requestID: requestID))
                opener.discardPendingIntent(.mcp(requestID: requestID))
            default:
                break
            }

            owner.nativeRestorationFinished()
            await fulfillment(of: [settled], timeout: 3)

            XCTAssertEqual(owner.restoreCoordinatorPhaseForTesting, .settled(.incomplete(unopened: 1)), "\(testCase)")
            XCTAssertTrue(primaryHost.sceneBlocked, "\(testCase)")
            XCTAssertFalse(primaryHost.isClosing, "\(testCase)")
            XCTAssertFalse(primaryHost.sceneReady, "\(testCase)")
            XCTAssertNil(primaryHost.state, "\(testCase)")
            XCTAssertEqual(primaryBindingKey, startingBindingKey, "\(testCase)")
            XCTAssertTrue(owner.allWindows.isEmpty, "\(testCase)")
            XCTAssertEqual(coordinator.preservedEntries, [savedRow], "\(testCase)")
            XCTAssertEqual(coordinator.preservedEntries.first?.lastFocused, true, "\(testCase)")
            XCTAssertEqual(coordinator.preservedEntries.first?.restoreFailureCount, 2, "\(testCase)")
            XCTAssertEqual(coordinator.blockedSlotCount, 1, "\(testCase)")
            XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["failed"], 0, "\(testCase)")
            XCTAssertEqual(try Data(contentsOf: sessionURL), initialBytes, "\(testCase)")

            // Explicit adoption turns the blocked shell into an independent .empty window while keeping saved rows on disk.
            primaryHost.reconcileScene(adopt: true)
            XCTAssertEqual(primaryHost.openIntent, .empty, "\(testCase)")
            XCTAssertTrue(primaryHost.sceneReady, "\(testCase)")
            XCTAssertEqual(owner.allWindows.map(\.windowID), [primaryHost.windowID], "\(testCase)")
            XCTAssertFalse(primaryHost.state?.restoreLifetime.hasAcceptedRestore ?? true, "\(testCase)")
            await owner.persistWindowSessionImmediately(reason: "afterAdoption-\(testCase)")
            let retainedOnDisk = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
            XCTAssertEqual(retainedOnDisk.windows, [savedRow], "\(testCase)")

            let oracleInvocations = await AgentSessionActor.run { OracleBackgroundInvocationRegistry() }
            owner.signalTermination(oracleInvocations: oracleInvocations)
            for window in retainedWindows {
                window.delegate = nil
            }
            for host in hosts {
                host.attachWindow(nil)
            }
            for state in hosts.compactMap(\.state) {
                owner.unregisterWindowState(state)
                await state.tearDown()
            }
            _ = retainedDelegates
        }
    }

    func testUndecodedLaunchAlongsideIssuedWindow() async throws {
        _ = NSApplication.shared
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer {
            opener.resetForTesting()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }

        func makeSavedRows() -> [WindowSessionEntry] {
            var first = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: "Preferred",
                isEphemeral: false, primaryRepoPath: nil, lastFocused: true,
                mcpToolsEnabled: false, lastFocusedAt: Date(timeIntervalSince1970: 2000)
            )
            first.sceneID = UUID()
            var second = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: "Secondary",
                isEphemeral: false, primaryRepoPath: nil, lastFocused: false,
                mcpToolsEnabled: false, lastFocusedAt: Date(timeIntervalSince1970: 1000)
            )
            second.sceneID = UUID()
            return [first, second]
        }

        func tearDown(
            manager: WindowStatesManager,
            hosts: [MainWindowSceneHost],
            windows: [NSWindow],
            extraStates: [WindowState] = []
        ) async {
            let oracleInvocations = await AgentSessionActor.run { OracleBackgroundInvocationRegistry() }
            manager.signalTermination(oracleInvocations: oracleInvocations)
            for window in windows {
                window.delegate = nil
            }
            for host in hosts {
                host.attachWindow(nil)
            }
            var seen: Set<Int> = []
            let states = (hosts.compactMap(\.state) + extraStates + manager.allWindows).filter {
                seen.insert($0.windowID).inserted
            }
            for state in states {
                state.attachWindow(nil)
                manager.unregisterWindowState(state)
                await state.tearDown()
            }
        }

        // 1. Separate .empty and slot-free .mcp resolved before grace stay independent while untouched launch restores with N-1 opens.
        for isMCP in [false, true] {
            opener.resetForTesting()
            let sessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("IssuedAlongside-\(UUID().uuidString).json")
            defer {
                opener.resetForTesting()
                try? FileManager.default.removeItem(at: sessionURL)
            }

            let rows = makeSavedRows()
            try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: rows))
                .write(to: sessionURL, options: .atomic)

            var issuedRequestKey: UUID?
            opener.install { issuedRequestKey = $0 }

            var openedSlotIDs: [UUID] = []
            var childStates: [WindowState] = []
            weak var weakManager: WindowStatesManager?
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: .init(slotOpenTimeout: .seconds(3), launchWindowGrace: .zero, settleDeadline: .seconds(5), pollInterval: .milliseconds(5)),
                openMainWindow: { intent in
                    if case let .restore(slotID) = intent { openedSlotIDs.append(slotID) }
                    guard let owner = weakManager else { return }
                    let child = WindowState(openRequestID: UUID(), openIntentOverride: .some(intent), windowStatesManager: owner)
                    childStates.append(child)
                    owner.registerWindowState(child)
                },
                isOpenerAvailable: { true }
            )
            weakManager = manager

            let enteredOpening = expectation(description: "entered opening (\(isMCP ? "mcp" : "empty"))")
            let settled = expectation(description: "settled complete (\(isMCP ? "mcp" : "empty"))")
            let priorOnPhaseChange = manager.restoreCoordinator.onPhaseChange
            manager.restoreCoordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if phase == .opening {
                    enteredOpening.fulfill()
                } else if case .settled = phase {
                    settled.fulfill()
                }
            }

            manager.loadNativeWindowRestoreSessionForTesting()
            await fulfillment(of: [enteredOpening], timeout: 3)

            let launchHost = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: manager)
            launchHost.automaticProviderModelDiscoveryEnabledForTesting = false
            let launchWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            var launchBindingKey: UUID?
            let launchBinding = Binding<UUID?>(get: { launchBindingKey }, set: { launchBindingKey = $0 })
            launchHost.observeSceneMove(launchWindow)
            launchHost.attachWindow(launchWindow)
            launchHost.receiveScene(launchBinding, attached: true)

            let expectedIntent: MainWindowOpenIntent
            if isMCP {
                let mcpID = UUID()
                expectedIntent = .mcp(requestID: mcpID)
                try opener.openMainWindow(intent: expectedIntent)
            } else {
                expectedIntent = .empty
                opener.requestEmptyMainWindow()
            }
            let key = try XCTUnwrap(issuedRequestKey)
            let issuedHost = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: manager)
            issuedHost.automaticProviderModelDiscoveryEnabledForTesting = false
            let issuedWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            issuedHost.observeSceneMove(issuedWindow)
            issuedHost.attachWindow(issuedWindow)
            issuedHost.receiveScene(.constant(key), attached: true)

            XCTAssertTrue(issuedHost.sceneReady)
            XCTAssertEqual(issuedHost.openIntent, expectedIntent)
            XCTAssertFalse(issuedHost.state?.restoreLifetime.hasAcceptedRestore ?? true)
            XCTAssertFalse(opener.hasPendingMainWindowRequest)
            XCTAssertFalse(launchHost.sceneReady)

            manager.nativeRestorationFinished()
            await fulfillment(of: [settled], timeout: 5)

            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .settled(.complete))
            XCTAssertTrue(launchHost.sceneReady)
            XCTAssertNil(launchHost.openIntent)
            try XCTAssertEqual(manager.restoreCoordinator.ownerWindowID(for: XCTUnwrap(rows[0].sceneID)), launchHost.windowID)
            XCTAssertEqual(launchBindingKey, rows[0].sceneID)
            try XCTAssertEqual(openedSlotIDs, [XCTUnwrap(rows[1].sceneID)])
            XCTAssertEqual(manager.allWindows.count, 3)
            XCTAssertFalse(issuedHost.state?.restoreLifetime.hasAcceptedRestore ?? true)

            await tearDown(manager: manager, hosts: [launchHost, issuedHost], windows: [launchWindow, issuedWindow], extraStates: childStates)
        }

        // 2 & 3. Delayed attachment vetoes reuse when request was pending at grace (even if consumed by another host)
        // or when a new request becomes pending before attachment.
        for pendingAtGrace in [true, false] {
            opener.resetForTesting()
            let sessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("DelayedAttachVeto-\(UUID().uuidString).json")
            defer {
                opener.resetForTesting()
                try? FileManager.default.removeItem(at: sessionURL)
            }

            let rows = makeSavedRows()
            try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: rows))
                .write(to: sessionURL, options: .atomic)

            var issuedRequestKey: UUID?
            opener.install { issuedRequestKey = $0 }

            let enteredOpening = expectation(description: "delayed attach entered opening (\(pendingAtGrace))")
            let postGraceSignal = expectation(description: "waitForOpener called after grace (\(pendingAtGrace))")
            let settled = expectation(description: "delayed attach settled (\(pendingAtGrace))")
            var signaledPostGrace = false

            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: .init(slotOpenTimeout: .seconds(3), launchWindowGrace: .zero, settleDeadline: .seconds(5), pollInterval: .milliseconds(5)),
                openMainWindow: { _ in XCTFail("Vetoed launch must not open replacement slots") },
                isOpenerAvailable: {
                    if !signaledPostGrace {
                        signaledPostGrace = true
                        postGraceSignal.fulfill()
                    }
                    return true
                }
            )
            let priorOnPhaseChange = manager.restoreCoordinator.onPhaseChange
            manager.restoreCoordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if phase == .opening {
                    enteredOpening.fulfill()
                } else if case .settled = phase {
                    settled.fulfill()
                }
            }

            manager.loadNativeWindowRestoreSessionForTesting()
            await fulfillment(of: [enteredOpening], timeout: 3)

            // Hold the launch host moved before attachment so awaitingSceneCallback keeps the loop waiting past grace.
            let launchHost = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: manager)
            launchHost.automaticProviderModelDiscoveryEnabledForTesting = false
            let launchWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            var launchBindingKey: UUID?
            let launchBinding = Binding<UUID?>(get: { launchBindingKey }, set: { launchBindingKey = $0 })
            launchHost.observeSceneMove(launchWindow)

            if pendingAtGrace {
                opener.requestEmptyMainWindow()
                XCTAssertTrue(opener.hasPendingMainWindowRequest)
            }

            manager.nativeRestorationFinished()
            await fulfillment(of: [postGraceSignal], timeout: 3)

            var hosts = [launchHost]
            var windows = [launchWindow]
            if pendingAtGrace {
                // Another host consumes the pending request after grace, so the fresh check is now false.
                let key = try XCTUnwrap(issuedRequestKey)
                let consumerHost = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: manager)
                consumerHost.automaticProviderModelDiscoveryEnabledForTesting = false
                let consumerWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
                consumerHost.observeSceneMove(consumerWindow)
                consumerHost.attachWindow(consumerWindow)
                consumerHost.receiveScene(.constant(key), attached: true)
                XCTAssertEqual(consumerHost.openIntent, .empty)
                XCTAssertFalse(opener.hasPendingMainWindowRequest)
                hosts.append(consumerHost)
                windows.append(consumerWindow)
            } else {
                // Grace saw no pending request, but a new request arrives before the held host attaches.
                opener.requestEmptyMainWindow()
                XCTAssertTrue(opener.hasPendingMainWindowRequest)
            }

            launchHost.attachWindow(launchWindow)
            launchHost.receiveScene(launchBinding, attached: true)

            await fulfillment(of: [settled], timeout: 3)

            XCTAssertTrue(launchHost.sceneBlocked)
            XCTAssertFalse(launchHost.sceneReady)
            XCTAssertNil(launchHost.state)
            XCTAssertNil(launchBindingKey)
            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .settled(.incomplete(unopened: 2)))
            XCTAssertEqual(manager.restoreCoordinator.preservedEntries, rows)

            await tearDown(manager: manager, hosts: hosts, windows: windows)
        }

        // 4. Key-down (such as Cmd+N) delivered to the launch shell itself during grace keeps it protected even if the new chooser resolves.
        do {
            opener.resetForTesting()
            let sessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShellKeyDownProtected-\(UUID().uuidString).json")
            defer {
                opener.resetForTesting()
                try? FileManager.default.removeItem(at: sessionURL)
            }

            let rows = makeSavedRows()
            try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: rows))
                .write(to: sessionURL, options: .atomic)

            var chooserKey: UUID?
            opener.install { chooserKey = $0 }

            let enteredOpening = expectation(description: "key-down entered opening")
            let settled = expectation(description: "key-down settled")
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: .init(slotOpenTimeout: .seconds(3), launchWindowGrace: .zero, settleDeadline: .seconds(5), pollInterval: .milliseconds(5)),
                openMainWindow: { _ in XCTFail("Interacted shell must fence opens") },
                isOpenerAvailable: { true }
            )
            let priorOnPhaseChange = manager.restoreCoordinator.onPhaseChange
            manager.restoreCoordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if phase == .opening {
                    enteredOpening.fulfill()
                } else if case .settled = phase {
                    settled.fulfill()
                }
            }

            manager.loadNativeWindowRestoreSessionForTesting()
            await fulfillment(of: [enteredOpening], timeout: 3)

            let launchHost = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: manager)
            launchHost.automaticProviderModelDiscoveryEnabledForTesting = false
            let launchWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            var launchBindingKey: UUID?
            let launchBinding = Binding<UUID?>(get: { launchBindingKey }, set: { launchBindingKey = $0 })
            launchHost.observeSceneMove(launchWindow)
            launchHost.attachWindow(launchWindow)
            launchHost.receiveScene(launchBinding, attached: true)

            // Key-down on the shell marks it interacted before its Cmd+N chooser window resolves.
            launchHost.sceneInteracted = true
            opener.requestEmptyMainWindow()
            let key = try XCTUnwrap(chooserKey)
            let chooserHost = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: manager)
            chooserHost.automaticProviderModelDiscoveryEnabledForTesting = false
            let chooserWindow = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
            chooserHost.observeSceneMove(chooserWindow)
            chooserHost.attachWindow(chooserWindow)
            chooserHost.receiveScene(.constant(key), attached: true)

            XCTAssertEqual(chooserHost.openIntent, .empty)
            XCTAssertFalse(opener.hasPendingMainWindowRequest)

            manager.nativeRestorationFinished()
            await fulfillment(of: [settled], timeout: 3)

            XCTAssertTrue(launchHost.sceneBlocked)
            XCTAssertFalse(launchHost.sceneReady)
            XCTAssertNil(launchHost.state)
            XCTAssertNil(launchBindingKey)
            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .settled(.incomplete(unopened: 2)))
            XCTAssertEqual(manager.restoreCoordinator.preservedEntries, rows)

            await tearDown(manager: manager, hosts: [launchHost, chooserHost], windows: [launchWindow, chooserWindow])
        }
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
