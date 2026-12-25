import AppKit
import Foundation
@testable import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

final class AgentRunLifecycleIntegrationTests: XCTestCase {
    @MainActor
    func testSessionLivenessDoesNotCreateTranscriptOrContextBuilderLogRows() async {
        let agentItemsEmpty = await AgentSessionActor.run {
            let agentSession = AgentModeViewModel.TabSession(tabID: UUID())
            let agentOwnership = agentSession.beginRunAttempt(source: "test")
            agentSession.recordRunProgress(
                ownership: agentOwnership,
                kind: .heartbeat,
                stage: .running
            )
            return agentSession.items.isEmpty
        }
        XCTAssertTrue(agentItemsEmpty)

        let contextBuilderSession = ContextBuilderAgentViewModel.TabSession(tabID: UUID())
        let contextOwnership = contextBuilderSession.beginRunAttempt(source: "test")
        contextBuilderSession.recordRunProgress(
            ownership: contextOwnership,
            kind: .providerEvent,
            stage: .running
        )
        let replacementOwnership = contextBuilderSession.beginRunAttempt(source: "test.replacement")
        XCTAssertFalse(contextBuilderSession.endRunAttempt(ifCurrent: contextOwnership, source: "test.staleCleanup"))
        XCTAssertEqual(contextBuilderSession.activeRunOwnership, replacementOwnership)
        XCTAssertTrue(contextBuilderSession.endRunAttempt(ifCurrent: replacementOwnership, source: "test.cleanup"))
        XCTAssertNil(contextBuilderSession.activeRunOwnership)
        XCTAssertTrue(contextBuilderSession.agentLog.isEmpty)
    }
}

final class HeadlessAgentConnectionGateDeadlineTests: XCTestCase {
    func testLeaseAcquireTimeoutFinalizesAsVisibleFailureNotCancel() {
        let timeout = MCPBootstrapLeaseAcquireFailureOutcome(timedOut: true)
        XCTAssertEqual(timeout.terminalState, .failed)
        XCTAssertEqual(timeout.errorText, HeadlessAgentConnectionAcquireTimeoutError().localizedDescription)

        let cancel = MCPBootstrapLeaseAcquireFailureOutcome(timedOut: false)
        XCTAssertEqual(cancel.terminalState, .cancelled)
        XCTAssertNil(cancel.errorText)
    }

    func testExpiredWaitRemovesOnlyWaiterAndPreservesOwner() async {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        let acquired = await gate.acquire(owner)
        XCTAssertTrue(acquired)
        let result = await gate.acquireWithDiagnostics(UUID(), deadline: .zero)
        XCTAssertFalse(result.acquired)
        XCTAssertTrue(result.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, owner)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.completeConnection(owner)
        let successor = await gate.acquire(UUID())
        XCTAssertTrue(successor)
        await gate.cancelAll()
    }

    func testClientDeadlineBoundsAnOccupiedGateAndRefusesExpiredIdleAcquisition() async {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        _ = await gate.acquire(owner)
        let cutoff = ContinuousClock.now + .milliseconds(20)
        let blocked = await gate.acquireWithDiagnostics(UUID(), deadline: .seconds(60), until: cutoff)
        XCTAssertFalse(blocked.acquired)
        XCTAssertTrue(blocked.timedOut)
        let held = await gate.snapshot()
        XCTAssertEqual(held.activeConnectionID, owner)
        XCTAssertEqual(held.queueDepth, 0)

        await gate.completeConnection(owner)
        let late = await gate.acquireWithDiagnostics(UUID(), until: cutoff)
        XCTAssertFalse(late.acquired)
        XCTAssertTrue(late.timedOut)
        let idle = await gate.snapshot()
        XCTAssertNil(idle.activeConnectionID)
        XCTAssertEqual(idle.queueDepth, 0)
    }

    func testCancellationDoesNotBecomeTimeoutOrReleaseOwner() async throws {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        _ = await gate.acquire(owner)
        let waiter = Task { await gate.acquireWithDiagnostics(UUID(), deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("gate waiter enqueued") {
            await gate.snapshot().queueDepth == 1
        }
        waiter.cancel()
        let result = await waiter.value
        XCTAssertFalse(result.acquired)
        XCTAssertFalse(result.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, owner)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.cancelAll()
    }

    func testReleaseHandsOffBeforeDeadlineAndClearsWaiter() async throws {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        let successor = UUID()
        _ = await gate.acquire(owner)
        let waiter = Task { await gate.acquireWithDiagnostics(successor, deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("gate waiter enqueued") {
            await gate.snapshot().queueDepth == 1
        }
        await gate.completeConnection(owner)
        let result = await waiter.value
        XCTAssertTrue(result.acquired)
        XCTAssertFalse(result.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, successor)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.cancelAll()
    }

    func testCancelledHandoffWakesNextWaiterWithoutWaitingForDeadline() async throws {
        let gate = HeadlessAgentConnectionGate()
        let owner = UUID()
        let successor = UUID()
        _ = await gate.acquire(owner)
        let first = Task { await gate.acquireWithDiagnostics(UUID(), deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("first gate waiter enqueued") {
            await gate.snapshot().queueDepth == 1
        }
        let second = Task { await gate.acquireWithDiagnostics(successor, deadline: .seconds(60)) }
        try await AsyncTestWait.waitUntil("second gate waiter enqueued") {
            await gate.snapshot().queueDepth == 2
        }
        // Both operations run in one actor turn, before the first waiter can reclaim it.
        await gate.debugCompleteConnectionAndCancelWaiter(owner, waiter: first)
        let cancelled = await first.value
        let acquired = await second.value
        XCTAssertFalse(cancelled.acquired)
        XCTAssertFalse(cancelled.timedOut)
        XCTAssertTrue(acquired.acquired)
        XCTAssertFalse(acquired.timedOut)
        let snapshot = await gate.snapshot()
        XCTAssertEqual(snapshot.activeConnectionID, successor)
        XCTAssertEqual(snapshot.queueDepth, 0)
        await gate.cancelAll()
    }
}

// MARK: - Manual agent reconnect

@MainActor
final class AgentReconnectTests: XCTestCase {
    private struct Fixture {
        let vm: AgentModeViewModel
        let workspace: WorkspaceManagerViewModel
        let session: AgentTabSession

        @MainActor
        func syncSnapshot() async {
            if let snapshot = await vm.runtimeHost.w25_tabSessionSnapshot(forTabID: session.tabID) {
                vm.w25_applyTabSessionSnapshot(snapshot)
            }
        }

        @MainActor
        func action() async throws -> AgentReconnectAction? {
            await syncSnapshot()
            let workspaceID = try XCTUnwrap(workspace.activeWorkspaceID)
            let rawSessionID = await AgentSessionActor.run { session.activeAgentSessionID }
            let sessionID = try XCTUnwrap(rawSessionID)
            return vm.reconnectAction(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID) { true }
        }
    }

    private func fixture(_ agent: AgentProviderKind) async throws -> Fixture {
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        let tabID = UUID()
        let workspace = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(on: vm, tabID: tabID, name: "Reconnect")
        let session = await vm.session(for: tabID)
        await AgentSessionActor.run {
            session.selectedAgent = agent
            session.hasLoadedPersistedState = true
        }
        let binding = await vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true)
        _ = try XCTUnwrap(binding)
        await AgentSessionActor.run {
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.runState = .completed
            _ = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        }
        _ = await vm.w25_ensureRunService()
        let f = Fixture(vm: vm, workspace: workspace, session: session)
        await f.syncSnapshot()
        return f
    }

    func testTitlebarOffersReconnectOnlyForLiveControllerAndDisablesItWhileBusy() async throws {
        let f = try await fixture(.claudeCode)
        let sessionID = await AgentSessionActor.run { f.session.activeAgentSessionID }
        let target = try AgentChatOptionsMenuTarget(
            windowID: 1, workspaceID: XCTUnwrap(f.workspace.activeWorkspaceID), tabID: f.session.tabID,
            agentSessionID: sessionID, tabName: "T1"
        )
        var currentAction: AgentReconnectAction?
        let actions = AgentChatOptionsMenuActions(
            togglePin: { _ in }, rename: { _ in }, stash: { _ in }, copyHandoffPrompt: { _ in },
            copySessionID: { _ in }, delete: { _ in }, reconnect: { _ in currentAction }
        )
        func item() async throws -> NSMenuItem? {
            currentAction = try await f.action()
            return AgentChatOptionsMenuPresenter.makeMenu(snapshot: .init(target: target, isPinned: false), actions: actions)
                .item(withTitle: "Reconnect Agent")
        }
        let beforeItem = try await item()
        XCTAssertNil(beforeItem)
        await AgentSessionActor.run {
            f.session.claudeController = MonitorFakeNativeController()
        }
        let readyItem = try await item()
        XCTAssertEqual(readyItem?.isEnabled, true)
        await AgentSessionActor.run {
            f.session.runState = .running
        }
        let busyItem = try await item()
        XCTAssertEqual(busyItem?.isEnabled, false)
    }

    func testClaudeReconnectPreservesBindingTranscriptDraftOversightAndLatestResumeIdentity() async throws {
        let f = try await fixture(.claudeCode)
        let session = f.session
        let controller = MonitorFakeNativeController()
        let peer = UUID()
        let rows: [UUID] = await AgentSessionActor.run {
            session.claudeController = controller
            session.providerSessionID = "earlier"
            session.appendItem(.assistant("previous answer", sequenceIndex: session.nextSequenceIndex))
            session.oversight.autoWakeTargetSessionIDs = [peer]
            return session.items.map(\.id)
        }
        f.vm.storeDraftText(for: session.tabID, "unfinished")
        let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(f.vm, tabID: session.tabID)
        let rawAction = try await f.action()
        let action = try XCTUnwrap(rawAction)
        await controller.setTurnInFlight(true)
        let refused = await action.reconnect()
        XCTAssertFalse(refused)
        let stillAttached = await AgentSessionActor.run { session.claudeController === controller }
        XCTAssertTrue(stillAttached)
        await controller.setTurnInFlight(false)
        let accepted = await action.reconnect()
        XCTAssertTrue(accepted)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 1)
        await AgentSessionActor.run {
            XCTAssertNil(session.claudeController)
            XCTAssertNil(session.runID)
            XCTAssertEqual(session.providerSessionID, "monitor-native-session")
            XCTAssertEqual(session.runState, .completed)
            XCTAssertEqual(session.items.map(\.id), rows)
            XCTAssertEqual(session.draftText, "unfinished")
            XCTAssertEqual(session.oversight.autoWakeTargetSessionIDs, [peer])
        }
        let endpointAfter = try await AgentSessionLinkEndpointTestSupport.endpoint(f.vm, tabID: session.tabID)
        XCTAssertEqual(endpointAfter, endpoint)
        let actionAfter = try await f.action()
        XCTAssertNil(actionAfter)
    }

    func testStaleMenuCannotCancelQueuedWorkSteeringOrReplacement() async throws {
        let f = try await fixture(.claudeCode)
        let session = f.session
        let original = MonitorFakeNativeController()
        await AgentSessionActor.run {
            session.claudeController = original
        }
        let rawAction = try await f.action()
        let action = try XCTUnwrap(rawAction)
        XCTAssertTrue(action.isEnabled)
        let runID = await AgentSessionActor.run {
            let runID = session.runID
            session.pendingInstructions = [.providerOnly("queued")]
            return runID
        }
        let queued = await action.reconnect()
        XCTAssertFalse(queued)
        await AgentSessionActor.run {
            XCTAssertEqual(session.pendingInstructions.count, 1)
            session.pendingInstructions = []
            session.pendingClaudeSteeringInstructions = [.init(
                id: UUID(), targetRunID: runID, targetRunAttemptID: nil, providerText: "steer", attachments: [],
                taggedFileAttachments: [], draftText: "steer", optimisticUserItemID: nil, createdAt: Date()
            )]
        }
        let steering = await action.reconnect()
        XCTAssertFalse(steering)
        let successor = MonitorFakeNativeController()
        await AgentSessionActor.run {
            XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
            session.pendingClaudeSteeringInstructions = []
            session.claudeController = successor
        }
        let stale = await action.reconnect()
        XCTAssertFalse(stale)
        await AgentSessionActor.run {
            XCTAssertTrue(session.claudeController === successor)
            XCTAssertEqual(session.runID, runID)
        }
        let shutdowns = await original.shutdownCount
        XCTAssertEqual(shutdowns, 0)
    }

    func testCodexRechecksWorkAfterProbeAndSerializesConcurrentClicks() async throws {
        let f = try await fixture(.codexExec)
        let session = f.session
        let controller = ReconnectCodexController()
        defer { controller.probe.release() }
        await AgentSessionActor.run {
            session.codexController = controller
            session.codexConversationID = "thread"
            session.codexRolloutPath = "/rollout"
        }
        let rawAction = try await f.action()
        let action = try XCTUnwrap(rawAction)
        let first = Task { await action.reconnect() }
        guard await controller.probe.waitUntilEntered() else { return XCTFail("Missing provider idle probe") }
        let duplicate = await action.reconnect()
        XCTAssertFalse(duplicate)
        await AgentSessionActor.run {
            session.mcpFollowUpRunPending = true
        }
        controller.probe.release()
        let raced = await first.value
        XCTAssertFalse(raced)
        let keptController = await AgentSessionActor.run { session.codexController === controller }
        XCTAssertTrue(keptController)
        XCTAssertEqual(controller.recorder.events, ["probe"])
        await AgentSessionActor.run {
            session.mcpFollowUpRunPending = false
        }
        let accepted = await action.reconnect()
        XCTAssertTrue(accepted)
        XCTAssertEqual(controller.recorder.events, ["probe", "probe", "shutdown"])
        await AgentSessionActor.run {
            XCTAssertNil(session.codexController)
            XCTAssertNil(session.runID)
            XCTAssertTrue(session.codexNeedsReconnect)
            XCTAssertEqual(session.codexConversationID, "thread")
            XCTAssertEqual(session.codexRolloutPath, "/rollout")
        }
    }

    func testACPReconnectClosesLiveTransportWithoutLosingLoadIDOrSendingPrompt() async throws {
        let f = try await fixture(.antigravity)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let promptLog = directory.appendingPathComponent("prompts.jsonl")
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: ["ACP_PROMPT_LOG": promptLog.path])
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
        addTeardownBlock { await controller.shutdown() }
        let identity = try await controller.bootstrap().providerSessionIdentity
        let session = f.session
        let loadID = try XCTUnwrap(identity.loadSessionID ?? identity.runtimeSessionID)
        await AgentSessionActor.run {
            session.acpController = controller
            session.providerSessionID = loadID
        }
        let rawAction = try await f.action()
        let action = try XCTUnwrap(rawAction)
        await AgentSessionActor.run {
            session.pendingACPSteeringInstructions = [.init(
                id: UUID(), targetRunID: session.runID, targetRunAttemptID: nil, providerText: "later", attachments: [],
                taggedFileAttachments: [], draftText: "later", optimisticUserItemID: nil, createdAt: Date()
            )]
        }
        let refused = await action.reconnect()
        XCTAssertFalse(refused)
        let live = await controller.hasReusableSession
        XCTAssertTrue(live)
        let runID = await AgentSessionActor.run {
            session.pendingACPSteeringInstructions = []
            return session.runID
        }
        await controller.handlePermissionRequest(id: .int(7), params: [
            "sessionId": loadID, "toolCall": ["toolCallId": "late", "status": "completed"]
        ])
        let duringPermission = await action.reconnect()
        XCTAssertFalse(duringPermission)
        await AgentSessionActor.run {
            XCTAssertTrue(session.acpController === controller)
            XCTAssertEqual(session.runID, runID)
        }
        let remaining = await controller.permissionStorageKeyByApprovalID.count
        XCTAssertEqual(remaining, 1)
        await controller.cancelPendingPermissionRequestsLocally()
        let accepted = await action.reconnect()
        XCTAssertTrue(accepted)
        let stillLive = await controller.hasReusableSession
        XCTAssertFalse(stillLive)
        await AgentSessionActor.run {
            XCTAssertNil(session.acpController)
            XCTAssertNil(session.runID)
            XCTAssertEqual(session.providerSessionID, loadID)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: promptLog.path))
    }
}

private final class ReconnectCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    let probe = TestReleaseFence()
    let recorder = LifecycleRecorder()
    var events: AsyncStream<CodexNativeSessionController.Event> {
        AsyncStream { $0.finish() }
    }

    func readThreadSnapshot(includeTurns _: Bool, timeout _: TimeInterval?) async throws -> CodexNativeSessionController.ThreadSnapshot {
        recorder.record("probe")
        if recorder.events.count == 1 { await probe.enterAndWait() }
        return .init(conversationID: "thread", rolloutPath: nil, model: nil, reasoningEffort: nil, runtimeStatus: .idle, currentTurnID: nil, activeTurnIDs: [], latestTurnStatus: nil)
    }

    func shutdown() async {
        recorder.record("shutdown")
    }
}

final class AgentRunOwnerAndHostOffMainPrepTests: XCTestCase {
    private struct OffMainRunOwnerOutcome: Sendable {
        let followedUpPrompt: String?
        let acceptedResource: Int?
        let refusalSettledCount: Int
        let drainReleased: Bool
        let unsettledAfterRelease: Bool
        let backgroundHostsAfterRelease: Int
    }

    @AgentSessionActor
    func testBackgroundProjectHostSnapshotAndUnsettledExecutionTrackStoreLifecycle() async throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let owner = NSObject()
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        let firstDate = Date(timeIntervalSince1970: 100)
        let secondDate = Date(timeIntervalSince1970: 250)
        var currentInfo: AgentSessionRuntimeStore.BackgroundProjectHostInfo? = .init(
            workspaceID: workspaceID,
            workspaceName: "Project Alpha",
            lastPresentedAt: firstDate
        )
        scope.appHooks.backgroundProjectHostInfo = { currentInfo }

        func hasUnsettled() async -> Bool {
            await MainActor.run { AppDelegate.hasUnsettledAgentExecution(store: store) }
        }

        store.retainExecutableHostStorage(owner, for: scope)
        let unsettledBefore = await hasUnsettled()
        XCTAssertFalse(unsettledBefore)
        XCTAssertEqual(store.backgroundProjectHostSnapshots().first?.hasBoundSessions, false)

        let session = scope.makeSession(tabID: tabID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        scope.installSession(session)

        let initialSnapshot = try XCTUnwrap(store.backgroundProjectHostSnapshots().first)
        XCTAssertEqual(initialSnapshot.scopeID, scope.id)
        XCTAssertEqual(initialSnapshot.workspaceID, workspaceID)
        XCTAssertEqual(initialSnapshot.workspaceName, "Project Alpha")
        XCTAssertEqual(initialSnapshot.lastPresentedAt, firstDate)
        XCTAssertTrue(initialSnapshot.hasBoundSessions)
        XCTAssertFalse(initialSnapshot.hasRunningBoundSession)
        let unsettledBound = await hasUnsettled()
        XCTAssertFalse(unsettledBound)

        let changes = store.observeBackgroundProjectHostChanges()
        var iterator = changes.makeAsyncIterator()

        session.runState = .running
        XCTAssertEqual(store.backgroundProjectHostSnapshots().first?.hasRunningBoundSession, true)
        let unsettledRunning = await hasUnsettled()
        XCTAssertTrue(unsettledRunning)
        let notified = await iterator.next()
        XCTAssertNotNil(notified)

        session.runState = .idle
        currentInfo = .init(workspaceID: workspaceID, workspaceName: "Project Beta", lastPresentedAt: secondDate)
        scope.noteBackgroundProjectHostChanged()

        let updatedSnapshot = try XCTUnwrap(store.backgroundProjectHostSnapshots().first)
        XCTAssertEqual(updatedSnapshot.workspaceName, "Project Beta")
        XCTAssertEqual(updatedSnapshot.lastPresentedAt, secondDate)
        XCTAssertFalse(updatedSnapshot.hasRunningBoundSession)
        let unsettledIdle = await hasUnsettled()
        XCTAssertFalse(unsettledIdle)

        let noOpJoin = AgentSessionHostDrainRuntime.EffectJoin(
            hasPending: { _ in false },
            drain: { _ in },
            hasPendingInScope: { false },
            drainScope: {}
        )
        let drain = AgentSessionHostDrainRuntime.begin(
            scope: scope,
            owner: owner,
            adapters: .init(
                managedInput: noOpJoin,
                selfCompact: noOpJoin,
                finishProvider: { _ in },
                probe: { _, current in current() }
            )
        )
        let unsettledDraining = await hasUnsettled()
        XCTAssertTrue(unsettledDraining)

        drain.attemptRecovery()
        let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(outcome, .released)
        let unsettledAfterRelease = await hasUnsettled()
        XCTAssertFalse(unsettledAfterRelease)
        XCTAssertTrue(store.backgroundProjectHostSnapshots().isEmpty)
    }

    @AgentSessionActor
    func testTerminationFreezeLatchesNonisolatedAndSchedulesCleanupIdempotently() async {
        let authority = DomainAgentSessionLinkAuthority(
            identity: .init(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date())
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        XCTAssertFalse(bridge.isFrozenForTermination)
        bridge.freezeSendsForTermination()
        XCTAssertTrue(bridge.isFrozenForTermination)
        XCTAssertFalse(bridge.latchFreezeForTermination())
    }

    /// Blocked-main readiness check for W3-A. Skipped until W4 switches session runtimes
    /// from `@MainActor` to `@AgentSessionActor` (opt in on the W4 trial build via
    /// `RPCE_RUN_OFF_MAIN_SESSION_TESTS=1`).
    func testRunOwnerHostDrainAndContinuationCompleteWithMainThreadBlocked() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["RPCE_RUN_OFF_MAIN_SESSION_TESTS"] == "1",
            "Skipped until W4 switches session runtimes from @MainActor to @AgentSessionActor"
        )

        let releaseMain = DispatchSemaphore(value: 0)
        defer { releaseMain.signal() }

        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                entered.resume()
                _ = releaseMain.wait(timeout: .now() + 5)
            }
        }

        let outcome = try await Task.detached {
            try await Self.runOffMainRunOwnerAndHostScenario()
        }.value

        XCTAssertEqual(outcome.followedUpPrompt, "off-main follow-up")
        XCTAssertEqual(outcome.acceptedResource, 42)
        XCTAssertEqual(outcome.refusalSettledCount, 1)
        XCTAssertTrue(outcome.drainReleased)
        XCTAssertFalse(outcome.unsettledAfterRelease)
        XCTAssertEqual(outcome.backgroundHostsAfterRelease, 0)
    }

    @AgentSessionActor
    private static func runOffMainRunOwnerAndHostScenario() async throws -> OffMainRunOwnerOutcome {
        _ = GlobalSettingsStore.sharedSessionSettings()

        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let owner = NSObject()
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        scope.appHooks.backgroundProjectHostInfo = {
            .init(workspaceID: workspaceID, workspaceName: "Off-Main Workspace", lastPresentedAt: nil)
        }
        store.retainExecutableHostStorage(owner, for: scope)

        let session = scope.makeSession(tabID: tabID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        scope.installSession(session)
        _ = try scope.admit(session: session)

        var acceptedResource: Int?
        let preparation = AgentRunResourcePreparation<Int>(
            isCurrent: { true },
            refused: {},
            receive: { value in
                acceptedResource = value
                return nil
            }
        )
        XCTAssertTrue(preparation.claimConstruction())
        _ = await preparation.accept(42)

        var refusalSettledCount = 0
        let refusedPreparation = AgentRunResourcePreparation<Int>(
            isCurrent: { false },
            refused: { refusalSettledCount += 1 },
            receive: { _ in nil }
        )
        XCTAssertFalse(refusedPreparation.claimConstruction())
        await refusedPreparation.settleRefusal()

        var followedUpPrompt: String?
        let launch = AgentSessionRunContinuationRuntime.Launch { _, instruction, outcome in
            followedUpPrompt = instruction.providerText
            outcome.recordAccepted()
        }
        await scope.continuation.startFollowUp(
            session: session,
            instruction: AgentRunPendingInstruction(providerText: "off-main follow-up", localDraftText: nil),
            launch: launch
        )
        await scope.continuation.drainPendingStarts(for: session)

        let noOpJoin = AgentSessionHostDrainRuntime.EffectJoin(
            hasPending: { _ in false },
            drain: { _ in },
            hasPendingInScope: { false },
            drainScope: {}
        )
        let drain = AgentSessionHostDrainRuntime.begin(
            scope: scope,
            owner: owner,
            adapters: .init(
                managedInput: noOpJoin,
                selfCompact: noOpJoin,
                finishProvider: { _ in },
                probe: { _, current in current() }
            )
        )
        drain.attemptRecovery()
        let drainOutcome = await drain.wait(until: .now.advanced(by: .seconds(5)))

        return OffMainRunOwnerOutcome(
            followedUpPrompt: followedUpPrompt,
            acceptedResource: acceptedResource,
            refusalSettledCount: refusalSettledCount,
            drainReleased: drainOutcome == .released,
            unsettledAfterRelease: store.hasUnsettledAgentExecutionSnapshot,
            backgroundHostsAfterRelease: store.backgroundProjectHostSnapshots().count
        )
    }
}
