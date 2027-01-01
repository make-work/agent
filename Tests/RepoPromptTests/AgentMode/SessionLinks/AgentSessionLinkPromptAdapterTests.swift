import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
@_spi(TestSupport) @testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import XCTest

// MARK: - Shared support

private actor CatalogAuthorityGate {
    private var entered = false
    private var isOpen = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Bool, Never>] = []

    func requirement() async -> Bool {
        if !entered {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        if isOpen {
            return true
        }
        return await withCheckedContinuation { continuation in
            openWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered {
            return
        }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func waitUntilEntered(timeout: TimeInterval) async throws {
        try await AsyncTestWait.waitUntil("catalog authority gate", timeout: timeout) {
            await self.entered
        }
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }
}

/// Assertions shared by every adapter suite.
///
/// The whole point of these suites is that they inspect the string that actually crossed a provider
/// boundary — `startUserTurn`, `steerUserTurn`, `sendUserMessage`, `streamAgentMessage`,
/// `session/prompt`, or a resumed continuation — rather than a value a test handed to itself.
enum MonitorSupplementAssertions {
    static let openTag = "<\(AgentSessionLinkPrompts.envelopeTag) "

    static func fragmentCount(in text: String) -> Int {
        text.components(separatedBy: openTag).count - 1
    }

    /// Exactly one supplement, appended after the user-controlled content.
    static func assertCarriesExactlyOneSupplement(
        _ text: String,
        userContent: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(fragmentCount(in: text), 1, "expected exactly one supplement", file: file, line: line)
        XCTAssertTrue(text.contains(userContent), "user content must survive", file: file, line: line)
        let supplementStart = try? XCTUnwrap(text.range(of: openTag), file: file, line: line)
        let contentStart = try? XCTUnwrap(text.range(of: userContent), file: file, line: line)
        if let supplementStart, let contentStart {
            XCTAssertTrue(
                contentStart.lowerBound < supplementStart.lowerBound,
                "the supplement must be the final RepoPrompt envelope, after user content",
                file: file,
                line: line
            )
        }
    }

    static func assertCarriesNoSupplement(
        _ text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(fragmentCount(in: text), 0, "expected no supplement", file: file, line: line)
    }

    /// The supplement must never become user-authored transcript or persisted queue state.
    @AgentSessionActor
    static func assertNotPersisted(
        in session: AgentModeViewModel.TabSession,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for item in session.items {
            XCTAssertFalse(
                item.text.contains(AgentSessionLinkPrompts.envelopeTag),
                "transcript row must never carry the supplement",
                file: file,
                line: line
            )
        }
        for instruction in session.pendingInstructions {
            XCTAssertFalse(instruction.providerText.contains(AgentSessionLinkPrompts.envelopeTag), file: file, line: line)
        }
        for instruction in session.pendingACPSteeringInstructions {
            XCTAssertFalse(
                instruction.providerText.contains(AgentSessionLinkPrompts.envelopeTag),
                file: file,
                line: line
            )
        }
        for entry in session.codexFallbackQueue {
            XCTAssertFalse(
                entry.providerText.contains(AgentSessionLinkPrompts.envelopeTag),
                "a queued entry must persist undecorated provider text",
                file: file,
                line: line
            )
        }
        XCTAssertFalse(
            session.codexPendingAuthRetryTurn?.text.contains(AgentSessionLinkPrompts.envelopeTag) ?? false,
            "the auth-retry buffer must persist undecorated provider text",
            file: file,
            line: line
        )
    }
}

/// Publishes a real inventory onto a live view model and advances membership like the bridge does.
///
/// Publication is addressed to the tab's exact live incarnation, exactly as the bridge addresses it,
/// so a suite cannot accidentally hand an inventory to a session UUID that no longer resolves.
@AgentSessionActor
final class MonitorInventoryPublisher {
    let viewModel: AgentModeViewModel
    let observerSessionID: UUID
    let tabID: UUID

    private var targetCount = 0
    private var publishedCatalogRunWindowIDs: [UUID: Int] = [:]

    init(viewModel: AgentModeViewModel, observerSessionID: UUID, tabID: UUID) {
        self.viewModel = viewModel
        self.observerSessionID = observerSessionID
        self.tabID = tabID
    }

    func publish(revision: UInt64, targetCount: Int) {
        self.targetCount = targetCount
        let linkExecution = viewModel.test_linkExecution
        guard let endpoint = linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID) else {
            let live = viewModel.test_session(for: tabID)?.activeAgentSessionID?.uuidString ?? "nil"
            return XCTFail(
                """
                expected a resolvable oversight endpoint for the publishing tab \
                (liveSession=\(live))
                """
            )
        }
        #if DEBUG
            if viewModel.test_session(for: tabID)?.selectedAgent.usesClaudeNativeRuntime == true {
                linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in targetCount > 0 }
            }
        #endif
        if targetCount > 0, let session = viewModel.test_session(for: tabID) {
            if session.runID == nil {
                session.installRunID(UUID())
            }
            if let runID = session.runID {
                let routeToken = AgentSessionLinkRunCatalogRouteToken(
                    runID: runID,
                    observerEndpoint: endpoint,
                    connectionID: UUID(),
                    routingAuthorityGeneration: 1,
                    connectionLifecycleGeneration: 1
                )
                #if DEBUG
                    if session.selectedAgent.usesClaudeNativeRuntime {
                        linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = {
                            requestedRunID,
                            requestedWindowID,
                            requestedTabID in
                            guard requestedRunID == routeToken.runID,
                                  requestedWindowID == routeToken.observerEndpoint.windowID,
                                  requestedTabID == routeToken.observerEndpoint.tabID
                            else { return nil }
                            return routeToken
                        }
                        linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, requestedTabID in
                            candidate == routeToken && requestedTabID == routeToken.observerEndpoint.tabID
                        }
                    }
                #endif
                linkExecution.agentSessionLinkPublishRunCatalogProjection(
                    AgentSessionLinkRunCatalogProjection(
                        runID: runID,
                        routeToken: routeToken,
                        projectionRevision: revision,
                        hasAgentSessionLink: true,
                        hasAnyActiveLink: true
                    ),
                    to: endpoint
                )
            }
        }
        linkExecution.agentSessionLinkPublishPromptInventory(
            AgentSessionLinkPromptInventory(
                observerSessionID: observerSessionID,
                linkSetRevision: revision,
                items: (0 ..< targetCount).map { index in
                    AgentSessionLinkPromptInventoryItem(
                        targetSessionID: UUID(
                            uuidString: String(format: "0000000%d-0000-0000-0000-00000000BEEF", index)
                        )!,
                        displayName: "Target \(index)",
                        capabilityNames: ["poll", "read", "send_when_idle", "wait"]
                    )
                }
            ),
            to: endpoint
        )
    }

    func publishCodex(revision: UInt64, targetCount: Int) async {
        #if DEBUG
            viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in targetCount > 0 }
        #endif
        publish(revision: revision, targetCount: targetCount)
        await republishCurrentCodexCatalog()
    }

    func republishCurrentCodexCatalog() async {
        #if DEBUG
            let linkExecution = viewModel.test_linkExecution
            guard let endpoint = linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID),
                  let session = viewModel.test_session(for: tabID)
            else {
                return XCTFail("expected a live Codex catalog publication endpoint")
            }
            if session.runID == nil {
                session.installRunID(UUID())
            }
            guard let runID = session.runID else {
                return XCTFail("expected a Codex run ID before catalog publication")
            }
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = {
                requestedRunID,
                requestedWindowID,
                requestedTabID in
                guard requestedRunID == routeToken.runID,
                      requestedWindowID == routeToken.observerEndpoint.windowID,
                      requestedTabID == routeToken.observerEndpoint.tabID
                else { return nil }
                return routeToken
            }
            linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, requestedTabID in
                candidate == routeToken && requestedTabID == routeToken.observerEndpoint.tabID
            }
            let projection = await ServerNetworkManager.shared.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: targetCount > 0
            )
            linkExecution.agentSessionLinkPublishRunCatalogProjection(projection, to: endpoint)
            publishedCatalogRunWindowIDs[runID] = endpoint.windowID
        #endif
    }

    func cleanupCodexCatalogPublications() async {
        #if DEBUG
            for (runID, windowID) in publishedCatalogRunWindowIDs {
                await ServerNetworkManager.shared.cleanupRunRoutingState(for: runID, windowID: windowID)
            }
            publishedCatalogRunWindowIDs.removeAll()
        #endif
    }
}

// MARK: - Codex adapters

/// Codex dispatch adapters, driven through the real `CodexAgentModeCoordinator`.
///
/// Every assertion reads the text the fake controller actually received, so a regression that stops
/// composing, composes at the wrong point, or double-composes is caught at the provider boundary.
@AgentSessionActor
final class AgentSessionLinkCodexPromptAdapterTests: XCTestCase {
    private var retained: [AgentModeViewModel] = []
    private var inventories: [MonitorInventoryPublisher] = []

    override func tearDown() async throws {
        for inventory in inventories {
            await inventory.cleanupCodexCatalogPublications()
        }
        inventories.removeAll()
        retained.removeAll()
        try await super.tearDown()
    }

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let coordinator: CodexAgentModeCoordinator
        let controller: MonitorFakeCodexController
        let dispatches: MonitorCodexDispatchRecorder
        let session: AgentModeViewModel.TabSession
        let sessionID: UUID
        let tabID: UUID
        let inventory: MonitorInventoryPublisher
        let authRecovery: MonitorStubCodexAuthRecovery
        /// Retained: the view model holds its workspace manager weakly.
        let workspaceManager: WorkspaceManagerViewModel

        var startedTurns: [String] {
            dispatches.startedTurns
        }
    }

    private func installSessionSaver(
        on viewModel: AgentModeViewModel,
        _ saver: @escaping AgentModeViewModel.AgentSessionSaver
    ) async {
        await MainActor.run { viewModel.test_setAgentSessionSaver(saver) }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        viewModel.test_persistence.saver = { session, workspace, count in
            try await saver(session, workspace, count)
        }
    }

    private func makeFixture(
        rejectFirstNativeStartForAuth: Bool = false,
        shouldManageCodexTooling: Bool = false,
        configureReplacement: (@Sendable (MonitorFakeCodexController) -> Void)? = nil
    ) async throws -> Fixture {
        let dispatches = MonitorCodexDispatchRecorder()
        let controller = MonitorFakeCodexController(dispatches: dispatches, rejectFirstStartForAuth: rejectFirstNativeStartForAuth)
        let initialController = OSAllocatedUnfairLock<MonitorFakeCodexController?>(initialState: controller)
        let startOrResumeHook = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
        let authRecovery = MonitorStubCodexAuthRecovery()
        let tabID = UUID()
        let (viewModel, workspaceManager) = await MainActor.run {
            let viewModel = AgentModeViewModel(
                testWindowID: 1,
                testWorkspacePath: FileManager.default.temporaryDirectory.path,
                shouldManageCodexTooling: shouldManageCodexTooling,
                codexControllerFactory: { _, _, _, _, _, _ in
                    // Controllers are single-use: shutdown permanently finishes their event stream.
                    let next = initialController.withLock { current -> MonitorFakeCodexController in
                        let resolved = current ?? MonitorFakeCodexController(dispatches: dispatches)
                        current = nil
                        return resolved
                    }
                    next.setStartOrResumeHook(startOrResumeHook.withLock { $0 })
                    if next !== controller { configureReplacement?(next) }
                    return next
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true },
                testCodexManagedAuthRecovery: authRecovery
            )
            // The supplement is scoped to an exact incarnation, so the tab needs a real workspace
            // binding rather than a bare `session(for:)` tab.
            let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
                on: viewModel,
                tabID: tabID,
                name: "Oversee Codex adapters"
            )
            return (viewModel, workspaceManager)
        }
        await viewModel.test_ensureRuntimeBootstrapped()
        retained.append(viewModel)
        let session = await viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.hasLoadedPersistedState = true
        // Provider dispatch exercises an existing restored session, not first-save preparation.
        let sessionID = UUID()
        let binding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(binding)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The fixture must establish restoration before exercising provider dispatch."
        )
        let inventory = MonitorInventoryPublisher(
            viewModel: viewModel,
            observerSessionID: sessionID,
            tabID: tabID
        )
        inventories.append(inventory)
        let hook: @Sendable () async -> Void = { [weak inventory] in
            await inventory?.republishCurrentCodexCatalog()
        }
        startOrResumeHook.withLock { $0 = hook }
        controller.setStartOrResumeHook(hook)
        return Fixture(
            viewModel: viewModel,
            coordinator: viewModel.test_runtimeHost.codexCoordinator,
            controller: controller,
            dispatches: dispatches,
            session: session,
            sessionID: sessionID,
            tabID: tabID,
            inventory: inventory,
            authRecovery: authRecovery,
            workspaceManager: workspaceManager
        )
    }

    func testCodexRunnerPreservesActiveAttemptWhenChildWaitsRefuseToDrain() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let command = try XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
        let ownership = session.beginRunAttempt(source: "test.codex.activeSend")
        session.installRunID(UUID())
        session.runState = .running
        let harness = await AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }
        )
        var drainCalls = 0
        fixture.coordinator.setActiveAgentRunWaitDrain { runID, attemptID, _, _ in
            XCTAssertEqual(runID, session.runID)
            XCTAssertEqual(attemptID, ownership.attemptID)
            drainCalls += 1
            return false
        }
        let runner = CodexIntegratedAgentModeRunner(
            mcpServerEnabler: { true }, codexCoordinator: fixture.coordinator, hooks: harness.hooks
        )
        let outcome = await runner.startRun(
            tabID: session.tabID, session: session, origin: command,
            initialMessageForRun: "active send", attachments: [], fallbackContext: nil
        )
        guard case let .preDispatchRejected(message) = outcome else { return XCTFail("Expected child-wait refusal") }
        XCTAssertTrue(message.contains("did not drain"))
        XCTAssertEqual(drainCalls, 1)
        XCTAssertEqual(session.activeRunOwnership, ownership)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.agentTask)
    }

    func testCatalogFailureRejectsAgentInputBeforeDispatch() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let command = try XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
        let ownership = session.beginRunAttempt(source: "catalog unavailable")
        session.installRunID(UUID())
        session.runState = .running
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let runner = CodexIntegratedAgentModeRunner(
            mcpServerEnabler: { false }, codexCoordinator: fixture.coordinator, hooks: harness.hooks
        )
        let ticket = session.codexDispatchSerialGate.issueTicket()
        defer { session.codexDispatchSerialGate.finish(ticket) }
        let outcome = await runner.startRun(
            tabID: session.tabID, session: session, origin: command, initialMessageForRun: "steer",
            attachments: [], fallbackContext: .init(
                queueID: UUID(), providerText: "steer", attachments: [], taggedFileAttachments: [],
                draftText: "", optimisticUserItemID: UUID(), origin: .mcp(attemptID: UUID()), dispatchTicket: ticket
            )
        )
        guard case .preDispatchRejected = outcome else { return XCTFail("Expected a definite refusal, got \(outcome)") }
        XCTAssertEqual(session.activeRunOwnership, ownership)
        XCTAssertNil(session.codexController)
    }

    func testCodexCancelledBeforeEntryRetiresOnlyTheAttemptItCreated() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let command = try XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
        XCTAssertNil(session.activeRunOwnership)
        let harness = await AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            attachmentHooks: command.writer.scope.attachments.makeRunHooks()
        )
        let entered = OSAllocatedUnfairLock(initialState: false)
        let runner = CodexIntegratedAgentModeRunner(
            mcpServerEnabler: {
                entered.withLock { $0 = true }
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }, codexCoordinator: fixture.coordinator, hooks: harness.hooks
        )
        let file = AgentFileAttachment(source: .url("https://example.invalid/unwritten.png"))
        let ticket = session.codexDispatchSerialGate.issueTicket()
        defer { session.codexDispatchSerialGate.finish(ticket) }
        let fence = AgentRunStartStopFence(session: session)
        let outcome = await runner.startRun(
            tabID: session.tabID, session: session, origin: command, initialMessageForRun: "file",
            attachments: [file], fallbackContext: .init(
                queueID: UUID(), providerText: "file", attachments: [file], taggedFileAttachments: [],
                draftText: "file", optimisticUserItemID: nil, origin: .manual, dispatchTicket: ticket,
                stopFence: fence, isLocalUserInput: true
            ), stopFence: fence
        )
        guard case .preDispatchRejected = outcome else { return XCTFail("No coordinator send was attempted") }
        XCTAssertTrue(entered.withLock { $0 })
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertNil(session.agentTask)
        XCTAssertEqual(session.attachmentTurnState, .idle)
        XCTAssertEqual(session.pendingFileAttachments, [file])
    }

    func testCodexRunnerRejectsFilesBeforeReplacingTheNewlyActiveTurnReservation() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let command = try XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
        let original = AgentFileAttachment(source: .localFile(path: "/tmp/active-image.png"))
        let later = AgentFileAttachment(source: .localFile(path: "/tmp/waiting-image.png"))
        let owner = session.beginRunAttempt(source: "test.codex.earlierProducer")
        let preparing = Task<Void, Never> {}
        session.agentTask = preparing
        defer { session.agentTask = nil }
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, attachmentHooks: command.writer.scope.attachments.makeRunHooks())
        let runner = CodexIntegratedAgentModeRunner(
            mcpServerEnabler: { XCTFail("Refusal must happen before provider preparation")
                return false
            }, codexCoordinator: fixture.coordinator, hooks: harness.hooks
        )
        // The first producer owns startup before publishing a run state or reserving any files.
        XCTAssertFalse(session.runState.isActive)
        let early = await runner.startRun(
            tabID: session.tabID, session: session, origin: command,
            initialMessageForRun: "during startup", attachments: [later], fallbackContext: nil
        )
        guard case .preDispatchRejected = early else { return XCTFail("An existing startup already owns the attempt") }
        XCTAssertEqual(session.attachmentTurnState, .idle)
        XCTAssertEqual(session.activeRunOwnership, owner)
        XCTAssertEqual(session.agentTask, preparing)

        session.runState = .running
        let reservation = try XCTUnwrap(fixture.viewModel.test_attachments.reserveAttachmentsForTurn([original], session: session))
        let result = await runner.startRun(
            tabID: session.tabID, session: session, origin: command,
            initialMessageForRun: "look at this too", attachments: [later], fallbackContext: nil
        )
        guard case let .preDispatchRejected(message) = result,
              case let .reserved(heldID, heldFiles) = session.attachmentTurnState
        else { return XCTFail("The delayed file send must be refused without taking the current reservation") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(heldID, reservation)
        XCTAssertEqual(heldFiles, [original])
        XCTAssertEqual(session.activeRunOwnership, owner)
    }

    func testCodexEarlyWaitsCannotPublishThroughAReplacementWriterOrAttempt() async throws {
        for boundary in ["observer", "drain"] {
            for drift in ["none", "reacquire", "retire", "successor", "cancelReacquired", "stop"] {
                let fixture = try await makeFixture()
                let session = fixture.session
                let command = try XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
                let scope = command.writer.scope
                let receipt = try XCTUnwrap(AgentSessionRuntimeStore.WriterReceipt(command))
                let ownership = session.beginRunAttempt(source: "test.codex.earlyWait")
                session.installRunID(UUID())
                session.runState = .running
                let attachment = AgentFileAttachment(source: .localFile(path: "/nonexistent-early-codex-send.png"))
                let reservation = try XCTUnwrap(scope.attachments.reserveAttachmentsForTurn([attachment], session: session))
                let harness = await AgentSessionLinkRunnerHarness(
                    headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                    attachmentHooks: scope.attachments.makeRunHooks()
                )
                var observerEntered = false
                var releaseObserver: CheckedContinuation<Void, Never>?
                var releaseDrain: CheckedContinuation<Bool, Never>?
                var drainCalls = 0
                fixture.coordinator.testCodexSendObserverWaitEntered = { observerEntered = true }
                if boundary == "observer" {
                    let barrier = Task { await withCheckedContinuation { releaseObserver = $0 } }
                    session.observerWaitRelease = (session.runID, ownership.attemptID, barrier)
                    try await AsyncTestWait.waitUntil("observer barrier installed") { releaseObserver != nil }
                }
                fixture.coordinator.setActiveAgentRunWaitDrain { _, _, _, _ in
                    drainCalls += 1
                    if boundary == "drain" {
                        return await withCheckedContinuation { releaseDrain = $0 }
                    }
                    return false
                }
                let task = Task {
                    await fixture.coordinator.sendCodexNativeMessage(
                        session: session, writerReceipt: receipt, ownership: ownership,
                        text: "held send", attachments: [], attachmentReservationID: reservation
                    )
                }
                try await AsyncTestWait.waitUntil("Codex early wait held") {
                    boundary == "observer" ? observerEntered : releaseDrain != nil
                }
                if drift == "reacquire" || drift == "cancelReacquired" {
                    var members = scope.sessions
                    members.removeValue(forKey: session.tabID)
                    scope.replaceSessions(members)
                    members[session.tabID] = session
                    scope.replaceSessions(members)
                    XCTAssertFalse(command.isCurrent)
                } else if drift == "retire" {
                    scope.beginRetirement()
                } else if drift == "successor" {
                    _ = session.beginRunAttempt(source: "successor")
                } else if drift == "stop" {
                    await harness.service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted)
                    XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, ownership)
                    XCTAssertEqual(session.attachmentTurnState, .idle)
                    session.attachmentsPendingProviderConsumptionCleanup = [attachment]
                }
                if drift == "cancelReacquired" { task.cancel() }
                let originalItems = session.items
                let originalDirty = session.isDirty
                let originalSave = session.saveRequestGeneration
                let originalOwnership = session.activeRunOwnership
                releaseObserver?.resume()
                releaseObserver = nil
                releaseDrain?.resume(returning: false)
                releaseDrain = nil
                let outcome = await task.value
                XCTAssertFalse(outcome.didSend)
                XCTAssertNil(session.codexController)
                XCTAssertEqual(session.activeRunOwnership, originalOwnership)
                XCTAssertNil(session.codexPendingAuthRetryTurn)
                if drift == "none" {
                    guard case let .preDispatchRejected(message) = outcome else { return XCTFail("Expected drain refusal") }
                    XCTAssertTrue(message.contains("did not drain"))
                    XCTAssertEqual(session.items.count, originalItems.count + 1)
                    XCTAssertEqual(drainCalls, 1)
                    XCTAssertEqual(session.attachmentTurnState, .idle)
                } else {
                    XCTAssertEqual(session.items, originalItems)
                    if drift == "retire" || drift == "stop" {
                        guard case .cancelled = outcome else { return XCTFail("Expected original-owner cancellation") }
                        XCTAssertEqual(session.attachmentTurnState, .idle)
                        XCTAssertTrue(session.pendingFileAttachments.contains(where: { $0.id == attachment.id }))
                        if drift == "stop" {
                            XCTAssertEqual(session.attachmentsPendingProviderConsumptionCleanup.map(\.id), [attachment.id])
                            XCTAssertEqual(session.isDirty, originalDirty)
                            XCTAssertEqual(session.saveRequestGeneration, originalSave)
                        }
                    } else {
                        guard case .stale = outcome else { return XCTFail("Expected stale origin refusal") }
                        XCTAssertEqual(session.attachmentTurnState, .reserved(reservationID: reservation, attachments: [attachment]))
                        XCTAssertEqual(session.isDirty, originalDirty)
                        XCTAssertEqual(session.saveRequestGeneration, originalSave)
                    }
                    XCTAssertEqual(drainCalls, boundary == "observer" ? 0 : 1)
                }
                session.observerWaitRelease = nil
                fixture.coordinator.testCodexSendObserverWaitEntered = nil
                session.saveDebounceTask?.cancel()
                session.saveDebounceTask = nil
            }
        }
    }

    private func assertReplayUsedFreshController(
        _ fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let replacement = try XCTUnwrap(
            fixture.session.codexController as? MonitorFakeCodexController,
            file: file,
            line: line
        )
        XCTAssertFalse(replacement === fixture.controller, file: file, line: line)
        XCTAssertEqual(fixture.controller.startedTurns.count, 1, file: file, line: line)
        XCTAssertEqual(replacement.startedTurns.count, 1, file: file, line: line)
    }

    private func makeWakeSnapshot(_ fixture: Fixture) throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let targetSessionID = UUID(uuidString: "00000000-0000-0000-0000-00000000BEEF")!
        let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        let targetEndpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 2,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: targetSessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        return AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: endpoint,
            queueEpoch: UUID(),
            queueRevision: 1,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [AgentSessionLinkPassiveStatusNotices.PendingEntry(
                reference: reference,
                targetEndpoint: targetEndpoint,
                targetSessionID: targetSessionID,
                displayName: "Target 0",
                fromStatus: .running,
                toStatus: .idle,
                idleForSend: true,
                latestVisibleAssistantPreview: "Done.",
                changeSequence: 1
            )],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: [AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                reference: reference,
                targetEndpoint: targetEndpoint,
                targetSessionID: targetSessionID,
                isEffectivelySelected: true
            )]
        )
    }

    private func prepareAutoWake(_ fixture: Fixture) throws -> UUID {
        let snapshot = try makeWakeSnapshot(fixture)
        let endpoint = snapshot.observerEndpoint
        fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        fixture.session.oversight.autoWakeOnUpdates = true
        let wakeID = UUID()
        fixture.session.oversight.pendingAutoWake = AgentSessionLinkAutoWakeAttempt(
            wakeID: wakeID,
            observerEndpoint: endpoint,
            queueEpoch: snapshot.queueEpoch,
            queueRevision: snapshot.queueRevision,
            wakeFingerprint: snapshot.wakeEligibilityFingerprint,
            admissionBasis: .routineStatusOrOverflow,
            attemptedFingerprint: nil,
            physicalOutcome: .notAttempted,
            phase: .preparingDispatch,
            task: nil
        )
        return wakeID
    }

    func testManualMissingRouteRestoresExactOptimisticSubmission() async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            await MainActor.run { fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID) }
            addTeardownBlock { @MainActor in fixture.viewModel.test_setCurrentTabIDOverride(nil) }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.inventory.publish(revision: 1, targetCount: 1)

            let runID = try XCTUnwrap(fixture.session.runID)
            fixture.session.beginRunAttempt(source: "test.catalog-timeout.manual")
            _ = try await fixture.controller.startOrResume(
                existing: nil,
                baseInstructions: "test",
                model: nil,
                reasoningEffort: nil,
                serviceTier: nil
            )
            fixture.session.runState = .running
            fixture.session.codexController = fixture.controller
            fixture.session.codexControllerPermissionProfile = fixture.session.permissionProfile
            fixture.session.codexControllerTaskLabelKind = fixture.session.mcpControlContext?.taskLabelKind
            fixture.session.codexControllerWorkspacePaths = .uniform(FileManager.default.temporaryDirectory.path)
            fixture.session.codexControllerFeatureState = .init(
                computerUseEnabled: false,
                goalSupportEnabled: CodexGoalSupport.isEnabled,
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
                memoriesEnabled: CodexMemories.isEnabled
            )
            fixture.session.codexConversationID = "monitor-thread"
            fixture.session.codexAuthoritativeActiveTurn = try .init(
                threadID: "monitor-thread",
                turnID: "active-turn",
                turnKind: .user,
                controllerInstanceID: ObjectIdentifier(fixture.controller),
                controllerGeneration: fixture.session.codexControllerGeneration,
                runID: runID,
                runAttemptID: XCTUnwrap(fixture.session.activeRunAttemptID)
            )
            fixture.session.codexRoutingObservedTurnID = "active-turn"

            let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(
                fixture.viewModel,
                tabID: fixture.tabID
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            let manager = ServerNetworkManager.shared
            let unready = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }

            let existing = AgentChatItem.user("confirmed", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(existing)
            let rawDraft = "  restore exact manual input  "
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: rawDraft, acknowledgingThrough: 0)
            let submission = await fixture.viewModel.submitUserTurn(
                text: rawDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                tabID: fixture.tabID,
                rawDraftText: rawDraft
            )
            XCTAssertEqual(submission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            try await AsyncTestWait.waitUntil("manual route refusal rollback") {
                await MainActor.run {
                    fixture.viewModel.draftRestorationEvent?.text == rawDraft
                }
            }
            XCTAssertEqual(fixture.session.items.filter { $0.kind == .user }.map(\.id), [existing.id])
            XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), rawDraft)
            let restorationMessage = await MainActor.run { fixture.viewModel.draftRestorationEvent?.message }
            XCTAssertTrue(
                restorationMessage?.contains("route qualification was unavailable") == true,
                "unexpected restoration message: \(restorationMessage ?? "nil")"
            )
            XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
            XCTAssertNil(fixture.session.codexPendingAuthRetryTurn)
            await manager.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testManualRouteQualificationSupersessionRestoresExactOptimisticSubmission() async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            // Route supersession must run after successful attachment admission, not rely on
            // silently dropping a nonexistent chip in a fixture with no readable-file context.
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("CodexRouteAttachment-\(UUID())")
            let file = root.appendingPathComponent("Sources/Feature/Superseded.swift")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = "// real attachment for the route-supersession regression"
            try content.write(to: file, atomically: true, encoding: .utf8)
            let api: APISettingsViewModel = try await { @MainActor in
                let prompt = fixture.workspaceManager.promptViewModel
                let api = try XCTUnwrap(prompt.apiSettingsViewModel)
                fixture.viewModel.promptManager = prompt
                _ = try await prompt.workspaceFileContextStore.loadRoot(path: root.path)
                fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
                return api
            }()
            defer { try? FileManager.default.removeItem(at: root) }
            addTeardownBlock { @MainActor in fixture.viewModel.test_setCurrentTabIDOverride(nil) }
            let authorityGate = CatalogAuthorityGate()
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in
                await authorityGate.requirement()
            }
            fixture.inventory.publish(revision: 1, targetCount: 1)

            let runID = try XCTUnwrap(fixture.session.runID)
            fixture.session.beginRunAttempt(source: "test.catalog-superseded.manual")
            _ = try await fixture.controller.startOrResume(
                existing: nil,
                baseInstructions: "test",
                model: nil,
                reasoningEffort: nil,
                serviceTier: nil
            )
            fixture.session.runState = .running
            fixture.session.codexController = fixture.controller
            fixture.session.codexControllerPermissionProfile = fixture.session.permissionProfile
            fixture.session.codexControllerTaskLabelKind = fixture.session.mcpControlContext?.taskLabelKind
            fixture.session.codexControllerWorkspacePaths = .uniform(FileManager.default.temporaryDirectory.path)
            fixture.session.codexControllerFeatureState = .init(
                computerUseEnabled: false,
                goalSupportEnabled: CodexGoalSupport.isEnabled,
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
                memoriesEnabled: CodexMemories.isEnabled
            )
            fixture.session.codexConversationID = "monitor-thread"
            fixture.session.codexAuthoritativeActiveTurn = try .init(
                threadID: "monitor-thread",
                turnID: "active-turn",
                turnKind: .user,
                controllerInstanceID: ObjectIdentifier(fixture.controller),
                controllerGeneration: fixture.session.codexControllerGeneration,
                runID: runID,
                runAttemptID: XCTUnwrap(fixture.session.activeRunAttemptID)
            )
            fixture.session.codexRoutingObservedTurnID = "active-turn"

            let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(
                fixture.viewModel,
                tabID: fixture.tabID
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            let manager = ServerNetworkManager.shared
            let unready = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)

            let existing = AgentChatItem.user("confirmed", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(existing)
            let image = AgentFileAttachment(
                source: .localFile(path: "/tmp/superseded-catalog-image.png"),
                title: "superseded-catalog-image.png"
            )
            let taggedFile = AgentTaggedFileAttachment(
                relativePath: "Sources/Feature/Superseded.swift",
                displayName: "Superseded.swift"
            )
            let workflow = AgentWorkflowDefinition(
                customID: UUID(),
                displayName: "Superseded Workflow",
                template: "Wrapped: $ARGUMENTS"
            )
            let expanded = await fixture.viewModel.augmentUserMessageForProviderSend("fixture precondition", taggedFileAttachments: [taggedFile], session: fixture.session)
            XCTAssertTrue(expanded.contains(content), "The route test must really admit the explicitly attached file: \(expanded)")
            fixture.session.pendingFileAttachments = [image]
            fixture.session.pendingTaggedFileAttachments = [taggedFile]
            fixture.session.selectedWorkflow = workflow
            let rawDraft = "  restore exact superseded input  "
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: rawDraft, acknowledgingThrough: 0)
            // Settings discovery may finish across the preparation awaits. The connected fake
            // controller owns availability at this synchronous submission boundary.
            let codexAvailable = await MainActor.run {
                api.isCodexConnected = true
                return fixture.viewModel.agentAvailabilityContext.codexAvailable
            }
            XCTAssertTrue(codexAvailable)
            let submission = await fixture.viewModel.submitUserTurn(
                text: rawDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                tabID: fixture.tabID,
                rawDraftText: rawDraft
            )
            XCTAssertEqual(submission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            do {
                try await authorityGate.waitUntilEntered(timeout: 3)
            } catch {
                let refusalNotice = await MainActor.run { fixture.viewModel.draftRestorationEvent?.message }
                XCTFail("Route qualification was never reached: \(refusalNotice ?? "no refusal notice")")
                throw error
            }
            // Rebind the process run while qualification is suspended. No catalog event is needed.
            fixture.session.installRunID(UUID())
            await authorityGate.open()

            try await AsyncTestWait.waitUntil("manual readiness supersession rollback") {
                await MainActor.run {
                    fixture.viewModel.draftRestorationEvent?.text == rawDraft
                }
            }
            XCTAssertEqual(fixture.session.items.filter { $0.kind == .user }.map(\.id), [existing.id])
            XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), rawDraft)
            XCTAssertEqual(fixture.session.pendingFileAttachments, [image])
            XCTAssertEqual(fixture.session.pendingTaggedFileAttachments, [taggedFile])
            XCTAssertEqual(fixture.session.selectedWorkflow, workflow)
            let (vmSelectedWorkflow, restorationMessage) = await MainActor.run {
                (fixture.viewModel.selectedWorkflow, fixture.viewModel.draftRestorationEvent?.message)
            }
            XCTAssertEqual(vmSelectedWorkflow, workflow)
            XCTAssertTrue(
                restorationMessage?.contains("route qualification was superseded") == true,
                "unexpected restoration message: \(restorationMessage ?? "nil")"
            )
            XCTAssertTrue(fixture.startedTurns.isEmpty)
            XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
            XCTAssertNil(fixture.session.codexPendingAuthRetryTurn)
            await manager.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testCodexManualDispatchRestoresExactDraftWhenCatalogRouteChangesAfterReadiness() async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            await MainActor.run { fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID) }
            addTeardownBlock { @MainActor in fixture.viewModel.test_setCurrentTabIDOverride(nil) }
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)

            let runID = try XCTUnwrap(fixture.session.runID)
            fixture.session.beginRunAttempt(source: "test.catalog-route-fence.manual")
            _ = try await fixture.controller.startOrResume(
                existing: nil,
                baseInstructions: "test",
                model: nil,
                reasoningEffort: nil,
                serviceTier: nil
            )
            fixture.session.runState = .running
            fixture.session.codexController = fixture.controller
            fixture.session.codexControllerPermissionProfile = fixture.session.permissionProfile
            fixture.session.codexControllerTaskLabelKind = fixture.session.mcpControlContext?.taskLabelKind
            fixture.session.codexControllerWorkspacePaths = .uniform(FileManager.default.temporaryDirectory.path)
            fixture.session.codexControllerFeatureState = .init(
                computerUseEnabled: false,
                goalSupportEnabled: CodexGoalSupport.isEnabled,
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
                memoriesEnabled: CodexMemories.isEnabled
            )
            fixture.session.codexConversationID = "monitor-thread"
            fixture.session.codexAuthoritativeActiveTurn = try .init(
                threadID: "monitor-thread",
                turnID: "active-turn",
                turnKind: .user,
                controllerInstanceID: ObjectIdentifier(fixture.controller),
                controllerGeneration: fixture.session.codexControllerGeneration,
                runID: runID,
                runAttemptID: XCTUnwrap(fixture.session.activeRunAttemptID)
            )
            fixture.session.codexRoutingObservedTurnID = "active-turn"

            let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(
                fixture.viewModel,
                tabID: fixture.tabID
            )
            let expectedRouteToken = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint]?.routeToken
            )
            var routeIsCurrent = true
            fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, requestedTabID in
                routeIsCurrent && candidate == expectedRouteToken && requestedTabID == fixture.tabID
            }
            let afterReadinessGate = CatalogAuthorityGate()
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAfterProviderInputRouteReadiness = {
                _ = await afterReadinessGate.requirement()
            }
            addTeardownBlock { @AgentSessionActor in
                await afterReadinessGate.open()
                fixture.viewModel.test_linkExecution.test_agentSessionLinkAfterProviderInputRouteReadiness = nil
            }

            let existing = AgentChatItem.user("confirmed", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(existing)
            let rawDraft = "  restore exact route-fenced input  "
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: rawDraft, acknowledgingThrough: 0)
            let submission = await fixture.viewModel.submitUserTurn(
                text: rawDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                tabID: fixture.tabID,
                rawDraftText: rawDraft
            )
            XCTAssertEqual(submission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            await afterReadinessGate.waitUntilEntered()
            routeIsCurrent = false
            await afterReadinessGate.open()

            try await AsyncTestWait.waitUntil("manual route-fence rollback") {
                await MainActor.run {
                    fixture.viewModel.draftRestorationEvent?.text == rawDraft
                }
            }
            XCTAssertEqual(fixture.session.items.filter { $0.kind == .user }.map(\.id), [existing.id])
            XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), rawDraft)
            let restorationMessage = await MainActor.run { fixture.viewModel.draftRestorationEvent?.message }
            XCTAssertTrue(
                restorationMessage?.contains("MCP route changed") == true,
                "unexpected restoration message: \(restorationMessage ?? "nil")"
            )
            XCTAssertTrue(fixture.startedTurns.isEmpty)
            XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
            XCTAssertNil(fixture.session.codexPendingAuthRetryTurn)
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testManagedCodexFinalProofPreservesCurrentWriterDispatch() async throws {
        try await assertManagedCodexFinalWriterFence(reacquire: false)
    }

    func testManagedCodexFinalProofRejectsSameObjectReacquiredWriterWithoutSuccessorCleanup() async throws {
        try await assertManagedCodexFinalWriterFence(reacquire: true)
    }

    func testManagedCodexAttemptedRejectionCannotReplayIntoReacquiredWriter() async throws {
        try await assertManagedCodexFinalWriterFence(reacquire: true, rejectAfterAttempt: true)
    }

    func testManagedCodexMismatchAfterStopWithdrawsRefusedInput() async throws {
        try await assertManagedCodexFinalWriterFence(reacquire: false, rejectAfterAttempt: true)
    }

    private func assertManagedCodexFinalWriterFence(reacquire: Bool, rejectAfterAttempt: Bool = false) async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let session = fixture.session
        let links = vm.test_linkExecution
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let runID = try XCTUnwrap(session.runID)
        let ownership = session.beginRunAttempt(source: "test.managedCodex.finalWriterFence")
        _ = try await fixture.controller.startOrResume(
            existing: nil, baseInstructions: "test", model: nil, reasoningEffort: nil, serviceTier: nil
        )
        session.runState = .running
        session.codexController = fixture.controller
        session.codexControllerPermissionProfile = session.permissionProfile
        session.codexControllerTaskLabelKind = session.mcpControlContext?.taskLabelKind
        session.codexControllerWorkspacePaths = .uniform(FileManager.default.temporaryDirectory.path)
        session.codexControllerFeatureState = .init(
            computerUseEnabled: false, goalSupportEnabled: CodexGoalSupport.isEnabled,
            reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled, memoriesEnabled: CodexMemories.isEnabled
        )
        session.codexConversationID = "monitor-thread"
        session.codexAuthoritativeActiveTurn = try .init(
            threadID: "monitor-thread", turnID: "active-turn", turnKind: .user,
            controllerInstanceID: ObjectIdentifier(fixture.controller), controllerGeneration: session.codexControllerGeneration,
            runID: runID, runAttemptID: XCTUnwrap(session.activeRunAttemptID)
        )
        session.codexRoutingObservedTurnID = "active-turn"
        let rawCandidate = await MainActor.run {
            vm.agentSessionLinkCandidate(
                tabID: session.tabID, sessionID: fixture.sessionID, tabName: "Managed Codex", isWindowClosing: false
            )
        }
        let candidate = try XCTUnwrap(rawCandidate)
        let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let original = try XCTUnwrap(vm.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
        let receipt = try XCTUnwrap(AgentSessionRuntimeStore.WriterReceipt(original))
        let stopFence = AgentRunStartStopFence(session: session)
        let originalBinding = session.persistentSessionBindingIdentity
        let originalIdentity = session.codexAuthoritativeActiveTurn
        let gate = TestReleaseFence(name: "managed Codex final provider input proof")
        var proofCalls = 0
        var physicalAttempts = 0
        if rejectAfterAttempt {
            fixture.controller.steerHandler = { _, _ in
                try await { @AgentSessionActor () async throws -> CodexTurnSteerReceipt in
                    physicalAttempts += 1
                    await gate.enterAndWait()
                    if !reacquire {
                        session.stopState.invalidateScheduledStarts()
                        throw CodexTurnSteerError.expectedTurnMismatch(
                            expectedTurnID: "active-turn", actualTurnID: "turn-2",
                            failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
                        )
                    }
                    throw CodexTurnSteerError.noActiveTurn(.init(
                        method: "turn/steer", code: nil, message: "definitive rejection after writer loss", data: nil
                    ))
                }()
            }
        }
        links.test_agentSessionLinkLocalInputDecoration = { rendered in
            .init(fragment: rendered.fragment + "\n<user_input>proof fixture</user_input>", markupDeltaBytes: 45, requirements: [])
        }
        links.test_agentSessionLinkLocalInputReadProof = { _ in
            proofCalls += 1
            if !rejectAfterAttempt { await gate.enterAndWait() }
            return true
        }
        let request = AgentSessionLinkSendRequest(
            linkID: UUID(), linkGeneration: 1,
            observerEndpoint: .init(
                windowID: 402,
                workspaceID: UUID(),
                tabID: UUID(),
                sessionID: UUID(),
                persistentBindingGeneration: UUID(),
                bindingTransitionGeneration: 1
            ),
            observerDisplayName: "Manager", message: "Managed late writer fence", workflow: nil
        )
        let environment = await vm.managedInputEnvironment()
        let send = Task {
            await links.agentSessionLinkPerformSteer(
                to: candidate, request: request,
                liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                commitAuthorization: { .committed }
            )
        }
        defer {
            gate.release()
            send.cancel()
            links.test_agentSessionLinkLocalInputReadProof = nil
            links.test_agentSessionLinkLocalInputDecoration = nil
            fixture.controller.steerHandler = nil
        }
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered, "Managed active Codex must reach the actual final provider-input proof")
        guard entered else { return }
        XCTAssertEqual(proofCalls, 1)
        XCTAssertEqual(physicalAttempts, rejectAfterAttempt ? 1 : 0)
        XCTAssertTrue(environment.resourcesAreCurrent())
        XCTAssertEqual(receipt.disposition(for: session), .current)
        XCTAssertTrue(fixture.startedTurns.isEmpty)
        XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), [request.message])
        if reacquire {
            let scope = original.writer.scope
            var members = scope.sessions
            members.removeValue(forKey: session.tabID)
            scope.replaceSessions(members)
            members[session.tabID] = session
            scope.replaceSessions(members)
        }
        let successor = try XCTUnwrap(vm.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
        XCTAssertTrue(successor.isCurrent)
        XCTAssertEqual(receipt.disposition(for: session), reacquire ? .claimLost : .current)
        XCTAssertEqual(original.isCurrent, !reacquire)
        XCTAssertTrue(environment.resourcesAreCurrent(), "Resource currency deliberately survives writer reacquisition")
        XCTAssertTrue(stopFence.permitsStart(of: session), "Stop is unchanged; it cannot substitute for writer currency")
        XCTAssertEqual(session.persistentSessionBindingIdentity, originalBinding)
        XCTAssertEqual(session.activeRunOwnership, ownership)
        XCTAssertEqual(session.codexAuthoritativeActiveTurn, originalIdentity)
        XCTAssertTrue(session.codexController === fixture.controller)
        XCTAssertEqual(links.agentSessionLinkObserverEndpoint(tabID: session.tabID), endpoint)
        let items = session.items
        let saveGeneration = session.saveRequestGeneration
        let retryTurn = session.codexPendingAuthRetryTurn
        let pendingKind = session.codexPendingTurnKind
        gate.release()
        let outcome = await send.value
        await original.writer.scope.messageDelivery.drain(for: ObjectIdentifier(session))
        if reacquire {
            XCTAssertEqual(outcome, .blocked(.steerUnconfirmed))
            XCTAssertTrue(fixture.startedTurns.isEmpty, "A stale producer must not start/fallback into its successor")
            XCTAssertTrue(fixture.controller.steeredTurns.isEmpty, "No accepted steer may cross writer incarnations")
            XCTAssertEqual(physicalAttempts, rejectAfterAttempt ? 1 : 0, "No physical replay after writer loss")
            XCTAssertEqual(session.items, items, "Originating cleanup must not withdraw a successor's transcript row")
            XCTAssertEqual(session.saveRequestGeneration, saveGeneration)
            XCTAssertEqual(session.codexPendingAuthRetryTurn, retryTurn, "No auth replay/cleanup may mutate the successor")
            XCTAssertEqual(session.codexPendingTurnKind, pendingKind)
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
            XCTAssertNil(session.codexFallbackDispatchInFlight)
        } else if rejectAfterAttempt {
            XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
            XCTAssertFalse(stopFence.permitsStart(of: session))
            XCTAssertEqual(physicalAttempts, 1)
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
            XCTAssertTrue(session.items.filter { $0.kind == .user }.isEmpty)
            XCTAssertTrue(session.pendingTurnRuntimeAnchors.isEmpty)
            XCTAssertNil(session.codexPendingAuthRetryTurn)
        } else {
            guard case let .delivered(delivery) = outcome else { return XCTFail("Current writer failed: \(outcome)") }
            XCTAssertEqual(delivery.deliveryState, .steered)
            XCTAssertEqual(fixture.controller.steeredTurns.count, 1)
            XCTAssertTrue(fixture.controller.steeredTurns[0].contains(request.message))
            XCTAssertTrue(fixture.controller.steeredTurns[0].contains(AgentSessionLinkMessageEnvelope.managementDelegation))
            XCTAssertTrue(fixture.startedTurns.isEmpty)
        }
        XCTAssertTrue(successor.isCurrent)
        XCTAssertEqual(session.activeRunOwnership, ownership)
        XCTAssertEqual(session.codexAuthoritativeActiveTurn, originalIdentity)
        XCTAssertTrue(session.codexController === fixture.controller)
    }

    func testFreshStartRouteLossTerminalizesEmptyRun() async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            let authorityGate = CatalogAuthorityGate()
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in
                await authorityGate.requirement()
            }
            fixture.inventory.publish(revision: 1, targetCount: 1)

            let send = Task {
                await fixture.viewModel.startAgentRun(
                    tabID: fixture.tabID,
                    initialMessage: "fresh rejected turn"
                )
            }
            await authorityGate.waitUntilEntered()
            let ownership = try XCTUnwrap(fixture.session.activeRunOwnership)
            fixture.session.codexController = nil
            await authorityGate.open()

            guard case let .preDispatchRejected(message)? = await send.value else {
                return XCTFail("Expected a definite fresh-start pre-dispatch rejection")
            }
            XCTAssertTrue(message.contains("Your message was restored"))
            XCTAssertTrue(fixture.startedTurns.isEmpty)
            XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
            XCTAssertNil(fixture.session.codexPendingAuthRetryTurn)
            XCTAssertEqual(fixture.session.runState, .failed)
            XCTAssertNil(fixture.session.activeRunOwnership)
            XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.ownership, ownership)
            XCTAssertEqual(fixture.session.lastTerminalCommitRevision?.terminalState, .failed)
            let activeTabs = await MainActor.run { fixture.viewModel.tabsWithActiveAgentRun }
            XCTAssertFalse(activeTabs.contains(fixture.tabID))
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    // MARK: Start

    func testCodexDedicatedContinuationNoteUsesDirectTurnAndExactProviderBytes() async throws {
        let fixture = try await makeFixture()
        fixture.session.beginRunAttempt(source: "test.codex.prime")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "prime", attachments: []
        )
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.selfNote")
        let binding = try XCTUnwrap(fixture.session.persistentSessionBindingIdentity)
        let owner = try AgentSelfCompactOwner(
            windowID: 1, workspaceID: UUID(), tabID: fixture.tabID,
            sessionID: binding.sessionID, persistentBindingGeneration: binding.generation,
            bindingTransitionGeneration: fixture.session.bindingTransitionGeneration,
            runID: XCTUnwrap(fixture.session.runID),
            runAttemptID: XCTUnwrap(fixture.session.activeRunAttemptID)
        )
        let note = "resume βeta\nwithout edits"
        var state = AgentSelfCompactState()
        _ = state.reserve(note: note, idempotencyKey: "codex-native-note", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner)
        state.active?.phase = .dispatchingNote
        state.active?.compactProviderConversation = fixture.session.codexConversationID
        let dispatchID = try AgentSelfCompactionDispatchID(
            requestID: XCTUnwrap(state.active?.id), stage: .note
        )
        fixture.session.selfCompactState = state
        let declaration = try XCTUnwrap(
            DomainAgentSessionWaitingOn(summary: "CI artifact", declaredAt: Date(timeIntervalSince1970: 50))
        )
        let handoff = AgentModeViewModel.PendingHandoffState(
            payload: "keep staged handoff",
            createdAt: Date(timeIntervalSince1970: 7),
            sourceItemID: UUID()
        )
        let workflow = AgentWorkflowDefinition(
            customID: UUID(), displayName: "Keep workflow", template: "keep"
        )
        let attachment = AgentFileAttachment(
            source: .localFile(path: "/tmp/self-compact-keep.png"),
            title: "self-compact-keep.png"
        )
        fixture.session.oversight.waitingOn = declaration
        fixture.session.pendingHandoff = handoff
        fixture.session.lastUserMessageAt = Date(timeIntervalSince1970: 9)
        fixture.session.draftText = "unsent draft"
        fixture.session.selectedWorkflow = workflow
        fixture.session.pendingFileAttachments = [attachment]
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)

        let outcome = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: AgentSelfCompactNoteEnvelope.frame(note),
            attachments: [],
            selfCompactDispatchID: dispatchID
        )
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(fixture.startedTurns.last, AgentSelfCompactNoteEnvelope.frame(note))
        XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
        XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .noteAccepted)
        XCTAssertEqual(fixture.session.oversight.waitingOn, declaration)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertEqual(fixture.session.lastUserMessageAt, Date(timeIntervalSince1970: 9))
        XCTAssertEqual(fixture.session.draftText, "unsent draft")
        XCTAssertEqual(fixture.session.selectedWorkflow, workflow)
        XCTAssertEqual(fixture.session.pendingFileAttachments, [attachment])
        XCTAssertFalse(fixture.startedTurns.contains { $0.contains("keep staged handoff") })
    }

    func testLocalInputCodexLateReadRefusalKeepsBaselineAndStopOrCancellationPreventsHandoff() async throws {
        for mode in ["revoked", "stop", "cancel", "computerUse"] {
            let fixture = try await makeFixture()
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            fixture.session.beginRunAttempt(source: "test.codex.localInput.\(mode)")
            let gate = TestReleaseFence(name: "Codex final optional Read \(mode)")
            var baseline: String?
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputDecoration = { rendered in
                baseline = rendered.fragment
                return .init(fragment: rendered.fragment + "\n<user_input>must not escape</user_input>", markupDeltaBytes: 49, requirements: [])
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { _ in
                await gate.enterAndWait()
                return false
            }
            let send = Task {
                await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "existing task", attachments: [])
            }
            defer { gate.release()
                send.cancel()
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            XCTAssertTrue(fixture.startedTurns.isEmpty, "Read proof precedes physical input")
            if mode == "stop" {
                fixture.session.stopState.invalidateScheduledStarts()
            }
            if mode == "cancel" {
                send.cancel()
            }
            let featureState = fixture.session.codexControllerFeatureState
            if mode == "computerUse" {
                fixture.session.codexControllerFeatureState?.computerUseEnabled = true
                XCTAssertEqual(fixture.session.codexControllerFeatureState?.computerUseEnabled, true)
            }
            gate.release()
            _ = await send.value
            fixture.session.codexControllerFeatureState = featureState
            if mode == "revoked" {
                let text = try XCTUnwrap(fixture.startedTurns.first)
                XCTAssertEqual(fixture.startedTurns.count, 1)
                XCTAssertEqual(text, try AgentSessionLinkPromptComposer.decorated("existing task", fragment: XCTUnwrap(baseline)))
                XCTAssertFalse(text.contains("must not escape"))
            } else {
                XCTAssertTrue(fixture.startedTurns.isEmpty, "existing final Stop/task/Computer Use fence wins during proof")
            }
        }
    }

    func testLocalInputCodexReadCancellationKeepsParkedNoteAndDisclosureForLaterStartAndSteer() async throws {
        for steer in [false, true] {
            let fixture = try await makeFixture()
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            fixture.session.beginRunAttempt(source: "test.localInput.parked.prime")
            _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "prime", attachments: [])
            if steer {
                fixture.controller.markActiveTurn(id: "turn-1")
                await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller)
            } else {
                fixture.session.runState = .idle
                fixture.session.beginRunAttempt(source: "test.localInput.parked.start")
            }
            let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
            addTeardownBlock { await input.cleanup() }
            await input.correction("PARKED-READ-CORRECTION")
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(fixture.viewModel, tabID: fixture.tabID)
            let owner = try AgentSelfCompactOwner(
                windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
                sessionID: endpoint.sessionID, persistentBindingGeneration: XCTUnwrap(endpoint.persistentBindingGeneration),
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
                runID: XCTUnwrap(fixture.session.runID), runAttemptID: UUID()
            )
            var state = AgentSelfCompactState()
            _ = state.reserve(note: "preserve parked continuation", idempotencyKey: "parked-read-cancellation", maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes, owner: owner)
            state.active?.compactTurnSucceeded = true
            state.active?.phase = .parked
            fixture.session.selfCompactState = state
            let parked = try XCTUnwrap(state.parkedNote)
            let startsBefore = fixture.startedTurns.count
            let steersBefore = fixture.controller.steeredTurns.count
            let priorAuthRetryTurn = fixture.session.codexPendingAuthRetryTurn
            let priorOwnership = fixture.session.activeRunOwnership
            let gate = TestReleaseFence(name: "parked Codex optional Read cancellation")
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
                await gate.enterAndWait()
                return await input.bridge.proveLocalInputRead(decoration, observer: input.observer)
            }
            let send = Task {
                await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "ordinary task", attachments: [])
            }
            defer { gate.release()
                send.cancel()
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            send.cancel()
            gate.release()
            _ = await send.value
            XCTAssertEqual(fixture.startedTurns.count, startsBefore)
            XCTAssertEqual(fixture.controller.steeredTurns.count, steersBefore)
            XCTAssertEqual(fixture.session.selfCompactState.parkedNote?.dispatchID, parked.dispatchID)
            if steer {
                XCTAssertEqual(fixture.session.activeRunOwnership, priorOwnership)
                XCTAssertEqual(fixture.session.codexPendingAuthRetryTurn, priorAuthRetryTurn)
            }
            XCTAssertEqual(fixture.session.selfCompactState.active?.noteDispatchStarted, false)
            XCTAssertNil(fixture.session.selfCompactState.latest)
            let inventory = try XCTUnwrap(input.host.publishedPromptInventories[input.observer.sessionID])
            let snapshot = try XCTUnwrap(input.host.publishedPassiveNoticesByEndpoint[input.observer])
            let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
            XCTAssertNotNil(input.bridge.localInputDecoration(observer: input.observer, inventory: inventory, baseline: baseline))
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = nil
            if !steer {
                fixture.session.runState = .idle
                fixture.session.beginRunAttempt(source: "test.localInput.parked.retryStart")
            }
            let retried = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "later valid task", attachments: [])
            XCTAssertEqual(retried, .sent)
            let text = try XCTUnwrap(steer ? fixture.controller.steeredTurns.last : fixture.startedTurns.last)
            XCTAssertTrue(text.hasPrefix(parked.frame + "\n\n"))
            XCTAssertEqual(text.components(separatedBy: parked.frame).count - 1, 1)
            XCTAssertTrue(text.contains("PARKED-READ-CORRECTION"))
            XCTAssertEqual(fixture.session.selfCompactState.latest?.outcome, .noteAccepted)
            XCTAssertEqual(fixture.session.selfCompactState.latest?.noteDelivery, .prepended)
            XCTAssertNil(fixture.session.selfCompactState.parkedNote)
            try input.assertConsumed()
        }
    }

    func testLocalInputRealAuthorityCodexStartAndSteerPhysicalTransports() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
        addTeardownBlock { await input.cleanup() }
        await input.correction("CODEX-START-CORRECTION")
        fixture.session.beginRunAttempt(source: "test.localInput.codex.start")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "existing task", attachments: [])
        XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains("CODEX-START-CORRECTION"))
        try input.assertConsumed()
        fixture.controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller)
        await input.correction("CODEX-STEER-CORRECTION")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "existing steering", attachments: [])
        let steered = try XCTUnwrap(fixture.controller.steeredTurns.last)
        XCTAssertTrue(steered.contains("<user_input at="))
        XCTAssertTrue(steered.contains("CODEX-STEER-CORRECTION"))
        XCTAssertFalse(steered.contains("CODEX-START-CORRECTION"))
        try input.assertConsumed()
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testProviderSwitchNativeReadProofRechecksFrozenCompositionBeforeTransport() async throws {
        for drift in ["none", "links", "model"] {
            let fixture = try await makeFixture()
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            let session = fixture.session
            let vm = fixture.viewModel
            let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: vm, session: session)
            addTeardownBlock { await input.cleanup() }
            await input.correction("SWITCH-READ-PROOF-CORRECTION")
            let request = AgentChatItem.user("retained source history", sequenceIndex: 0)
            let turn = AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
            let payload = try SavedProviderHandover.history(of: AgentTranscript(turns: [turn]))
            session.pendingHandoff = .init(payload: payload, createdAt: Date(), providerSwitchDelivery: .ready)
            await installSessionSaver(on: vm) { _, _, _ in
                FileManager.default.temporaryDirectory.appendingPathComponent("switch-read-proof-\(UUID()).json")
            }
            guard case let .success(.some(preparation)) = await vm.test_linkExecution.providerSwitchSendAdmission(session: session, input: "ordinary switched input") else {
                return XCTFail("Fitting carrier must admit before native acquisition")
            }
            let messages = await vm.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
            let text = try XCTUnwrap(messages?.initial)
            session.beginRunAttempt(source: "test.switch.nativeReadFence")
            let gate = TestReleaseFence(name: "switched Codex optional Read proof")
            vm.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
                let valid = await input.bridge.proveLocalInputRead(decoration, observer: input.observer)
                XCTAssertTrue(valid, "The existing real Read authority must pass, not cause the refusal")
                await gate.enterAndWait()
                return valid
            }
            let send = Task {
                await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: text, attachments: [])
            }
            defer { gate.release()
                send.cancel()
                vm.test_linkExecution.test_agentSessionLinkLocalInputReadProof = nil
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            let proof = try XCTUnwrap(session.pendingHandoff.providerSwitchDispatch)
            XCTAssertNotNil(proof.dispatchID, "The actual native coordinator must have acquired before Read proof waits")
            XCTAssertNotNil(proof.runOwnership)
            XCTAssertTrue(fixture.startedTurns.isEmpty)
            let route = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[input.observer]?.routeToken)
            if drift == "links" {
                let inventory = try XCTUnwrap(input.host.publishedPromptInventories[input.observer.sessionID])
                vm.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
                    observerSessionID: inventory.observerSessionID, linkSetRevision: inventory.linkSetRevision + 1,
                    items: inventory.items + [.init(targetSessionID: UUID(), displayName: "Additional same-route lane", capabilityNames: ["poll", "read", "send_when_idle", "wait"])]
                ), to: input.observer)
            } else if drift == "model" {
                session.selectedModelRaw = "another-model"
            }
            XCTAssertEqual(vm.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[input.observer]?.routeToken, route, "Supplement drift must not invalidate the route instead")
            XCTAssertEqual(session.pendingHandoff.providerSwitchDispatch, proof, "Admitted evidence must never refresh")
            let bindingUpdatesBeforeAcceptance = await MainActor.run { vm.test_updateBindingsCallCount }
            gate.release()
            let outcome = await send.value
            if drift == "model" {
                XCTAssertFalse(outcome.didSend)
                XCTAssertTrue(fixture.startedTurns.isEmpty, "No controller transport may follow postacquisition composition drift")
                XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
                XCTAssertEqual(session.pendingHandoff.payload, payload)
            } else {
                XCTAssertEqual(outcome, .sent, "Links that change during the send must not stop it")
                let bindingUpdatesAfterAcceptance = await MainActor.run { vm.test_updateBindingsCallCount }
                XCTAssertGreaterThan(bindingUpdatesAfterAcceptance, bindingUpdatesBeforeAcceptance, "Physical acceptance must publish the cleared handover projection")
                XCTAssertEqual(fixture.startedTurns.count, 1)
                XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.first).contains("ordinary switched input"))
                XCTAssertEqual(session.pendingHandoff, .init())
                if drift == "none" {
                    XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.first).contains("SWITCH-READ-PROOF-CORRECTION"))
                    try input.assertConsumed()
                }
            }
            vm.test_linkExecution.test_agentSessionLinkLocalInputReadProof = nil
        }
    }

    func testExpectedTurnRetryRechecksOverseerMessageBeforeSecondSteer() async throws {
        for scenario in ["accepted", "withdrawn", "differentReceipt", "lostReconciliation", "returnedOriginal", "laterSubmission"] {
            let withdraw = scenario == "withdrawn"
            let fixture = try await makeFixture()
            fixture.controller.canReconcile = scenario != "lostReconciliation"
            let session = fixture.session
            let runtime = fixture.viewModel.test_linkExecution
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            let owner = session.beginRunAttempt(source: "test.message.mismatch")
            let prime = await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: owner, text: "prime", attachments: [])
            XCTAssertEqual(prime, .sent)
            fixture.controller.markActiveTurn(id: "turn-1")
            await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: session, sourceController: fixture.controller)

            let observer = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID))
            let source = AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID())
            let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
            let fence = DomainAgentSessionLinkRevocationFence()
            let grant = DomainAgentSessionLinkGrant(id: ref.linkID, generation: ref.generation, observer: observer, target: source, createdAt: .distantPast, capabilities: [.poll])
            runtime.test_agentSessionLinkOverseerMessageProof = { _ in
                .init(grant: grant, fence: fence, consent: nil, now: { .distantPast })
            }
            runtime.agentSessionLinkPublishPromptInventory(.init(
                observerSessionID: observer.sessionID, linkSetRevision: 2,
                items: [.init(targetSessionID: source.sessionID, displayName: "Worker", capabilityNames: ["poll"], reference: ref)]
            ), to: observer)
            var queue = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer)
            queue.enable(samples: [.init(reference: ref, targetEndpoint: source, targetSessionID: source.sessionID, displayName: "Worker", status: .idle)], linkSetRevision: 2)
            XCTAssertEqual(queue.enqueueOverseerMessage(reference: ref, sourceEndpoint: source, linkSetRevision: 2, body: "private update"), .accepted)
            let occurrence = try XCTUnwrap(queue.snapshot.overseerMessages.first?.occurrence)
            runtime.agentSessionLinkPublishPassiveStatusNotices(queue.snapshot, to: observer)

            var writes: [String] = []
            fixture.controller.steerHandler = { @MainActor text, expected in
                try await AgentSessionActor.run {
                    writes.append(text)
                    if writes.count == 1 {
                        if withdraw { fence.revoke() } // Keep the route and published inventory unchanged.
                        throw CodexTurnSteerError.expectedTurnMismatch(
                            expectedTurnID: expected, actualTurnID: "turn-2",
                            failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
                        )
                    }
                    XCTAssertEqual(expected, "turn-2")
                    if scenario == "returnedOriginal" { return CodexTurnSteerReceipt(acceptedTurnID: "turn-1") }
                    return CodexTurnSteerReceipt(acceptedTurnID: scenario == "differentReceipt" ? "turn-3" : expected)
                }
            }
            let successor = AgentTabSession.CodexPendingAuthRetryTurn(
                text: "next input", attachments: [], model: nil, reasoningEffort: nil, serviceTier: nil,
                attachmentReservationID: nil, expectedTurnID: "turn-2", auditTurnID: nil,
                monitoringDispatchID: .codexNativeSend(UUID())
            )
            if scenario == "laterSubmission" {
                fixture.controller.onPrepareReconciliation = { session.codexPendingAuthRetryTurn = successor }
            }
            defer {
                fixture.controller.steerHandler = nil
                fixture.controller.onPrepareReconciliation = nil
            }
            let outcome = await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: owner, text: "local steer", attachments: [])
            XCTAssertEqual(outcome, .sent)
            XCTAssertEqual(writes.count, 2)
            XCTAssertEqual(writes.first?.contains("private update"), true)
            let accepted = try XCTUnwrap(writes.last)
            XCTAssertEqual(accepted.components(separatedBy: "local steer").count, 2)
            XCTAssertEqual(accepted.contains("private update"), !withdraw)
            if scenario == "laterSubmission" {
                XCTAssertEqual(session.codexPendingAuthRetryTurn, successor)
                XCTAssertEqual(fixture.controller.preparedTurnIDs, ["turn-2"])
            } else {
                let receipt = session.codexPendingAuthRetryTurn?.monitoringClaim?.passive?.receipt
                XCTAssertEqual(receipt?.deliveredOverseerMessageOccurrences ?? [], withdraw ? [] : [occurrence])
            }
            XCTAssertNil(session.oversight.overseerMessageOwners[occurrence])
            if scenario == "returnedOriginal" {
                XCTAssertNil(session.codexPendingSteerLifecycleReconciliation)
                XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnID, "turn-1")
            }
            if withdraw {
                runtime.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }
                let nextID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
                let next = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(for: session, dispatchID: nextID))
                let nextProof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: next)
                XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: nextID))
                let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: nextID, claim: next, proof: nextProof)
                XCTAssertEqual(released.claim?.overseerMessage?.occurrence, occurrence)
                runtime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: nextID)
            }
        }
    }

    func testLocalInputCodexExpectedTurnRetryUsesBaselineWithoutHarvestingNewCorrection() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.mismatch.prime")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "prime", attachments: [])
        fixture.controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
        addTeardownBlock { await input.cleanup() }
        await input.correction("FIRST-HANDOFF-CORRECTION")
        var proofCalls = 0
        var baselineFragment: String?
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
            proofCalls += 1
            return await input.bridge.proveLocalInputRead(decoration, observer: input.observer)
        }
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputDecoration = { rendered in
            baselineFragment = rendered.fragment
            let inventory = input.host.publishedPromptInventories[input.observer.sessionID]!
            return input.bridge.localInputDecoration(observer: input.observer, inventory: inventory, baseline: rendered)
        }
        var attempts: [String] = []
        fixture.controller.steerHandler = { @MainActor text, expectedTurnID in
            try await { @AgentSessionActor () async throws -> CodexTurnSteerReceipt in
                attempts.append(text)
                if attempts.count == 1 {
                    await input.correction("NEW-DURING-RETRY-CORRECTION")
                    throw CodexTurnSteerError.expectedTurnMismatch(
                        expectedTurnID: expectedTurnID, actualTurnID: "turn-2",
                        failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
                    )
                }
                return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
            }()
        }
        let outcome = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "existing steering", attachments: [])
        XCTAssertEqual(outcome, .sent)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(try XCTUnwrap(attempts.first).contains("FIRST-HANDOFF-CORRECTION"))
        let retry = try XCTUnwrap(attempts.last)
        XCTAssertEqual(Array(retry.utf8), try Array(AgentSessionLinkPromptComposer.decorated("existing steering", fragment: XCTUnwrap(baselineFragment)).utf8))
        XCTAssertFalse(retry.contains("<user_input"))
        XCTAssertFalse(retry.contains("NEW-DURING-RETRY-CORRECTION"))
        XCTAssertEqual(proofCalls, 1)
        fixture.controller.steerHandler = nil
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputDecoration = nil
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.mismatch.fresh")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "independently permitted fresh turn", attachments: [])
        let fresh = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertTrue(fresh.contains("NEW-DURING-RETRY-CORRECTION"))
        XCTAssertFalse(fresh.contains("FIRST-HANDOFF-CORRECTION"))
        XCTAssertEqual(proofCalls, 2)
        try input.assertConsumed()
    }

    func testMismatchRetryStopsAtInvalidatedFence() async throws {
        try await assertMismatchRetry(.stop)
    }

    func testMismatchRetryDoesNotQueueAcceptedWrite() async throws {
        try await assertMismatchRetry(.acceptedOtherTurn)
    }

    func testMismatchRetryReconcilesReceiptAfterTargetStarted() async throws {
        try await assertMismatchRetry(.earlyTarget)
    }

    func testMismatchRetryAcceptedOnOriginalTurnClearsProvisionalTarget() async throws {
        try await assertMismatchRetry(.acceptedOriginalTurn)
    }

    func testMismatchRetryKeepsReceiptWhenReconciliationFails() async throws {
        try await assertMismatchRetry(.unreconciled)
    }

    func testMismatchRetryDoesNotQueueUncertainWrite() async throws {
        try await assertMismatchRetry(.uncertain)
    }

    func testUnconfirmedLiveSteerRetryKeepsFilesOutOfTheNextDraft() async throws {
        try await assertMismatchRetry(.uncertain, liveAttachments: true)
    }

    func testEarlyTurnFailureCannotRequeueFilesDuringUnconfirmedSteerRetry() async throws {
        try await assertMismatchRetry(.uncertain, liveAttachments: true, earlyFailure: true)
    }

    func testMismatchRetryWithCurrentOwner() async throws {
        try await assertMismatchRetry(.unchanged)
    }

    func testMismatchRetryQueuesDefinitiveRejectionOnce() async throws {
        try await assertMismatchRetry(.rejected)
    }

    func testMismatchRetryAcknowledgesAcceptanceAfterWriterReacquisition() async throws {
        try await assertMismatchRetry(.reacquiredDuringWrite)
    }

    func testMismatchRetryAcknowledgesAcceptanceAfterWriterReacquisitionDuringPreparation() async throws {
        try await assertMismatchRetry(.reacquiredDuringPreparation)
    }

    private enum MismatchScenario {
        case stop, earlyTarget, acceptedOtherTurn, acceptedOriginalTurn, unreconciled, uncertain, unchanged, rejected
        case reacquiredDuringWrite, reacquiredDuringPreparation
    }

    private func assertMismatchRetry(_ scenario: MismatchScenario, liveAttachments: Bool = false, earlyFailure: Bool = false) async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let owner = session.beginRunAttempt(source: "test.codex.mismatch")
        let prime = await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: owner, text: "prime", attachments: [])
        XCTAssertEqual(prime, .sent)
        await fixture.inventory.publishCodex(revision: 2, targetCount: 1)
        fixture.controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: session, sourceController: fixture.controller)
        // Keep a no-active-turn fallback observable until we inspect it.
        fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
        defer {
            fixture.controller.steerHandler = nil
            fixture.controller.onPrepareReconciliation = nil
            session.codexFallbackPumpTask?.cancel()
        }

        fixture.controller.canReconcile = scenario != .unreconciled
        let fence = AgentRunStartStopFence(session: session)
        var fallback: AgentTabSession.CodexFallbackSubmissionContext?
        var successorAuth: AgentTabSession.CodexPendingAuthRetryTurn?
        @AgentSessionActor func reacquireWriter() {
            guard let command = try? fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID),
                  let receipt = AgentSessionRuntimeStore.WriterReceipt(command),
                  var auth = session.codexPendingAuthRetryTurn else { return XCTFail("Missing originating writer or auth payload") }
            let scope = command.writer.scope
            let members = scope.sessions
            scope.replaceSessions(members.filter { $0.key != session.tabID })
            scope.replaceSessions(members)
            XCTAssertEqual(receipt.disposition(for: session), .claimLost)
            XCTAssertTrue((try? fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))?.isCurrent == true)
            XCTAssertEqual(session.activeRunOwnership, owner)
            XCTAssertTrue(session.codexController === fixture.controller)
            auth.text = "successor input"
            auth.monitoringClaim = nil
            auth.monitoringDispatchID = nil
            successorAuth = auth
            session.codexPendingAuthRetryTurn = auth
            _ = session.updateRunningStatus("Successor working", source: .transport)
        }
        if scenario == .reacquiredDuringWrite || scenario == .reacquiredDuringPreparation {
            let attempt = session.codexSteerAckTracker.beginAttempt()
            session.codexSteerAckTracker.authorizeDispatch(attemptID: attempt)
            fallback = .init(
                queueID: UUID(), providerText: "ordinary steer", attachments: [], taggedFileAttachments: [],
                draftText: "", optimisticUserItemID: nil, origin: .mcp(attemptID: attempt), dispatchTicket: nil, stopFence: fence
            )
            if scenario == .reacquiredDuringPreparation {
                fixture.controller.onPrepareReconciliation = { reacquireWriter() }
            }
        }
        var turns: [String] = []
        var payloads: [String] = []
        fixture.controller.steerHandler = { @MainActor text, expected in
            try await { @AgentSessionActor () async throws -> CodexTurnSteerReceipt in
                turns.append(expected)
                payloads.append(text)
                if turns.count == 1 {
                    if scenario == .stop {
                        XCTAssertTrue(fence.permitsStart(of: session))
                        session.stopState.invalidateScheduledStarts()
                        XCTAssertFalse(fence.permitsStart(of: session))
                        XCTAssertEqual(session.activeRunOwnership, owner)
                    }
                    throw CodexTurnSteerError.expectedTurnMismatch(
                        expectedTurnID: expected, actualTurnID: "turn-2",
                        failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
                    )
                }
                switch scenario {
                case .acceptedOriginalTurn:
                    return CodexTurnSteerReceipt(acceptedTurnID: "turn-1")
                case .earlyTarget:
                    await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: expected), session: session, sourceController: fixture.controller)
                    XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnID, expected)
                    XCTAssertNil(session.codexPendingSteerLifecycleReconciliation)
                    return CodexTurnSteerReceipt(acceptedTurnID: "turn-3")
                case .reacquiredDuringWrite:
                    reacquireWriter()
                    return CodexTurnSteerReceipt(acceptedTurnID: "turn-3")
                case .acceptedOtherTurn, .reacquiredDuringPreparation:
                    return CodexTurnSteerReceipt(acceptedTurnID: "turn-3")
                case .uncertain:
                    if earlyFailure {
                        await fixture.coordinator.test_handleCodexNativeEvent(
                            .turnCompleted(turnID: expected, status: .failed), session: session, sourceController: fixture.controller
                        )
                        XCTAssertEqual(session.runState, .failed)
                    }
                    throw CancellationError()
                case .rejected:
                    throw CodexTurnSteerError.noActiveTurn(.init(method: "turn/steer", code: nil, message: "no active turn", data: nil))
                case .unchanged, .unreconciled, .stop:
                    return CodexTurnSteerReceipt(acceptedTurnID: expected)
                }
            }()
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-retry-\(UUID())")
        let file = AgentAttachmentStore.managedStorageRootURL(for: root).appendingPathComponent("steer.png")
        let bytes = Data([1, 2, 3])
        let runtime = fixture.viewModel.test_attachments
        let configuration = runtime.configuration
        if liveAttachments {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file, options: .withoutOverwriting)
            runtime.configuration = .canonical { _ in .init(workspaceDirectory: root, retainedRoot: nil) }
        }
        defer {
            if liveAttachments {
                runtime.configuration = configuration
                try? FileManager.default.removeItem(at: root)
            }
        }
        let submitted = AgentFileAttachment(source: .localFile(path: file.path))
        let newer = AgentFileAttachment(source: .localFile(path: "/nonexistent-newer-draft.png"))
        var reservation: UUID?
        if liveAttachments {
            let command = try XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID))
            reservation = try XCTUnwrap(command.writer.scope.attachments.reserveAttachmentsForTurn([submitted], session: session))
            session.pendingFileAttachments = [newer]
        }
        let outcome = await fixture.coordinator.test_sendCodexNativeMessage(
            session: session, ownership: owner, text: "ordinary steer", attachments: liveAttachments ? [submitted] : [],
            fallbackContext: fallback, stopFence: fence, attachmentReservationID: reservation,
            terminalizeRejectedSend: !liveAttachments
        )
        if liveAttachments {
            XCTAssertEqual(session.attachmentTurnState, .idle)
            XCTAssertEqual(session.pendingFileAttachments, [newer])
            await runtime.waitForRetention(for: session)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        XCTAssertEqual(turns, scenario == .stop ? ["turn-1"] : ["turn-1", "turn-2"])
        let first = try XCTUnwrap(payloads.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(first, userContent: "ordinary steer")
        XCTAssertEqual(payloads.last, first)
        XCTAssertEqual(fixture.startedTurns.count, 1)
        XCTAssertNil(session.codexFallbackDispatchInFlight)
        XCTAssertEqual(session.codexFallbackQueue.count, scenario == .rejected ? 1 : 0)
        switch scenario {
        case .stop:
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertNil(session.codexPendingSteerLifecycleReconciliation)
        case .reacquiredDuringWrite, .reacquiredDuringPreparation:
            XCTAssertEqual(outcome, .sent)
            XCTAssertEqual(fixture.controller.preparedTurnIDs, scenario == .reacquiredDuringWrite ? [] : ["turn-3"])
            XCTAssertEqual(session.codexPendingAuthRetryTurn, try XCTUnwrap(successorAuth))
            XCTAssertEqual(session.runningStatusText, "Successor working")
            XCTAssertEqual(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore.test_lastAcceptedRevision(observerSessionID: fixture.sessionID), 2)
            guard case let .mcp(attemptID)? = fallback?.origin else { return XCTFail("Missing original attempt") }
            let terminal = await session.codexSteerAckTracker.awaitTerminalState(attemptID: attemptID, timeoutSeconds: 1)
            XCTAssertEqual(terminal, .steerAccepted)
        case .acceptedOriginalTurn:
            XCTAssertEqual(outcome, .sent)
            XCTAssertTrue(fixture.controller.preparedTurnIDs.isEmpty)
            XCTAssertNil(session.codexPendingSteerLifecycleReconciliation)
        case .earlyTarget:
            XCTAssertEqual(outcome, .sent)
            XCTAssertEqual(fixture.controller.preparedTurnIDs, ["turn-3"])
            XCTAssertEqual(session.codexPendingSteerLifecycleReconciliation?.priorIdentity.turnID, "turn-2")
            await fixture.coordinator.test_handleCodexNativeEvent(.turnCompleted(turnID: "turn-3", status: .completed), session: session, sourceController: fixture.controller)
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertEqual(session.lastTerminalCommitRevision?.ownership, owner)
        case .acceptedOtherTurn, .unchanged, .unreconciled:
            XCTAssertEqual(outcome, .sent)
            let accepted = scenario == .acceptedOtherTurn ? "turn-3" : "turn-2"
            XCTAssertEqual(fixture.controller.preparedTurnIDs, [accepted])
            XCTAssertEqual(session.codexPendingSteerLifecycleReconciliation?.acceptedDispatchTurnID, accepted)
        case .uncertain:
            if earlyFailure {
                guard case .stale = outcome else { return XCTFail("Expected a settled turn, got \(outcome)") }
            } else {
                guard case .failed = outcome else { return XCTFail("Expected uncertain send failure, got \(outcome)") }
            }
        case .rejected:
            guard case let .queuedFallback(queueID, .noActiveTurn) = outcome else { return XCTFail("Expected final rejection, got \(outcome)") }
            XCTAssertEqual(session.codexFallbackQueue.first?.id, queueID)
        }
    }

    func testLocalInputRealAuthorityCodexFallbackHarvestsOnlyAtPhysicalDrain() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
        addTeardownBlock { await input.cleanup() }
        fixture.session.beginRunAttempt(source: "test.localInput.codex.fallback")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed task", attachments: [])
        await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller)
        fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
        fixture.controller.steerFailure = .noActiveTurn(.init(method: "turn/steer", code: nil, message: "no active turn", data: nil))
        let queued = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "queued existing task", attachments: [])
        guard case .queuedFallback = queued else { return XCTFail("expected fallback queue") }
        await input.correction("CODEX-DRAIN-CORRECTION")
        fixture.controller.steerFailure = nil
        fixture.controller.threadRuntimeStatus = .idle
        try await AsyncTestWait.waitUntil("positive Read fallback transport", timeout: 5) {
            fixture.startedTurns.contains { $0.hasPrefix("queued existing task") }
        }
        let drained = try XCTUnwrap(fixture.startedTurns.last { $0.hasPrefix("queued existing task") })
        XCTAssertTrue(drained.contains("<user_input at="))
        XCTAssertTrue(drained.contains("CODEX-DRAIN-CORRECTION"))
        try input.assertConsumed()
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testInitialStartCarriesExactlyOneSupplementThenGoesQuiet() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 2)
        fixture.session.beginRunAttempt(source: "test.codex.start")

        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "first turn",
            attachments: []
        )

        let first = try XCTUnwrap(fixture.startedTurns.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(first, userContent: "first turn")
        XCTAssertTrue(
            first.contains("mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__agent_session_link"),
            "Codex sessions must see the namespace-qualified tool reference"
        )

        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.start.second")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "second turn",
            attachments: []
        )

        let second = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesNoSupplement(second)
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testMembershipChangeReopensTheSupplementOnTheNextStart() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.rev1")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "turn one",
            attachments: []
        )

        await fixture.inventory.publishCodex(revision: 2, targetCount: 2)
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.rev2")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "turn two",
            attachments: []
        )

        let second = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(second, userContent: "turn two")
        XCTAssertTrue(second.contains("count=\"2\""))
    }

    func testLastLinkRevocationDeliversOneClosingNoticeThenSilence() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.linked")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "linked turn",
            attachments: []
        )

        await fixture.inventory.publishCodex(revision: 2, targetCount: 0)
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.revoked")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "after revoke",
            attachments: []
        )
        let closing = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(closing, userContent: "after revoke")
        XCTAssertTrue(closing.contains("status=\"ended\""))

        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.after-revoked")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "silent turn",
            attachments: []
        )
        try MonitorSupplementAssertions.assertCarriesNoSupplement(
            XCTUnwrap(fixture.startedTurns.last)
        )
    }

    // MARK: Steer

    func testSteerDispatchCarriesTheSupplement() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.steer.seed")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "seed turn",
            attachments: []
        )
        // The seed consumed revision 1; a membership change makes the steer owe a fresh supplement.
        await fixture.inventory.publishCodex(revision: 2, targetCount: 1)

        // Reach a steerable state the same way the runtime does: the provider reports the turn it
        // started, which installs the authoritative turn identity `codexTurnDispatchPlan` requires.
        fixture.controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "turn-1"),
            session: fixture.session,
            sourceController: fixture.controller
        )
        XCTAssertEqual(
            fixture.session.codexAuthoritativeActiveTurn?.turnID,
            "turn-1",
            "the next send must resolve to a steer, not another start"
        )
        XCTAssertTrue(fixture.session.runState.isActive)

        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "steered instruction",
            attachments: []
        )

        let steered = try XCTUnwrap(fixture.controller.steeredTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            steered,
            userContent: "steered instruction"
        )
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    // MARK: Queued fallback

    func testCodexIdleFallbackActivatesManagedFileAfterPriorReservation() async throws {
        try await checkManagedIdleFallback(loseReceipt: false)
    }

    func testUnconfirmedFallbackKeepsManagedCopyWithoutReattachingIt() async throws {
        try await checkManagedIdleFallback(loseReceipt: true)
    }

    private func checkManagedIdleFallback(loseReceipt: Bool) async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let owner = session.beginRunAttempt(source: "test.codex.fallback.files")
        let original = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
        let id = try XCTUnwrap(fixture.viewModel.test_attachments.reserveAttachmentsForTurn([original], session: session))
        let start = await fixture.coordinator.test_sendCodexNativeMessage(
            session: session, ownership: owner, text: "first", attachments: [original], attachmentReservationID: id
        )
        XCTAssertEqual(start, .sent)
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "turn-1"), session: session, sourceController: fixture.controller
        )
        fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
        fixture.controller.steerFailure = .noActiveTurn(.init(method: "turn/steer", code: nil, message: "no active turn", data: nil))
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
        try png.write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let attachTask = await MainActor.run { fixture.viewModel.attachFiles(tabID: session.tabID, urls: [image]) }
        await attachTask.value
        let file = try XCTUnwrap(session.pendingFileAttachments.first)
        guard case let .localFile(path) = file.source else { return XCTFail("Expected managed image") }
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertNotEqual(path, image.path)
        let secondSubmission = await fixture.viewModel.submitUserTurn(text: "second", tabID: session.tabID)
        XCTAssertEqual(secondSubmission, .submitted)
        try await AsyncTestWait.waitUntil("file enters fallback") { !session.codexFallbackQueue.isEmpty }
        let entry = try XCTUnwrap(session.codexFallbackQueue.first)
        XCTAssertEqual(entry.attachments, [file])
        XCTAssertEqual(session.attachmentTurnState, .consumed(reservationID: id, attachments: [original]))
        let pump = try XCTUnwrap(session.codexFallbackPumpTask)
        if loseReceipt { fixture.controller.setStartFailure(true) {} }
        fixture.controller.threadRuntimeStatus = .idle
        await pump.value
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertEqual(fixture.startedTurns.count, 2)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        if loseReceipt {
            XCTAssertEqual(session.attachmentTurnState, .idle)
            XCTAssertFalse(session.draftText.contains("second"))
        } else {
            XCTAssertEqual(session.attachmentTurnState, try .consumed(reservationID: XCTUnwrap(entry.attachmentReservationID), attachments: [file]))
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png)
    }

    func testQueuedResetWithdrawsControlledRequest() async throws {
        try await checkQueuedReset(.controlled)
    }

    func testQueuedResetWithdrawsLinkedRequest() async throws {
        try await checkQueuedReset(.linked)
    }

    func testQueuedResetWithdrawsLinkedRequestWithHandoff() async throws {
        try await checkQueuedReset(.linkedWithHandoff)
    }

    func testQueuedResetPreservesLeadingResponseAfterCondensedPrefix() async throws {
        try await checkQueuedReset(.leading)
    }

    func testQueuedResetRestoresManualInputOnceAndRetiresItsSavedRequest() async throws {
        try await checkQueuedReset(.manual)
    }

    func testAgentMessageStaysInTheSavedChatWhenItsConfirmationFails() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let controller = fixture.controller
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let owner = session.beginRunAttempt(source: "test.codex.unconfirmedSteer")
        let prime = await fixture.coordinator.test_sendCodexNativeMessage(
            session: session, ownership: owner, text: "prime", attachments: []
        )
        XCTAssertEqual(prime, .sent)
        controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "turn-1"), session: session, sourceController: controller
        )
        func submit(_ text: String) async {
            let attempt = session.codexSteerAckTracker.beginAttempt()
            let submitted = await fixture.viewModel.submitUserTurn(
                text: text, tabID: fixture.tabID, codexAttemptID: attempt, isLocalComposerInput: false
            )
            XCTAssertEqual(submitted, .submitted)
            session.codexSteerAckTracker.authorizeDispatch(attemptID: attempt)
            _ = await session.codexSteerAckTracker.awaitTerminalState(attemptID: attempt, timeoutSeconds: 5)
        }
        await submit("accepted")
        controller.steerHandler = { @MainActor _, _ in throw URLError(.networkConnectionLost) }
        defer { controller.steerHandler = nil }
        await submit("unconfirmed")
        let id = try XCTUnwrap(
            session.items.last { $0.kind == .user && $0.text == "unconfirmed" }?.id, "Codex may act on this message"
        )
        session.appendItem(.assistant("Output below"))

        let saved = AgentSessionTranscriptRefreshRuntime.prepareSave(
            for: session, isActiveOwnedForSave: true, perfRecorder: session.perfRecorder, diagnosticPresentationID: "test"
        ).snapshot.transcript
        XCTAssertTrue(saved.hasRequest(id))
        XCTAssertEqual(saved.turns.flatMap(\.allActivities).count(where: { $0.text == "Output below" }), 1)
    }

    private enum QueuedResetCase { case controlled, linked, linkedWithHandoff, leading, manual }

    private func checkQueuedReset(_ scenario: QueuedResetCase) async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let controller = fixture.controller
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let owner = session.beginRunAttempt(source: "test.codex.queuedReset")
        let prime = await fixture.coordinator.test_sendCodexNativeMessage(
            session: session, ownership: owner, text: "prime", attachments: []
        )
        XCTAssertEqual(prime, .sent)
        controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "turn-1"), session: session, sourceController: controller
        )
        // Keep the fallback pump from draining B before control is torn down.
        controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
        defer { session.codexFallbackPumpTask?.cancel() }

        func submit(_ text: String) async throws -> (UUID, CodexSteerAckTracker.TerminalState) {
            let tracker = session.codexSteerAckTracker
            let attempt = tracker.beginAttempt()
            let result = await fixture.viewModel.submitUserTurn(
                text: text, tabID: fixture.tabID, codexAttemptID: attempt, isLocalComposerInput: false
            )
            guard result == .submitted else {
                tracker.cancel(attemptID: attempt)
                XCTFail("Unexpected submission result for \(text): \(result)")
                throw CancellationError()
            }
            tracker.authorizeDispatch(attemptID: attempt)
            let receipt = await tracker.awaitTerminalState(attemptID: attempt, timeoutSeconds: 5)
            let row = try XCTUnwrap(session.items.last { $0.kind == .user && $0.text == text })
            return (row.id, receipt)
        }

        func snapshot() -> AgentTranscript {
            AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: session, isActiveOwnedForSave: true, perfRecorder: session.perfRecorder, diagnosticPresentationID: "test"
            ).snapshot.transcript
        }

        let prior = AgentChatItem.user("condensed", sequenceIndex: session.nextSequenceIndex)
        session.transcript.turns.append(.init(
            request: .init(from: prior), retentionTier: .condensed, terminalState: .completed,
            startedAt: prior.timestamp, completedAt: prior.timestamp
        ))
        session.nextSequenceIndex = prior.sequenceIndex + 1
        var earlier: [UUID] = []
        if scenario != .leading {
            let (a, first) = try await submit("accepted A")
            XCTAssertEqual(first, .steerAccepted)
            earlier.append(a)
        }
        controller.steerFailure = .noActiveTurn(.init(method: "turn/steer", code: nil, message: "no active turn", data: nil))
        let b: UUID
        if scenario == .linked || scenario == .linkedWithHandoff {
            if scenario == .linkedWithHandoff {
                session.pendingHandoff = .init(payload: "prior context", createdAt: Date())
            }
            let vm = fixture.viewModel
            let rawCandidate = await MainActor.run {
                vm.agentSessionLinkCandidate(
                    tabID: session.tabID, sessionID: fixture.sessionID, tabName: "Review", isWindowClosing: false
                )
            }
            let candidate = try XCTUnwrap(rawCandidate)
            let result = await vm.test_linkExecution.agentSessionLinkPerformSteer(
                to: candidate, request: .init(
                    linkID: UUID(), linkGeneration: 1, observerEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID()),
                    observerDisplayName: "Manager", message: "queued B", workflow: nil
                ),
                liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                commitAuthorization: { .committed }
            )
            guard case let .delivered(receipt) = result else { return XCTFail("Unexpected linked delivery \(result)") }
            XCTAssertEqual(receipt.deliveryState, .queuedFollowUp)
            let row = try XCTUnwrap(session.items.last { $0.crossSessionAttribution != nil && $0.kind == .user })
            if scenario == .linkedWithHandoff {
                let wrapped = try XCTUnwrap(row.dispatchedProviderText)
                XCTAssertEqual(session.codexFallbackQueue.first?.providerText, "prior context\n\n" + wrapped)
            }
            b = row.id
        } else if scenario == .manual {
            let file = AgentFileAttachment(source: .url("https://example.invalid/queued.png"))
            session.pendingFileAttachments = [file]
            let manualSubmission = await fixture.viewModel.submitUserTurn(text: "queued B", tabID: session.tabID, rawDraftText: "queued B")
            XCTAssertEqual(manualSubmission, .submitted)
            try await AsyncTestWait.waitUntil("manual input enters fallback") { !session.codexFallbackQueue.isEmpty }
            let pending = try XCTUnwrap(session.codexFallbackQueue.first)
            XCTAssertEqual(pending.attachments, [file])
            XCTAssertEqual(pending.origin, .manual)
            b = try XCTUnwrap(pending.optimisticUserItemID)
        } else {
            let (id, queued) = try await submit("queued B")
            let entry = try XCTUnwrap(session.codexFallbackQueue.first)
            XCTAssertEqual(queued, .durablyQueued(queueID: entry.id))
            b = id
        }
        controller.steerFailure = nil
        let reply = AgentChatItem.assistant("intervening reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(reply)
        let (c, last) = try await submit("accepted C")
        XCTAssertEqual(last, .steerAccepted)
        let entry = try XCTUnwrap(session.codexFallbackQueue.first)
        XCTAssertEqual(entry.optimisticUserItemID, b)
        XCTAssertEqual(entry.state, .queued)

        // Materialize B before cancellation so the save must reconcile an existing turn.
        let before = snapshot()
        let prefix = try XCTUnwrap(before.turns.first)
        XCTAssertEqual(prefix.retentionTier, .condensed)
        XCTAssertEqual(before.turns.compactMap { $0.request?.id }, [prior.id] + earlier + [b, c])
        let taken = TakenBackMessages()
        defer { taken.stop() }
        await fixture.viewModel.teardownMCPControl(for: session, cleanupSessionStore: false)
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertEqual(taken.itemIDs, [b], "The accepted messages around it were delivered")
        if scenario == .manual {
            XCTAssertEqual(session.draftText, "queued B")
            XCTAssertEqual(session.pendingFileAttachments, entry.attachments)
        }
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.id), earlier + [c])

        let decoded = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(snapshot()))
        XCTAssertEqual(decoded.turns.first, prefix)
        XCTAssertEqual(decoded.turns.compactMap { $0.request?.id }, [prior.id] + earlier + [c])
        XCTAssertEqual(decoded.turns.dropFirst().map(\.id), [earlier.first ?? reply.id, c])
        XCTAssertEqual(AgentTranscriptIO.workingSourceItems(from: decoded).map(\.id), earlier + [reply.id, c])
    }

    func testQueuedFallbackComposesAtDrainTimeWithCurrentMembership() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.fallback.seed")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "seed turn",
            attachments: []
        )
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "turn-1"),
            session: fixture.session,
            sourceController: fixture.controller
        )

        // Hold the thread non-idle *before* anything is queued. The pump starts the moment the entry
        // lands and drains on the first idle snapshot it sees, so without this the drain races the
        // membership change below — and a drain that wins composes against the revision the seed turn
        // already acknowledged, which owes no supplement at all. That is a race in the test, not in
        // the product, and anchoring the wait cannot fix it because the bare turn matches the anchor.
        fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])

        // The provider rejects the steer with "no active turn", which is exactly how a turn lands in
        // the fallback queue. Membership changes while it sits there.
        fixture.controller.steerFailure = .noActiveTurn(
            CodexAppServerClient.RequestFailure(
                method: "turn/steer",
                code: nil,
                message: "no active turn",
                data: nil
            )
        )
        let outcome = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "queued instruction",
            attachments: []
        )
        guard case .queuedFallback = outcome else {
            return XCTFail("expected the steer rejection to queue a fallback, got \(outcome)")
        }
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)

        fixture.controller.steerFailure = nil
        await fixture.inventory.publishCodex(revision: 2, targetCount: 3)
        let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let catalog = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint])
        fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(
            .init(
                runID: catalog.runID,
                routeToken: catalog.routeToken,
                projectionRevision: catalog.projectionRevision + 1,
                hasAgentSessionLink: false,
                hasAnyActiveLink: true
            ),
            to: endpoint
        )
        // Only now may the head drain, so "drain time" provably means "after revision 2".
        fixture.controller.threadRuntimeStatus = .idle

        // The pump drains the head once the thread reports idle.
        //
        // Both the wait and the selection below are anchored with `hasPrefix`, not `contains`: the
        // supplement is always appended *after* the provider text, so a dispatch of this entry is
        // exactly a turn that starts with it. A substring match instead reads the guidance prose,
        // which itself talks about "draining a queued instruction" — so the *seed* turn's supplement
        // satisfied it, the wait returned before the queue had drained at all, and the assertions
        // then ran against the seed turn (one supplement, but ahead of "queued instruction" in the
        // guidance text, and at the enqueue-time revision). Whether the drain happened to land first
        // decided whether the suite passed, which is what made this read as a timing flake.
        try await AsyncTestWait.waitUntil("the queued Codex fallback entry to dispatch", timeout: 5) {
            fixture.startedTurns.contains { $0.hasPrefix("queued instruction") }
        }

        let dispatched = try XCTUnwrap(
            fixture.startedTurns.last { $0.hasPrefix("queued instruction") }
        )
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            dispatched,
            userContent: "queued instruction"
        )
        XCTAssertTrue(
            dispatched.contains("count=\"3\""),
            "a queued entry must render membership at drain time, not at enqueue time"
        )
        XCTAssertEqual(fixture.startedTurns.count(where: { $0.hasPrefix("queued instruction") }), 1)
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    #if DEBUG
        private func publishManagedStatus(_ fixture: Fixture) async throws -> (DomainAgentSessionLinkAuthority, DomainAgentSessionLinkReference) {
            let observer = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(fixture.viewModel, tabID: fixture.tabID)
            let target = AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID())
            let authority = DomainAgentSessionLinkAuthority(identity: .init(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: .distantPast
            ))
            let observation = DomainAgentSessionObservationSnapshot(
                sessionID: target.sessionID, displayName: "Managed worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true, pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: .distantPast
            )
            guard case let .reserved(reservation, _) = await authority.reserveLink(observer: observer, target: target),
                  case let .activated(activation) = await authority.activateLink(
                      reservation: reservation, initialSnapshot: observation, sourcePublicationSequence: 1
                  )
            else {
                XCTFail("Expected an active Manage grant")
                throw CancellationError()
            }
            let reference = DomainAgentSessionLinkReference(linkID: activation.grant.id, generation: activation.grant.generation)
            let links = fixture.viewModel.test_linkExecution
            links.agentSessionLinkPublishPromptInventory(.init(
                observerSessionID: observer.sessionID, linkSetRevision: 2,
                items: [.init(targetSessionID: target.sessionID, displayName: "Managed worker", capabilityNames: ["manage", "poll"], reference: reference)]
            ), to: observer)
            links.agentSessionLinkPublishPassiveStatusNotices(.init(
                observerEndpoint: observer, queueEpoch: UUID(), queueRevision: 1, linkSetRevision: 2,
                isEnabled: true, isDeliverable: true,
                entries: [.init(
                    reference: reference, targetEndpoint: target, targetSessionID: target.sessionID,
                    displayName: "Managed worker", fromStatus: .running, toStatus: .idle,
                    changeSequence: 1, managedMetadata: .init(observation)
                )],
                unacknowledgedOverflowCount: 0, overflowProduced: 0
            ), to: observer)
            return (authority, reference)
        }
    #endif

    func testMismatchRetryDropsRevokedManageMetadata() async throws {
        try await assertManagedRetryBaseline(revoke: true)
    }

    func testMismatchRetryKeepsAuthorizedManageMetadata() async throws {
        try await assertManagedRetryBaseline(revoke: false)
    }

    private func assertManagedRetryBaseline(revoke: Bool) async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            let session = fixture.session
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            let owner = session.beginRunAttempt(source: "test.codex.mismatch.manage")
            let prime = await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: owner, text: "prime", attachments: [])
            XCTAssertEqual(prime, .sent)
            fixture.controller.markActiveTurn(id: "turn-1")
            await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: session, sourceController: fixture.controller)
            let (authority, reference) = try await publishManagedStatus(fixture)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkManagedMetadataProof = { observer, requirements in
                XCTAssertEqual(requirements.map(\.reference), [reference])
                return await authority.managedObservationAuthorizations(observer: observer, requirements: requirements)
            }
            var payloads: [String] = []
            fixture.controller.steerHandler = { @MainActor text, expected in
                try await { @AgentSessionActor () async throws -> CodexTurnSteerReceipt in
                    payloads.append(text)
                    if payloads.count == 1 {
                        XCTAssertTrue(text.contains("Managed worker"))
                        if revoke {
                            guard case .revoked = await authority.revoke(linkID: reference.linkID, generation: reference.generation, reason: .userRequested) else {
                                XCTFail("Manage grant did not revoke")
                                throw CancellationError()
                            }
                        }
                        throw CodexTurnSteerError.expectedTurnMismatch(
                            expectedTurnID: expected, actualTurnID: "turn-2",
                            failure: .init(method: "turn/steer", code: nil, message: "expected turn mismatch", data: nil)
                        )
                    }
                    return CodexTurnSteerReceipt(acceptedTurnID: expected)
                }()
            }
            defer {
                fixture.controller.steerHandler = nil
                fixture.viewModel.test_linkExecution.test_agentSessionLinkManagedMetadataProof = nil
            }
            let outcome = await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: owner, text: "ordinary steer", attachments: [])
            XCTAssertEqual(outcome, .sent)
            XCTAssertEqual(payloads.count, 2)
            XCTAssertEqual(payloads.last, revoke ? "ordinary steer" : payloads.first)
            XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        #endif
    }

    func testLocalCodexStartDiscardsManagedMetadataRevokedDuringPermissionPreparation() async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            let (authority, reference) = try await publishManagedStatus(fixture)
            let permissionGate = TestReleaseFence(name: "local Codex permission preparation")
            fixture.controller.setTurnPermissionPreparationGate(permissionGate)
            var proofCalls = 0
            fixture.viewModel.test_linkExecution.test_agentSessionLinkManagedMetadataProof = { observer, requirements in
                proofCalls += 1
                XCTAssertFalse(Task.isCancelled, "The ordinary local send remains live after revocation")
                XCTAssertEqual(requirements.map(\.reference), [reference])
                return await authority.managedObservationAuthorizations(observer: observer, requirements: requirements)
            }
            let ownership = fixture.session.beginRunAttempt(source: "test.codex.permission.revocation")
            let message = "Continue the local task"
            let sending = Task {
                await fixture.coordinator.test_sendCodexNativeMessage(
                    session: fixture.session, ownership: ownership, text: message, attachments: []
                )
            }
            defer {
                permissionGate.release()
                sending.cancel()
                fixture.controller.setTurnPermissionPreparationGate(nil)
                fixture.viewModel.test_linkExecution.test_agentSessionLinkManagedMetadataProof = nil
            }
            guard await permissionGate.waitUntilEntered() else { return XCTFail("Permission preparation did not suspend") }
            XCTAssertEqual(proofCalls, 0, "Authorization proof must follow permission-store I/O")
            XCTAssertTrue(fixture.startedTurns.isEmpty)
            guard case .revoked = await authority.revoke(
                linkID: reference.linkID, generation: reference.generation, reason: .userRequested
            ) else { return XCTFail("Manage grant did not revoke") }
            permissionGate.release()

            let outcome = await sending.value
            XCTAssertEqual(outcome, .sent)
            XCTAssertEqual(proofCalls, 1)
            XCTAssertEqual(fixture.startedTurns, [message], "Revoked managed bytes must never reach the provider")
        #endif
    }

    func testQueuedFallbackManagedOnlyProofRechecksRouteBeforePhysicalStart() async throws {
        #if DEBUG
            for withdrawRoute in [false, true] {
                let fixture = try await makeFixture()
                await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
                fixture.session.beginRunAttempt(source: "test.codex.fallback.managed-proof")
                _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed turn", attachments: [])
                await fixture.coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller)
                fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
                fixture.controller.steerFailure = .noActiveTurn(.init(method: "turn/steer", code: nil, message: "no active turn", data: nil))
                let outcome = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "managed queued instruction", attachments: [])
                guard case .queuedFallback = outcome else { return XCTFail("expected fallback, got \(outcome)") }
                fixture.controller.steerFailure = nil
                let observer = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(fixture.viewModel, tabID: fixture.tabID)
                let target = AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID())
                let authority = DomainAgentSessionLinkAuthority(identity: .init(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: .distantPast))
                let observation = DomainAgentSessionObservationSnapshot(sessionID: target.sessionID, displayName: "Managed worker", providerDisplayName: nil, status: .idle, board: .empty, idleForSend: true, pendingInteractionKind: nil, latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: .distantPast)
                guard case let .reserved(reservation, _) = await authority.reserveLink(observer: observer, target: target),
                      case let .activated(activation) = await authority.activateLink(reservation: reservation, initialSnapshot: observation, sourcePublicationSequence: 1) else { return XCTFail("activation failed") }
                let reference = DomainAgentSessionLinkReference(linkID: activation.grant.id, generation: activation.grant.generation)
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(observerSessionID: observer.sessionID, linkSetRevision: 2, items: [.init(targetSessionID: target.sessionID, displayName: "Managed worker", capabilityNames: ["manage", "poll"], reference: reference)]), to: observer)
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(.init(observerEndpoint: observer, queueEpoch: UUID(), queueRevision: 1, linkSetRevision: 2, isEnabled: true, isDeliverable: true, entries: [.init(reference: reference, targetEndpoint: target, targetSessionID: target.sessionID, displayName: "Managed worker", fromStatus: .running, toStatus: .idle, changeSequence: 1, managedMetadata: .init(observation))], unacknowledgedOverflowCount: 0, overflowProduced: 0), to: observer)
                let qualification = await fixture.viewModel.test_linkExecution.qualifyProviderInputRoute(for: fixture.session)
                XCTAssertTrue(qualification.allowsDispatch)
                let gate = TestReleaseFence(name: "fallback managed-only proof, withdraw route=\(withdrawRoute)")
                var proofCalls = 0
                fixture.viewModel.test_linkExecution.test_agentSessionLinkManagedMetadataProof = { observer, requirements in
                    proofCalls += 1
                    XCTAssertEqual(requirements.count, 1)
                    await gate.enterAndWait()
                    XCTAssertFalse(Task.isCancelled, "route withdrawal must not pass by cancelling the proof task")
                    let proofs = await authority.managedObservationAuthorizations(observer: observer, requirements: requirements)
                    XCTAssertNotNil(proofs, "Manage stays live; only the provider route is withdrawn")
                    return proofs
                }
                fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { _ in XCTFail("managed-only claim has no local-input decoration")
                    return false
                }
                defer {
                    gate.release()
                    fixture.viewModel.test_linkExecution.test_agentSessionLinkManagedMetadataProof = nil
                    fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = nil
                }
                fixture.controller.threadRuntimeStatus = .idle
                guard await gate.waitUntilEntered() else { return XCTFail("fallback did not enter managed proof") }
                XCTAssertEqual(fixture.startedTurns.count, 1)
                XCTAssertTrue(fixture.session.codexController === fixture.controller)
                if withdrawRoute {
                    fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
                    fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { _, _ in false }
                    let catalog = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[observer])
                    fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(.init(runID: catalog.runID, routeToken: nil, projectionRevision: catalog.projectionRevision + 1, hasAgentSessionLink: false, hasAnyActiveLink: true), to: observer)
                    XCTAssertFalse(fixture.viewModel.test_linkExecution.agentSessionLinkHasCurrentProviderInputRoute(for: fixture.session, qualification: qualification))
                    XCTAssertTrue(fixture.session.codexController === fixture.controller, "route withdrawal leaves the controller live")
                }
                gate.release()
                if withdrawRoute {
                    try await AsyncTestWait.waitUntil("managed fallback route refusal settles") {
                        fixture.session.codexFallbackQueue.isEmpty && fixture.session.codexFallbackDispatchInFlight == nil
                    }
                    XCTAssertEqual(fixture.startedTurns.count, 1, "no fallback start after late route withdrawal")
                    XCTAssertTrue(fixture.session.items.contains { $0.kind == .error && $0.text.contains("lost its exact RepoPrompt MCP route") })
                    XCTAssertEqual(fixture.viewModel.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID]?.entries.count, 1, "refusal does not acknowledge the queued row")
                } else {
                    try await AsyncTestWait.waitUntil("control managed fallback physically starts") {
                        fixture.startedTurns.count == 2
                    }
                    XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains("run_outcome="))
                }
                XCTAssertEqual(proofCalls, 1)
            }
        #else
            throw XCTSkip("Route authority seam requires DEBUG helpers.")
        #endif
    }

    func testQueuedFallbackMissingRouteRefusesWithoutStartingAnotherTurn() async throws {
        #if DEBUG
            let fixture = try await makeFixture()
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            fixture.session.beginRunAttempt(source: "test.codex.fallback.route-refusal")
            _ = await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed turn", attachments: []
            )
            await fixture.coordinator.test_handleCodexNativeEvent(
                .turnStarted(turnID: "turn-1"), session: fixture.session, sourceController: fixture.controller
            )
            fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
            fixture.controller.steerFailure = .noActiveTurn(
                CodexAppServerClient.RequestFailure(method: "turn/steer", code: nil, message: "no active turn", data: nil)
            )
            let outcome = await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "queued route refusal", attachments: []
            )
            guard case .queuedFallback = outcome else { return XCTFail("expected fallback, got \(outcome)") }
            fixture.controller.steerFailure = nil
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
            fixture.controller.threadRuntimeStatus = .idle
            try await AsyncTestWait.waitUntil("the fallback route refusal to settle") {
                fixture.session.codexFallbackQueue.isEmpty && fixture.session.codexFallbackDispatchInFlight == nil
            }
            XCTAssertEqual(fixture.startedTurns.count, 1, "only the seed physically dispatched")
            XCTAssertFalse(fixture.startedTurns.contains { $0.hasPrefix("queued route refusal") })
        #else
            throw XCTSkip("Route authority seam requires DEBUG helpers.")
        #endif
    }

    func testScheduledCompletionHandsOffManagedQueueDespiteLostReceipt() async throws {
        try await checkScheduledCompletionHandoff(lostReceipt: true)
    }

    func testScheduledCompletionBeforeSuccessfulReceiptHandsOffManagedQueue() async throws {
        try await checkScheduledCompletionHandoff(lostReceipt: false)
    }

    func testScheduledCompletionWithLostReceiptStillCancelsUnrelatedHookWaiter() async throws {
        try await checkScheduledCompletionHandoff(lostReceipt: true, overlap: .hookWaiter)
    }

    func testScheduledCompletionKeepsManagedQueueWhenIdleReadReturnsBeforeLostReceipt() async throws {
        try await checkScheduledCompletionHandoff(lostReceipt: true, overlap: .idleRead)
    }

    func testScheduledCompletionSkipsExpiredRouteBeforeLostReceipt() async throws {
        try await checkScheduledCompletionHandoff(lostReceipt: true, overlap: .expiredRoute)
    }

    private enum CompletionOverlap { case hookWaiter, idleRead, expiredRoute }

    private func checkScheduledCompletionHandoff(lostReceipt: Bool, overlap: CompletionOverlap? = nil) async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let controller = fixture.controller
        let vm = fixture.viewModel
        let gate = CatalogAuthorityGate()
        addTeardownBlock { await gate.open() }
        controller.setStartGate(gate, fail: false, loseFirstReceipt: lostReceipt)
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let snapshot = try makeWakeSnapshot(fixture)
        let entry = try XCTUnwrap(snapshot.entries.first)
        vm.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
            observerSessionID: fixture.sessionID, linkSetRevision: snapshot.linkSetRevision,
            items: [.init(
                targetSessionID: entry.targetSessionID, displayName: entry.displayName,
                capabilityNames: ["poll", "read", "send_when_idle", "wait"], reference: entry.reference
            )]
        ), to: snapshot.observerEndpoint)
        session.oversight.autoWakeOnUpdates = true
        vm.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: snapshot.observerEndpoint)
        let wake = try XCTUnwrap(session.oversight.pendingAutoWake?.task)
        defer {
            wake.cancel()
            session.codexFallbackPumpTask?.cancel()
            session.codexFallbackSuccessorDispatchTask?.cancel()
            vm.test_mcp.test_terminalPublicationOverride = nil
        }
        try await gate.waitUntilEntered(timeout: 8)
        XCTAssertEqual(session.oversight.pendingAutoWake?.phase, .dispatching)
        let owner = try XCTUnwrap(session.activeRunOwnership)
        // Hold idle polling until the completion has consumed the authoritative turn.
        controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
        controller.markActiveTurn(id: "turn-1")
        await fixture.coordinator.test_handleCodexNativeEvent(
            .turnStarted(turnID: "turn-1"), session: session, sourceController: controller
        )
        XCTAssertEqual(session.codexAuthoritativeActiveTurn?.turnID, "turn-1")
        let idleRead = CatalogAuthorityGate()
        if overlap == .idleRead {
            addTeardownBlock { await idleRead.open() }
            controller.setSnapshotGate(idleRead)
        }
        let expired = "earlier instruction with an expiring route"
        let message = "managed follow-up after scheduled wake"
        let rawCandidate = await MainActor.run {
            vm.agentSessionLinkCandidate(
                tabID: fixture.tabID, sessionID: fixture.sessionID, tabName: "Observer", isWindowClosing: false
            )
        }
        let candidate = try XCTUnwrap(rawCandidate)
        var steerTargets: [String] = []
        controller.steerHandler = { payload, turnID in
            try await AgentSessionActor.run {
                steerTargets.append(turnID)
                XCTAssertTrue(payload.contains(overlap == .expiredRoute && steerTargets.count == 1 ? expired : message))
                throw CodexTurnSteerError.noActiveTurn(.init(method: "turn/steer", code: nil, message: "no active turn", data: nil))
            }
        }
        defer { controller.steerHandler = nil }
        var routeIsCurrent = true
        if overlap == .expiredRoute {
            let sink = AgentSessionLinkManagedSteerSink()
            let submitted = await vm.submitNoncomposerSteer(
                tabID: fixture.tabID, session: session, displayText: expired,
                turn: .init(endpoint: snapshot.observerEndpoint, providerText: expired, sink: sink),
                route: .codex, routeIsCurrent: { routeIsCurrent }
            )
            XCTAssertTrue(submitted)
            let outcome = await sink.awaitOutcome(timeoutSeconds: 5)
            XCTAssertEqual(outcome, .delivered(.queuedFollowUp))
        }
        let result = await vm.test_linkExecution.agentSessionLinkPerformSteer(
            to: candidate, request: .init(
                linkID: UUID(), linkGeneration: 1, observerEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID()),
                observerDisplayName: "Manager", message: message, workflow: nil
            ),
            liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
            commitAuthorization: { .committed }
        )
        guard case let .delivered(receipt) = result else { return XCTFail("Expected queued steer, got \(result)") }
        XCTAssertEqual(receipt.deliveryState, .queuedFollowUp)
        XCTAssertEqual(session.codexFallbackQueue.count, overlap == .expiredRoute ? 2 : 1)
        let head = try XCTUnwrap(session.codexFallbackQueue.last)
        routeIsCurrent = false
        XCTAssertEqual(head.optimisticUserItemID, receipt.targetItemID)
        XCTAssertEqual(head.blockingTurn?.turnID, "turn-1")
        if overlap == .idleRead {
            try await idleRead.waitUntilEntered(timeout: 5)
        }

        var publications: [AgentRunTerminalCommitRevision] = []
        vm.test_mcp.test_terminalPublicationOverride = { revision, _, _ in
            publications.append(revision)
            return .accepted(successorEpoch: nil)
        }
        let completion = Task {
            await fixture.coordinator.test_handleCodexNativeEvent(
                .turnCompleted(turnID: "turn-1", status: .completed), session: session, sourceController: controller
            )
        }
        defer { completion.cancel() }
        try await AsyncTestWait.waitUntil("completion consumed before the start receipt") {
            session.codexAuthoritativeActiveTurn == nil
        }
        XCTAssertEqual(session.activeRunOwnership, owner)
        XCTAssertTrue(publications.isEmpty)
        XCTAssertEqual(fixture.startedTurns.count, 1)
        var waiter: Task<Void, Never>?
        defer { waiter?.cancel() }
        if overlap == .idleRead {
            controller.threadRuntimeStatus = .idle
            await idleRead.open()
            try await AsyncTestWait.waitUntil("in-flight idle read retired without taking the queue") {
                session.codexFallbackPumpTask == nil || session.codexFallbackQueue.first != head
            }
            XCTAssertEqual(session.codexFallbackQueue.first?.blockingTurn, head.blockingTurn)
            XCTAssertNil(session.codexFallbackDispatchInFlight)
        }
        if overlap == .hookWaiter {
            let waiting = session.codexHookGateCoalescedContinuations.count
            waiter = Task {
                do {
                    try await fixture.coordinator.test_gateFirstTurnForProjectHooks(session: session, controller: controller)
                    XCTFail("The completed turn must not authorize an unrelated waiter")
                } catch is CancellationError {
                    // A lost receipt still cancels ordinary gate waiters.
                } catch {
                    XCTFail("Unexpected hook gate error: \(error)")
                }
            }
            try await AsyncTestWait.waitUntil("unrelated hook waiter joined") {
                session.codexHookGateCoalescedContinuations.count == waiting + 1
            }
        }
        await gate.open()
        var settled = false
        let join = Task {
            await completion.value
            await wake.value
            await waiter?.value
            await session.codexFallbackSuccessorDispatchTask?.value
            settled = true
        }
        defer { join.cancel() }
        try await AsyncTestWait.waitUntil("wake, completion and successor dispatch returned", timeout: 8) { settled }

        XCTAssertEqual(steerTargets, overlap == .expiredRoute ? ["turn-1", "turn-1"] : ["turn-1"])
        XCTAssertFalse(fixture.startedTurns.contains { $0.contains(expired) })
        XCTAssertEqual(publications.map(\.ownership), [owner])
        XCTAssertEqual(publications.first?.terminalState, .completed)
        XCTAssertEqual(publications.first?.providerSuccessorID, head.id)
        XCTAssertFalse(session.items.contains { $0.kind == .error })
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertEqual(session.codexFallbackDispatchInFlight?.id, head.id)
        XCTAssertEqual(session.codexFallbackDispatchInFlight?.state, .awaitingLifecycleStart)
        XCTAssertEqual(fixture.startedTurns.count, 2)
        XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains(message))
    }

    // MARK: Auto-wake dispatch identity

    /// The Auto-wake dispatch identity is exactly one canonical UUID after the reserved prefix.
    func testAutoWakeDispatchIDRendersAndRoundTripsAWakeIDOnly() async {
        let wakeID = UUID()
        let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wakeID)

        XCTAssertEqual(dispatchID.rawValue, "lane.autowake:\(wakeID.uuidString)")
        XCTAssertTrue(dispatchID.isAutoWakeFamily)
        XCTAssertEqual(dispatchID.autoWakeID, wakeID)
    }

    /// Ordinary provider dispatch IDs stay ordinary: they are outside the reserved family, so they
    /// take the pass-through path at the physical fence and require no lane batch.
    func testOrdinaryProviderDispatchIDsAreNotAutoWakeFamily() async {
        for dispatchID in [
            AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID()),
            .headlessRun(runID: UUID()),
            .acpPromptTurn(runAttemptID: UUID()),
            .acpActiveSteering(batchID: UUID()),
            .waitingContinuation(waitID: UUID())
        ] {
            XCTAssertFalse(dispatchID.isAutoWakeFamily, dispatchID.rawValue)
            XCTAssertNil(dispatchID.autoWakeID, dispatchID.rawValue)
        }
    }

    /// A reserved-family value that does not parse is **malformed, not ordinary**.
    ///
    /// This is the fail-closed rule the whole atomic ID change depends on. If a constructor and the
    /// parser ever disagreed — the historical `lane.autowake:<UUID>:<epoch>` form is the concrete
    /// example — a `nil` identity that also read as "not a wake" would let the physical fence take
    /// its ordinary-dispatch early return and wave an unfenced, unclaimed lane update straight to a
    /// provider. Classifying by prefix first makes that impossible: the value is refused instead.
    func testMalformedReservedFamilyDispatchIDsAreRefusedRatherThanTreatedAsOrdinary() async throws {
        let malformed = [
            "lane.autowake:\(UUID().uuidString):7",
            "lane.autowake:\(UUID().uuidString):0",
            "lane.autowake:not-a-uuid",
            "lane.autowake:"
        ]
        let fixture = try await makeFixture()

        for raw in malformed {
            let dispatchID = AgentSessionLinkPromptDispatchID(rawValue: raw)
            XCTAssertTrue(dispatchID.isAutoWakeFamily, raw)
            XCTAssertNil(dispatchID.autoWakeID, "\(raw) must not parse as a current wake identity")
            XCTAssertFalse(
                fixture.viewModel.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(
                    for: fixture.session,
                    dispatchID: dispatchID
                ),
                "\(raw) must never acquire the physical dispatch boundary"
            )
            XCTAssertTrue(
                AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(fixture.session, dispatchID),
                "\(raw) must never bypass the lane-batch requirement"
            )
            // The claim store is the authoritative lane-batch fence, and it must classify the same
            // way. Reporting `.nothingOwed` here would tell every provider family "send undecorated"
            // for what is really a lane update — an empty, unjustified turn with no batch at all.
            XCTAssertEqual(
                fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimOutcome(
                    for: fixture.session,
                    dispatchID: dispatchID
                ),
                .requiredLaneBatchUnavailable,
                "\(raw) must refuse rather than report nothing owed"
            )
        }
    }

    /// The rewrite seam substitutes the in-flight wake's identity for an *ordinary* provider ID, and
    /// preserves the exact wake ID across preparation, tombstone, and dispatching.
    func testEffectiveDispatchIDPreservesTheExactWakeIDAcrossEveryOwnedPhase() async throws {
        let fixture = try await makeFixture()
        let wakeID = try prepareAutoWake(fixture)
        let providerID = AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID())

        for phase in [
            AgentSessionLinkAutoWakeAttempt.Phase.preparingDispatch,
            .cancelledBeforeDispatch,
            .dispatching
        ] {
            var attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            attempt.phase = phase
            fixture.session.oversight.pendingAutoWake = attempt

            let effective = fixture.viewModel.test_linkExecution.agentSessionLinkEffectiveDispatchID(
                for: fixture.session,
                dispatchID: providerID
            )
            XCTAssertEqual(effective.autoWakeID, wakeID, "\(phase)")
            XCTAssertEqual(effective.rawValue, "lane.autowake:\(wakeID.uuidString)", "\(phase)")
        }
    }

    /// A malformed reserved-family value is left alone by the rewrite: handing it the current wake's
    /// identity would launder a dispatch that never legitimately held one.
    func testEffectiveDispatchIDDoesNotRewriteMalformedReservedFamilyValues() async throws {
        let fixture = try await makeFixture()
        _ = try prepareAutoWake(fixture)
        let raw = "lane.autowake:\(UUID().uuidString):7"

        let effective = fixture.viewModel.test_linkExecution.agentSessionLinkEffectiveDispatchID(
            for: fixture.session,
            dispatchID: AgentSessionLinkPromptDispatchID(rawValue: raw)
        )

        XCTAssertEqual(effective.rawValue, raw)
        XCTAssertNil(effective.autoWakeID)
    }

    // MARK: Managed-auth recovery replay

    func testCodexAuthRetryPreservesBudgetGuardAcrossRefreshAndRetryWithPaidControl() async throws {
        let (settings, previousLimit) = await MainActor.run {
            let settings = GlobalSettingsStore.shared
            return (settings, settings.automaticLinkTurnLimit())
        }
        addTeardownBlock { @MainActor in
            settings.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        // 1. Unpaid flip during managed-auth refresh (`0 -> 1`): preserved externalInputFence must
        //    block unpaid replay after refresh without starting a second provider turn.
        await MainActor.run { _ = settings.setAutomaticLinkTurnLimit(0, commit: false) }
        let unpaidRefreshFixture = try await makeFixture(rejectFirstNativeStartForAuth: true)
        await unpaidRefreshFixture.authRecovery.setOnRefresh {
            await MainActor.run { _ = settings.setAutomaticLinkTurnLimit(1, commit: false) }
        }
        let unpaidGuard = AgentSessionLinkTurnBudgetWiring.immutableDirectReleaseGuard(dispatchID: nil)
        let unpaidOwnership = unpaidRefreshFixture.session.beginRunAttempt(source: "test.codex.auth.unpaid.refresh")
        let unpaidRefreshOutcome = await unpaidRefreshFixture.coordinator.test_sendCodexNativeMessage(
            session: unpaidRefreshFixture.session,
            ownership: unpaidOwnership,
            text: "unpaid auth refresh turn",
            attachments: [],
            inputResourcesAreCurrent: unpaidGuard
        )
        let unpaidDidRefresh = await unpaidRefreshFixture.authRecovery.didRefresh
        XCTAssertTrue(unpaidDidRefresh, "First start auth failure must drive real managed-auth refresh")
        if case .sent = unpaidRefreshOutcome {
            XCTFail("Unpaid turn must not replay after limit flips during managed-auth refresh")
        }
        XCTAssertEqual(unpaidRefreshFixture.startedTurns.count, 1, "Only the rejected first attempt may run; unpaid replay must be blocked")
        XCTAssertFalse(unpaidRefreshFixture.session.runState.isActive)

        // 2. Unpaid flip inside claimless compatibility retry:
        //    must abort BEFORE starting the retried provider turn even with no monitoring claim.
        await MainActor.run { _ = settings.setAutomaticLinkTurnLimit(0, commit: false) }
        let unpaidCompatibilityRetryRan = OSAllocatedUnfairLock(initialState: false)
        let unpaidRetryFixture = try await makeFixture(
            rejectFirstNativeStartForAuth: true,
            configureReplacement: { replacement in
                replacement.beforeCompatibilityRetry = { _ in
                    unpaidCompatibilityRetryRan.withLock { $0 = true }
                    settings.setAutomaticLinkTurnLimit(1, commit: false)
                }
            }
        )
        let unpaidRetryGuard = AgentSessionLinkTurnBudgetWiring.immutableDirectReleaseGuard(dispatchID: nil)
        let unpaidRetryOwnership = unpaidRetryFixture.session.beginRunAttempt(source: "test.codex.auth.unpaid.retry")
        let unpaidRetryOutcome = await unpaidRetryFixture.coordinator.test_sendCodexNativeMessage(
            session: unpaidRetryFixture.session,
            ownership: unpaidRetryOwnership,
            text: "unpaid auth compatibility retry turn",
            attachments: [],
            inputResourcesAreCurrent: unpaidRetryGuard
        )
        let retryDidRefresh = await unpaidRetryFixture.authRecovery.didRefresh
        XCTAssertTrue(retryDidRefresh)
        XCTAssertTrue(unpaidCompatibilityRetryRan.withLock { $0 }, "Auth replay must reach the unpaid compatibility retry hook")
        if case .sent = unpaidRetryOutcome {
            XCTFail("Unpaid turn must not slip through claimless compatibility retry during auth recovery")
        }
        XCTAssertEqual(unpaidRetryFixture.startedTurns.count, 1, "Compatibility retry budget check must abort before startUserTurn")
        XCTAssertFalse(unpaidRetryFixture.session.runState.isActive)

        // 3. Paid control: even after outer bridge unregisters `dispatchID` and limit flips `0 -> 1`
        //    during auth refresh, the immutable budget guard permits the paid replay.
        await MainActor.run { _ = settings.setAutomaticLinkTurnLimit(0, commit: false) }
        let paidFixture = try await makeFixture(
            rejectFirstNativeStartForAuth: true,
            configureReplacement: { replacement in
                replacement.beforeCompatibilityRetry = { _ in }
            }
        )
        await paidFixture.authRecovery.setOnRefresh {
            await MainActor.run { _ = settings.setAutomaticLinkTurnLimit(1, commit: false) }
        }
        let paidDispatchID = "send:codex-auth-paid-\(UUID().uuidString)"
        AgentSessionLinkTurnBudgetWiring.registerPaidDirectTransaction(paidDispatchID)
        let paidGuard = AgentSessionLinkTurnBudgetWiring.immutableDirectReleaseGuard(dispatchID: paidDispatchID)
        AgentSessionLinkTurnBudgetWiring.unregisterPaidDirectTransaction(paidDispatchID)
        let paidOwnership = paidFixture.session.beginRunAttempt(source: "test.codex.auth.paid.refresh")
        let paidOutcome = await paidFixture.coordinator.test_sendCodexNativeMessage(
            session: paidFixture.session,
            ownership: paidOwnership,
            text: "paid auth retry turn",
            attachments: [],
            inputResourcesAreCurrent: paidGuard
        )
        guard case .sent = paidOutcome else {
            return XCTFail("Paid Codex turn must complete managed-auth replay cleanly, got \(paidOutcome)")
        }
        let paidDidRefresh = await paidFixture.authRecovery.didRefresh
        XCTAssertTrue(paidDidRefresh)
        XCTAssertEqual(paidFixture.startedTurns.count, 2, "Paid turn must replay once after managed-auth refresh")
    }

    func testProviderSwitchFirstStartAuthRejectionThenManagedReplayConfirmsExactlyOnce() async throws {
        let fixture = try await makeFixture(rejectFirstNativeStartForAuth: true)
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let session = fixture.session
        session.selectedModelRaw = await MainActor.run { fixture.viewModel.defaultModelRaw(for: .codexExec) }
        let request = AgentChatItem.user("retained source history", sequenceIndex: 0)
        let turn = AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
        let payload = try SavedProviderHandover.history(of: AgentTranscript(turns: [turn]))
        session.pendingHandoff = .init(payload: payload, createdAt: Date(), providerSwitchDelivery: .ready)
        let savedDeliveries = OSAllocatedUnfairLock<[AgentProviderSwitchDelivery?]>(initialState: [])
        let saveURL = FileManager.default.temporaryDirectory.appendingPathComponent("provider-switch-auth-\(UUID().uuidString).json")
        await installSessionSaver(on: fixture.viewModel) { saved, _, _ in
            savedDeliveries.withLock { $0.append(saved.pendingHandoffProviderSwitchDelivery) }
            return saveURL
        }
        guard case let .success(.some(preparation)) = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: session, input: "ordinary destination input") else {
            return XCTFail("The first ordinary input must admit the ready carrier")
        }
        let messages = await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(preparation, session: session, stopFence: .init(session: session))
        let text = try XCTUnwrap(messages?.initial)
        XCTAssertEqual(savedDeliveries.withLock { $0 }, [.sending], "Sending must be saved before either physical attempt")
        XCTAssertEqual(session.pendingHandoff.providerSwitchDelivery, .sending)
        XCTAssertTrue(session.pendingHandoff.isStagedForSend)
        session.beginRunAttempt(source: "test.providerSwitch.auth.firstStartRejected")

        let outcome = await fixture.coordinator.test_sendCodexNativeMessage(session: session, ownership: session.activeRunOwnership ?? session.beginRunAttempt(source: "test.codex.send"), text: text, attachments: [])

        guard case .sent = outcome else { return XCTFail("Existing managed-auth recovery must accept the replay: \(outcome)") }
        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh, "The first physical start must reject auth and drive the real recovery path")
        try assertReplayUsedFreshController(fixture)
        XCTAssertEqual(fixture.startedTurns.count, 2)
        let rejected = try XCTUnwrap(fixture.startedTurns.first)
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(rejected, userContent: text)
        XCTAssertTrue(rejected.hasPrefix(text + "\n\n"))
        // A rejected start never acknowledged its optional supplement. Recovery keeps the exact
        // carrier/input baseline without promoting that unaccepted claim into replay authority.
        XCTAssertEqual(Array(replay.utf8), Array(text.utf8))
        MonitorSupplementAssertions.assertCarriesNoSupplement(replay)
        XCTAssertTrue(replay.contains(payload))
        try await AsyncTestWait.waitUntil("provider switch managed-auth replay clear save") {
            savedDeliveries.withLock { $0.contains { $0 == nil } }
        }
        XCTAssertEqual(session.pendingHandoff, .init())
        XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.reason == "providerSwitch" }, "Delivery adds nothing to the chat")
        guard case .success(nil) = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(session: session, input: "next ordinary input") else {
            return XCTFail("Positive native replay must remove the handover's next-input blocker")
        }
    }

    func testAuthRecoveryReplayOfSettledAutoWakeUsesExactAcceptedEnvelope() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let wakeID = try prepareAutoWake(fixture)
        fixture.session.beginRunAttempt(source: "test.codex.auth.autowake")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "",
            attachments: []
        )

        let original = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertFalse(original.isEmpty)
        XCTAssertEqual(MonitorSupplementAssertions.fragmentCount(in: original), 1)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "the accepted wake must be settled")
        XCTAssertEqual(
            fixture.session.codexPendingAuthRetryTurn?.monitoringDispatchID?.autoWakeID,
            wakeID
        )

        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "external auth is active",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        XCTAssertEqual(fixture.startedTurns.count, 2)
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertFalse(replay.isEmpty)
        XCTAssertEqual(replay, original, "the settled wake must replay its exact accepted envelope")
        XCTAssertEqual(
            fixture.session.items.count(where: { $0.id == wakeID }),
            1,
            "accepted auth replay reattaches bytes but is not a second marker producer"
        )
    }

    func testAuthRecoveryReplayRefusesAcceptedManagedMetadataWithoutLiveGrant() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        _ = try prepareAutoWake(fixture)
        fixture.session.beginRunAttempt(source: "test.codex.auth.managed-metadata")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
        XCTAssertEqual(fixture.startedTurns.count, 1)
        var retry = try XCTUnwrap(fixture.session.codexPendingAuthRetryTurn)
        var claim = try XCTUnwrap(retry.monitoringClaim)
        let delivered = try XCTUnwrap(claim.passive?.receipt.deliveredStatuses.first)
        // The adapter fixture publishes presentation only, not a live authority grant. Attach the
        // exact rendered row requirement to distinguish the real replay fence from epoch-only reuse.
        claim.managedMetadataRequirements = [.init(reference: delivered.reference, target: delivered.targetEndpoint)]
        retry.monitoringClaim = claim
        fixture.session.codexPendingAuthRetryTurn = retry
        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(message: "external auth is active", willRetry: false, threadID: nil, turnID: nil, itemID: nil)),
            session: fixture.session, sourceController: fixture.controller
        )
        let refreshed = await fixture.authRecovery.didRefresh
        XCTAssertTrue(refreshed)
        XCTAssertEqual(fixture.startedTurns.count, 1, "accepted managed bytes still need live Manage at auth replay")
    }

    func testProviderSwitchAdmissionAndPhysicalDispatchPreserveRequiredOverseerMessageOccurrence() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        session.selectedModelRaw = await MainActor.run { fixture.viewModel.defaultModelRaw(for: .codexExec) }
        let observer = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let t1 = DomainAgentSessionLinkEndpointIdentity(
            windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let t2 = DomainAgentSessionLinkEndpointIdentity(
            windowID: 3, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let r1 = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        let r2 = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: observer.sessionID,
            linkSetRevision: 1,
            items: [
                .init(targetSessionID: t1.sessionID, displayName: "T1", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: r1),
                .init(targetSessionID: t2.sessionID, displayName: "T2", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: r2)
            ]
        )
        fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(inventory, to: observer)
        var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer)
        reducer.setAutoWakeLanes([
            .init(reference: r1, targetEndpoint: t1, targetSessionID: t1.sessionID, isEffectivelySelected: false),
            .init(reference: r2, targetEndpoint: t2, targetSessionID: t2.sessionID, isEffectivelySelected: false)
        ])
        reducer.enable(
            samples: [
                .init(reference: r1, targetEndpoint: t1, targetSessionID: t1.sessionID, displayName: "T1", status: .idle, idleForSend: true),
                .init(reference: r2, targetEndpoint: t2, targetSessionID: t2.sessionID, displayName: "T2", status: .idle, idleForSend: true)
            ],
            linkSetRevision: 1
        )
        XCTAssertEqual(reducer.enqueueOverseerMessage(reference: r1, sourceEndpoint: t1, linkSetRevision: 1, body: String(repeating: "a", count: 50)), .accepted)
        XCTAssertEqual(reducer.enqueueOverseerMessage(reference: r2, sourceEndpoint: t2, linkSetRevision: 1, body: String(repeating: "B", count: 2000)), .accepted)
        let snap = reducer.snapshot
        let requiredMessage = try XCTUnwrap(snap.overseerMessages.last)

        // Stage a ready provider-switch handover.
        let request = AgentChatItem.user("retained source history", sequenceIndex: 0)
        let turn = AgentTranscriptTurn(request: .init(from: request), responseSpans: [], conclusionActivityID: nil, terminalState: .completed, startedAt: request.timestamp, completedAt: request.timestamp)
        let payload = try SavedProviderHandover.history(of: AgentTranscript(turns: [turn]))
        session.pendingHandoff = .init(payload: payload, createdAt: Date(), providerSwitchDelivery: .ready)
        let saveURL = FileManager.default.temporaryDirectory.appendingPathComponent("provider-switch-msg-\(UUID().uuidString).json")
        await installSessionSaver(on: fixture.viewModel) { _, _, _ in saveURL }

        // Publish and take ownership on the same actor turn, before the automatic producer runs.
        fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(snap, to: observer)
        session.oversight.pendingAutoWake?.task?.cancel()
        // Reserve a message-required wake specifically targeting the second message occurrence.
        let wakeID = UUID()
        let attempt = AgentSessionLinkAutoWakeAttempt(
            wakeID: wakeID,
            observerEndpoint: observer,
            queueEpoch: snap.queueEpoch,
            queueRevision: snap.queueRevision,
            wakeFingerprint: snap.wakeEligibilityFingerprint,
            admissionBasis: .purposefulOverseerMessage(requiredMessage.occurrence),
            attemptedFingerprint: nil,
            physicalOutcome: .notAttempted,
            phase: .preparingDispatch,
            task: nil
        )
        session.oversight.pendingAutoWake = attempt

        let admission = await fixture.viewModel.test_linkExecution.providerSwitchSendAdmission(
            session: session,
            input: "",
            autoWakeID: wakeID
        )
        guard case let .success(.some(preparation)) = admission else {
            return XCTFail("Expected required-occurrence provider-switch admission to succeed, got \(admission)")
        }
        let messages = await fixture.viewModel.test_linkExecution.prepareProviderSwitchHandoverForSend(
            preparation,
            session: session,
            stopFence: .init(session: session)
        )
        XCTAssertNotNil(messages, "Expected handover preparation to stay current for required occurrence")

        // Physical dispatch admission must also compute the instructions digest with the exact required occurrence.
        session.installRunID(UUID())
        session.beginRunAttempt(source: "test.providerSwitch.requiredMessage")
        let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(
            for: session,
            dispatchID: .autoWake(wakeID: wakeID)
        ))
        XCTAssertEqual(claim.overseerMessage?.occurrence, requiredMessage.occurrence)
        XCTAssertTrue(
            fixture.viewModel.test_linkExecution.agentSessionLinkAcquirePhysicalDispatch(
                for: session,
                dispatchID: .autoWake(wakeID: wakeID)
            ),
            "physical dispatch admission must match instructions digest for the required overseer message occurrence"
        )
        XCTAssertEqual(session.oversight.pendingAutoWake?.phase, .dispatching)
    }

    func testAuthRecoveryReplayAllowsMessageOnlyAcceptedClaimWithLiveProofAndRefusesWhenRevoked() async throws {
        // 1. Legitimate message-only accepted claim (no managedMetadataRequirements) obtains proof and replays intact.
        do {
            let fixture = try await makeFixture()
            let observer = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.session.tabID))
            let target = DomainAgentSessionLinkEndpointIdentity(
                windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
            let inventory = AgentSessionLinkPromptInventory(
                observerSessionID: observer.sessionID,
                linkSetRevision: 1,
                items: [.init(targetSessionID: target.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: ref)]
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(inventory, to: observer)
            await fixture.inventory.republishCurrentCodexCatalog()
            var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer)
            reducer.enable(
                samples: [.init(reference: ref, targetEndpoint: target, targetSessionID: target.sessionID, displayName: "Worker", status: .idle, idleForSend: true)],
                linkSetRevision: 1
            )
            XCTAssertEqual(
                reducer.enqueueOverseerMessage(reference: ref, sourceEndpoint: target, linkSetRevision: 1, body: "Substantive message for replay"),
                .accepted
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: observer)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }

            fixture.session.beginRunAttempt(source: "test.codex.auth.message-only-replay")
            _ = await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session,
                ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
                text: "ordinary prompt",
                attachments: []
            )
            let original = try XCTUnwrap(fixture.startedTurns.last)
            XCTAssertTrue(original.contains("Substantive message for replay"))
            let acceptedClaim = try XCTUnwrap(fixture.session.codexPendingAuthRetryTurn?.monitoringClaim)
            XCTAssertNotNil(acceptedClaim.overseerMessage)
            XCTAssertTrue(acceptedClaim.managedMetadataRequirements.isEmpty, "test must cover message-only claim without managed metadata")

            await fixture.coordinator.test_handleCodexNativeEvent(
                .errorNotification(.init(message: "external auth is active", willRetry: false, threadID: nil, turnID: nil, itemID: nil)),
                session: fixture.session,
                sourceController: fixture.controller
            )
            XCTAssertEqual(fixture.startedTurns.count, 2)
            let replay = try XCTUnwrap(fixture.startedTurns.last)
            XCTAssertEqual(replay, original, "authorized message-only accepted claim must obtain proof and replay intact")
            XCTAssertTrue(replay.contains("Substantive message for replay"))
        }

        // 2. Same message-only accepted claim when live proof fails strips the message cleanly on ordinary replay.
        do {
            let fixture = try await makeFixture()
            let observer = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.session.tabID))
            let target = DomainAgentSessionLinkEndpointIdentity(
                windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let ref = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
            let inventory = AgentSessionLinkPromptInventory(
                observerSessionID: observer.sessionID,
                linkSetRevision: 1,
                items: [.init(targetSessionID: target.sessionID, displayName: "Worker", capabilityNames: ["poll", "wait", "read", "send_when_idle", "manage"], reference: ref)]
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(inventory, to: observer)
            await fixture.inventory.republishCurrentCodexCatalog()
            var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer)
            reducer.enable(
                samples: [.init(reference: ref, targetEndpoint: target, targetSessionID: target.sessionID, displayName: "Worker", status: .idle, idleForSend: true)],
                linkSetRevision: 1
            )
            XCTAssertEqual(
                reducer.enqueueOverseerMessage(reference: ref, sourceEndpoint: target, linkSetRevision: 1, body: "Revoked message for replay"),
                .accepted
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: observer)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkOverseerMessageProof = { $0.fixtureWithdrawal }

            fixture.session.beginRunAttempt(source: "test.codex.auth.message-revoked-replay")
            _ = await fixture.coordinator.test_sendCodexNativeMessage(
                session: fixture.session,
                ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
                text: "ordinary prompt",
                attachments: []
            )
            XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains("Revoked message for replay"))

            // Revoke live proof before auth recovery replay.
            fixture.viewModel.test_linkExecution.test_agentSessionLinkOverseerMessageProof = { _ in nil }
            await fixture.coordinator.test_handleCodexNativeEvent(
                .errorNotification(.init(message: "external auth is active", willRetry: false, threadID: nil, turnID: nil, itemID: nil)),
                session: fixture.session,
                sourceController: fixture.controller
            )
            XCTAssertEqual(fixture.startedTurns.count, 2)
            let replay = try XCTUnwrap(fixture.startedTurns.last)
            XCTAssertFalse(replay.contains("Revoked message for replay"), "unauthorized message must be stripped on ordinary replay")
            XCTAssertTrue(replay.contains("ordinary prompt"))
        }
    }

    func testAuthRecoveryReplayOfSettledAutoWakeRefusesWhenPromptContextIsWithheld() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        _ = try prepareAutoWake(fixture)
        fixture.session.beginRunAttempt(source: "test.codex.auth.autowake.withheld")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "",
            attachments: []
        )
        XCTAssertEqual(fixture.startedTurns.count, 1)

        let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        _ = fixture.viewModel.test_linkExecution.agentSessionLinkWithholdPromptInventory(for: endpoint)
        await fixture.inventory.publishCodex(revision: 2, targetCount: 0)

        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "external auth is active",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh, "managed-auth recovery must reach its replay fence")
        XCTAssertEqual(
            fixture.startedTurns.count,
            1,
            "invalid AutoWake authority must not make a second provider call"
        )
    }

    func testAuthRecoveryAcceptedBaselineReplayLeavesNewCorrectionOwedForFreshTurn() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
        addTeardownBlock { await input.cleanup() }
        var proofCalls = 0
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
            proofCalls += 1
            return await input.bridge.proveLocalInputRead(decoration, observer: input.observer)
        }
        fixture.session.beginRunAttempt(source: "test.auth.acceptedBaseline")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "BASELINE-ONLY", attachments: [])
        let original = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertFalse(original.contains("<user_input"))
        XCTAssertNil(fixture.session.codexPendingAuthRetryTurn?.monitoringClaim?.localInput)
        let acceptedProofCalls = proofCalls

        // This is new retained composer input AFTER acceptance, not the already-consumed offer.
        await input.correction("FRESH-OWED-CORRECTION")
        let inventory = try XCTUnwrap(input.host.publishedPromptInventories[input.observer.sessionID])
        let snapshot = try XCTUnwrap(input.host.publishedPassiveNoticesByEndpoint[input.observer])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let owed = try XCTUnwrap(input.bridge.localInputDecoration(observer: input.observer, inventory: inventory, baseline: baseline))
        let range = try XCTUnwrap(owed.requirements.first?.offer.range)
        XCTAssertEqual(range.capturedFrontier, 0)
        XCTAssertEqual(range.throughOrdinal, 1)

        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(message: "external auth is active", willRetry: false, threadID: nil, turnID: nil, itemID: nil)),
            session: fixture.session, sourceController: fixture.controller
        )
        XCTAssertEqual(fixture.startedTurns.count, 2)
        try assertReplayUsedFreshController(fixture)
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(Array(replay.utf8), Array(original.utf8), "accepted replay must use the original baseline bytes")
        XCTAssertFalse(replay.contains("FRESH-OWED-CORRECTION"))
        XCTAssertEqual(proofCalls, acceptedProofCalls, "accepted replay must not perform another Read proof")
        XCTAssertEqual(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore.test_pendingClaimCount(observerSessionID: fixture.sessionID), 0, "accepted replay must not mint a fresh claim")
        let stillOwed = input.bridge.localInputDecoration(observer: input.observer, inventory: inventory, baseline: baseline)
        XCTAssertEqual(stillOwed?.requirements.first?.offer.range, range, "accepted replay must not advance the disclosure frontier")
        let replayFrontier = stillOwed?.requirements.first?.offer.range.capturedFrontier
        print("OVERSIGHT_ACCEPTED_REPLAY baselineBytes=\(original.utf8.count) replayBytes=\(replay.utf8.count) readProofs=\(acceptedProofCalls)->\(proofCalls) frontier=\(range.capturedFrontier)->\(String(describing: replayFrontier)) through=\(range.throughOrdinal)")

        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.auth.independentFreshTurn")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "independently permitted fresh turn", attachments: [])
        let fresh = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertTrue(fresh.contains("FRESH-OWED-CORRECTION"))
        XCTAssertEqual(proofCalls, acceptedProofCalls + 1)
        try input.assertConsumed()
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.auth.afterFreshTurn")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "later permitted turn", attachments: [])
        XCTAssertFalse(try XCTUnwrap(fixture.startedTurns.last).contains("FRESH-OWED-CORRECTION"))
        XCTAssertEqual(proofCalls, acceptedProofCalls + 1)
    }

    func testAuthRecoveryReplayDoesNotUpgradeFreshOwedLocalInput() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
        addTeardownBlock { await input.cleanup() }
        var proofCalls = 0
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
            proofCalls += 1
            return await input.bridge.proveLocalInputRead(decoration, observer: input.observer)
        }
        await input.correction("ORIGINAL-ACCEPTED-CORRECTION")
        fixture.session.beginRunAttempt(source: "test.codex.auth.freshLocalInput")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "auth turn", attachments: [])
        let original = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(fixture.startedTurns.count, 1)
        XCTAssertTrue(original.contains("ORIGINAL-ACCEPTED-CORRECTION"))
        XCTAssertEqual(proofCalls, 1)
        let accepted = try XCTUnwrap(fixture.session.codexPendingAuthRetryTurn?.monitoringClaim)
        XCTAssertNil(accepted.localInput)
        let baseline = AgentSessionLinkPromptComposer.decorated("auth turn", with: accepted)
        try input.assertConsumed()
        await input.correction("FRESH-OWED-CORRECTION")
        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "stream error: unexpected status 401 Unauthorized from api.openai.com/v1/responses",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session, sourceController: fixture.controller
        )
        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh)
        XCTAssertEqual(fixture.startedTurns.count, 2)
        try assertReplayUsedFreshController(fixture)
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(replay, baseline, "accepted auth replay must retain its exact baseline only")
        XCTAssertEqual(Array(replay.utf8), Array(baseline.utf8))
        XCTAssertFalse(replay.contains("ORIGINAL-ACCEPTED-CORRECTION"))
        XCTAssertFalse(replay.contains("FRESH-OWED-CORRECTION"))
        XCTAssertEqual(proofCalls, 1, "accepted replay must not prove or upgrade a fresh optional offer")
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
        print("OVERSIGHT_VERA_REPLAY originalBytes=\(original.utf8.count) acceptedBaselineBytes=\(baseline.utf8.count) replayBytes=\(replay.utf8.count) readProofs=1->\(proofCalls)")
    }

    func testAuthRecoveryReplayPreservesTheAlreadyAcknowledgedSupplement() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.auth")
        var proofCalls = 0
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputDecoration = { rendered in
            .init(fragment: rendered.fragment + "\n<user_input>withheld optional text</user_input>", markupDeltaBytes: 49, requirements: [])
        }
        fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { _ in
            proofCalls += 1
            return false
        }
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "auth turn",
            attachments: []
        )
        let original = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(original, userContent: "auth turn")
        XCTAssertEqual(proofCalls, 1)
        XCTAssertFalse(original.contains("withheld optional text"))
        XCTAssertNil(fixture.session.codexPendingAuthRetryTurn?.monitoringClaim?.localInput)

        // The provider accepted the dispatch, then failed it with an auth-classified error. Managed
        // recovery replays the same turn; without the acknowledged claim it would ship bare text and
        // the revision would be lost forever, because no later turn owes it again.
        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "stream error: unexpected status 401 Unauthorized from api.openai.com/v1/responses",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh, "the recovery path must have run")
        XCTAssertEqual(fixture.startedTurns.count, 2, "the turn must have been replayed")
        try assertReplayUsedFreshController(fixture)
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(replay, original, "the replay must be byte-identical to the accepted dispatch")
        XCTAssertEqual(proofCalls, 1, "accepted baseline replay never proves or upgrades optional data")
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(replay, userContent: "auth turn")
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testAuthRecoveryReplayDoesNotResurrectAcceptedInventoryWhilePromptContextIsWithheld() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.auth.withheld")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "withheld turn",
            attachments: []
        )
        try MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            XCTUnwrap(fixture.startedTurns.last),
            userContent: "withheld turn"
        )

        let endpoint = try AgentSessionLinkEndpointTestSupport.endpointOnSessionActor(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        let hold = fixture.viewModel.test_linkExecution.agentSessionLinkWithholdPromptInventory(for: endpoint)
        await fixture.inventory.publishCodex(revision: 2, targetCount: 0)

        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "external auth is active",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        XCTAssertEqual(fixture.startedTurns.count, 2, "the turn must have been replayed")
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(replay, "withheld turn")
        MonitorSupplementAssertions.assertCarriesNoSupplement(replay)

        fixture.viewModel.test_linkExecution.agentSessionLinkReleasePromptInventoryHold(
            hold,
            for: endpoint,
            publishing: AgentSessionLinkPromptInventory(
                observerSessionID: fixture.sessionID,
                linkSetRevision: 2,
                items: []
            )
        )
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.auth.withheld.after")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "later turn",
            attachments: []
        )
        let later = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(later, userContent: "later turn")
        XCTAssertTrue(later.contains("status=\"ended\""), "the closing notice must remain owed")
    }

    func testAuthRecoveryReplayViaServerRequestIssuePreservesTheSupplement() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.auth.issue")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "issue turn",
            attachments: []
        )
        let original = try XCTUnwrap(fixture.startedTurns.last)

        await fixture.coordinator.test_handleCodexNativeEvent(
            .serverRequestIssue(.init(
                requestID: .string("req-1"),
                method: "account/chatgptAuthTokens/refresh",
                kind: .authTokensRefreshFailed,
                message: "account/chatgptAuthTokens/refresh failed"
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh)
        XCTAssertEqual(fixture.startedTurns.count, 2)
        try assertReplayUsedFreshController(fixture)
        XCTAssertEqual(try XCTUnwrap(fixture.startedTurns.last), original)
        try MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            XCTUnwrap(fixture.startedTurns.last),
            userContent: "issue turn"
        )
    }

    func testAuthRecoveryReplayLeavesChangedMembershipOwedForFreshTurn() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        fixture.session.beginRunAttempt(source: "test.codex.auth.churn")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "churn turn",
            attachments: []
        )
        XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains("count=\"1\""))

        // A monitor is added while the failed turn is being recovered.
        await fixture.inventory.publishCodex(revision: 2, targetCount: 3)
        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "external auth is active",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        XCTAssertEqual(fixture.startedTurns.count, 2)
        try assertReplayUsedFreshController(fixture)
        let replay = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(replay, "churn turn", "changed authority must not resurrect the accepted fragment or mint a fresh claim")
        MonitorSupplementAssertions.assertCarriesNoSupplement(replay)
        XCTAssertEqual(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore.test_pendingClaimCount(observerSessionID: fixture.sessionID), 0)
        XCTAssertEqual(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore.test_lastAcceptedRevision(observerSessionID: fixture.sessionID), 1)

        // Recovery cannot acknowledge a new revision; a separately permitted fresh turn owns it.
        fixture.session.runState = .idle
        fixture.session.beginRunAttempt(source: "test.codex.auth.after")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "later turn",
            attachments: []
        )
        let fresh = try XCTUnwrap(fixture.startedTurns.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(fresh, userContent: "later turn")
        XCTAssertTrue(fresh.contains("count=\"3\""))
    }

    /// Regression: managed-auth replay classifies by reserved dispatch-ID *family*, never by a parsed
    /// wake.
    ///
    /// `lane.autowake:<UUID>:<epoch>` is the historical spelling: reserved family, no parseable wake.
    /// If this branch asked `autoWakeID != nil` instead of `isAutoWakeFamily`, that value would read
    /// as an ordinary dispatch and fall into the ordinary replay branch that may ship raw stored text.
    /// A settled wake is already spent; the only thing it
    /// may ever replay is the exact fragment that was accepted, and an identity that cannot be matched
    /// to that fragment must refuse instead of composing a new turn.
    ///
    /// Membership churns mid-recovery on purpose: the ordinary branch would then have something to
    /// say, so reaching the provider at all is the failure this pins down.
    func testAuthRecoveryReplayRefusesAMalformedReservedFamilyMonitoringIdentity() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let wakeID = try prepareAutoWake(fixture)
        fixture.session.beginRunAttempt(source: "test.codex.auth.autowake.malformed")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(
            session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"),
            text: "",
            attachments: []
        )
        let accepted = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertEqual(fixture.startedTurns.count, 1)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "the accepted wake must be settled")
        XCTAssertEqual(
            fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore
                .test_lastAcceptedRevision(observerSessionID: fixture.sessionID),
            1
        )

        // Only the stored replay identity is corrupted. The accepted claim itself stays valid, so the
        // refusal can only come from the identity no longer matching it.
        let malformed = AgentSessionLinkPromptDispatchID(
            rawValue: "lane.autowake:\(wakeID.uuidString):3"
        )
        XCTAssertTrue(malformed.isAutoWakeFamily)
        XCTAssertNil(malformed.autoWakeID, "the fixture must be malformed, not a current wake identity")
        var replayTurn = try XCTUnwrap(fixture.session.codexPendingAuthRetryTurn)
        replayTurn.monitoringDispatchID = malformed
        fixture.session.codexPendingAuthRetryTurn = replayTurn

        await fixture.inventory.publishCodex(revision: 2, targetCount: 3)
        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(
                message: "external auth is active",
                willRetry: false,
                threadID: nil,
                turnID: nil,
                itemID: nil
            )),
            session: fixture.session,
            sourceController: fixture.controller
        )

        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh, "recovery must reach the replay fence rather than stopping before it")
        XCTAssertEqual(
            fixture.startedTurns,
            [accepted],
            "a malformed reserved-family identity must make no second provider call and ship no raw text"
        )
        XCTAssertEqual(
            fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore
                .test_pendingClaimCount(observerSessionID: fixture.sessionID),
            0,
            "the refused replay must not mint a fresh lane claim"
        )
        XCTAssertEqual(
            fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore
                .test_lastAcceptedRevision(observerSessionID: fixture.sessionID),
            1,
            "the refused replay must not acknowledge the membership it never delivered"
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a refusal must not resurrect wake state either"
        )
        // Recovery reports refusal rather than success, so the status a dispatched replay would have
        // installed is never reached. The run's terminal handling belongs to the caller and is
        // deliberately not asserted here.
        XCTAssertNotEqual(
            fixture.session.runningStatusText,
            "Waiting for response\u{2026}",
            "a refused replay must not report the success status a dispatched one sets"
        )
    }
}

// MARK: - Claude native, headless, and continuation adapters

/// Non-Codex dispatch adapters driven through the real runners.
@AgentSessionActor
final class AgentSessionLinkNativeAndHeadlessPromptAdapterTests: XCTestCase {
    private var retained: [AgentModeViewModel] = []

    override func tearDown() async throws {
        retained.removeAll()
        try await super.tearDown()
    }

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let sessionID: UUID
        let tabID: UUID
        let inventory: MonitorInventoryPublisher
        /// Retained: the view model holds its workspace manager weakly.
        let workspaceManager: WorkspaceManagerViewModel
        let mcpServer: MCPServerViewModel?
    }

    private func makeFixture(
        agent: AgentProviderKind,
        claudeController: MonitorFakeNativeController? = nil,
        replacementClaudeController: MonitorFakeNativeController? = nil,
        codexController: MonitorFakeCodexController? = nil,
        acpProvider: AgentSessionLinkCapturingACPProvider? = nil,
        withMCPServer: Bool = false,
        connectionPolicyInstaller: AgentModeViewModel.ConnectionPolicyInstaller? = nil,
        mcpServerEnabler: @escaping AgentModeViewModel.MCPServerEnabler = { true }
    ) async throws -> Fixture {
        let tabID = UUID()
        var claudeControllers = [claudeController, replacementClaudeController].compactMap(\.self)
        let claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory = { _, _, _, _ in
            claudeControllers.count > 1
                ? claudeControllers.removeFirst()
                : claudeControllers.first ?? MonitorFakeNativeController()
        }
        let acpProviderFactory: AgentModeViewModel.ACPProviderFactory = { agent, modelString in
            if let acpProvider { return acpProvider }
            return try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: modelString)
        }
        let resolvedPolicyInstaller: AgentModeViewModel.ConnectionPolicyInstaller = connectionPolicyInstaller
            ?? { _, _, _, _, _, _, _, _, _, _, _, _, _ in }
        let saver: AgentModeViewModel.AgentSessionSaver = { _, _, _ in
            URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString).json")
        }
        let (viewModel, manager, mcpServer) = await { @MainActor () async -> (AgentModeViewModel, WorkspaceManagerViewModel, MCPServerViewModel?) in
            // A real run resolves its workspace before it reaches a provider, so the runner-level suites
            // need the same live workspace wiring the cross-session send suite uses.
            let workspaceFiles = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
            )
            let aiQueriesService = AIQueriesService(keyManager: keyManager)
            let apiSettings = APISettingsViewModel(
                aiQueriesService: aiQueriesService,
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: workspaceFiles,
                apiSettingsViewModel: apiSettings,
                windowID: -1,
                settingsManager: WindowSettingsManager(windowID: -1)
            )
            // Join the prompt's actual constructor-owned refresh, which reloads stored settings
            // even when APISettingsViewModel's separate initial load is disabled.
            await prompt.awaitInitialModelRefreshCompletion()
            apiSettings.isClaudeCodeConnected = agent == .claudeCode
            apiSettings.isCodexConnected = agent == .codexExec
            apiSettings.isOpenCodeConnected = agent == .openCode
            let manager = WorkspaceManagerViewModel(
                fileManager: workspaceFiles,
                promptViewModel: prompt,
                performInitialWorkspaceActivation: false
            )
            let workspace = WorkspaceModel(
                name: "Oversee prompt adapters",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: tabID)],
                activeComposeTabID: tabID
            )
            manager.workspaces = [workspace]
            manager.activeWorkspace = workspace

            let mcpServer: MCPServerViewModel? = if withMCPServer {
                MCPServerViewModel(
                    service: MCPService(
                        hostBootstrapOperation: {},
                        controllerStartOperation: {},
                        controllerFullShutdownOperation: {}
                    ),
                    promptVM: prompt,
                    oracleVM: OracleViewModel(
                        aiQueriesService: aiQueriesService,
                        promptViewModel: prompt,
                        workspaceManager: manager,
                        chatData: ChatDataService()
                    ),
                    workspaceManager: manager,
                    windowID: 1,
                    workspaceSearch: { _, _, _, _, _, _, _, _, _, _, _, _, _, _ in
                        throw MCPError.internalError("search is not used by route removal tests")
                    },
                    ensureGitDataRootLoaded: { _, _ in
                        throw MCPError.internalError("Git-data loading is not used by route removal tests")
                    }
                )
            } else {
                nil
            }

            let viewModel = AgentModeViewModel(
                testWindowID: 1,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    if let codexController {
                        return codexController
                    }
                    return LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                // A session may recycle a pre-seeded fake when its launch metadata is absent.
                // Never let that replacement fall through to the real provider factory.
                claudeControllerFactory: claudeControllerFactory,
                acpProviderFactory: acpProviderFactory,
                connectionPolicyInstaller: resolvedPolicyInstaller,
                mcpServerEnabler: mcpServerEnabler,
                testMCPServer: mcpServer,
                testPromptManager: prompt,
                testWorkspaceManager: manager
            )
            viewModel.test_setCurrentTabIDOverride(tabID)
            viewModel.test_setAgentSessionSaver(saver)
            return (viewModel, manager, mcpServer)
        }()
        await viewModel.test_ensureRuntimeBootstrapped()
        viewModel.test_persistence.saver = { session, workspace, count in
            try await saver(session, workspace, count)
        }
        retained.append(viewModel)
        let session = await viewModel.session(for: tabID)
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        // Provider dispatch exercises an existing restored session, not first-save preparation.
        let sessionID = UUID()
        let binding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(binding)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The fixture must establish restoration before exercising provider dispatch."
        )
        return Fixture(
            viewModel: viewModel,
            session: session,
            sessionID: sessionID,
            tabID: tabID,
            inventory: MonitorInventoryPublisher(
                viewModel: viewModel,
                observerSessionID: sessionID,
                tabID: tabID
            ),
            workspaceManager: manager,
            mcpServer: mcpServer
        )
    }

    private func cancelWaitingInstructionForTest(_ session: AgentModeViewModel.TabSession) {
        session.instructionTimeoutTask?.cancel()
        session.instructionWait?.timeoutTask = nil
        let continuation = session.instructionContinuation
        session.instructionWait = nil

        session.waitingPrompt = nil
        continuation?.resume(throwing: CancellationError())
    }

    private func claudeRunIntent(
        for session: AgentModeViewModel.TabSession,
        source: String
    ) throws -> ClaudeNativeSessionIntent {
        let runID = try XCTUnwrap(session.runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: source)
        return .runAttempt(ownership: ownership, runID: runID)
    }

    // MARK: Claude native

    func testLocalInputClaudeLateReadRefusalKeepsBaselineAndSupersessionOrCancellationPreventsHandoff() async throws {
        for mode in ["revoked", "superseded", "cancel"] {
            let controller = MonitorFakeNativeController()
            let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let intent = try claudeRunIntent(for: fixture.session, source: "test.claude.localInput.\(mode)")
            let startup = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_ensureClaudeNativeSession(session: fixture.session, intent: intent)
            XCTAssertEqual(startup, .ready)
            let gate = TestReleaseFence(name: "Claude final optional Read \(mode)")
            var baseline: String?
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputDecoration = { rendered in
                baseline = rendered.fragment
                return .init(fragment: rendered.fragment + "\n<user_input>must not escape</user_input>", markupDeltaBytes: 49, requirements: [])
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { _ in
                await gate.enterAndWait()
                return false
            }
            let send = Task {
                await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
                    session: fixture.session, text: "existing task", attachments: [], intent: intent,
                    allowsCatalogRouteControllerRecovery: false
                )
            }
            defer { gate.release()
                send.cancel()
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            let before = await controller.sentMessages
            XCTAssertTrue(before.isEmpty)
            if mode == "superseded" {
                fixture.session.beginRunAttempt(source: "test.claude.successor")
            }
            if mode == "cancel" {
                send.cancel()
            }
            gate.release()
            _ = await send.value
            let sent = await controller.sentMessages
            if mode == "revoked" {
                let text = try XCTUnwrap(sent.first)
                XCTAssertEqual(sent.count, 1)
                XCTAssertTrue(try text.hasSuffix(XCTUnwrap(baseline)), "exact baseline survives failed optional Read")
                XCTAssertTrue(text.contains("existing task"))
                XCTAssertFalse(text.contains("must not escape"))
            } else {
                XCTAssertTrue(sent.isEmpty, "existing intent/task fence wins during proof")
            }
        }
    }

    func testLocalInputClaudeNativeAcceptanceAndRetainedSendFailureSettleProducerOnce() async throws {
        for fails in [false, true] {
            let controller = MonitorFakeNativeController()
            await controller.setFailSendAfterRecord(fails)
            await controller.setFinishEventsAfterSend(true)
            let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
            let session = fixture.session
            session.installLocalInputSeed(.init())
            let item = AgentChatItem.user("Retained native composer input", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(item)
            let token = session.registerLocalComposerCandidate(itemID: item.id, at: session.items.count - 1)
            let harness = await AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, sessionLinkHost: fixture.viewModel
            )
            let runner = ClaudeIntegratedAgentModeRunner(
                claudeCoordinator: fixture.viewModel.test_runtimeHost.claudeCoordinator, hooks: harness.hooks,
                terminalCommitBarrier: AgentRunTerminalCommitBarrier()
            )
            try await runner.startRun(
                tabID: fixture.tabID, session: session,
                origin: XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID)),
                initialUserMessage: item.text,
                initialMessageForRun: item.text, attachments: [],
                makeLease: { runID in harness.makeLease(runID: runID, tabID: fixture.tabID) },
                localComposerCandidate: token
            )
            await session.agentTask?.value
            let sent = await controller.sentMessages
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(session.items.first(where: { $0.id == item.id })?.userInputOrigin, .localComposer)
            XCTAssertEqual(session.localInputIndex.producedThrough, 1)
            XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
            XCTAssertFalse(session.settleLocalComposerOrigin(token, disposition: .retained))
        }
    }

    func testLocalComposerCodexTargetRetentionCompactionReachesClaudeCodeObserverOnce() async throws {
        let controller = MonitorFakeNativeController()
        let observer = try await makeFixture(agent: .claudeCode, claudeController: controller)
        observer.session.oversight.autoWakeOnUpdates = false
        observer.inventory.publish(revision: 1, targetCount: 1)
        let intent = try claudeRunIntent(for: observer.session, source: "test.retention.claude.observer")
        let startup = await observer.viewModel.test_runtimeHost.claudeCoordinator.test_ensureClaudeNativeSession(session: observer.session, intent: intent)
        XCTAssertEqual(startup, .ready)

        let codex = MonitorFakeCodexController(dispatches: MonitorCodexDispatchRecorder())
        let target = try await makeFixture(agent: .codexExec, codexController: codex)
        target.session.oversight.autoWakeOnUpdates = false
        // A real long transcript, not a large independent retained-input index. Hydration is over
        // before the grant baseline; validated composer refresh prunes the suffix during ingress.
        let history = (0 ..< 500).flatMap { turn in
            [
                AgentChatItem.user("Historical request \(turn)", sequenceIndex: turn * 2),
                AgentChatItem.assistant("Historical answer \(turn)", sequenceIndex: turn * 2 + 1)
            ]
        }
        XCTAssertGreaterThanOrEqual(history.count, 900)
        target.session.replaceItems(history)
        target.viewModel.test_refreshDerivedTranscriptState(target.session, reason: .manualRefresh)
        target.viewModel.test_refreshDerivedTranscriptState(target.session, reason: .manualRefresh)
        XCTAssertEqual(target.session.transcript.turns.count, 500)
        XCTAssertLessThan(target.session.items.count, history.count, "actual initial working-suffix pruning")
        let targetEndpoint = try XCTUnwrap(target.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: target.tabID))
        let observerEndpoint = try XCTUnwrap(observer.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: observer.tabID))
        let host = AgentSessionLinkRuntimeBridgeTests.FakeEndpointHost()
        func candidate(_ endpoint: DomainAgentSessionLinkEndpointIdentity, provider: String) -> AgentSessionLinkEndpointCandidate {
            let readiness: AgentSessionRestorationReadiness
            if let generation = endpoint.persistentBindingGeneration {
                let token = AgentSessionRestorationBindingToken(
                    bindingIdentity: AgentPersistentSessionBindingIdentity(
                        tabID: endpoint.tabID, sessionID: endpoint.sessionID, generation: generation
                    ),
                    bindingTransitionGeneration: endpoint.bindingTransitionGeneration
                )
                readiness = .authoritative(token, .persistedPayloadApplied)
            } else {
                readiness = .unbound
            }
            return .init(
                windowID: endpoint.windowID,
                workspaceID: endpoint.workspaceID,
                tabID: endpoint.tabID,
                sessionID: endpoint.sessionID,
                persistentBindingGeneration: endpoint.persistentBindingGeneration,
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
                isTopLevel: true,
                hasLoadedPersistedState: true,
                bindingTransitionInProgress: false,
                isClosing: false,
                isMCPControlled: false,
                isMCPOriginated: false,
                roleAllowsOutboundMonitoring: true,
                displayName: provider,
                providerDisplayName: provider,
                locationLabel: nil,
                restorationReadiness: readiness
            )
        }
        host.candidates = [candidate(observerEndpoint, provider: "Claude Code"), candidate(targetEndpoint, provider: "Codex CLI")]
        host.promptViewModel = observer.viewModel
        host.localInputSnapshotOverride = { endpoint, includeRecords in
            guard endpoint == targetEndpoint else { return nil }
            return target.viewModel.test_linkExecution.agentSessionLinkLocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock { @AgentSessionActor in
            let links = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observerEndpoint.sessionID)
            for link in links.items {
                await bridge.revokeLink(linkID: link.linkID, generation: link.generation)
            }
            target.session.agentTask?.cancel()
            target.session.codexEventTask?.cancel()
            await codex.shutdown()
            await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
            await bridge.test_settleProjections()
        }
        var tick: TimeInterval = 1000
        func status(_ value: DomainAgentSessionLinkStatus) async {
            tick += 1
            host.snapshotOverrides[target.sessionID] = .init(
                sessionID: target.sessionID, displayName: "Codex target", providerDisplayName: "Codex CLI",
                status: value, board: .empty, idleForSend: value == .idle, pendingInteractionKind: nil,
                latestVisibleAssistantPreview: "Completed.", visibleRowCount: Int(tick), lastActivityAt: Date(timeIntervalSince1970: tick)
            )
            host.fireObservation(for: target.sessionID)
            await bridge.test_settleProjections()
        }
        guard case .added = await bridge.addMonitorLink(observerSessionID: observer.sessionID, rawTargetSessionID: target.sessionID.uuidString)
        else { return XCTFail("exact Read grant must precede local input") }
        await status(.running)
        let initialSnapshot = try XCTUnwrap(target.viewModel.test_linkExecution.agentSessionLinkLocalInputSnapshot(for: targetEndpoint, includeRecords: true))
        XCTAssertEqual(initialSnapshot.producedThrough, 0)

        let workingBefore = Set(target.session.items.map(\.id))
        let marker = "LOCAL-COMPOSER-RETENTION-CORRECTION"
        let rawSubmitTarget = await MainActor.run { target.viewModel.makeComposerSubmitTarget(tabID: target.tabID, session: target.session) }
        let submitTarget = try XCTUnwrap(rawSubmitTarget)
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: submitTarget, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: marker)
        guard case let .claimed(claim) = await target.viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        else { return XCTFail("validated local composer must own ingress") }
        let submitted = await target.viewModel.executeComposerSubmitAttempt(text: marker, claim: claim, createAndActivateSessionTab: { nil })
        XCTAssertEqual(submitted, .submitted)
        try await AsyncTestWait.waitUntil("authentic Codex producer retained origin", timeout: 5) {
            target.session.items.contains { $0.text == marker && $0.userInputOrigin == .localComposer }
        }
        XCTAssertEqual(codex.startedTurns.count, 1, "actual native Codex physical start")
        // The last finished turn keeps its rows until the new turn ends.
        codex.emit(.turnStarted(turnID: "turn-1"))
        codex.emit(.assistantDelta("Answer to the correction"))
        codex.emit(.turnCompleted(turnID: "turn-1", status: .completed))
        try await AsyncTestWait.waitUntil("the old rows are trimmed", timeout: 10) {
            !workingBefore.isSubset(of: target.session.items.map(\.id))
        }
        let row = try XCTUnwrap(target.session.items.first { $0.text == marker })
        XCTAssertEqual(row.userInputOrigin, .localComposer)
        // Trimming can precede the rebuild that includes composer settlement.
        let session = target.session
        func logRetention(_ phase: String) {
            let request = session.transcript.turns.first { $0.request?.id == row.id }?.request
            let origin = request.map { $0.userInputOrigin?.rawValue ?? "nil" } ?? "missing"
            let current = AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: session)
            let applied = session.derivedTranscriptSyncState?.sourceItemsRevision
            print("LOCAL_INPUT_RETENTION_\(phase) current=\(current) origin=\(origin) pending=\(session.derivedTranscriptRefreshTask != nil) source_revision=\(session.sourceItemsRevision) applied_revision=\(applied.map(String.init) ?? "nil") transcript_revision=\(session.remoteTranscriptMutationRevision)")
        }
        logRetention("BEFORE")
        await target.viewModel.test_runtimeScope.observation.waitForBackgroundRefresh(of: session)
        logRetention("AFTER")
        XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: session))
        let after = try XCTUnwrap(target.viewModel.test_linkExecution.agentSessionLinkLocalInputSnapshot(for: targetEndpoint, includeRecords: true))
        let record = try XCTUnwrap(after.records.first { $0.itemID == row.id })
        XCTAssertEqual(record.ordinal, 1)
        let workingAfter = Set(target.session.items.map(\.id))
        let pruned = workingBefore.subtracting(workingAfter)
        XCTAssertFalse(pruned.isEmpty, "validated composer refresh must actually prune old mutable rows")
        // Working-source pruning is not canonical deletion: the previous request survives, too.
        let requests = target.session.transcript.turns.compactMap(\.request)
        XCTAssertTrue(requests.contains { pruned.contains($0.id) })
        let retained = try XCTUnwrap(requests.first { $0.id == row.id })
        XCTAssertEqual(retained.userInputOrigin, .localComposer)
        XCTAssertEqual(retained.text, marker)
        XCTAssertEqual(after.epoch, initialSnapshot.epoch, "ordinary retention must preserve the grant's index incarnation")
        XCTAssertEqual(after.producedThrough, initialSnapshot.producedThrough + 1)
        await status(.idle)
        let inventory = try XCTUnwrap(host.publishedPromptInventories[observer.sessionID])
        let passive = try XCTUnwrap(host.publishedPassiveNoticesByEndpoint[observerEndpoint])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: passive))
        let offered = bridge.localInputDecoration(observer: observerEndpoint, inventory: inventory, baseline: baseline)
        // Do not unwrap here: the known-bad retention reset loses the offer, but the regression
        // must continue all the way through the actual Claude Code physical-send boundary.
        XCTAssertEqual(offered?.requirements.first?.offer.range.indexEpoch, initialSnapshot.epoch)
        XCTAssertEqual(offered?.requirements.first?.offer.range.capturedFrontier, 0)
        XCTAssertEqual(offered?.requirements.first?.offer.range.throughOrdinal, 1)
        XCTAssertEqual(offered?.requirements.first?.renderedRecords.first?.contentVersion, record.contentVersion)
        print("LOCAL_INPUT_RETENTION history_rows=\(history.count) pruned_rows=\(pruned.count) canonical_origin=\(retained.userInputOrigin?.rawValue ?? "nil") epoch_preserved=\(after.epoch == initialSnapshot.epoch) produced_before=\(initialSnapshot.producedThrough) produced_after=\(after.producedThrough) offered_after=\(offered?.requirements.count ?? 0)")

        var readCalls = 0
        observer.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
            readCalls += 1
            return await bridge.proveLocalInputRead(decoration, observer: observerEndpoint)
        }
        _ = await observer.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: observer.session, text: "existing observer task", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        let messages = await controller.sentMessages
        XCTAssertEqual(messages.count, 1)
        let sent = try XCTUnwrap(messages.first)
        XCTAssertTrue(sent.contains("<user_input at="))
        XCTAssertTrue(sent.contains(marker))
        XCTAssertFalse(sent.contains("user_inputs_omitted="))
        XCTAssertEqual(readCalls, 1, "real exact Read proof at physical Claude Code boundary")
        XCTAssertNil(bridge.localInputDecoration(observer: observerEndpoint, inventory: inventory, baseline: baseline), "frozen owed range consumed, not vacuous receipt removal")
        _ = await observer.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: observer.session, text: "next independent observer task", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        let later = await controller.sentMessages
        XCTAssertEqual(later.count, 2)
        XCTAssertFalse(try XCTUnwrap(later.last).contains(marker))
        XCTAssertEqual(readCalls, 1)
        MonitorSupplementAssertions.assertNotPersisted(in: observer.session)
        print("LOCAL_INPUT_RETENTION_TRANSPORT sends=\(later.count) read_proofs=\(readCalls) first_contains_input=\(sent.contains(marker)) second_contains_input=\(later.last?.contains(marker) ?? false)")

        // Genuine history replacement remains a new incarnation: a typed retained copy is not
        // a new composer event and cannot be caught up through the still-live Read grant.
        target.session.replaceItems([retained.toItem()])
        target.viewModel.test_refreshDerivedTranscriptState(target.session, reason: .manualRefresh)
        XCTAssertNotEqual(target.session.localInputIndex.epoch, after.epoch)
        await status(.running)
        await status(.idle)
        let replacementPassive = try XCTUnwrap(host.publishedPassiveNoticesByEndpoint[observerEndpoint])
        let replacementBaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: replacementPassive))
        XCTAssertNil(bridge.localInputDecoration(observer: observerEndpoint, inventory: inventory, baseline: replacementBaseline))
        _ = await observer.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: observer.session, text: "after genuine history replacement", attachments: [], intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        let replacementMessages = await controller.sentMessages
        XCTAssertEqual(replacementMessages.count, 3)
        XCTAssertFalse(try XCTUnwrap(replacementMessages.last).contains(marker))
        XCTAssertEqual(readCalls, 1)

        // The retained index can change epoch between lifecycle passes. A refresh must
        // establish the new baseline before the next local input, even without a switch.
        await status(.running)
        await status(.idle)
        let pending = try XCTUnwrap(host.publishedPassiveNoticesByEndpoint[observerEndpoint])
        let selected = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: pending))
        target.session.localInputIndex = AgentSessionLinkRetainedLocalInputIndex()
        observer.viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: observer.session)
        target.session.localInputIndex.settle(
            AgentChatItem.user("First input after epoch change", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        let next = bridge.localInputDecoration(observer: observerEndpoint, inventory: inventory, baseline: selected)
        XCTAssertEqual(next?.requirements.first?.offer.totalCount, 1)
    }

    func testRetentionPreservesCanonicalOnlyRecordsAndExactPendingProducerTokens() async throws {
        let fixture = try await makeFixture(agent: .codexExec)
        let session = fixture.session
        session.installLocalInputSeed(.init())
        let history = (0 ..< 500).flatMap { turn in
            [
                AgentChatItem.user("Older request \(turn)", sequenceIndex: turn * 2),
                AgentChatItem.assistant("Older answer \(turn)", sequenceIndex: turn * 2 + 1)
            ]
        }
        let a = AgentChatItem.user("canonical retained A", sequenceIndex: 1000)
        let b = AgentChatItem.user("pending retained B", sequenceIndex: 1001)
        session.appendItem(a)
        let tokenA = session.registerLocalComposerCandidate(itemID: a.id, at: 0)
        XCTAssertTrue(session.settleLocalComposerOrigin(tokenA, disposition: .retained))
        session.appendItem(b)
        let tokenB = session.registerLocalComposerCandidate(itemID: b.id, at: 1)
        session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: .empty, workingItems: history + session.items, terminalState: .idle,
            nextSequenceIndex: session.nextSequenceIndex,
            policy: .liveSession(hidePendingQuestionToolCall: false)
        )
        var seed = AgentSessionLinkRetainedLocalInputIndex.Seed(trackedIDs: [a.id])
        for request in session.transcript.turns.compactMap(\.request) {
            seed.append(request.toItem())
        }
        session.installLocalInputSeed(seed)
        let before = try XCTUnwrap(session.localInputIndex.snapshot)
        let original = try XCTUnwrap(before.records.first)
        session.setItemsSilentlyForRetentionCompaction([])
        XCTAssertTrue(session.items.isEmpty)
        XCTAssertTrue(Set(session.transcript.turns.compactMap(\.request).map(\.id)).isSuperset(of: [a.id, b.id]))
        let after = try XCTUnwrap(session.localInputIndex.snapshot)
        XCTAssertEqual(after.epoch, before.epoch)
        XCTAssertEqual(after.producedThrough, before.producedThrough)
        XCTAssertEqual(after.records.first?.ordinal, original.ordinal)
        XCTAssertEqual(after.records.first?.contentVersion, original.contentVersion)
        XCTAssertEqual(after.records.first?.content, original.content)
        XCTAssertNil(after.records.first?.sourcePosition)
        XCTAssertTrue(session.settleLocalComposerOrigin(tokenB, disposition: .retained))
        XCTAssertEqual(session.transcript.turns.first { $0.request?.id == b.id }?.request?.userInputOrigin, .localComposer)
        XCTAssertEqual(session.localInputIndex.producedThrough, 2)
        XCTAssertEqual(session.localInputIndex.records.map(\.itemID), [a.id, b.id])
        let settled = try XCTUnwrap(session.localInputIndex.snapshot)
        // Follow the production structural notification through an actual canonical refresh:
        // a genuinely compacted request must retain provenance and its original event identity.
        fixture.viewModel.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
        let compacted = try XCTUnwrap(session.transcript.turns.first { $0.request?.id == a.id })
        XCTAssertNotEqual(compacted.retentionTier, .full)
        XCTAssertEqual(compacted.request?.userInputOrigin, .localComposer)
        XCTAssertEqual(session.transcript.turns.first { $0.request?.id == b.id }?.request?.userInputOrigin, .localComposer)
        XCTAssertEqual(session.localInputIndex.epoch, settled.epoch)
        XCTAssertEqual(session.localInputIndex.producedThrough, settled.producedThrough)
        XCTAssertEqual(session.localInputIndex.records.map(\.ordinal), settled.records.map(\.ordinal))
        XCTAssertEqual(session.localInputIndex.records.map(\.contentVersion), settled.records.map(\.contentVersion))
        XCTAssertFalse(session.settleLocalComposerOrigin(tokenB, disposition: .retained))
        XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
    }

    func testCanonicalOnlyProducerRefusalsRetireTokenWithoutProducingInput() async {
        for mode in ["pending", "missing", "rolledBack"] {
            let session = AgentTabSession(tabID: UUID())
            let item = AgentChatItem.user("exact pending producer", sequenceIndex: 0)
            session.appendItem(item)
            let token = session.registerLocalComposerCandidate(itemID: item.id, at: 0)
            session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: .empty, workingItems: session.items, terminalState: .idle,
                nextSequenceIndex: session.nextSequenceIndex,
                policy: .liveSession(hidePendingQuestionToolCall: false)
            )
            session.installLocalInputSeed(.init())
            session.setItemsSilentlyForRetentionCompaction([])
            if mode == "pending" {
                session.transcript.turns[0].request?.text = "uncommitted canonical edit"
            } else if mode == "missing" {
                session.transcript.turns.removeAll()
                session.installLocalInputSeed(.init())
            }
            XCTAssertFalse(session.settleLocalComposerOrigin(token, disposition: mode == "rolledBack" ? .rolledBack : .retained), mode)
            XCTAssertEqual(session.localInputIndex.producedThrough, 0, mode)
            XCTAssertTrue(session.localInputIndex.records.isEmpty, mode)
            XCTAssertNil(session.transcript.turns.first?.request?.userInputOrigin, mode)
            session.installLocalInputSeed(.init())
            XCTAssertFalse(session.settleLocalComposerOrigin(token, disposition: .retained), "refusal retires token: \(mode)")
            XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0, mode)
        }
    }

    func testCanonicalDeleteAndEditInvalidateRetainedContentWhileHydrationRetiresTokens() async throws {
        let session = AgentTabSession(tabID: UUID())
        let a = AgentChatItem.user("delete A", sequenceIndex: 0)
        let b = AgentChatItem.user("survive B", sequenceIndex: 1)
        for item in [a, b] {
            session.appendItem(item)
            let token = session.registerLocalComposerCandidate(itemID: item.id, at: session.items.count - 1)
            XCTAssertTrue(session.settleLocalComposerOrigin(token, disposition: .retained))
        }
        session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: .empty, workingItems: session.items, terminalState: .idle,
            nextSequenceIndex: session.nextSequenceIndex,
            policy: .liveSession(hidePendingQuestionToolCall: false)
        )
        func installCanonicalSeed() {
            var seed = AgentSessionLinkRetainedLocalInputIndex.Seed(trackedIDs: Set(session.localInputIndex.records.map(\.itemID)))
            for request in session.transcript.turns.compactMap(\.request) {
                seed.append(request.toItem())
            }
            session.installLocalInputSeed(seed)
        }
        installCanonicalSeed()
        let before = try XCTUnwrap(session.localInputIndex.snapshot)
        let survivor = try XCTUnwrap(before.records.first { $0.itemID == b.id })
        session.setItemsSilentlyForRetentionCompaction([])
        session.transcript.turns.removeAll { $0.request?.id == a.id }
        installCanonicalSeed()
        XCTAssertEqual(session.localInputIndex.epoch, before.epoch)
        XCTAssertEqual(session.localInputIndex.producedThrough, 2)
        XCTAssertNil(session.localInputIndex.records.first { $0.itemID == a.id }?.content, "only actual canonical absence invalidates retained disclosure")
        XCTAssertEqual(session.localInputIndex.records.first { $0.itemID == b.id }?.contentVersion, survivor.contentVersion)
        session.transcript.turns[0].request?.text = "edited B"
        installCanonicalSeed()
        let edited = try XCTUnwrap(session.localInputIndex.records.first { $0.itemID == b.id })
        XCTAssertEqual(edited.ordinal, survivor.ordinal)
        XCTAssertNotEqual(edited.contentVersion, survivor.contentVersion, "frozen content proof cannot release an edited row")
        XCTAssertEqual(edited.content?.text, "edited B")
        let c = AgentChatItem.user("pending before hydration", sequenceIndex: 2)
        session.appendItem(c)
        let stale = session.registerLocalComposerCandidate(itemID: c.id, at: 0)
        session.setItemsSilently([c], reason: .persistedSessionHydration)
        XCTAssertNotEqual(session.localInputIndex.epoch, before.epoch)
        XCTAssertNil(session.localInputIndex.snapshot)
        XCTAssertFalse(session.settleLocalComposerOrigin(stale, disposition: .retained))
        XCTAssertNil(session.items[0].userInputOrigin)
    }

    func testClaudeNativeSendCarriesExactlyOneSupplementThenGoesQuiet() async throws {
        let controller = MonitorFakeNativeController()
        let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
        fixture.inventory.publish(revision: 1, targetCount: 2)
        let intent = try claudeRunIntent(
            for: fixture.session,
            source: "test.claude.native.supplement"
        )
        let startup = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_ensureClaudeNativeSession(
            session: fixture.session,
            intent: intent
        )
        XCTAssertEqual(startup, .ready)

        _ = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: fixture.session,
            text: "claude turn",
            attachments: [],
            intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )

        let sent = await controller.sentMessages
        let first = try XCTUnwrap(sent.first)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(first, userContent: "claude turn")
        XCTAssertTrue(
            first.contains("mcp__\(MCPIntegrationHelper.repoPromptMCPServerName)__agent_session_link"),
            "Claude-compatible runtimes resolve RepoPrompt tools by their server-qualified name"
        )
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)

        _ = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: fixture.session,
            text: "second turn",
            attachments: [],
            intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )
        let after = await controller.sentMessages
        try MonitorSupplementAssertions.assertCarriesNoSupplement(XCTUnwrap(after.last))
    }

    func testClaudeNativeStaleCatalogSendsOnceWithoutRecyclingController() async throws {
        let controller = MonitorFakeNativeController()
        let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
        fixture.inventory.publish(revision: 0, targetCount: 0)
        fixture.session.installRunID(UUID())
        fixture.session.claudeController = controller
        let intent = try claudeRunIntent(for: fixture.session, source: "test.claude.stale-catalog")
        // Establish ordinary launch settings before measuring catalog-triggered recycling.
        let seed = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: fixture.session, text: "seed", attachments: [],
            intent: intent, allowsCatalogRouteControllerRecovery: false
        )
        XCTAssertEqual(seed, .sent)
        let initialShutdownCount = await controller.shutdownCount
        fixture.inventory.publish(revision: 1, targetCount: 1)
        let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let projection = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint])
        fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(
            .init(
                runID: projection.runID,
                routeToken: projection.routeToken,
                projectionRevision: projection.projectionRevision + 1,
                hasAgentSessionLink: false,
                hasAnyActiveLink: true
            ),
            to: endpoint
        )
        let outcome = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: fixture.session, text: "oversight despite stale tools", attachments: [],
            intent: intent, allowsCatalogRouteControllerRecovery: true
        )
        XCTAssertEqual(outcome, .sent)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 2)
        try MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            XCTUnwrap(sent.last), userContent: "oversight despite stale tools"
        )
        let shutdownCount = await controller.shutdownCount
        XCTAssertEqual(shutdownCount, initialShutdownCount)
        XCTAssertTrue(fixture.session.claudeController === controller)
        let next = fixture.viewModel.test_linkExecution.agentSessionLinkDecoratedProviderText(
            "next turn", session: fixture.session,
            dispatchID: .claudeNativeSend(projection.runID)
        )
        MonitorSupplementAssertions.assertCarriesNoSupplement(next.text)
    }

    /// A Claude process kept between turns can outlive its MCP connection, with or without links.
    func testClaudeTurnReplacesAReusedProcessThatLostItsRoute() async throws {
        try await assertReusedClaudeProcess(.lostRoute, isReplaced: true)
        try await assertReusedClaudeProcess(.policyRefused, isReplaced: true)
    }

    func testClaudeTurnKeepsAReusedProcessWhenNoRouteWasLostOrItCannotBeReplaced() async throws {
        for scenario in [ReusedProcessScenario.liveRoute, .serverStopped, .toolsOff, .noPolicy, .steering, .processRestarted] {
            try await assertReusedClaudeProcess(scenario, isReplaced: false)
        }
    }

    /// On an independent host, stopping the old process uses up its registration. If no new one can be
    /// installed, the turn is refused and handed back; a new one that could not be armed still sends.
    /// The refused message goes above a newer draft, and both keep their files.
    func testClaudeTurnIsHandedBackOnlyWhenAReplacementHasNoRegistrationLeft() async throws {
        #if DEBUG
            for (registrationRemains, hasNewerDraft) in [(false, false), (false, true), (true, false)] {
                try await MCPSharedServerTestLease.shared.withLease { _ in
                    let controller = MonitorFakeNativeController(connectOwnedRoute: { _ in })
                    await controller.setFinishEventsAfterSend(true)
                    let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
                    fixture.inventory.publish(revision: 0, targetCount: 0)
                    let session = fixture.session
                    let coordinator = fixture.viewModel.test_runtimeHost.claudeCoordinator
                    let conversation = "monitor-native-session"
                    session.installRunID(UUID())
                    session.providerSessionID = conversation
                    session.runState = .completed
                    let ready = try await coordinator.test_ensureClaudeNativeSession(session: session, intent: .reconnect(
                        runID: XCTUnwrap(session.runID), providerSessionID: conversation,
                        currency: session.persistentBindingTransitionToken()
                    ))
                    XCTAssertEqual(ready, .ready)
                    let row = AgentChatItem.user(
                        "unsent turn",
                        attachments: [AgentFileAttachment(source: .url("https://example.invalid/unsent.png"), title: "unsent")],
                        taggedFileAttachments: [AgentTaggedFileAttachment(relativePath: "unsent.txt", displayName: "unsent.txt")],
                        sequenceIndex: session.nextSequenceIndex
                    )
                    session.appendItem(row)
                    let newerImage = AgentFileAttachment(source: .url("https://example.invalid/newer.png"), title: "newer")
                    let newerFile = AgentTaggedFileAttachment(relativePath: "newer.txt", displayName: "newer.txt")
                    if hasNewerDraft {
                        session.draftText = "newer draft"
                        session.pendingFileAttachments = [newerImage]
                        session.pendingTaggedFileAttachments = [newerFile]
                    }

                    let route = MCPHostRouteResources(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: nil)
                    let installs = OSAllocatedUnfairLock(initialState: 0)
                    let context: MCPHostRouteResources.ProviderContextResolver = { nil }
                    let contextSource: MCPHostRouteResources.ProviderContextSource = { _, _ in
                        let install = installs.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        return install == 1 || registrationRemains ? context : nil
                    }
                    route.test_afterExpectedPIDPolicyArmed = { spec, receipt in
                        guard installs.withLock({ $0 }) > 1, let generation = receipt.routingWaitGeneration else { return true }
                        await MCPRoutingWaiter.notifyRouted(runID: spec.runID, generation: generation)
                        return false
                    }
                    let server = ServerNetworkManager.shared.connectionLifecycleState
                    server.isRunning = true
                    server.toolsEnabled = true

                    let runnerHarness = await AgentSessionLinkRunnerHarness(
                        headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                        sessionLinkHost: fixture.viewModel
                    )
                    let base = try XCTUnwrap(runnerHarness.hooks)
                    let hooks = AgentModeRunService.Hooks(
                        usage: base.usage, attachments: fixture.viewModel.test_attachments.makeRunHooks(),
                        presentation: base.presentation, bindingObservation: base.bindingObservation,
                        queuedWorkRecovery: fixture.viewModel.test_drafts.makeRunHooks(),
                        persistence: base.persistence, transcript: base.transcript, providerInput: base.providerInput,
                        interactions: base.interactions, terminalSettlement: base.terminalSettlement, continuation: base.continuation
                    )
                    let runner = ClaudeIntegratedAgentModeRunner(
                        claudeCoordinator: coordinator, hooks: hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier()
                    )
                    var lease: MCPBootstrapLease?
                    try await runner.startRun(
                        tabID: fixture.tabID, session: session,
                        origin: XCTUnwrap(fixture.viewModel.test_runtimeHost.w25RuntimeCommandSync(sessionID: fixture.sessionID)),
                        initialUserMessage: row.text, initialMessageForRun: row.text, attachments: row.attachments,
                        makeLease: { runID in
                            let created = MCPBootstrapLease(
                                spec: .agentMode(
                                    tabID: fixture.tabID, runID: runID, gateID: UUID(),
                                    windowID: route.identity.routeID, agent: .claudeCode
                                ),
                                routingOwner: route, originatingContextSource: contextSource
                            )
                            lease = created
                            return created
                        },
                        initialUserItemID: row.id
                    )
                    await session.agentTask?.value

                    let sent = await controller.sentMessages
                    let userRows = session.items.filter { $0.kind == .user }.map(\.id)
                    XCTAssertEqual(installs.withLock { $0 }, 2, "the replacement asks for a new registration once")
                    XCTAssertEqual(session.providerSessionID, conversation, "the conversation continues")
                    if registrationRemains {
                        XCTAssertEqual(sent.count, 1)
                        XCTAssertEqual(userRows, [row.id])
                    } else {
                        XCTAssertTrue(sent.isEmpty)
                        XCTAssertTrue(userRows.isEmpty, "a message that never went out is not shown as sent")
                        XCTAssertEqual(session.draftText, hasNewerDraft ? "unsent turn\nnewer draft" : row.text)
                        XCTAssertEqual(
                            Set(session.pendingFileAttachments.map(\.id)),
                            Set((row.attachments + (hasNewerDraft ? [newerImage] : [])).map(\.id))
                        )
                        XCTAssertEqual(
                            Set(session.pendingTaggedFileAttachments.map(\.id)),
                            Set((row.taggedFileAttachments + (hasNewerDraft ? [newerFile] : [])).map(\.id))
                        )
                        XCTAssertEqual(session.runState, .failed)
                        XCTAssertTrue(session.items.contains { $0.kind == .error && $0.text.contains("[route:unavailable]") })
                    }
                    await coordinator.shutdownClaudeSession(session)
                    await lease?.finishOwnedProviderRouting()
                    await route.close()
                }
            }
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    private enum ReusedProcessScenario {
        case lostRoute, policyRefused, liveRoute, serverStopped, toolsOff, noPolicy, steering, processRestarted
    }

    private func assertReusedClaudeProcess(_ scenario: ReusedProcessScenario, isReplaced: Bool) async throws {
        #if DEBUG
            let controller = MonitorFakeNativeController()
            // As in the app, a new process: a shut down one has ended its event stream for good.
            let replacement = MonitorFakeNativeController()
            let fixture = try await makeFixture(
                agent: .claudeCode, claudeController: controller, replacementClaudeController: replacement
            )
            fixture.inventory.publish(revision: 0, targetCount: 0)
            fixture.session.installRunID(UUID())
            let intent = try claudeRunIntent(for: fixture.session, source: "test.claude.reused-process")
            let coordinator = fixture.viewModel.test_runtimeHost.claudeCoordinator
            let seed = await coordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "seed", attachments: [],
                intent: intent, allowsCatalogRouteControllerRecovery: false
            )
            XCTAssertEqual(seed, .sent)
            let shutdownsBefore = await controller.shutdownCount

            // Only `liveRoute` has a route. The others ask the real server, which has none for this run.
            if scenario == .liveRoute {
                let endpoint = try XCTUnwrap(
                    fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
                )
                fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, _, _ in
                    AgentSessionLinkRunCatalogRouteToken(
                        runID: runID, observerEndpoint: endpoint, connectionID: UUID(),
                        routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                    )
                }
            }
            if scenario == .processRestarted { await controller.exitProcess() }

            var policyReinstalls = 0
            let reinstall: @AgentSessionActor () async -> Bool = {
                policyReinstalls += 1
                return scenario != .policyRefused
            }
            try await MCPSharedServerTestLease.shared.withLease { _ in
                let server = ServerNetworkManager.shared.connectionLifecycleState
                server.isRunning = scenario != .serverStopped
                server.toolsEnabled = scenario != .toolsOff
                let outcome = await coordinator.test_sendClaudeNativeMessage(
                    session: fixture.session, text: "next turn", attachments: [],
                    intent: intent, allowsCatalogRouteControllerRecovery: scenario != .steering,
                    reinstallRunRoutingPolicy: scenario == .noPolicy ? nil : reinstall
                )
                XCTAssertEqual(outcome, .sent, "\(scenario)")
            }

            let sent = await controller.sentMessages
            let sentToReplacement = await replacement.sentMessages
            let shutdowns = await controller.shutdownCount - shutdownsBefore
            let lastResumeID = await (isReplaced ? replacement : controller).startOrResumeExistingSessionIDs.last
            XCTAssertEqual(sent, isReplaced ? ["seed"] : ["seed", "next turn"], "\(scenario): the prompt is sent once")
            XCTAssertEqual(sentToReplacement, isReplaced ? ["next turn"] : [], "\(scenario): the prompt is sent once")
            XCTAssertEqual(shutdowns, isReplaced ? 1 : 0, "\(scenario)")
            XCTAssertEqual(policyReinstalls, isReplaced ? 1 : 0, "\(scenario)")
            XCTAssertEqual(lastResumeID, "monitor-native-session", "\(scenario): the conversation continues")
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    func testClaudeConnectionRemovalDuringConfigurationRefusesAndPreservesMessage() async throws {
        try await assertClaudeClosedConnectionDuringConfiguration(pauseTermination: false)
    }

    func testClaudeTerminalConnectionDuringConfigurationRefusesAndPreservesMessage() async throws {
        try await assertClaudeClosedConnectionDuringConfiguration(pauseTermination: true)
    }

    private func assertClaudeClosedConnectionDuringConfiguration(pauseTermination: Bool) async throws {
        #if DEBUG
            let controller = MonitorFakeNativeController()
            let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller, withMCPServer: true)
            let server = try XCTUnwrap(fixture.mcpServer)
            fixture.inventory.publish(revision: 0, targetCount: 0)
            fixture.session.installRunID(UUID())
            fixture.session.claudeController = controller
            let intent = try claudeRunIntent(for: fixture.session, source: "test.claude.removing-route")
            let seed = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "seed", attachments: [],
                intent: intent, allowsCatalogRouteControllerRecovery: false
            )
            XCTAssertEqual(seed, .sent)
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            let connectionID = UUID()
            let manager = ServerNetworkManager.shared
            let transportBaseline = await manager.debugTransportState()
            // Direct admission starts the shared manager even without a listener. Removing
            // only the connection leaves that owner active for later routed-runtime tests.
            // Register first so the gate/connection teardown below runs before restoration.
            addTeardownBlock {
                if !transportBaseline.isRunning {
                    await manager.stop()
                }
                await manager.setEnabled(transportBaseline.isEnabled)
                let restored = await manager.debugTransportState()
                XCTAssertEqual(restored, transportBaseline, "Fixture must restore its shared transport ownership")
            }
            let removalGate = CatalogAuthorityGate()
            let connection = TestMCPServerConnection(
                onTerminate: {
                    if pauseTermination {
                        _ = await removalGate.requirement()
                    }
                },
                onResponseDeliverySnapshot: {
                    if !pauseTermination {
                        _ = await removalGate.requirement()
                    }
                    return nil
                }
            )
            await manager.debugInstallDirectAdmissionConnectionForTesting(
                connectionID: connectionID,
                connection: connection
            )
            let state = await manager.debugDirectAdmissionStateForTesting(connectionID: connectionID)
            let token = try AgentSessionLinkRunCatalogRouteToken(
                runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: XCTUnwrap(state.connectionLifecycleGeneration)
            )
            let runRouteBindings = try await MainActor.run {
                try server.bindTabForConnection(
                    route: server.routeResources,
                    connectionID: connectionID,
                    clientName: nil,
                    tabID: fixture.tabID,
                    workspaceID: XCTUnwrap(fixture.workspaceManager.activeWorkspaceID),
                    windowID: endpoint.windowID,
                    runID: runID
                )
                return server.runRouteBindings
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in token }
            // The synthetic async authority query needs an explicit final-fence hook;
            // otherwise the test seam deliberately bypasses live transport qualification.
            // Exercise the composed runtime, not a simulated boolean or the server VM.
            let routeRuntime = fixture.viewModel.test_mcp
            fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
                routeRuntime.hasCurrentRunCatalogRouteToken(candidate, tabID: tabID)
            }
            XCTAssertTrue(fixture.viewModel.test_linkExecution.hasCurrentRunCatalogRouteTokenInCurrentMCPServer(token, tabID: fixture.tabID))
            let otherScope = AgentSessionRuntimeStore().makeScope()
            XCTAssertFalse(otherScope.mcp.hasCurrentRunCatalogRouteToken(token, tabID: fixture.tabID))
            otherScope.mcp.installRunRoute(id: endpoint.windowID + 1, bindings: runRouteBindings)
            XCTAssertFalse(otherScope.mcp.hasCurrentRunCatalogRouteToken(token, tabID: fixture.tabID), "A live mapping must not authorize another runtime route")
            let configurationGate = CatalogAuthorityGate()
            await controller.setConfigurationGate(configurationGate)
            addTeardownBlock {
                await configurationGate.open()
                await removalGate.open()
                await manager.debugRemoveConnection(connectionID)
            }
            let confirmed = AgentChatItem.user("confirmed", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(confirmed)
            let rawDraft = "preserve removing-route input"
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: rawDraft, acknowledgingThrough: 0)
            let claudeCodeAvailable = await MainActor.run { fixture.viewModel.agentAvailabilityContext.claudeCodeAvailable }
            XCTAssertTrue(
                claudeCodeAvailable,
                "The fixture's connected transport must remain available after route preparation"
            )
            let submission = await fixture.viewModel.submitUserTurn(
                text: rawDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                tabID: fixture.tabID, rawDraftText: rawDraft
            )
            XCTAssertEqual(submission, .submitted)
            guard submission == .submitted else { return }
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)
            await configurationGate.waitUntilEntered()
            let removal = Task {
                if pauseTermination {
                    await manager.terminateConnection(connectionID, reason: .runCompleted)
                } else {
                    await manager.removeConnection(connectionID)
                }
            }
            // Hold either transport termination (after termination commits its removal owner) or removal
            // BEFORE mapping cleanup. Both intervals are already inside the committed removal.
            await removalGate.waitUntilEntered()
            let removalHasBegun = await manager.debugHasConnectionRemovalOperation(for: connectionID)
            XCTAssertTrue(removalHasBegun, "Removal must be committed before transport termination is observable")
            XCTAssertTrue(runRouteBindings.hasCurrentMapping(
                runID: runID, connectionID: connectionID, expectedTabID: fixture.tabID
            ), "retained mappings must reproduce the unsafe cleanup interval")
            XCTAssertFalse(fixture.viewModel.test_linkExecution.hasCurrentRunCatalogRouteTokenInCurrentMCPServer(token, tabID: fixture.tabID))
            await configurationGate.open()
            try await AsyncTestWait.waitUntil("removing-route refusal or physical send") {
                let refused = fixture.session.items.contains {
                    $0.kind == .error && $0.text.contains("[route:configuration-fence]")
                } && !fixture.viewModel.test_drafts.text(for: fixture.tabID).isEmpty
                if refused {
                    return true
                }
                return await controller.sentCount > 1
            }
            let sent = await controller.sentMessages
            XCTAssertEqual(sent, ["seed"], "removal must cause definite no-call, not an uncertain write")
            XCTAssertEqual(
                fixture.session.items.filter { $0.kind == .user }.map(\.text),
                [confirmed.text],
                "the unsent row is withdrawn so a resend cannot duplicate it"
            )
            XCTAssertEqual(
                fixture.viewModel.test_drafts.text(for: fixture.tabID), rawDraft,
                "native refusal returns the unsent message to the composer for retry"
            )
            XCTAssertTrue(fixture.session.items.contains {
                $0.kind == .error && $0.text.contains("No provider message was sent")
            })
            XCTAssertNil(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore.test_lastAcceptedRevision(
                observerSessionID: fixture.sessionID
            ))
            await removalGate.open()
            await removal.value
        #else
            throw XCTSkip("Connection lifecycle diagnostics require DEBUG helpers.")
        #endif
    }

    func testClaudeFirstLinkDuringConfigurationRequiresCurrentRoute() async throws {
        let controller = MonitorFakeNativeController()
        let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
        fixture.inventory.publish(revision: 0, targetCount: 0)
        fixture.session.installRunID(UUID())
        fixture.session.claudeController = controller
        let intent = try claudeRunIntent(for: fixture.session, source: "test.claude.late-link")
        let gate = CatalogAuthorityGate()
        await controller.setConfigurationGate(gate)
        addTeardownBlock { await gate.open() }
        let send = Task {
            await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "late first link", attachments: [],
                intent: intent, allowsCatalogRouteControllerRecovery: false
            )
        }
        await gate.waitUntilEntered()
        fixture.inventory.publish(revision: 1, targetCount: 1)
        fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
        await gate.open()
        let outcome = await send.value
        guard case .failed = outcome else { return XCTFail("Expected a real route refusal") }
        let sent = await controller.sentMessages
        XCTAssertTrue(sent.isEmpty, "a stale link-less qualification cannot send a new supplement")
    }

    func testClaudeFirstLinkDuringConfigurationRequalifiesWithoutCatalogRefresh() async throws {
        let controller = MonitorFakeNativeController()
        let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
        fixture.inventory.publish(revision: 0, targetCount: 0)
        fixture.session.installRunID(UUID())
        fixture.session.claudeController = controller
        let intent = try claudeRunIntent(for: fixture.session, source: "test.claude.late-link.valid")
        let gate = CatalogAuthorityGate()
        await controller.setConfigurationGate(gate)
        addTeardownBlock { await gate.open() }
        let send = Task {
            await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
                session: fixture.session, text: "late linked turn", attachments: [],
                intent: intent, allowsCatalogRouteControllerRecovery: false
            )
        }
        await gate.waitUntilEntered()
        fixture.inventory.publish(revision: 1, targetCount: 1)
        let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let projection = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint])
        fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(
            .init(
                runID: projection.runID,
                routeToken: projection.routeToken,
                projectionRevision: projection.projectionRevision + 1,
                hasAgentSessionLink: false,
                hasAnyActiveLink: true
            ), to: endpoint
        )
        await gate.open()
        let outcome = await send.value
        XCTAssertEqual(outcome, .sent)
        let sent = await controller.sentMessages
        XCTAssertEqual(sent.count, 1)
        try MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            XCTUnwrap(sent.first), userContent: "late linked turn"
        )
    }

    func testClaudeNativeRevocationDeliversOneClosingNotice() async throws {
        let controller = MonitorFakeNativeController()
        let fixture = try await makeFixture(agent: .claudeCode, claudeController: controller)
        fixture.inventory.publish(revision: 1, targetCount: 1)
        let intent = try claudeRunIntent(
            for: fixture.session,
            source: "test.claude.native.revocation"
        )
        let startup = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_ensureClaudeNativeSession(
            session: fixture.session,
            intent: intent
        )
        XCTAssertEqual(startup, .ready)
        _ = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: fixture.session,
            text: "linked",
            attachments: [],
            intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )

        fixture.inventory.publish(revision: 2, targetCount: 0)
        _ = await fixture.viewModel.test_runtimeHost.claudeCoordinator.test_sendClaudeNativeMessage(
            session: fixture.session,
            text: "after revoke",
            attachments: [],
            intent: intent,
            allowsCatalogRouteControllerRecovery: false
        )

        let sent = await controller.sentMessages
        let closing = try XCTUnwrap(sent.last)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(closing, userContent: "after revoke")
        XCTAssertTrue(closing.contains("status=\"ended\""))
    }

    func testClaudeNativeLosingPreseededFakeRefusesRealProviderReplacement() async throws {
        let fake = MonitorFakeNativeController()
        // Intentionally use the production factory to reproduce a fixture that loses its fake.
        let coordinator = ClaudeAgentModeCoordinator(windowID: 1, workspacePathProvider: { _ in nil })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        defer { scope.replaceSessions([:]) }
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The fixture must establish restoration before exercising provider dispatch."
        )
        session.installRunID(UUID())
        session.claudeController = fake
        let intent = try claudeRunIntent(for: session, source: "test.claude.lost-fake-refusal")

        let outcome = await coordinator.test_ensureClaudeNativeSession(session: session, intent: intent)

        guard case let .failed(message) = outcome else {
            return XCTFail("Losing a fake must refuse real provider launch, got \(outcome)")
        }
        XCTAssertTrue(message.contains("Provider process launch refused under XCTest"), message)
        let shutdowns = await fake.shutdownCount
        let sends = await fake.sentCount
        XCTAssertEqual(shutdowns, 1, "Missing launch metadata must reproduce fake retirement")
        XCTAssertEqual(sends, 0)
        XCTAssertFalse(session.claudeController === fake)
        await session.claudeController?.shutdown()
    }

    func testClaudeNativeMissingRouteRecoversBeforeDispatch() async throws {
        try await assertClaudeNativeLostRouteRecovery(
            readiness: [false, true],
            finalRoutePresence: [true]
        )
    }

    func testClaudeNativeFinalRouteFenceLossRecoversBeforeDispatch() async throws {
        try await assertClaudeNativeLostRouteRecovery(
            readiness: [true, true],
            finalRoutePresence: [false, true]
        )
    }

    func testClaudeNativeActiveSteeringFailsClosedWithoutRecyclingOwnedEventStream() async throws {
        let controller = MonitorFakeNativeController()
        var factoryCalls = 0
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: { _ in nil },
            claudeControllerFactory: { _, _, _, _ in
                factoryCalls += 1
                return controller
            }
        )
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        defer { scope.replaceSessions([:]) }
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The fixture must establish restoration before exercising provider dispatch."
        )
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "test.claude.active-steering-route-loss")
        let intent = ClaudeNativeSessionIntent.runAttempt(
            ownership: ownership,
            runID: runID
        )

        var physicalDispatchNotAttemptedCount = 0
        var routeWaitOffered = false
        var policyReinstalls = 0
        coordinator.installHostCapabilities(
            .init(
                isSessionCurrent: { candidate in candidate === session },
                requestUIRefresh: { _, _ in },
                scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in true },
                prependPendingHandoff: { text, _ in text },
                qualifyAgentSessionLinkProviderInputRoute: { _, routeWait in
                    if routeWait != nil {
                        routeWaitOffered = true
                    }
                    return .unavailable
                },
                hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in false },
                decorateAgentSessionLinkPrompt: { text, _, _ in
                    .init(text: text, claim: nil, mustAbortDispatch: false)
                },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in
                    physicalDispatchNotAttemptedCount += 1
                },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
                acceptAgentSessionLinkPromptClaim: { _, _, _ in }
            ),
            providerBindingService: AgentModeProviderBindingService()
        )
        let initialSessionOutcome = await coordinator.test_ensureClaudeNativeSession(
            session: session,
            intent: intent
        )
        XCTAssertEqual(initialSessionOutcome, .ready)

        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session,
            text: "steer active run",
            attachments: [],
            intent: intent,
            allowsCatalogRouteControllerRecovery: false,
            reinstallRunRoutingPolicy: {
                policyReinstalls += 1
                return true
            }
        )
        let shutdownCount = await controller.shutdownCount
        let sentCount = await controller.sentCount

        guard case let .failed(message) = outcome else {
            return XCTFail("expected route loss to fail closed, got \(outcome)")
        }
        XCTAssertTrue(message.contains("could not verify the exact RepoPrompt MCP route"))
        XCTAssertFalse(routeWaitOffered, "a steer waits while still queued, never once it is being sent")
        XCTAssertEqual(policyReinstalls, 0, "steering never recycles, so it never re-arms a policy")
        XCTAssertEqual(factoryCalls, 1)
        XCTAssertEqual(physicalDispatchNotAttemptedCount, 1)
        XCTAssertEqual(shutdownCount, 0)
        XCTAssertEqual(sentCount, 0)
        XCTAssertTrue(session.claudeController === controller)
    }

    private enum OpeningOutcome { case routeArrives, routeNeverArrives, stopped }

    /// Messages sent while a turn is still starting never overtake its first message, and none is lost.
    func testClaudeSteersSentWhileTheTurnIsStartingFollowItsFirstMessage() async throws {
        #if DEBUG
            for outcome in [OpeningOutcome.routeArrives, .routeNeverArrives, .stopped] {
                let controller = MonitorFakeNativeController()
                let policies = MonitorRunPolicyInstallRecorder()
                let fixture = try await makeFixture(
                    agent: .claudeCode, claudeController: controller, connectionPolicyInstaller: policies.installer
                )
                fixture.inventory.publish(revision: 1, targetCount: 1)
                let viewModel = fixture.viewModel
                let session = fixture.session
                let tabID = fixture.tabID
                let endpoint = try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID))
                let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
                let connectionID = UUID()
                addTeardownBlock {
                    await viewModel.cancelAgentRun(tabID: tabID)
                    for runID in Set(policies.installedRunIDs) {
                        await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                            for: clientName, windowID: endpoint.windowID, runID: runID
                        )
                    }
                }
                if outcome == .routeNeverArrives {
                    viewModel.test_runtimeHost.claudeCoordinator.test_setProviderInputRouteWaitBudget(perWaitSeconds: 0.5, totalSeconds: 1)
                }
                var routeChecks = 0
                var isConnected = false
                viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, _, _ in
                    routeChecks += 1
                    guard isConnected else { return nil }
                    return AgentSessionLinkRunCatalogRouteToken(
                        runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                        routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                    )
                }
                viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, _ in
                    candidate.connectionID == connectionID
                }

                let openingSubmission = await viewModel.submitUserTurn(text: "opening message", tabID: tabID)
                XCTAssertEqual(openingSubmission, .submitted)
                try await AsyncTestWait.waitUntil("the first message to wait for its route", timeout: 10) {
                    routeChecks >= 3
                }
                let sending = XCTestExpectation(description: "the message waits for running tools")
                if outcome == .routeArrives {
                    let oracle = try await session.startWaitingOracle(workspaceID: endpoint.workspaceID)
                    viewModel.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = { @AgentSessionActor in
                        guard case .released = oracle.end else { return XCTFail("The Oracle call must return before the message goes out") }
                        sending.fulfill()
                    }
                }
                let steers = ["steer one", "steer two"]
                for steer in steers {
                    let steerSubmission = await viewModel.submitUserTurn(text: steer, tabID: tabID)
                    XCTAssertEqual(steerSubmission, .submitted)
                }
                XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 2, "\(outcome)")

                switch outcome {
                case .routeArrives:
                    isConnected = true
                    try await AsyncTestWait.waitUntil("all three messages to go out", timeout: 10) {
                        await controller.sentCount >= 3
                    }
                    await fulfillment(of: [sending], timeout: 1)
                    viewModel.test_runtimeHost.w25Aux.testBeforeACPToolIdleWait = nil
                    try await session.endWaitingOracles()
                case .stopped:
                    await viewModel.cancelAgentRun(tabID: tabID)
                    fallthrough
                case .routeNeverArrives:
                    try await AsyncTestWait.waitUntil("both steers to come back", timeout: 10) {
                        session.pendingClaudeSteeringInstructions.isEmpty && !session.runState.isActive
                    }
                }
                await session.claudeSteeringFlushTask?.task.value

                let sent = await controller.sentMessages
                let expected = outcome == .routeArrives ? ["opening message"] + steers : []
                XCTAssertEqual(sent.count, expected.count, "\(outcome)")
                for (message, text) in zip(sent, expected) {
                    XCTAssertTrue(message.contains(text), "\(outcome): \(text) went out in order")
                }
                let draft = viewModel.test_drafts.text(for: tabID)
                for steer in steers {
                    XCTAssertEqual(
                        draft.components(separatedBy: steer).count - 1, outcome == .routeArrives ? 0 : 1, "\(outcome): \(draft)"
                    )
                }
            }
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    func testRouteWaitLogLineCarriesAReasonAndNoRawIdentifiers() async {
        let runID = UUID(), tabID = UUID()
        let gap = await ServerNetworkManager.shared.runCatalogRouteGap(runID: runID, windowID: 1, tabID: tabID, attemptID: nil)
        XCTAssertEqual(gap, .policy, "an unknown run has no registration")
        let line = AgentSessionLinkCatalogDiagnostics.routeUnavailable(
            gap, isSteering: true, runID: runID, tabID: tabID, waited: .milliseconds(1250)
        )
        XCTAssertTrue(line.hasPrefix("event=route-unavailable reason=policy input=steering run="), line)
        XCTAssertTrue(line.hasSuffix(" waitedMs=1250"), line)
        XCTAssertFalse(line.contains(runID.uuidString) || line.contains(tabID.uuidString), line)
    }

    /// After an app restart the first oversight send launches a fresh Claude process whose MCP child
    /// has not committed its route yet. The send waits for the exact route instead of refusing.
    func testClaudeNativeFreshControllerWaitsForRouteThenSendsOnce() async throws {
        #if DEBUG
            let controller = MonitorFakeNativeController()
            let policies = MonitorRunPolicyInstallRecorder()
            let fixture = try await makeFixture(
                agent: .claudeCode,
                claudeController: controller,
                connectionPolicyInstaller: policies.installer
            )
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            let connectionID = UUID()
            let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let windowID = endpoint.windowID
            addTeardownBlock {
                await viewModel.cancelAgentRun(tabID: tabID)
                for runID in Set(policies.installedRunIDs) {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: clientName, windowID: windowID, runID: runID
                    )
                }
            }
            var routeChecks = 0
            // The fresh run's route commits only after the first few strict checks.
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
                routeChecks += 1
                guard routeChecks > 3, windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
                return AgentSessionLinkRunCatalogRouteToken(
                    runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                )
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, tabID in
                candidate.connectionID == connectionID && tabID == fixture.tabID
            }
            let confirmed = AgentChatItem.user("confirmed", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(confirmed)
            let draft = "first oversight send after restart"
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: draft, acknowledgingThrough: 0)
            let submission = await fixture.viewModel.submitUserTurn(text: draft, tabID: fixture.tabID, rawDraftText: draft)
            XCTAssertEqual(submission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            try await AsyncTestWait.waitUntil("the fresh controller's send", timeout: 10) {
                await controller.sentCount > 0
            }
            let runID = try XCTUnwrap(fixture.session.runID)
            let sent = await controller.sentMessages
            let shutdownCount = await controller.shutdownCount
            XCTAssertEqual(sent.count, 1)
            XCTAssertTrue(sent.first?.contains(draft) == true)
            XCTAssertGreaterThan(routeChecks, 3, "the send waited for the route rather than refusing")
            XCTAssertEqual(shutdownCount, 0, "a route that commits within the wait needs no recycle")
            XCTAssertEqual(policies.installedRunIDs, [runID], "only the lease's own install; nothing re-armed")
            XCTAssertEqual(
                fixture.session.items.filter { $0.kind == .user }.map(\.text),
                [confirmed.text, draft],
                "exactly one user row for the one send"
            )
            XCTAssertFalse(fixture.session.items.contains { $0.kind == .error })
            let restorationEvent = await MainActor.run { fixture.viewModel.draftRestorationEvent }
            XCTAssertNil(restorationEvent)
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    func testQueuedClaudeFileSettlesAtNativeSendBoundary() async throws {
        #if DEBUG
            enum Delivery: CaseIterable { case routeRefusal, rejected, cancelled, sent, uncertain }
            for delivery in Delivery.allCases {
                let controller = MonitorFakeNativeController()
                await controller.setFinishEventsAfterSend(true)
                await controller.setRejectBeforeWrite(delivery == .rejected || delivery == .cancelled)
                await controller.setFailSendAfterRecord(delivery == .uncertain)
                if delivery == .cancelled {
                    await controller.setSendSuspension { withUnsafeCurrentTask { $0?.cancel() } }
                }
                let policies = MonitorRunPolicyInstallRecorder()
                let fixture = try await makeFixture(
                    agent: .claudeCode, claudeController: controller, connectionPolicyInstaller: policies.installer
                )
                let vm = fixture.viewModel
                let session = fixture.session
                let endpoint = try XCTUnwrap(vm.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
                let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
                addTeardownBlock {
                    await vm.cancelAgentRun(tabID: fixture.tabID)
                    for runID in Set(policies.installedRunIDs) {
                        await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                            for: clientName, windowID: endpoint.windowID, runID: runID
                        )
                    }
                }
                if delivery == .routeRefusal {
                    fixture.inventory.publish(revision: 1, targetCount: 1)
                    vm.test_runtimeHost.claudeCoordinator.test_setProviderInputRouteWaitBudget(perWaitSeconds: 0.01, totalSeconds: 0.02)
                    vm.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
                    vm.test_linkExecution.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken = { _, _, _, _ in nil }
                }
                let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let url = root.appendingPathComponent("\(UUID()).txt")
                try Data("queued".utf8).write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let file = AgentFileAttachment(source: .localFile(path: url.path), kind: .text)
                let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeQueue-\(UUID())")
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: workspace) }
                let tag = AgentTaggedFileAttachment(relativePath: "Feature.swift", displayName: "Feature.swift")
                try Data("// queued source".utf8).write(to: workspace.appendingPathComponent(tag.relativePath))
                try await { @MainActor in
                    let prompt = fixture.workspaceManager.promptViewModel
                    vm.promptManager = prompt
                    _ = try await prompt.workspaceFileContextStore.loadRoot(path: workspace.path)
                }()
                let turn = AgentQueuedComposerTurn(displayText: "inspect", attachments: [file], tags: [tag], workflow: nil, workflowGeneration: 0)
                session.runState = .completed
                session.mcpFollowUpRunPending = true
                _ = vm.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "newer", acknowledgingThrough: 0)
                await vm.startFollowUpRun(for: session, instruction: .init(
                    providerText: "inspect", localDraftText: "inspect", stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
                ))
                await session.agentTask?.value
                let delivered = delivery == .sent || delivery == .uncertain
                let sends = await controller.sentCount
                XCTAssertEqual(sends, delivered ? 1 : 0, "\(delivery)")
                let refused = await controller.rejectedSendCount
                XCTAssertEqual(refused, delivery == .rejected || delivery == .cancelled ? 1 : 0, "\(delivery)")
                XCTAssertEqual(session.items.count(where: { $0.id == turn.id }), delivered ? 1 : 0, "\(delivery)")
                XCTAssertEqual(session.pendingFileAttachments, delivered ? [] : [file], "\(delivery)")
                XCTAssertEqual(session.pendingTaggedFileAttachments, delivered ? [] : [tag], "\(delivery)")
                if delivered {
                    XCTAssertEqual(session.items.first { $0.id == turn.id }?.taggedFileAttachments, [tag], "\(delivery)")
                }
                XCTAssertEqual(session.draftText, delivered ? "newer" : "inspect\nnewer", "\(delivery)")
                XCTAssertFalse(vm.test_attachments.hasUnsettledFiles(for: session))
                XCTAssertFalse(session.mcpFollowUpRunPending)
                if !delivered {
                    XCTAssertEqual(try Data(contentsOf: url), Data("queued".utf8))
                    XCTAssertFalse(session.pendingTurnRuntimeAnchors.contains { $0.userItemID == turn.id })
                }
                if delivery == .routeRefusal {
                    XCTAssertTrue(session.items.contains { $0.kind == .error && $0.text.contains("[route:unavailable]") })
                }
            }
        #else
            throw XCTSkip("Catalog route seams require DEBUG helpers.")
        #endif
    }

    func testClaudeNativeRouteRefusalWithoutSubmissionRowPreservesUnansweredHistory() async throws {
        #if DEBUG
            let controller = MonitorFakeNativeController()
            let policies = MonitorRunPolicyInstallRecorder()
            let fixture = try await makeFixture(
                agent: .claudeCode, claudeController: controller,
                connectionPolicyInstaller: policies.installer
            )
            fixture.inventory.publish(revision: 1, targetCount: 1)
            fixture.viewModel.test_runtimeHost.claudeCoordinator.test_setProviderInputRouteWaitBudget(
                perWaitSeconds: 0.01, totalSeconds: 0.02
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken = { _, _, _, _ in nil }
            let historical = AgentChatItem.user("Previously unanswered input", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(historical)
            fixture.session.appendItem(.error("Previous failure", sequenceIndex: fixture.session.nextSequenceIndex))
            let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
            addTeardownBlock {
                for runID in Set(policies.installedRunIDs) {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: clientName, windowID: endpoint.windowID, runID: runID
                    )
                }
            }

            // Rowless producers (including nonperiodic Auto-wake) have no submission ID. Even
            // identical input text and an error-only suffix do not make this historical row theirs.
            await fixture.viewModel.startAgentRun(tabID: fixture.tabID, initialMessage: historical.text)
            await fixture.session.agentTask?.value

            let sentCount = await controller.sentCount
            XCTAssertEqual(sentCount, 0)
            XCTAssertTrue(fixture.session.items.contains {
                $0.kind == .error && $0.text.contains("[route:unavailable]")
            }, "exercise a real route refusal, not an earlier startup exit")
            XCTAssertEqual(fixture.session.items.filter { $0.kind == .user }.map(\.id), [historical.id])
            XCTAssertTrue(fixture.viewModel.test_drafts.text(for: fixture.tabID).isEmpty)
            let restorationEvent = await MainActor.run { fixture.viewModel.draftRestorationEvent }
            XCTAssertNil(restorationEvent)
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    /// A route that never commits fails within the injected budget after at most one recycle, which
    /// re-arms the run policy, and hands the unsent message back instead of leaving a stale row.
    func testClaudeNativeFreshControllerRouteWaitTimeoutRestoresDraftWithoutSending() async throws {
        #if DEBUG
            let controller = MonitorFakeNativeController()
            let policies = MonitorRunPolicyInstallRecorder()
            let fixture = try await makeFixture(
                agent: .claudeCode,
                claudeController: controller,
                connectionPolicyInstaller: policies.installer
            )
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let endpoint = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let windowID = endpoint.windowID
            addTeardownBlock {
                await viewModel.cancelAgentRun(tabID: tabID)
                for runID in Set(policies.installedRunIDs) {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: clientName, windowID: windowID, runID: runID
                    )
                }
            }
            fixture.viewModel.test_runtimeHost.claudeCoordinator.test_setProviderInputRouteWaitBudget(
                perWaitSeconds: 0.3,
                totalSeconds: 0.5
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
            var awaitedTimeouts: [TimeInterval] = []
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken = { _, _, _, timeout in
                awaitedTimeouts.append(timeout)
                try? await Task.sleep(for: .milliseconds(Int64(timeout * 1000)))
                return nil
            }
            let confirmed = AgentChatItem.user("confirmed", sequenceIndex: fixture.session.nextSequenceIndex)
            fixture.session.appendItem(confirmed)
            let draft = "restore me when the route never commits"
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: draft, acknowledgingThrough: 0)
            let started = ContinuousClock.now
            let submission = await fixture.viewModel.submitUserTurn(text: draft, tabID: fixture.tabID, rawDraftText: draft)
            XCTAssertEqual(submission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            try await AsyncTestWait.waitUntil("the route refusal to restore the draft", timeout: 10) {
                await MainActor.run { fixture.viewModel.draftRestorationEvent?.text == draft }
            }
            let elapsed = ContinuousClock.now - started
            let runID = try XCTUnwrap(policies.installedRunIDs.first)
            let sentCount = await controller.sentCount
            let shutdownCount = await controller.shutdownCount
            XCTAssertEqual(sentCount, 0, "nothing reaches the provider without the exact route")
            XCTAssertLessThan(elapsed, .seconds(5), "the whole send is bounded by the injected budget")
            XCTAssertFalse(awaitedTimeouts.isEmpty)
            XCTAssertTrue(awaitedTimeouts.allSatisfy { $0 <= 0.3 + 0.001 }, "per-wait budget: \(awaitedTimeouts)")
            XCTAssertLessThanOrEqual(awaitedTimeouts.reduce(0, +), 0.5 + 0.05, "total wait budget: \(awaitedTimeouts)")
            // A timed-out wait recycles exactly once, and that recycle re-arms the same run's policy.
            XCTAssertEqual(policies.installedRunIDs, [runID, runID])
            XCTAssertGreaterThanOrEqual(shutdownCount, 1)
            XCTAssertTrue(fixture.session.items.contains {
                $0.kind == .error && $0.text.contains("[route:unavailable]")
            })
            XCTAssertEqual(
                fixture.session.items.filter { $0.kind == .user }.map(\.text),
                [confirmed.text],
                "the unsent row is withdrawn so a resend cannot duplicate it"
            )
            XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), draft)
            let restorationEvent = await MainActor.run { fixture.viewModel.draftRestorationEvent }
            XCTAssertTrue(
                restorationEvent?.message.contains("Your message was restored") == true,
                "unexpected restoration message: \(restorationEvent?.message ?? "nil")"
            )
            XCTAssertNotNil(restorationEvent?.operation)
            _ = fixture.viewModel.test_drafts.performStoreDraft(
                tabID: fixture.tabID, text: "new typing before restoration delivery", acknowledgingThrough: 0
            )
            XCTAssertEqual(
                fixture.viewModel.test_drafts.text(for: fixture.tabID),
                draft + "\nnew typing before restoration delivery",
                "an unacknowledged withdrawn row survives stale composer writes"
            )
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    #if DEBUG
        /// A linked Claude chat whose route never arrives.
        private func makeUnroutedClaudeFixture(waitSeconds: TimeInterval) async throws -> (Fixture, MonitorFakeNativeController) {
            let controller = MonitorFakeNativeController()
            let policies = MonitorRunPolicyInstallRecorder()
            let fixture = try await makeFixture(
                agent: .claudeCode, claudeController: controller, connectionPolicyInstaller: policies.installer
            )
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let viewModel = fixture.viewModel
            let tabID = fixture.tabID
            let endpoint = try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID))
            let clientName = try XCTUnwrap(AgentProviderKind.claudeCode.mcpClientNameHint)
            addTeardownBlock {
                await viewModel.cancelAgentRun(tabID: tabID)
                for runID in Set(policies.installedRunIDs) {
                    await ServerNetworkManager.shared.revokeClientConnectionPolicy(
                        for: clientName, windowID: endpoint.windowID, runID: runID
                    )
                }
            }
            viewModel.test_runtimeHost.claudeCoordinator.test_setProviderInputRouteWaitBudget(perWaitSeconds: waitSeconds, totalSeconds: waitSeconds)
            viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }
            return (fixture, controller)
        }
    #endif

    func testRefusedFirstMessageReturnsToTheWindowThatTypedIt() async throws {
        #if DEBUG
            let (fixture, controller) = try await makeUnroutedClaudeFixture(waitSeconds: 0.1)
            let viewModel = fixture.viewModel
            let session = fixture.session
            _ = viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "this window's draft", acknowledgingThrough: 0)
            let window = StubPeerComposerInput("typed elsewhere")
            let rawTarget = await MainActor.run { viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: session) }
            let target = try XCTUnwrap(rawTarget)
            let result = await viewModel.submitUserTurnCreatingSessionIfNeeded(
                text: window.text, target: target, draftOrigin: .peerWindow, peerInput: window
            )
            XCTAssertEqual(result, .submitted)

            try await AsyncTestWait.waitUntil("the refused message to return", timeout: 10) { window.returned > 0 }
            await session.agentTask?.value
            let sent = await controller.sentCount
            XCTAssertEqual(sent, 0)
            XCTAssertEqual(window.returned, 1)
            XCTAssertEqual(viewModel.test_drafts.text(for: fixture.tabID), "this window's draft")
            XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text == window.text }, "a resend leaves no duplicate")
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    /// Nothing is written when the process never starts, so the message must not stay looking sent.
    func testFirstMessageReturnsWhenTheProcessCannotStart() async throws {
        #if DEBUG
            let (fixture, controller) = try await makeUnroutedClaudeFixture(waitSeconds: 0.1)
            await controller.setRejectStart(true)
            let viewModel = fixture.viewModel
            let session = fixture.session
            let firstSubmission = await viewModel.submitUserTurn(text: "first", tabID: fixture.tabID)
            XCTAssertEqual(firstSubmission, .submitted)
            _ = viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "newer draft", acknowledgingThrough: 0)
            try await AsyncTestWait.waitUntil("the unsent message to return", timeout: 10) {
                !session.items.contains { $0.kind == .user && $0.text == "first" }
            }
            await session.agentTask?.value

            let starts = await controller.startOrResumeExistingSessionIDs
            let sent = await controller.sentCount
            XCTAssertFalse(starts.isEmpty, "the start itself must be what failed")
            XCTAssertEqual(sent, 0)
            XCTAssertEqual(viewModel.test_drafts.text(for: fixture.tabID), "first\nnewer draft")
            XCTAssertFalse(session.items.contains { $0.kind == .user && $0.text == "first" })
            XCTAssertTrue(session.items.contains { $0.kind == .error && $0.text.contains("Claude native start failed") })
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    /// The slot is refused before any provider launches, so the message must not stay looking sent.
    func testFirstMessageReturnsWhenTheConnectionSlotIsRefused() async throws {
        for agent in [AgentProviderKind.claudeCode, .openCode] {
            let slotRequests = OSAllocatedUnfairLock(initialState: 0)
            try await assertUnsentFirstMessageReturns(agent: agent, endsAs: .cancelled, mcpServerEnabler: { @MainActor in
                slotRequests.withLock { $0 += 1 }
                return false
            })
            XCTAssertGreaterThan(slotRequests.withLock { $0 }, 0, "\(agent): the slot itself must be what was refused")
        }
    }

    /// A missing worktree fails the run before it asks for a connection slot.
    func testFirstMessageReturnsWhenSetupFails() async throws {
        for agent in [AgentProviderKind.claudeCode, .openCode] {
            let slotRequests = OSAllocatedUnfairLock(initialState: 0)
            try await assertUnsentFirstMessageReturns(agent: agent, endsAs: .failed, mcpServerEnabler: { @MainActor in
                slotRequests.withLock { $0 += 1 }
                return true
            }, prepare: { session in
                session.worktreeBindings = [AgentSessionWorktreeBinding(
                    id: UUID().uuidString, repositoryID: "repo", repoKey: "repo",
                    logicalRootPath: FileManager.default.currentDirectoryPath, worktreeID: "missing",
                    worktreeRootPath: "/var/empty/repoprompt-missing-worktree-\(UUID().uuidString)", source: "test"
                )]
            })
            XCTAssertEqual(slotRequests.withLock { $0 }, 0, "\(agent)")
        }
    }

    private func assertUnsentFirstMessageReturns(
        agent: AgentProviderKind,
        endsAs terminalState: AgentSessionRunState,
        mcpServerEnabler: @escaping AgentModeViewModel.MCPServerEnabler,
        prepare: (AgentModeViewModel.TabSession) -> Void = { _ in }
    ) async throws {
        let controller = MonitorFakeNativeController()
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .openCode, commandPath: "/usr/bin/false")
        let fixture = try await makeFixture(
            agent: agent, claudeController: controller, acpProvider: provider, mcpServerEnabler: mcpServerEnabler
        )
        let viewModel = fixture.viewModel
        let session = fixture.session
        prepare(session)
        let file = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
        session.pendingFileAttachments = [file]
        let firstSubmission = await viewModel.submitUserTurn(text: "first", tabID: fixture.tabID)
        XCTAssertEqual(firstSubmission, .submitted, "\(agent)")
        XCTAssertTrue(session.items.contains { $0.kind == .user && $0.text == "first" }, "\(agent)")
        _ = viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "newer draft", acknowledgingThrough: 0)

        try await AsyncTestWait.waitUntil("\(agent) to return the message", timeout: 10) {
            session.runState == terminalState && !session.items.contains { $0.kind == .user }
        }
        await session.agentTask?.value
        let sent = await controller.sentCount
        XCTAssertEqual(sent, 0, "\(agent)")
        XCTAssertTrue(provider.promptedMessages.isEmpty, "\(agent)")
        XCTAssertEqual(viewModel.test_drafts.text(for: fixture.tabID), "first\nnewer draft", "\(agent)")
        XCTAssertEqual(session.pendingFileAttachments, [file], "\(agent)")
        XCTAssertEqual(session.items.contains { $0.kind == .error }, terminalState == .failed, "\(agent)")
    }

    /// The first message and what waits behind it come back as one group, in the order sent.
    func testRefusedFirstMessageReturnsOnTopOfTheMessagesBehindIt() async throws {
        #if DEBUG
            for waitsAsSteer in [true, false] {
                let (fixture, controller) = try await makeUnroutedClaudeFixture(waitSeconds: 1)
                let viewModel = fixture.viewModel
                let session = fixture.session
                var routeChecks = 0
                viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in
                    routeChecks += 1
                    return nil
                }
                let firstSubmission = await viewModel.submitUserTurn(text: "first", tabID: fixture.tabID)
                XCTAssertEqual(firstSubmission, .submitted)
                try await AsyncTestWait.waitUntil("the first message to wait for its route", timeout: 10) { routeChecks >= 3 }
                let row = try XCTUnwrap(session.items.last { $0.kind == .user && $0.text == "first" })

                let file = AgentFileAttachment(source: .url("https://example.invalid/second.png"))
                if waitsAsSteer {
                    let secondSubmission = await viewModel.submitUserTurn(text: "second", tabID: fixture.tabID)
                    XCTAssertEqual(secondSubmission, .submitted)
                    XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
                } else {
                    let turn = AgentQueuedComposerTurn(
                        displayText: "second", attachments: [file], tags: [], workflow: nil, workflowGeneration: 0
                    )
                    session.pendingInstructions.append(.init(
                        providerText: "second", localDraftText: "second",
                        stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
                    ))
                }
                _ = viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "newer draft", acknowledgingThrough: 0)
                await session.agentTask?.value

                let label = waitsAsSteer ? "waiting steer" : "queue with a file"
                let sent = await controller.sentCount
                XCTAssertEqual(sent, 0, label)
                XCTAssertEqual(viewModel.test_drafts.text(for: fixture.tabID), "first\nsecond\nnewer draft", label)
                XCTAssertEqual(session.pendingFileAttachments, waitsAsSteer ? [] : [file], label)
                XCTAssertFalse(session.items.contains { $0.id == row.id }, label)
                XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty && session.pendingInstructions.isEmpty, label)
            }
        #else
            throw XCTSkip("Route authority seams require DEBUG helpers.")
        #endif
    }

    private func assertClaudeNativeLostRouteRecovery(
        readiness: [Bool],
        finalRoutePresence: [Bool]
    ) async throws {
        let firstController = MonitorFakeNativeController()
        let replacementController = MonitorFakeNativeController()
        var controllers = [firstController, replacementController]
        let coordinator = ClaudeAgentModeCoordinator(
            windowID: 1,
            workspacePathProvider: { _ in nil },
            claudeControllerFactory: { _, _, _, _ in
                controllers.removeFirst()
            }
        )
        let providerBindingService = AgentModeProviderBindingService()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        let scope = AgentSessionRuntimeStore.shared.makeScope()
        defer { scope.replaceSessions([:]) }
        scope.replaceSessions([session.tabID: session])
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: UUID()))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        _ = try XCTUnwrap(
            session.permitsBoundOperationAndSave ? session.currentRestorationBindingToken : nil,
            "The fixture must establish restoration before exercising provider dispatch."
        )
        let runID = UUID()
        session.installRunID(runID)
        session.runState = .running
        let ownership = session.beginRunAttempt(source: "test.claude.catalog-route-recovery")

        let endpoint = try DomainAgentSessionLinkEndpointIdentity(
            windowID: 1, workspaceID: UUID(), tabID: session.tabID,
            sessionID: XCTUnwrap(session.activeAgentSessionID),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 0
        )
        let routeToken = AgentSessionLinkRunCatalogRouteToken(
            runID: runID, observerEndpoint: endpoint, connectionID: UUID(),
            routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
        )
        var pendingReadiness = readiness
        var pendingFinalRoutePresence = finalRoutePresence
        var physicalDispatchNotAttemptedCount = 0
        var routeWaitsOffered: [Bool] = []
        var policyReinstalls = 0
        coordinator.installHostCapabilities(
            .init(
                isSessionCurrent: { candidate in candidate === session },
                requestUIRefresh: { _, _ in },
                scheduleSave: { _ in },
                stageClaudeResumeRecoveryHandoff: { _ in true },
                prependPendingHandoff: { text, _ in text },
                qualifyAgentSessionLinkProviderInputRoute: { _, routeWait in
                    // An immediate `.unavailable` here stands in for a route wait that ran out.
                    routeWaitsOffered.append(routeWait != nil)
                    return pendingReadiness.removeFirst() ? .ready(routeToken) : .unavailable
                },
                hasCurrentAgentSessionLinkProviderInputRoute: { _, _ in
                    // Route state persists through the additional post-configuration proof fence.
                    pendingFinalRoutePresence.isEmpty ? finalRoutePresence.last == true : pendingFinalRoutePresence.removeFirst()
                },
                decorateAgentSessionLinkPrompt: { text, _, _ in
                    .init(text: text, claim: nil, mustAbortDispatch: false)
                },
                acquireAgentSessionLinkPhysicalDispatch: { _, _ in true },
                recordAgentSessionLinkPhysicalDispatchNotAttempted: { _, _ in
                    physicalDispatchNotAttemptedCount += 1
                },
                recordAgentSessionLinkPhysicalDispatchFailure: { _, _ in },
                acceptAgentSessionLinkPromptClaim: { _, _, _ in }
            ),
            providerBindingService: providerBindingService
        )

        let outcome = await coordinator.test_sendClaudeNativeMessage(
            session: session,
            text: "continue oversight",
            attachments: [],
            intent: .runAttempt(ownership: ownership, runID: runID),
            allowsCatalogRouteControllerRecovery: true,
            reinstallRunRoutingPolicy: {
                policyReinstalls += 1
                return true
            }
        )
        let firstSentCount = await firstController.sentCount
        let firstShutdownCount = await firstController.shutdownCount
        let firstResumeIDs = await firstController.startOrResumeExistingSessionIDs
        let replacementMessages = await replacementController.sentMessages
        let replacementResumeIDs = await replacementController.startOrResumeExistingSessionIDs

        XCTAssertEqual(outcome, .sent)
        XCTAssertTrue(pendingReadiness.isEmpty)
        XCTAssertTrue(pendingFinalRoutePresence.isEmpty)
        XCTAssertEqual(physicalDispatchNotAttemptedCount, 0)
        XCTAssertEqual(firstSentCount, 0)
        XCTAssertEqual(firstShutdownCount, 1)
        XCTAssertEqual(firstResumeIDs.count, 1)
        let firstResumeID = try XCTUnwrap(firstResumeIDs.first)
        XCTAssertNil(firstResumeID)
        XCTAssertEqual(replacementResumeIDs, ["monitor-native-session"])
        XCTAssertEqual(replacementMessages, ["continue oversight"])
        XCTAssertEqual(session.runID, runID, "route recovery preserves the logical process run")
        // Both controllers were launched by this send, so each qualification may wait for its route.
        XCTAssertEqual(routeWaitsOffered, [true, true])
        XCTAssertEqual(policyReinstalls, 1, "the recycle re-arms the run policy for the replacement's MCP child")
    }

    func testClaudeNativeCatalogReadinessUsesExactReadyRoute() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .claudeCode)
            fixture.session.installRunID(UUID())
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { candidate in
                candidate == endpoint
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = {
                requestedRunID,
                requestedWindowID,
                requestedTabID in
                guard requestedRunID == runID,
                      requestedWindowID == endpoint.windowID,
                      requestedTabID == endpoint.tabID
                else { return nil }
                return routeToken
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { candidate, requestedTabID in
                candidate == routeToken && requestedTabID == endpoint.tabID
            }
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(
                AgentSessionLinkRunCatalogProjection(
                    runID: runID,
                    routeToken: routeToken,
                    projectionRevision: 1,
                    hasAgentSessionLink: true,
                    hasAnyActiveLink: true
                ),
                to: endpoint
            )

            let readiness = await fixture.viewModel.test_linkExecution.qualifyProviderInputRoute(for: fixture.session)
            XCTAssertEqual(readiness, .ready(routeToken))
            XCTAssertTrue(
                fixture.viewModel.test_linkExecution.agentSessionLinkHasCurrentProviderInputRoute(for: fixture.session, qualification: readiness)
            )
        #else
            throw XCTSkip("Catalog route seams require DEBUG helpers.")
        #endif
    }

    func testClaudeNativeCatalogReadinessIsNotRequiredWithoutActiveOutboundLink() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .claudeCode)
            fixture.session.installRunID(UUID())
            _ = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in false }

            let readiness = await fixture.viewModel.test_linkExecution.qualifyProviderInputRoute(for: fixture.session)
            XCTAssertEqual(readiness, .notRequired)
        #else
            throw XCTSkip("Catalog route seams require DEBUG helpers.")
        #endif
    }

    func testClaudeNativeFinalCatalogFenceRejectsStaleRouteToken() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .claudeCode)
            fixture.session.installRunID(UUID())
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in
                routeToken
            }
            fixture.viewModel.test_linkExecution.test_agentSessionLinkCurrentRunCatalogRouteToken = { _, _ in false }
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(
                AgentSessionLinkRunCatalogProjection(
                    runID: runID,
                    routeToken: routeToken,
                    projectionRevision: 1,
                    hasAgentSessionLink: true,
                    hasAnyActiveLink: true
                ),
                to: endpoint
            )

            let readiness = await fixture.viewModel.test_linkExecution.qualifyProviderInputRoute(for: fixture.session)
            XCTAssertEqual(readiness, .ready(routeToken))
            XCTAssertFalse(
                fixture.viewModel.test_linkExecution.agentSessionLinkHasCurrentProviderInputRoute(for: fixture.session, qualification: readiness)
            )
        #else
            throw XCTSkip("Catalog route seams require DEBUG helpers.")
        #endif
    }

    // MARK: Waiting-instruction continuations

    func testWaitingForInstructionValidatesLifecycleTargetOnMainActor() async throws {
        let fixture = try await makeFixture(agent: .claudeCode)
        fixture.session.beginRunAttempt(source: "test.waiting.lifecycle")
        fixture.session.pendingInstructions = ["continue the review"]
        let target = try await fixture.viewModel.resolveAgentSessionLifecycleMutationTarget(
            tabID: fixture.tabID, expectedSessionID: fixture.sessionID, intent: .waitForInstruction
        )

        let response = try await fixture.viewModel.waitForNextUserInstruction(target: target)

        XCTAssertEqual(response.text, "continue the review")
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
    }

    func testQueuedContinuationComposesAtDrainTimeWithCurrentMembership() async throws {
        let fixture = try await makeFixture(agent: .claudeCode)
        fixture.session.beginRunAttempt(source: "test.waiting.adapter")
        // The instruction was queued before any monitor existed; membership is read at drain time.
        fixture.session.pendingInstructions = ["queued instruction"]
        fixture.inventory.publish(revision: 1, targetCount: 2)

        let response = try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID)

        let text = try XCTUnwrap(response.text)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            text,
            userContent: "queued instruction"
        )
        XCTAssertTrue(text.contains("count=\"2\""))
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testCatalogReadinessRejectsAppliedProjectionWithoutAuthoritativeRouteToken() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .codexExec)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.session.installRunID(UUID())
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            XCTAssertNil(
                fixture.viewModel.test_linkExecution.agentSessionLinkPromptInventoryBySessionID[fixture.sessionID],
                "prompt inventory is intentionally withheld"
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            let manager = ServerNetworkManager.shared
            let unready = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)

            let readiness = Task {
                await fixture.viewModel.test_linkExecution.qualifyProviderInputRoute(for: fixture.session)
            }
            let readyProjection = AgentSessionLinkRunCatalogProjection(
                runID: runID,
                routeToken: routeToken,
                projectionRevision: unready.projectionRevision + 1,
                hasAgentSessionLink: true,
                hasAnyActiveLink: true
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(readyProjection, to: endpoint)
            let published = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: true
            )
            XCTAssertEqual(published, readyProjection)
            let readinessOutcome = await readiness.value
            XCTAssertEqual(
                readinessOutcome,
                .unavailable,
                "an applied same-run/endpoint projection cannot prove the server's authoritative connection token"
            )
            await manager.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testCodexContinuationMissingRouteRestoresInstructionWithoutResumingProvider() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .codexExec)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            let manager = ServerNetworkManager.shared
            let unready = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in nil }

            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            fixture.session.codexController = controller
            // A provider-owned wait has a current attempt; without it C2 correctly refuses input
            // before this fixture's route gate, so the gate would never be reached.
            fixture.session.beginRunAttempt(source: "test.waiting.adapter")
            let waiting = Task {
                try await fixture.viewModel.waitForNextUserInstruction(
                    tabID: fixture.tabID,
                    timeoutSeconds: 30
                )
            }
            defer { cancelWaitingInstructionForTest(fixture.session) }
            try await AsyncTestWait.waitUntil("the timeout continuation to install") {
                fixture.session.instructionContinuation != nil
            }
            let waitID = fixture.session.instructionWaitID
            let rawDraft = "  recover this waiting instruction  "
            let submission = await fixture.viewModel.submitUserTurn(
                text: rawDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                tabID: fixture.tabID,
                rawDraftText: rawDraft
            )
            XCTAssertEqual(submission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            try await AsyncTestWait.waitUntil(
                "continuation route refusal rollback",
                timeout: 15
            ) {
                await MainActor.run { fixture.viewModel.draftRestorationEvent?.text == rawDraft }
            }
            XCTAssertNotNil(fixture.session.instructionContinuation)
            XCTAssertEqual(fixture.session.instructionWaitID, waitID)
            XCTAssertEqual(fixture.session.runState, .waitingForUser)
            XCTAssertTrue(fixture.session.items.allSatisfy { $0.kind != .user })
            XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), rawDraft)
            let restorationMessage = await MainActor.run { fixture.viewModel.draftRestorationEvent?.message }
            XCTAssertTrue(
                restorationMessage?.contains("route qualification was unavailable") == true
            )

            cancelWaitingInstructionForTest(fixture.session)
            _ = try? await waiting.value
            await manager.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
            withExtendedLifetime(controller) {}
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testRapidCodexContinuationSubmissionsSerializeAndRestoreUnconsumedSecondInstruction() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .codexExec)
            let authorityGate = CatalogAuthorityGate()
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in
                await authorityGate.requirement()
            }
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = {
                requestedRunID,
                requestedWindowID,
                requestedTabID in
                guard requestedRunID == routeToken.runID,
                      requestedWindowID == routeToken.observerEndpoint.windowID,
                      requestedTabID == routeToken.observerEndpoint.tabID
                else { return nil }
                return routeToken
            }
            let manager = ServerNetworkManager.shared
            let unready = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)

            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            fixture.session.codexController = controller
            // A provider-owned wait has a current attempt; without it C2 correctly refuses input
            // before this fixture's route gate, so the gate would never be reached.
            fixture.session.beginRunAttempt(source: "test.waiting.adapter")
            let waiting = Task {
                try await fixture.viewModel.waitForNextUserInstruction(
                    tabID: fixture.tabID,
                    timeoutSeconds: 10
                )
            }
            try await AsyncTestWait.waitUntil("the rapid-submit continuation to install") {
                fixture.session.instructionContinuation != nil
            }

            let firstSubmission = await fixture.viewModel.submitUserTurn(text: "first instruction", tabID: fixture.tabID)
            XCTAssertEqual(firstSubmission, .submitted)
            await authorityGate.waitUntilEntered()
            let secondDraft = "second instruction"
            let secondSubmission = await fixture.viewModel.submitUserTurn(
                text: secondDraft,
                tabID: fixture.tabID,
                rawDraftText: secondDraft
            )
            XCTAssertEqual(secondSubmission, .submitted)
            _ = fixture.viewModel.test_drafts.performStoreDraft(tabID: fixture.tabID, text: "", acknowledgingThrough: 0)

            await authorityGate.open()
            // Both submissions raced under an unknown catalog; do not heal it to resume.
            let response = try await waiting.value
            XCTAssertTrue(try XCTUnwrap(response.text).contains("first instruction"))
            try await AsyncTestWait.waitUntil("the queued second instruction to restore") {
                await MainActor.run { fixture.viewModel.draftRestorationEvent?.text == secondDraft }
            }
            XCTAssertEqual(
                fixture.session.items.filter { $0.kind == .user }.map(\.text),
                ["first instruction"]
            )
            XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), secondDraft)
            XCTAssertNil(fixture.session.instructionContinuation)
            await manager.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
            withExtendedLifetime(controller) {}
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testCodexResumedContinuationProceedsWithoutCatalogRefresh() async throws {
        #if DEBUG
            let fixture = try await makeFixture(agent: .codexExec)
            let authorityGate = CatalogAuthorityGate()
            fixture.viewModel.test_linkExecution.test_agentSessionLinkHasActiveOutboundLink = { _ in
                await authorityGate.requirement()
            }
            fixture.inventory.publish(revision: 1, targetCount: 1)
            let runID = try XCTUnwrap(fixture.session.runID)
            let endpoint = try XCTUnwrap(
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
            let routeToken = AgentSessionLinkRunCatalogRouteToken(
                runID: runID,
                observerEndpoint: endpoint,
                connectionID: UUID(),
                routingAuthorityGeneration: 1,
                connectionLifecycleGeneration: 1
            )
            fixture.viewModel.test_linkExecution.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = {
                requestedRunID,
                requestedWindowID,
                requestedTabID in
                guard requestedRunID == routeToken.runID,
                      requestedWindowID == routeToken.observerEndpoint.windowID,
                      requestedTabID == routeToken.observerEndpoint.tabID
                else { return nil }
                return routeToken
            }
            let manager = ServerNetworkManager.shared
            let unready = await manager.debugPublishRunCatalogObservation(
                routeToken: routeToken,
                hasAgentSessionLink: nil
            )
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishRunCatalogProjection(unready, to: endpoint)

            let controller = LifecycleNoopCodexController(recorder: LifecycleRecorder())
            fixture.session.codexController = controller
            defer { withExtendedLifetime(controller) {} }
            // A provider-owned wait has a current attempt; without it C2 correctly refuses input
            // before this fixture's route gate, so the gate would never be reached.
            fixture.session.beginRunAttempt(source: "test.waiting.adapter")
            let waiting = Task {
                try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID)
            }
            try await AsyncTestWait.waitUntil("the Codex continuation to install") {
                fixture.session.instructionContinuation != nil
            }
            let expectedWaitID = fixture.session.instructionWaitID
            let expectedControllerID = fixture.session.codexController.map(ObjectIdentifier.init)
            let submission = await fixture.viewModel.submitUserTurn(text: "resumed instruction")
            XCTAssertEqual(submission, .submitted)

            await authorityGate.waitUntilEntered()
            XCTAssertNotNil(
                fixture.session.instructionContinuation,
                "active-link input remains suspended until exact route qualification finishes"
            )
            XCTAssertEqual(fixture.session.instructionWaitID, expectedWaitID)
            XCTAssertEqual(fixture.session.codexController.map(ObjectIdentifier.init), expectedControllerID)
            await authorityGate.open()

            // Never publish a ready catalog: the route, not tools/list, admits this continuation.
            let readiness = await fixture.viewModel.test_linkExecution.qualifyProviderInputRoute(for: fixture.session)
            XCTAssertEqual(readiness, .ready(routeToken))
            try? await AsyncTestWait.waitUntil(
                "exact route qualification to resume the continuation"
            ) {
                fixture.session.instructionContinuation == nil
            }
            guard fixture.session.instructionContinuation == nil else {
                cancelWaitingInstructionForTest(fixture.session)
                _ = try? await waiting.value
                return XCTFail("exact route qualification did not resume the waiting continuation")
            }
            let response = try await waiting.value
            try MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
                XCTUnwrap(response.text),
                userContent: "resumed instruction"
            )
            XCTAssertNil(fixture.session.instructionContinuation)
            await manager.cleanupRunRoutingState(for: runID, windowID: endpoint.windowID)
        #else
            throw XCTSkip("Catalog observation diagnostics require DEBUG helpers.")
        #endif
    }

    func testDequeuedInstructionRestoresAfterWriterReacquisitionDuringAugmentation() async throws {
        let fixture = try await makeFixture(agent: .openCode)
        let runtime = fixture.viewModel.test_linkExecution
        let original = try XCTUnwrap(runtime.instructionCommand(for: fixture.session))
        let scope = original.writer.scope
        let queued = AgentTabSession.PendingInstruction(providerText: "queued ordinary input", localDraftText: "original draft")
        fixture.session.pendingInstructions = [queued]
        let gate = TestReleaseFence(name: "queued augmentation before writer reacquisition")
        runtime.commands.input.test_afterProviderInputAugmentation = { await gate.enterAndWait() }
        let waiting = Task { try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID) }
        defer {
            gate.release()
            waiting.cancel()
            runtime.commands.input.test_afterProviderInputAugmentation = nil
        }
        let entered = await gate.waitUntilEntered()
        XCTAssertTrue(entered)
        XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        scope.replaceSessions([:])
        scope.replaceSessions([fixture.session.tabID: fixture.session])
        XCTAssertFalse(original.isCurrent)
        gate.release()
        do { _ = try await waiting.value
            XCTFail("A reacquired claim must not return old queued input")
        } catch { XCTAssertTrue(error is MCPError) }
        XCTAssertEqual(fixture.session.pendingInstructions, [queued], "The original dequeue still owns recovery of its input")
        XCTAssertNil(fixture.session.instructionWait)
        XCTAssertTrue(fixture.session.items.isEmpty)
    }

    /// Once the wait has returned, the tab can get another chat. The text must be back in its own by then,
    /// also when the tab is already changing chats or has the next one.
    func testStoppedInstructionIsBackInItsChatWhenTheWaitReturns() async throws {
        for (stops, changes, hasNextChat) in [(true, false, false), (true, true, false), (false, true, false), (true, true, true)] {
            let label = "stops \(stops), changes \(changes), next chat \(hasNextChat)"
            let fixture = try await makeFixture(agent: .openCode)
            let session = fixture.session
            let runtime = fixture.viewModel.test_linkExecution, host = fixture.viewModel.test_runtimeHost
            let scope = try XCTUnwrap(runtime.instructionCommand(for: session)).writer.scope
            let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
            let workspaceID = try XCTUnwrap(binding.workspaceID)
            scope.drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: { nil })
            session.pendingInstructions = [.init(providerText: "queued ordinary input", localDraftText: "original draft")]
            host.w25DrainPendingDraftOps()
            runtime.commands.input.test_afterProviderInputAugmentation = {
                // The wait is refused, a Stop keeps the message out of the queue, and draft operations have to wait.
                scope.replaceSessions([:])
                scope.replaceSessions([session.tabID: session])
                if stops { session.stopState.invalidateScheduledStarts() }
                if changes { _ = session.beginPersistentBindingTransition() }
                if hasNextChat {
                    session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
                }
                host.w25DrainPendingDraftOps()
                host.w25SnapshotCache.withLockUnchecked { $0.isDraftDrainScheduled = true }
            }
            defer { runtime.commands.input.test_afterProviderInputAugmentation = nil }

            do {
                _ = try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID)
                XCTFail("A refused wait must not return the queued input: \(label)")
            } catch { XCTAssertTrue(error is MCPError, label) }
            XCTAssertTrue(session.pendingInstructions.isEmpty, label)
            XCTAssertEqual(session.draftText, changes ? "" : "original draft", label)
            let kept = scope.drafts.unsentTextStore.takeKept(ofChat: binding.sessionID, in: workspaceID)
            XCTAssertEqual(kept, changes ? ["original draft"] : [], label)
        }
    }

    func testLocalInputDequeuedInstructionDuringReadProofRecoversQueueOrStoppedDraftExactlyOnce() async throws {
        for stopped in [false, true] {
            let fixture = try await makeFixture(agent: .claudeCode)
            let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
            addTeardownBlock { await input.cleanup() }
            await input.correction("QUEUE-RECOVERY-CORRECTION")
            let queued = AgentTabSession.PendingInstruction(providerText: "provider queued input", localDraftText: "distinct local draft")
            fixture.session.pendingInstructions = [queued]
            let gate = TestReleaseFence(name: "dequeued instruction optional Read cancellation")
            fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = { decoration in
                await gate.enterAndWait()
                return await input.bridge.proveLocalInputRead(decoration, observer: input.observer)
            }
            let waiting = Task { try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID) }
            defer { gate.release()
                waiting.cancel()
            }
            let entered = await gate.waitUntilEntered()
            XCTAssertTrue(entered)
            XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
            if stopped {
                fixture.session.stopState.invalidateScheduledStarts()
            }
            waiting.cancel()
            gate.release()
            do {
                _ = try await waiting.value
                XCTFail("cancelled queued input must never return to the provider")
            } catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
            if stopped {
                XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
                XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), "distinct local draft")
            } else {
                XCTAssertEqual(fixture.session.pendingInstructions, [queued])
                XCTAssertEqual(fixture.viewModel.test_drafts.text(for: fixture.tabID), "")
            }
            let snapshot = try XCTUnwrap(input.host.publishedPassiveNoticesByEndpoint[input.observer])
            let inventory = try XCTUnwrap(input.host.publishedPromptInventories[input.observer.sessionID])
            let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
            XCTAssertNotNil(input.bridge.localInputDecoration(observer: input.observer, inventory: inventory, baseline: baseline))
            if !stopped {
                fixture.viewModel.test_linkExecution.test_agentSessionLinkLocalInputReadProof = nil
                let response = try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID)
                let acceptedText = try XCTUnwrap(response.text)
                XCTAssertTrue(acceptedText.contains("provider queued input"))
                XCTAssertTrue(acceptedText.contains("QUEUE-RECOVERY-CORRECTION"))
                try input.assertConsumed()
                XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
            }
        }
    }

    func testLocalInputRealAuthorityWaitingContinuationPhysicalResume() async throws {
        let fixture = try await makeFixture(agent: .claudeCode)
        fixture.inventory.publish(revision: 1, targetCount: 1)
        let input = try await AgentSessionLinkTransportLocalInputFixture.install(on: fixture.viewModel, session: fixture.session)
        addTeardownBlock { await input.cleanup() }
        await input.correction("WAITING-AUTHORITY-CORRECTION")
        let waiting = Task { try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID) }
        try await AsyncTestWait.waitUntil("positive Read waiting continuation") {
            fixture.session.instructionContinuation != nil
        }
        _ = await fixture.viewModel.submitUserTurn(text: "existing resumed instruction")
        let response = try await waiting.value
        let text = try XCTUnwrap(response.text)
        XCTAssertTrue(text.contains("<user_input at="))
        XCTAssertTrue(text.contains("WAITING-AUTHORITY-CORRECTION"))
        try input.assertConsumed()
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
    }

    func testResumedContinuationCarriesExactlyOneSupplementAndConsumesItOnce() async throws {
        let fixture = try await makeFixture(agent: .claudeCode)
        fixture.session.beginRunAttempt(source: "test.waiting.adapter")
        fixture.inventory.publish(revision: 1, targetCount: 1)

        let waiting = Task {
            try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID)
        }
        try await AsyncTestWait.waitUntil("the waiting continuation to install") {
            fixture.session.instructionContinuation != nil
        }

        _ = await fixture.viewModel.submitUserTurn(text: "resumed instruction")

        let response = try await waiting.value
        let text = try XCTUnwrap(response.text)
        MonitorSupplementAssertions.assertCarriesExactlyOneSupplement(
            text,
            userContent: "resumed instruction"
        )
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)

        // The revision is consumed: a later queued continuation at the same membership is quiet.
        fixture.session.runState = .idle
        fixture.session.pendingInstructions = ["later instruction"]
        let later = try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID)
        try MonitorSupplementAssertions.assertCarriesNoSupplement(XCTUnwrap(later.text))
    }
}

// MARK: - Non-Codex fakes

actor MonitorFakeNativeController: NativeAgentRuntimeControlling, MCPRunRoutingCleanupRetaining {
    private var ownedRouting: MCPRunRoutingCleanupReceipt?
    private var routeInstallation: Task<Void, Error>?
    private var connectOwnedRoute: (@MainActor @Sendable (MCPRunRoutingCleanupReceipt) async throws -> Void)?

    init(connectOwnedRoute: (@MainActor @Sendable (MCPRunRoutingCleanupReceipt) async throws -> Void)? = nil) {
        self.connectOwnedRoute = connectOwnedRoute
    }

    func installOwnedRouteConnector(_ connect: @escaping @MainActor @Sendable (MCPRunRoutingCleanupReceipt) async throws -> Void) {
        connectOwnedRoute = connect
    }

    /// Fake controllers share the test process PID. Install this controller's exact receipt
    /// without opening a second socket that could consume another controller's policy.
    @MainActor
    static func installFixtureRoute(_ receipt: MCPRunRoutingCleanupReceipt, tabID: UUID) async throws -> UUID {
        let route = try XCTUnwrap(receipt.routeOwner)
        let network = ServerNetworkManager.shared
        let connectionID = UUID()
        do {
            guard !Task.isCancelled, !receipt.isConsumed, !route.isClosing else { throw CancellationError() }
            let installation = await route.installPendingPolicy(receipt, connectionID: connectionID, clientName: nil, tabID: tabID)
            if installation == nil, Task.isCancelled || receipt.isConsumed || route.isClosing {
                throw CancellationError()
            }
            let token = try XCTUnwrap(installation?.token)
            let canCommit = await route.canCommitPendingPolicy(receipt, token: token)
            if !canCommit, Task.isCancelled || receipt.isConsumed || route.isClosing {
                throw CancellationError()
            }
            _ = try XCTUnwrap(canCommit ? token : nil, "The fake transport must retain the originating policy")
            let generation = try XCTUnwrap(receipt.routingWaitGeneration)
            await network.debugSeedConnectionRunRouting(
                connectionID: connectionID, runID: receipt.runID, purpose: .agentModeRun,
                windowID: route.identity.routeID, registration: receipt
            )
            await MCPRoutingWaiter.notifyRouted(runID: receipt.runID, generation: generation)
            return connectionID
        } catch {
            await network.cleanupRunRoutingState(ownedBy: receipt)
            await network.debugRemoveConnection(connectionID)
            throw error
        }
    }

    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        guard let connectOwnedRoute, !receipt.isConsumed else { return false }
        if ownedRouting == receipt { return true }
        let previous = ownedRouting
        let pending = routeInstallation
        guard previous == nil || previous?.routeOwner === receipt.routeOwner else { return false }
        ownedRouting = receipt
        routeInstallation = Task {
            _ = await pending?.result
            if let previous { await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: previous) }
            try await connectOwnedRoute(receipt)
        }
        return true
    }

    func emit(_ event: NativeAgentRuntimeEvent) {
        continuation?.yield(event)
    }

    private var configuration = SessionLinkNativeConfigurationFixture()
    private(set) var sentMessages: [String] = []
    private(set) var sentDeliveries: [NativeAgentRuntimeUserMessageDelivery] = []
    private(set) var permissionResponses: [(id: String, decision: AgentApprovalDecision)] = []
    private(set) var inputBoundaryCalls: [String] = []
    private var immediateReplyDuringSend = false
    private var immediateReply = "immediate-steer-reply"
    private var rejectBeforeWrite = false
    private(set) var rejectedSendCount = 0
    private var cooperativeSteeringSupported = false

    func setSupportsCooperativeSteering(_ enabled: Bool) {
        cooperativeSteeringSupported = enabled
    }

    func setRejectBeforeWrite(_ enabled: Bool) {
        rejectBeforeWrite = enabled
    }

    private var autoApproves = false

    func setAutoApproves(_ enabled: Bool) {
        autoApproves = enabled
    }

    func autoApproveAdmittedPermissionRequest(
        id _: String, admission _: @Sendable (String) async -> NativeAgentRuntimePermissionAdmission
    ) async -> Bool {
        autoApproves
    }

    private var interruptedTurnID: UUID?

    func setInterruptedTurnID(_ id: UUID) {
        interruptedTurnID = id
    }

    private let permissionAnswer = OSAllocatedUnfairLock<(@Sendable () async -> Bool)?>(initialState: nil)

    /// Whether this process takes a new permission level. Without an answer, nothing is staged.
    nonisolated func setPermissionAnswer(_ answer: @escaping @Sendable () async -> Bool) {
        permissionAnswer.withLock { $0 = answer }
    }

    nonisolated func stagePermissionPolicy(_: NativeAgentRuntimePermissionPolicy) -> UInt64? {
        permissionAnswer.withLock { $0 == nil ? nil : 1 }
    }

    func applyStagedPermissionPolicy(revision _: UInt64) async -> Bool {
        await permissionAnswer.withLock { $0 }?() ?? false
    }

    func setImmediateReplyDuringSend(_ enabled: Bool, text: String = "immediate-steer-reply") {
        immediateReplyDuringSend = enabled
        immediateReply = text
    }

    private var lastSentTurnID: UUID?

    func completeLastTurn(text: String? = nil, status: NativeAgentRuntimeTurnStatus = .completed) {
        guard let lastSentTurnID else { return }
        _ = events // Buffer an immediate reply even if the real runner has not subscribed yet.
        if let text {
            continuation?.yield(.stream(.init(type: "content", text: text)))
        }
        continuation?.yield(.turnCompleted(turnID: lastSentTurnID, status: status))
        self.lastSentTurnID = nil
    }

    private(set) var shutdownCount = 0
    private(set) var startOrResumeExistingSessionIDs: [String?] = []
    private var rejectResume = false
    private var rejectStart = false
    private var turnInFlight = false
    private var failSendAfterRecord = false
    private var sendSuspension: (@Sendable () async -> Void)?
    private var shutdownSuspension: (@Sendable () async -> Void)?
    private var interruptSuspension: (@Sendable () async -> Void)?

    func setInterruptSuspension(_ suspension: @escaping @Sendable () async -> Void) {
        interruptSuspension = suspension
    }

    func setSendSuspension(_ suspension: @escaping @Sendable () async -> Void) {
        sendSuspension = suspension
    }

    func setShutdownSuspension(_ suspension: @escaping @Sendable () async -> Void) {
        shutdownSuspension = suspension
    }

    private var finishEventsAfterSend = false

    func setFinishEventsAfterSend(_ value: Bool) {
        finishEventsAfterSend = value
    }

    func setTurnInFlight(_ value: Bool) {
        turnInFlight = value
    }

    func setRejectResume(_ value: Bool) {
        rejectResume = value
    }

    func setRejectStart(_ value: Bool) {
        rejectStart = value
    }

    func setFailSendAfterRecord(_ value: Bool) {
        failSendAfterRecord = value
    }

    private var stream: AsyncStream<NativeAgentRuntimeEvent>?
    private var continuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation?

    var sentCount: Int {
        sentMessages.count
    }

    private(set) var hasActiveSession = true

    /// The next `startOrResume` restarts the process in this same controller.
    func exitProcess() {
        hasActiveSession = false
    }

    var hasTurnInFlight: Bool {
        turnInFlight
    }

    var supportsCooperativeSteering: Bool {
        cooperativeSteeringSupported
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        if let stream {
            return stream
        }
        let created = AsyncStream<NativeAgentRuntimeEvent> { continuation in
            self.continuation = continuation
        }
        stream = created
        return created
    }

    func ensureEventsStreamReady() async {
        _ = events
    }

    func resetEventsStreamForNewRun() async {}

    func startOrResume(
        existingSessionID: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        configuration.replaceProcess()
        hasActiveSession = true
        startOrResumeExistingSessionIDs.append(existingSessionID)
        if rejectStart || (rejectResume && existingSessionID != nil) {
            throw NativeAgentRuntimeControllerError.processNotRunning
        }
        try await routeInstallation?.value
        return NativeAgentRuntimeSessionRef(sessionID: existingSessionID ?? "monitor-native-session")
    }

    func currentSessionRef() async -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "monitor-native-session")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        _ = configuration.apply()
    }

    private var configurationGate: CatalogAuthorityGate?

    fileprivate func setConfigurationGate(_ gate: CatalogAuthorityGate?) {
        configurationGate = gate
    }

    func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
        if let configurationGate {
            _ = await configurationGate.requirement()
        }
        return configuration.apply()
    }

    func sendUserMessage(_ text: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        try await sendUserMessage(text, configuration: proof, delivery: .standard)
    }

    func sendUserMessage(
        _ text: String,
        configuration proof: NativeAgentRuntimeConfigurationProof,
        delivery: NativeAgentRuntimeUserMessageDelivery
    ) async throws -> UUID {
        try configuration.validate(proof)
        if delivery == .cooperativeNext, !cooperativeSteeringSupported {
            await sendSuspension?()
            throw NativeAgentRuntimeControllerError.cooperativeSteeringUnsupported
        }
        if rejectBeforeWrite {
            rejectedSendCount += 1
            await sendSuspension?()
            if Task.isCancelled { throw NativeAgentRuntimeControllerError.cancelledBeforeWrite }
            throw NativeAgentRuntimeControllerError.configurationNotCurrent
        }
        inputBoundaryCalls.append(delivery == .cooperativeNext ? "send:cooperative" : "send")
        sentMessages.append(text)
        sentDeliveries.append(delivery)
        if immediateReplyDuringSend {
            let id = UUID()
            lastSentTurnID = id
            continuation?.yield(.stream(.init(type: "content", text: immediateReply)))
            continuation?.yield(.turnsCompleted(turnIDs: [id], status: .completed))
            await sendSuspension?()
            return id
        }
        await sendSuspension?()
        if failSendAfterRecord {
            throw NativeAgentRuntimeControllerError.processNotRunning
        }
        let turnID = UUID()
        lastSentTurnID = turnID
        if finishEventsAfterSend {
            _ = events
            continuation?.finish()
        }
        return turnID
    }

    func sendUserMessage(_ text: String) async throws -> UUID {
        sentMessages.append(text)
        await sendSuspension?()
        if failSendAfterRecord {
            throw NativeAgentRuntimeControllerError.processNotRunning
        }
        let turnID = UUID()
        lastSentTurnID = turnID
        if finishEventsAfterSend {
            _ = events
            continuation?.finish()
        }
        return turnID
    }

    func interruptTurn(reason: String) async -> NativeAgentRuntimeInterruptOutcome {
        inputBoundaryCalls.append("interrupt:\(reason)")
        await interruptSuspension?()
        if let id = interruptedTurnID {
            interruptedTurnID = nil
            continuation?.yield(.turnsCompleted(turnIDs: [id], status: .cancelled))
        }
        return .noTurnInFlight
    }

    func shutdown() async {
        await shutdownSuspension?()
        configuration.replaceProcess()
        shutdownCount += 1
        continuation?.finish()
        let installation = routeInstallation
        let receipt = ownedRouting
        routeInstallation = nil
        ownedRouting = nil
        installation?.cancel()
        _ = await installation?.result
        if let receipt { await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt) }
    }

    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) async {
        permissionResponses.append((id, decision))
        inputBoundaryCalls.append("permission:\(id):\(decision)")
    }
}

/// Records each run-policy install while forwarding it to the shared manager, so a Claude run's
/// lease arms its expected-PID policy exactly as production does and a recycle's re-arm is visible.
final class MonitorRunPolicyInstallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var runIDs: [UUID] = []

    var installedRunIDs: [UUID] {
        lock.withLock { runIDs }
    }

    private func record(_ runID: UUID?) {
        guard let runID else { return }
        lock.withLock { runIDs.append(runID) }
    }

    var installer: AgentModeViewModel.ConnectionPolicyInstaller {
        { [self] clientName, windowID, restrictedTools, oneShot, reason, ttl, tabID, runID, additionalTools, purpose, taskLabelKind, allowsExternalControl, requiresExpectedPID in
            record(runID)
            await ServerNetworkManager.shared.installClientConnectionPolicy(
                for: clientName,
                windowID: windowID,
                restrictedTools: restrictedTools,
                oneShot: oneShot,
                reason: reason,
                ttl: ttl,
                tabID: tabID,
                runID: runID,
                additionalTools: additionalTools,
                purpose: purpose,
                taskLabelKind: taskLabelKind,
                allowsAgentExternalControlTools: allowsExternalControl,
                requiresExpectedAgentPID: requiresExpectedPID
            )
        }
    }
}

// MARK: - Codex fakes

/// Provider calls span controller lifetimes, while each fake keeps its own connection state.
final class MonitorCodexDispatchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    typealias Start = (text: String, model: String?, effort: String?, tier: String?)
    private var started: [Start] = []

    var starts: [Start] {
        lock.withLock { started }
    }

    var startedTurns: [String] {
        starts.map(\.text)
    }

    func recordStart(_ start: Start) -> Int {
        lock.withLock {
            started.append(start)
            return started.count
        }
    }
}

final class MonitorFakeCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    func emit(_ event: CodexNativeSessionController.Event) {
        continuation.yield(event)
    }

    private let dispatches: MonitorCodexDispatchRecorder
    private let rejectFirstStartForAuth: Bool
    private let processID: pid_t?
    private let lock = NSLock()
    private var started: [String] = []
    private var steered: [String] = []
    private var activeTurnID: String?
    private var threadStarted = false
    private var startOrResumeHook: (@Sendable () async -> Void)?
    private var sendGate: TestReleaseFence?
    private var turnPermissionPreparationGate: TestReleaseFence?
    private var routingExpectation: (runID: UUID, routeID: Int, owner: MCPHostRouteResources)?
    private var routingReceipts: [MCPRunRoutingCleanupReceipt] = []
    private var didShutDown = false

    func expectRouting(runID: UUID, routeID: Int, owner: MCPHostRouteResources) {
        lock.withLock { routingExpectation = (runID, routeID, owner) }
    }

    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        lock.withLock {
            guard let routingExpectation, !didShutDown, !receipt.isConsumed,
                  receipt.managerIdentity == ObjectIdentifier(ServerNetworkManager.shared),
                  receipt.runID == routingExpectation.runID, receipt.routeID == routingExpectation.routeID,
                  receipt.routeOwner === routingExpectation.owner else { return false }
            if !routingReceipts.contains(receipt) { routingReceipts.append(receipt) }
            return true
        }
    }

    func setSendGate(_ gate: TestReleaseFence?) {
        lock.withLock { sendGate = gate }
    }

    func setTurnPermissionPreparationGate(_ gate: TestReleaseFence?) {
        lock.withLock { turnPermissionPreparationGate = gate }
    }

    func prepareUserTurnPermissions() async {
        let gate = lock.withLock { turnPermissionPreparationGate }
        await gate?.enterAndWait()
    }

    private var snapshotGate: CatalogAuthorityGate?

    fileprivate func setSnapshotGate(_ gate: CatalogAuthorityGate) {
        lock.withLock { snapshotGate = gate }
    }

    private var startGate: CatalogAuthorityGate?
    private var loseFirstStartReceipt = false
    private var failStartAfterGate = false
    private var startSuspension: (@Sendable () async -> Void)?

    func setStartFailure(_ value: Bool, onStart: @escaping @Sendable () async -> Void) {
        lock.withLock {
            failStartAfterGate = value
            startSuspension = onStart
        }
    }

    fileprivate func setStartGate(_ gate: CatalogAuthorityGate, fail: Bool, loseFirstReceipt: Bool = false) {
        lock.withLock {
            startGate = gate
            failStartAfterGate = fail
            loseFirstStartReceipt = loseFirstReceipt
        }
    }

    /// When set, `steerUserTurn` throws it instead of accepting, which is how the runtime lands in
    /// the queued-fallback path.
    var steerFailure: CodexTurnSteerError?
    @AgentSessionActor var canReconcile = true
    @AgentSessionActor var onPrepareReconciliation: (() -> Void)?
    @AgentSessionActor private(set) var preparedTurnIDs: [String] = []
    /// Intercepts each physical steer attempt to drive the actual bounded transport retry.
    var steerHandler: (@MainActor @Sendable (String, String) async throws -> CodexTurnSteerReceipt)?
    /// Runtime status the queued-fallback pump reads. Idle unless a test deliberately holds it.
    var threadRuntimeStatus: CodexNativeSessionController.ThreadSnapshot.RuntimeStatus {
        get { lock.withLock { runtimeStatus } }
        set { lock.withLock { runtimeStatus = newValue } }
    }

    private var runtimeStatus: CodexNativeSessionController.ThreadSnapshot.RuntimeStatus = .idle
    private let continuation: AsyncStream<CodexNativeSessionController.Event>.Continuation
    private let stream: AsyncStream<CodexNativeSessionController.Event>

    init(dispatches: MonitorCodexDispatchRecorder, rejectFirstStartForAuth: Bool = false, processID: pid_t? = nil) {
        self.dispatches = dispatches
        self.rejectFirstStartForAuth = rejectFirstStartForAuth
        self.processID = processID
        var storedContinuation: AsyncStream<CodexNativeSessionController.Event>.Continuation!
        stream = AsyncStream { storedContinuation = $0 }
        continuation = storedContinuation
    }

    func routingProcessID() async -> pid_t? {
        processID
    }

    var startedTurns: [String] {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    var steeredTurns: [String] {
        lock.lock()
        defer { lock.unlock() }
        return steered
    }

    func markActiveTurn(id: String) {
        lock.lock()
        activeTurnID = id
        lock.unlock()
    }

    func setStartOrResumeHook(_ hook: (@Sendable () async -> Void)?) {
        lock.lock()
        startOrResumeHook = hook
        lock.unlock()
    }

    /// False until `startOrResume` runs, exactly like the real controller.
    ///
    /// A fake that reports an active thread from construction makes `ensureCodexNativeSession`
    /// short-circuit, so the session never receives a conversation ID and can never reach a steerable
    /// authoritative turn.
    var hasActiveThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return threadStarted
    }

    var events: AsyncStream<CodexNativeSessionController.Event> {
        stream
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        let hook = lock.withLock {
            threadStarted = true
            return startOrResumeHook
        }
        await hook?()
        return CodexNativeSessionController.SessionRef(
            conversationID: "monitor-thread",
            rolloutPath: nil,
            model: model,
            reasoningEffort: reasoningEffort
        )
    }

    private var beforeCompatibilityRetryStorage: (@MainActor @Sendable (String) -> Void)?
    var beforeCompatibilityRetry: (@MainActor @Sendable (String) -> Void)? {
        get { lock.withLock { beforeCompatibilityRetryStorage } }
        set { lock.withLock { beforeCompatibilityRetryStorage = newValue } }
    }

    @AgentSessionActor func startUserTurnWithPreparedPermissions(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        retryText: () throws -> String?
    ) async throws -> CodexTurnStartReceipt {
        var accepted = text
        if let beforeCompatibilityRetry {
            await beforeCompatibilityRetry(text)
            accepted = try retryText() ?? text
        }
        return try await startUserTurn(
            text: accepted, attachments: attachments, model: model, reasoningEffort: reasoningEffort, serviceTier: serviceTier
        )
    }

    func startUserTurn(
        text: String,
        attachments _: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexTurnStartReceipt {
        let rejectsAuth = lock.withLock {
            let rejectsAuth = rejectFirstStartForAuth && started.isEmpty
            started.append(text)
            return rejectsAuth
        }
        let submissionNumber = dispatches.recordStart((text, model, reasoningEffort, serviceTier))
        if rejectsAuth {
            throw NSError(domain: "MonitorFakeCodexController", code: 401, userInfo: [NSLocalizedDescriptionKey: "unexpected status 401 Unauthorized from api.openai.com/v1/responses"])
        }
        let sendGate = lock.withLock { self.sendGate }
        await sendGate?.enterAndWait()
        let (gate, fail, suspension, lostReceipt) = lock.withLock {
            (startGate, failStartAfterGate, startSuspension, loseFirstStartReceipt && submissionNumber == 1)
        }
        await suspension?()
        if let gate { _ = await gate.requirement() }
        if lostReceipt {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        if fail { throw NativeAgentRuntimeControllerError.processNotRunning }
        return CodexTurnStartReceipt(provisionalSubmissionID: "sub-\(submissionNumber)")
    }

    func steerUserTurn(
        text: String,
        attachments _: [AgentFileAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt {
        if let steerHandler {
            return try await steerHandler(text, expectedTurnID)
        }
        if let steerFailure {
            throw steerFailure
        }
        lock.lock()
        steered.append(text)
        lock.unlock()
        return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
    }

    /// Reports an idle thread by default, so the queued-fallback pump can claim its head.
    ///
    /// `threadRuntimeStatus` exists because "the pump may drain at any moment" is exactly what makes
    /// a drain-time assertion racy: a test that changes state *after* queueing has no way to be sure
    /// the drain has not already happened. Holding the thread non-idle is the seam that lets one test
    /// order the two, and the default keeps every other suite drainable exactly as before.
    func readThreadSnapshot(
        includeTurns _: Bool,
        timeout _: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot {
        if let gate = lock.withLock({ snapshotGate }) {
            _ = await gate.requirement()
        }
        return CodexNativeSessionController.ThreadSnapshot(
            conversationID: "monitor-thread",
            rolloutPath: nil,
            model: nil,
            reasoningEffort: nil,
            runtimeStatus: threadRuntimeStatus,
            currentTurnID: nil,
            activeTurnIDs: [],
            latestTurnStatus: nil
        )
    }

    func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
        expectedCurrentTurnID _: String,
        acceptedDispatchTurnID: String
    ) async -> Bool {
        await AgentSessionActor.run {
            preparedTurnIDs.append(acceptedDispatchTurnID)
            onPrepareReconciliation?()
            return canReconcile
        }
    }

    func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt {
        CodexTurnInterruptReceipt(interruptedTurnID: activeTurnID ?? "turn")
    }

    func pendingTurnFailure(turnID _: String?) async -> CodexNativeSessionController.TurnFailure? {
        nil
    }

    func acknowledgePendingTurnFailure(
        turnID _: String?,
        failure _: CodexNativeSessionController.TurnFailure
    ) async {}

    func shutdown() async {
        let receipts = lock.withLock {
            didShutDown = true
            routingExpectation = nil
            let receipts = routingReceipts
            routingReceipts.removeAll()
            return receipts
        }
        continuation.finish()
        for receipt in receipts {
            await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
        }
    }
}

actor MonitorStubCodexAuthRecovery: CodexManagedAuthRecovering {
    private(set) var didRefresh = false
    private var onRefresh: (@Sendable () async -> Void)?

    func setOnRefresh(_ handler: (@Sendable () async -> Void)?) {
        onRefresh = handler
    }

    func refreshManagedAccount() async -> CodexManagedAuthRefreshResult {
        didRefresh = true
        await onRefresh?()
        return .recovered(account: nil)
    }

    func managedAccountSnapshot() async -> CodexManagedAccount? {
        nil
    }

    func startManagedChatgptLogin(
        openURL _: @escaping @Sendable (URL) async -> Void
    ) async -> CodexManagedChatgptLoginResult {
        .failed(message: "unused")
    }

    func startManagedChatgptDeviceCodeLogin(
        presentDeviceCode _: @escaping @Sendable (CodexManagedChatgptDeviceCode, Bool) async -> Void
    ) async -> CodexManagedChatgptLoginResult {
        .failed(message: "unused")
    }

    func logoutManagedAccount() async -> CodexManagedAuthLogoutResult {
        .signedOut
    }
}

extension AgentSessionLinkCodexPromptAdapterTests {
    private func seedCodexMarkerLifetimeBaseline(_ fixture: Fixture) {
        XCTAssertNil(fixture.session.activeRunOwnership)
        fixture.session.runState = .completed
        fixture.session.appendItem(.user("Existing ordinary marker request", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.session.appendItem(.assistant("Existing ordinary marker conclusion", sequenceIndex: fixture.session.nextSequenceIndex))
        fixture.viewModel.test_refreshDerivedTranscriptState(fixture.session, reason: .manualRefresh)
    }

    /// Opens the attempt only. The real send proves the invitation and acquires the wake.
    private func beginCodexQuietOwner(_ fixture: Fixture, wakeID: UUID, source: String) throws -> AgentRunOwnership {
        XCTAssertNil(fixture.session.activeRunOwnership)
        let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertTrue(claim.routineQuietCheckIn)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake?.quietMarkerProducerLifetime)
        let owner = fixture.session.beginRunAttempt(source: source)
        XCTAssertNotNil(fixture.session.quietLedger.baseline(owner: owner))
        return owner
    }

    private func settleCodexQuietReply(_ fixture: Fixture, owner: AgentRunOwnership, wakeID: UUID) {
        XCTAssertEqual(fixture.session.quietLedger.routineWakeID(owner: owner), wakeID)
        let reply = AgentChatItem.assistant(AgentQuietCheckInMode.token, sequenceIndex: fixture.session.nextSequenceIndex)
        fixture.session.noteAcceptedStream(.init(type: "content", text: reply.text), owner: owner)
        fixture.session.appendItem(reply)
        fixture.session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
        XCTAssertEqual(fixture.session.items.first(where: { $0.id == reply.id })?.quietCheckInWakeID, wakeID)
    }

    /// A replay on another attempt keeps the update and loses only the closing-reply line.
    private func withoutQuietInvitation(_ text: String) -> String {
        let line = "\n" + AgentSessionLinkPrompts.routineQuietWakeInstruction(for: .codexExec)
        XCTAssertTrue(text.contains(line))
        return text.replacingOccurrences(of: line, with: "")
    }

    func testSuspendedNativeProducerRetainsPendingMarkerThroughClearUntilItsOwnAcceptanceOrFailure() async throws {
        for fails in [false, true] {
            let fixture = try await makeFixture()
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            // Finish first-controller setup before freezing the source revision for this
            // producer-lifetime unit; registered tests own cold catalog qualification.
            let seedOwner = fixture.session.beginRunAttempt(source: "test.seed.hook-gate")
            _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed", attachments: [])
            XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: seedOwner, source: "test.seed.complete"))
            fixture.session.runState = .completed
            seedCodexMarkerLifetimeBaseline(fixture)
            let wakeID = try prepareAutoWake(fixture)
            let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
            XCTAssertTrue(claim.routineQuietCheckIn)
            let binding = fixture.session.currentRestorationBindingToken
            let before = try XCTUnwrap(fixture.session.quietLedger.facts)
            let owner = try beginCodexQuietOwner(fixture, wakeID: wakeID, source: "test.native.suspended")
            let gate = CatalogAuthorityGate()
            fixture.controller.setStartGate(gate, fail: fails)
            addTeardownBlock { await gate.open() }
            let producer = Task {
                await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
            }
            await gate.waitUntilEntered()
            // The reply settles and the chat is cleared while acceptance is still suspended.
            settleCodexQuietReply(fixture, owner: owner, wakeID: wakeID)
            XCTAssertEqual(fixture.session.quietLedger.facts, .init(settledThrough: before.settledThrough + 1, ordinaryThrough: before.ordinaryThrough))
            XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.native.sealed"))
            fixture.session.runState = .completed
            await fixture.viewModel.clearChatAsync(tabID: fixture.tabID)
            XCTAssertEqual(fixture.session.currentRestorationBindingToken, binding)
            let successor = fixture.session.beginRunAttempt(source: "test.native.successor")
            XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
            await gate.open()
            _ = await producer.value
            if fails {
                // The fake's manually reserved attempt has no coordinator task. Settle that existing
                // reservation explicitly only AFTER the physical producer has truly completed.
                fixture.session.runState = .completed
                fixture.viewModel.test_linkExecution.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
                try await AsyncTestWait.waitUntil("last producer retires its unmaterialized marker") {
                    !fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID)
                }
            }
            XCTAssertEqual(fixture.session.liveItemIDs.contains(wakeID), !fails)
            XCTAssertEqual(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), !fails)
            XCTAssertEqual(fixture.session.activeRunOwnership, successor, "old producer cannot end its successor")
        }
    }
}

extension AgentSessionLinkCodexPromptAdapterTests {
    /// The first send on a Codex connection holds the hook gate until its turn starts. Only another
    /// caller waiting on that gate is pending work.
    func testPeriodicKeepAliveKeepsItsInvitationOnFirstAndReconnectedCodexStarts() async throws {
        for anotherCallerWaits in [false, true] {
            let configure = OSAllocatedUnfairLock<(@Sendable (MonitorFakeCodexController) -> Void)?>(initialState: nil)
            let fixture = try await makeFixture(configureReplacement: { controller in
                configure.withLock { $0 }?(controller)
            })
            let session = fixture.session
            let runtime = fixture.viewModel.test_linkExecution
            await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
            runtime.agentSessionLinkPeriodicObserverIsLive = { _ in true }
            session.oversight.periodicIdleWakeEnabled = true
            seedCodexMarkerLifetimeBaseline(fixture)
            let endpoint = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            for start in 1 ... 2 {
                let label = "start=\(start) waits=\(anotherCallerWaits)"
                let preparation = TestReleaseFence(name: "Codex periodic turn preparation")
                addTeardownBlock { preparation.release() }
                if start == 1 {
                    fixture.controller.setTurnPermissionPreparationGate(preparation)
                } else {
                    configure.withLock { $0 = { $0.setTurnPermissionPreparationGate(preparation) } }
                    await fixture.coordinator.shutdownCodexSession(session)
                }
                let attempt = AgentSessionLinkAutoWakeAttempt(
                    wakeID: UUID(), observerEndpoint: endpoint, queueEpoch: nil, queueRevision: 0,
                    wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
                    physicalOutcome: .notAttempted, phase: .scheduled, task: nil, stopFence: .init(session: session)
                )
                session.oversight.pendingAutoWake = attempt
                let wake = Task { await runtime.agentSessionLinkRunPeriodicAttempt(attempt, session: session) }
                guard await preparation.waitUntilEntered() else { return }
                XCTAssertNotNil(session.codexHookGateDispatchOwnerToken, label)
                XCTAssertTrue(session.hasOwnPendingQuietInteraction, "The terminal check still counts the hold: \(label)")
                XCTAssertFalse(session.hasPendingQuietInteractionBeforeDispatch, label)
                let origin = session.codexHookGateOrigin
                session.codexHookGateOrigin = nil
                XCTAssertTrue(session.hasPendingQuietInteractionBeforeDispatch, "A hold this attempt does not own is pending: \(label)")
                session.codexHookGateOrigin = origin
                var waiter: Task<Void, Error>?
                if anotherCallerWaits {
                    let controller = try XCTUnwrap(session.codexController)
                    waiter = Task {
                        try await fixture.coordinator.test_gateFirstTurnForProjectHooks(session: session, controller: controller)
                    }
                    try await AsyncTestWait.waitUntil("another caller joined the gate") {
                        !session.codexHookGateCoalescedContinuations.isEmpty
                    }
                }
                preparation.release()
                await wake.value
                try await waiter?.value
                XCTAssertEqual(fixture.startedTurns.count, start, label)
                let input = try XCTUnwrap(fixture.startedTurns.last)
                XCTAssertTrue(input.contains(AgentSessionLinkExecutionRuntime.periodicWakeMessage), label)
                XCTAssertEqual(input.contains(AgentSessionLinkPrompts.routineQuietWakeInstruction(for: .codexExec)), !anotherCallerWaits, label)
                let owner = try XCTUnwrap(session.activeRunOwnership)
                XCTAssertEqual(session.quietLedger.routineWakeID(owner: owner), anotherCallerWaits ? nil : attempt.wakeID, label)
                XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), anotherCallerWaits, label)
                XCTAssertNil(session.codexHookGateDispatchOwnerToken, label)
                XCTAssertTrue(session.endRunAttempt(ifCurrent: owner, source: "test.periodic.end"), label)
                session.runState = .completed
            }
        }
    }

    func testFailedNewOwnerNativeReplayCannotRetireSuspendedOriginalQuietMarkerProducer() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        // A warm controller has already completed first-turn hook discovery. That existing gate
        // serializes its FIRST physical call, not all later sends on this binding.
        let seedOwner = fixture.session.beginRunAttempt(source: "test.seed.hook-gate")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed", attachments: [])
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: seedOwner, source: "test.seed.complete"))
        fixture.session.runState = .completed
        seedCodexMarkerLifetimeBaseline(fixture)
        let wakeID = try prepareAutoWake(fixture)
        let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertTrue(claim.routineQuietCheckIn)
        let owner = try beginCodexQuietOwner(fixture, wakeID: wakeID, source: "test.original.quiet")
        let originalGate = CatalogAuthorityGate()
        fixture.controller.setStartGate(originalGate, fail: false)
        addTeardownBlock { await originalGate.open() }
        let original = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
        }
        await originalGate.waitUntilEntered()
        settleCodexQuietReply(fixture, owner: owner, wakeID: wakeID)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.original.quiet.sealed"))
        fixture.session.runState = .completed
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        let successor = fixture.session.beginRunAttempt(source: "test.newowner.native")
        let replayGate = CatalogAuthorityGate()
        await replayGate.open()
        fixture.controller.setStartGate(replayGate, fail: true)
        // A real native send on a new owner while the first return is still suspended. The existing
        // effective-ID substitution reuses the dispatching wake; this is NOT managed auth replay.
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "successor", attachments: [])
        XCTAssertEqual(fixture.startedTurns.count, 3, "seed and both racing physical calls must actually be reached")
        XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains(withoutQuietInvitation(claim.fragment)))
        XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: successor), "new-owner replay is ordinary")
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), "replay completion must not prune the still-suspended original producer")
        await originalGate.open()
        _ = await original.value
        XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID), "original native acceptance still appends its canonical marker")
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), "the original quiet verdict must still hide its late marker")
    }
}

extension AgentSessionLinkCodexPromptAdapterTests {
    func testOriginalFailureCannotRetireQuietMarkerWhileNewOwnerNativeProducerCanAccept() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let seed = fixture.session.beginRunAttempt(source: "test.seed.hook")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed", attachments: [])
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: seed, source: "test.seed.end"))
        fixture.session.runState = .completed
        seedCodexMarkerLifetimeBaseline(fixture)
        let wakeID = try prepareAutoWake(fixture)
        let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertTrue(claim.routineQuietCheckIn)
        let owner = try beginCodexQuietOwner(fixture, wakeID: wakeID, source: "test.original")
        let originalGate = CatalogAuthorityGate()
        fixture.controller.setStartGate(originalGate, fail: true)
        addTeardownBlock { await originalGate.open() }
        let original = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
        }
        await originalGate.waitUntilEntered()
        settleCodexQuietReply(fixture, owner: owner, wakeID: wakeID)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.original.sealed"))
        fixture.session.runState = .completed
        let successor = fixture.session.beginRunAttempt(source: "test.other.producer")
        let otherGate = CatalogAuthorityGate()
        fixture.controller.setStartGate(otherGate, fail: false)
        addTeardownBlock { await otherGate.open() }
        let other = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "successor", attachments: [], terminalizeRejectedSend: false)
        }
        await otherGate.waitUntilEntered()
        XCTAssertEqual(fixture.startedTurns.count, 3)
        XCTAssertTrue(try XCTUnwrap(fixture.startedTurns.last).contains(withoutQuietInvitation(claim.fragment)))
        XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: successor))
        await originalGate.open()
        _ = await original.value
        // Release the existing attempt as its coordinator would after terminal ambiguity. The
        // independently suspended other producer, not a slot or claim cache, must keep proof alive.
        fixture.session.runState = .completed
        fixture.viewModel.test_linkExecution.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        await otherGate.open()
        _ = await other.value
        XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hostMarkerIDs.contains(wakeID))
    }
}

extension AgentSessionLinkCodexPromptAdapterTests {
    func testOrdinaryRerenderSharesQuietWakeLifetimeAcrossBothNativeCompletionOrders() async throws {
        for losesPendingClaim in [false, true] {
            for secondAcceptsFirst in [false, true] {
                let fixture = try await makeFixture()
                await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
                let seed = fixture.session.beginRunAttempt(source: "test.quiet.rerender.seed")
                _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed", attachments: [])
                XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: seed, source: "test.seed.end"))
                fixture.session.runState = .completed
                seedCodexMarkerLifetimeBaseline(fixture)
                let wakeID = try prepareAutoWake(fixture)
                let originalClaim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
                XCTAssertTrue(originalClaim.routineQuietCheckIn)
                let owner = try beginCodexQuietOwner(fixture, wakeID: wakeID, source: "test.quiet.original")
                let originalGate = CatalogAuthorityGate()
                fixture.controller.setStartGate(originalGate, fail: true)
                addTeardownBlock { await originalGate.open() }
                let original = Task {
                    await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
                }
                await originalGate.waitUntilEntered()
                weak var cohort = fixture.session.oversight.pendingAutoWake?.quietMarkerProducerLifetime
                XCTAssertNotNil(cohort)
                settleCodexQuietReply(fixture, owner: owner, wakeID: wakeID)
                XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.quiet.sealed"))
                fixture.session.runState = .completed
                if losesPendingClaim {
                    // Exercise the real store's abandonment seam, not a forged ordinary claim.
                    fixture.viewModel.test_linkExecution.abandonAgentSessionLinkPromptClaim(originalClaim)
                    XCTAssertNil(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaimStore.pendingClaim(dispatchID: originalClaim.dispatchID, observerSessionID: fixture.sessionID))
                }
                let successor = fixture.session.beginRunAttempt(source: "test.quiet.ordinary-rerender")
                let snapshot = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID])
                let entry = try XCTUnwrap(snapshot.entries.first)
                // Attention needs the exact grant reference, not just this fixture's target UUID.
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPromptInventory(.init(
                    observerSessionID: fixture.sessionID, linkSetRevision: snapshot.linkSetRevision,
                    items: [.init(
                        targetSessionID: entry.targetSessionID,
                        displayName: entry.displayName,
                        capabilityNames: ["poll", "read", "send_when_idle", "wait"],
                        reference: entry.reference
                    )]
                ), to: snapshot.observerEndpoint)
                let attention = AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest(
                    occurrence: .init(queueEpoch: snapshot.queueEpoch, reference: entry.reference, attentionSequence: 1),
                    targetEndpoint: entry.targetEndpoint, targetSessionID: entry.targetSessionID,
                    requestedAt: Date(timeIntervalSince1970: 1), status: .idle
                )
                fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(.init(
                    observerEndpoint: snapshot.observerEndpoint, queueEpoch: snapshot.queueEpoch,
                    queueRevision: snapshot.queueRevision + 1, linkSetRevision: snapshot.linkSetRevision,
                    isEnabled: snapshot.isEnabled, isDeliverable: snapshot.isDeliverable,
                    entries: snapshot.entries, attentionRequests: [attention],
                    unacknowledgedOverflowCount: snapshot.unacknowledgedOverflowCount,
                    overflowProduced: snapshot.overflowProduced, autoWakeLanes: snapshot.autoWakeLanes
                ), to: snapshot.observerEndpoint)
                let ordinaryClaim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .codexNativeSend(UUID())))
                XCTAssertEqual(ordinaryClaim.dispatchID, originalClaim.dispatchID)
                XCTAssertFalse(ordinaryClaim.routineQuietCheckIn)
                XCTAssertEqual(ordinaryClaim.passive?.receipt.deliveredAttentionOccurrences, [attention.occurrence])
                let secondGate = CatalogAuthorityGate()
                fixture.controller.setStartGate(secondGate, fail: false)
                addTeardownBlock { await secondGate.open() }
                let second = Task {
                    await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "ordinary successor", attachments: [], terminalizeRejectedSend: false)
                }
                await secondGate.waitUntilEntered()
                XCTAssertEqual(fixture.startedTurns.count, 3)
                XCTAssertEqual(fixture.startedTurns.last, AgentSessionLinkPromptComposer.decorated("ordinary successor", with: ordinaryClaim))
                XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: successor))
                // Attention remains independently owed. Park any subsequent reservation at the
                // existing worktree readiness fence so it cannot launch a third physical producer.
                fixture.session.isPreparingInitialWorktree = true
                if secondAcceptsFirst {
                    await secondGate.open()
                    _ = await second.value
                }
                await originalGate.open()
                _ = await original.value
                fixture.session.runState = .completed
                fixture.viewModel.test_linkExecution.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: originalClaim.dispatchID)
                XCTAssertNotEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
                if !secondAcceptsFirst {
                    XCTAssertNotNil(cohort, "the ordinary producer must share the already-quiet wake's cohort after original and slot retirement")
                    await Task { @AgentSessionActor in }.value
                    XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
                    await secondGate.open()
                    _ = await second.value
                }
                XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID))
                XCTAssertTrue(fixture.session.quietLedger.hostMarkerIDs.contains(wakeID))
                XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID), "callback ordering must not change the old quiet verdict")
                XCTAssertEqual(fixture.session.activeRunOwnership, successor)
                let parked = fixture.session.oversight.pendingAutoWake?.task
                fixture.viewModel.test_linkExecution.cancelAgentSessionLinkAutoWake(for: snapshot.observerEndpoint, reason: .settingDisabled)
                await parked?.value
            }
        }
    }
}

extension AgentSessionLinkCodexPromptAdapterTests {
    /// The provider accepted the wake's input, then lost its sign-in. The same input goes out once more.
    func testManagedAuthReplaySendsAFinishedOracleWakeAgainWithoutKeepAlive() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let runtime = fixture.viewModel.test_linkExecution
        runtime.agentSessionLinkPeriodicObserverIsLive = { _ in true }
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        seedCodexMarkerLifetimeBaseline(fixture)
        XCTAssertFalse(session.oversight.periodicIdleWakeEnabled)
        let endpoint = try XCTUnwrap(runtime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let registry = OracleBackgroundInvocationRegistry.shared
        let owner = try OracleBackgroundInvocationRegistry.Owner(
            workspaceID: endpoint.workspaceID, binding: XCTUnwrap(session.persistentSessionBindingIdentity)
        )
        XCTAssertTrue(session.installOracleBackgroundOwnerIfDrained(owner))
        addTeardownBlock { @AgentSessionActor in
            await registry.close(owner).value
            try? registry.remove(owner)
        }
        let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
            try job.reserveSingle(.init(chatID: UUID(), turnID: OracleBackgroundContract.makeStandaloneTurnID()), mode: "chat")
            try await job.preparedSingle()
            job.recordSingleOutcome(.completed("answer", saved: true))
        }
        try await registry.join(owner: owner, reference: reference)
        runtime.agentSessionLinkReconcileOracleWake(session)
        let wake = try XCTUnwrap(session.oversight.pendingAutoWake)
        XCTAssertTrue(wake.isOracleFinished)
        await wake.task?.value
        let accepted = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertTrue(accepted.hasPrefix(AgentSessionLinkExecutionRuntime.oracleFinishedWakeMessage))
        XCTAssertFalse(registry.wantsWake(owner, wakeID: wake.wakeID), "The accepted input told the result")
        XCTAssertFalse(runtime.agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint), "A start would be refused now, but not a replay")
        XCTAssertEqual(session.codexPendingAuthRetryTurn?.monitoringDispatchContext?.isPeriodic, true)
        await fixture.coordinator.test_handleCodexNativeEvent(
            .errorNotification(.init(message: "external auth is active", willRetry: false, threadID: nil, turnID: nil, itemID: nil)),
            session: session, sourceController: fixture.controller
        )
        let didRefresh = await fixture.authRecovery.didRefresh
        XCTAssertTrue(didRefresh)
        XCTAssertEqual(fixture.startedTurns.count, 2)
        XCTAssertTrue(fixture.startedTurns.last?.hasPrefix(AgentSessionLinkExecutionRuntime.oracleFinishedWakeMessage) == true)
    }

    func testOrdinaryManagedAuthReplayLeavesNewQuietWakeForItsOwnDispatch() async throws {
        let replayGate = CatalogAuthorityGate()
        let fixture = try await makeFixture(configureReplacement: { $0.setStartGate(replayGate, fail: false) })
        addTeardownBlock { await replayGate.open() }
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let seed = fixture.session.beginRunAttempt(source: "test.auth.ordinary.seed")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "ordinary auth turn", attachments: [])
        let acceptedText = try XCTUnwrap(fixture.startedTurns.last)
        XCTAssertFalse(try XCTUnwrap(fixture.session.codexPendingAuthRetryTurn?.monitoringDispatchID).isAutoWakeFamily)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: seed, source: "test.auth.seed.end"))
        fixture.session.runState = .completed

        // A new wake is parked behind recovery, not adopted by the accepted-baseline replay.
        let wakeID = try prepareAutoWake(fixture)
        let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertTrue(claim.routineQuietCheckIn)
        fixture.session.oversight.pendingAutoWake?.phase = .awaitingSettlement
        let replayOwner = fixture.session.beginRunAttempt(source: "test.auth.ordinary.replay")
        fixture.session.runState = .running
        let replay = Task {
            await fixture.coordinator.test_handleCodexNativeEvent(
                .errorNotification(.init(message: "external auth is active", willRetry: false, threadID: nil, turnID: nil, itemID: nil)),
                session: fixture.session, sourceController: fixture.controller
            )
        }
        try await replayGate.waitUntilEntered(timeout: 3)
        let replacement = try XCTUnwrap(fixture.session.codexController as? MonitorFakeCodexController)
        XCTAssertFalse(replacement === fixture.controller)
        XCTAssertEqual(replacement.startedTurns, [acceptedText])
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .awaitingSettlement)
        XCTAssertFalse(fixture.session.liveItemIDs.contains(wakeID), "recovery must not accept the new wake")
        XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: replayOwner), "application-managed replay remains ordinary")
        await replayGate.open()
        await replay.value
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: replayOwner, source: "test.auth.replay.end"))
        fixture.session.runState = .completed
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID, "the wake is still owed after replay")

        // Its own physical producer, not auth replay, owns the marker lifetime.
        seedCodexMarkerLifetimeBaseline(fixture)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let wakeGate = CatalogAuthorityGate()
        replacement.setStartGate(wakeGate, fail: false)
        addTeardownBlock { await wakeGate.open() }
        let owner = try beginCodexQuietOwner(fixture, wakeID: wakeID, source: "test.auth.fresh-wake")
        let producer = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
        }
        try await wakeGate.waitUntilEntered(timeout: 3)
        XCTAssertEqual(replacement.startedTurns, [acceptedText, AgentSessionLinkPromptComposer.decorated("", with: claim)])
        settleCodexQuietReply(fixture, owner: owner, wakeID: wakeID)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.auth.fresh-wake.sealed"))
        fixture.session.runState = .completed
        weak var cohort = fixture.session.oversight.pendingAutoWake?.quietMarkerProducerLifetime
        fixture.viewModel.test_linkExecution.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotNil(cohort, "the wake's own producer must outlive its retired reservation")
        await Task { @AgentSessionActor in }.value
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        await wakeGate.open()
        _ = await producer.value
        XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hostMarkerIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        XCTAssertEqual(fixture.session.items.count(where: { $0.id == wakeID }), 1)
    }

    func testMapNextModelReachesExistingCodexFallbackOnlyAfterSuccessfulPublication() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let codex = fixture.coordinator
        let controller = fixture.controller
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let user = AgentChatItem.user("first", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(user)
        session.selectedModelRaw = "gpt-5.3-codex-fast-low"
        session.selectedReasoningEffortRaw = "low"
        let owner = session.beginRunAttempt(source: "test.map.fallback")
        let sent = await codex.test_sendCodexNativeMessage(session: session, ownership: owner, text: user.text, attachments: [])
        XCTAssertEqual(sent, .sent)
        controller.markActiveTurn(id: "turn-1")
        await codex.test_handleCodexNativeEvent(.turnStarted(turnID: "turn-1"), session: session, sourceController: controller)
        let original = codex.effectiveCodexSelection(for: session)
        for text in ["queued first", "queued second"] {
            let outcome = codex.enqueueCodexFallback(
                session: session, context: nil, text: text, attachments: [], selection: original,
                attachmentReservationID: nil, reason: .activeWithoutAuthoritativeIdentity, controller: controller,
                stopFence: .init(session: session), launchFence: nil
            )
            guard case .queuedFallback = outcome else { return XCTFail("Expected an existing fallback") }
        }
        let queued = session.codexFallbackQueue
        XCTAssertEqual(queued.first?.blockingTurn?.turnID, "turn-1")
        let links = fixture.viewModel.test_linkExecution
        let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
        let command = try XCTUnwrap(links.admit(endpoint: endpoint))
        let raw = "gpt-5.4-fast-high"
        let selection = AgentModelCatalogSelection(
            id: .init(agentRaw: "codexExec", modelRaw: raw), agent: .codexExec,
            option: .init(rawValue: raw, displayName: raw, description: nil, isPlaceholderDefault: false, isProviderDefault: false),
            reasoningEffortRaw: "high", codexServiceTier: "fast"
        )
        var commits = 0
        session.nextModel = .init(owner: owner, turnID: user.id, modelID: selection.id.rawValue, configuration: "test") { _ in
            {
                guard command.isCurrent else { return false }
                commits += 1
                return links.agentSessionLinkCommitModel(selection, command: command).changed
            }
        }
        fixture.viewModel.test_mcp.test_terminalPublicationOverride = { revision, successor, current in
            XCTAssertEqual(successor, .relatedFollowUp)
            XCTAssertEqual(revision.providerSuccessorID, queued.first?.id)
            XCTAssertEqual(current.selectedModelRaw, "gpt-5.3-codex-fast-low")
            XCTAssertEqual(current.codexFallbackQueue.first?.model, original.model)
            XCTAssertEqual(commits, 0)
            return .accepted(successorEpoch: nil)
        }
        defer { fixture.viewModel.test_mcp.test_terminalPublicationOverride = nil }
        await codex.test_handleCodexNativeEvent(.turnCompleted(turnID: "turn-1", status: .completed), session: session, sourceController: controller)
        await session.codexFallbackSuccessorDispatchTask?.value
        XCTAssertEqual(commits, 1)
        XCTAssertNil(session.nextModel)
        XCTAssertNotEqual(session.activeRunOwnership, owner)
        XCTAssertEqual(session.selectedModelRaw, raw)
        let expected = codex.effectiveCodexSelection(for: session)
        let calls = fixture.dispatches.starts
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.first?.model, original.model)
        let followUp = try XCTUnwrap(calls.last)
        XCTAssertTrue(followUp.text.contains("queued first"))
        XCTAssertEqual(followUp.model, "gpt-5.4")
        XCTAssertEqual(followUp.effort, expected.reasoningEffort)
        XCTAssertEqual(followUp.tier, "fast")
        XCTAssertTrue(controller.steeredTurns.isEmpty)
        var sibling = try XCTUnwrap(queued.last)
        sibling.applyFollowUpSelection(expected)
        XCTAssertEqual(session.codexFallbackQueue, [sibling], "Preserve the queued sibling's payload, identity and fences")
    }

    func testFallbackSuccessorRefreshesTrackerBeforePhysicalToolActivity() async throws {
        let fixture = try await makeFixture(shouldManageCodexTooling: true)
        let session = fixture.session
        session.installRunID(UUID())
        let owner = session.beginRunAttempt(source: "test.fallback.tracking.original")
        let runID = try XCTUnwrap(session.runID)
        let reference = try await fixture.controller.startOrResume(existing: nil, baseInstructions: "", model: nil, reasoningEffort: nil, serviceTier: nil)
        session.codexController = fixture.controller
        session.codexConversationID = reference.conversationID
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        await fixture.coordinator.testStartCodexToolTracking(for: session, runID: runID)
        addTeardownBlock { @AgentSessionActor in
            await fixture.coordinator.testStopCodexToolTracking(for: session)
        }
        let queueID = UUID()
        session.codexFallbackQueue.append(.init(
            id: queueID, providerText: "queued ordinary successor", attachments: [], taggedFileAttachments: [],
            model: nil, reasoningEffort: nil, serviceTier: nil,
            attachmentReservationID: nil, optimisticUserItemID: nil, draftText: "queued ordinary successor",
            origin: .manual, fallbackReason: .activeWithoutAuthoritativeIdentity,
            originThreadID: reference.conversationID, originControllerInstanceID: ObjectIdentifier(fixture.controller),
            originControllerGeneration: session.codexControllerGeneration, originRunID: runID,
            originRunAttemptID: owner.attemptID, blockingTurn: nil, state: .queued,
            monitoringDispatchContext: nil, stopFence: nil
        ))
        XCTAssertTrue(session.endRunAttempt(ifCurrent: owner, source: "test.fallback.tracking.completed"))
        session.runState = .completed
        let gate = CatalogAuthorityGate()
        fixture.controller.setStartGate(gate, fail: false)
        addTeardownBlock { await gate.open() }
        let pump = Task {
            await fixture.coordinator.test_dispatchCodexFallbackHead(session: session, expectedQueueID: queueID, beginsSuccessorAttempt: true)
        }
        defer { pump.cancel() }
        try await gate.waitUntilEntered(timeout: 3)
        let successor = try XCTUnwrap(session.activeRunOwnership)
        XCTAssertNotEqual(successor.attemptID, owner.attemptID)
        let invocationID = UUID()
        // Fire the real registered host observer while the physical start is still suspended.
        // Native tool events do not render this RepoPrompt result for us.
        let called = await ServerNetworkManager.shared.debugFireToolCalledObservers(runID: runID, invocationID: invocationID, toolName: "file_search", args: nil)
        let completed = await ServerNetworkManager.shared.debugFireToolCompletedObservers(runID: runID, invocationID: invocationID, toolName: "file_search", args: nil, resultJSON: "{\"matches\":1}", isError: false)
        XCTAssertEqual(called, 1)
        XCTAssertEqual(completed, 1)
        await fixture.coordinator.testFlushCodexToolTracking(for: session)
        let result = session.items.last { $0.toolInvocationID == invocationID }
        XCTAssertEqual(result?.kind, .toolResult, "A provider successor must not lose ordinary host results to the previous attempt's fence")
        XCTAssertEqual(result?.toolName, "file_search")
        XCTAssertEqual(result?.toolIsError, false)
        let resultJSON = try XCTUnwrap(result?.toolResultJSON)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(resultJSON.utf8)) as? [String: Any])
        XCTAssertEqual(payload["status"] as? String, "success", "The existing summary-only writer still owns the retained tool payload")
        await gate.open()
        let dispatched = await pump.value
        XCTAssertTrue(dispatched)
    }

    func testLateCodexFallbackFailureDoesNotRestoreDiscardedInputIntoReplacementRun() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        session.installRunID(UUID())
        let original = session.beginRunAttempt(source: "test.fallback.discard.original")
        let runID = try XCTUnwrap(session.runID)
        let reference = try await fixture.controller.startOrResume(existing: nil, baseInstructions: "", model: nil, reasoningEffort: nil, serviceTier: nil)
        session.codexController = fixture.controller
        session.codexConversationID = reference.conversationID
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)

        let queuedText = "discarded fallback"
        let taggedFile = AgentTaggedFileAttachment(relativePath: "Sources/Discarded.swift", displayName: "Discarded.swift")
        let optimisticItem = AgentChatItem.user(queuedText, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(optimisticItem)
        let queueID = UUID()
        session.codexFallbackQueue.append(.init(
            id: queueID, providerText: queuedText, attachments: [], taggedFileAttachments: [taggedFile],
            model: nil, reasoningEffort: nil, serviceTier: nil,
            attachmentReservationID: nil, optimisticUserItemID: optimisticItem.id, draftText: queuedText,
            origin: .manual, fallbackReason: .activeWithoutAuthoritativeIdentity,
            originThreadID: reference.conversationID, originControllerInstanceID: ObjectIdentifier(fixture.controller),
            originControllerGeneration: session.codexControllerGeneration, originRunID: runID,
            originRunAttemptID: original.attemptID, blockingTurn: nil, state: .queued,
            monitoringDispatchContext: nil, stopFence: nil
        ))
        XCTAssertTrue(session.endRunAttempt(ifCurrent: original, source: "test.fallback.discard.original.completed"))
        session.runState = .completed

        let gate = CatalogAuthorityGate()
        fixture.controller.setStartGate(gate, fail: true)
        addTeardownBlock { await gate.open() }
        let dispatch = Task {
            await fixture.coordinator.test_dispatchCodexFallbackHead(session: session, expectedQueueID: queueID, beginsSuccessorAttempt: true)
        }
        defer { dispatch.cancel() }
        try await gate.waitUntilEntered(timeout: 3)
        XCTAssertEqual(session.codexFallbackDispatchInFlight?.id, queueID)

        fixture.coordinator.abandonCodexFallbackQueue(session: session, reason: "Discard queued input.", mode: .discardInput)
        XCTAssertNil(session.codexFallbackDispatchInFlight)
        let abandoned = try XCTUnwrap(session.activeRunOwnership)
        XCTAssertTrue(session.endRunAttempt(ifCurrent: abandoned, source: "test.fallback.discard.abandoned"))
        let replacement = session.beginRunAttempt(source: "test.fallback.discard.replacement")
        session.runState = .running
        session.draftText = "replacement draft"
        let transcriptIDs = session.items.map(\.id)

        await gate.open()
        _ = await dispatch.value

        XCTAssertEqual(session.draftText, "replacement draft")
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertEqual(session.items.map(\.id), transcriptIDs)
        XCTAssertEqual(session.activeRunAttemptID, replacement.attemptID)
        XCTAssertEqual(session.runState, .running)
    }

    /// The provider may have the first message. The one still waiting is certainly unsent.
    func testProviderFailureReportsOnlyTheMessageItWasNeverGiven() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let runID = UUID()
        session.installRunID(runID)
        let original = session.beginRunAttempt(source: "test.fallback.failure")
        let reference = try await fixture.controller.startOrResume(existing: nil, baseInstructions: "", model: nil, reasoningEffort: nil, serviceTier: nil)
        session.codexController = fixture.controller
        session.codexConversationID = reference.conversationID
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        for text in ["attempted", "waiting"] {
            let row = AgentChatItem.user(text, sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            session.codexFallbackQueue.append(.init(
                id: UUID(), providerText: text, attachments: [], taggedFileAttachments: [],
                model: nil, reasoningEffort: nil, serviceTier: nil,
                attachmentReservationID: nil, optimisticUserItemID: row.id, draftText: text,
                origin: .manual, fallbackReason: .activeWithoutAuthoritativeIdentity,
                originThreadID: reference.conversationID, originControllerInstanceID: ObjectIdentifier(fixture.controller),
                originControllerGeneration: session.codexControllerGeneration, originRunID: runID,
                originRunAttemptID: original.attemptID, blockingTurn: nil, state: .queued,
                monitoringDispatchContext: nil, stopFence: nil
            ))
        }
        let queued = session.codexFallbackQueue
        XCTAssertTrue(session.endRunAttempt(ifCurrent: original, source: "test.fallback.failure.completed"))
        session.runState = .completed
        fixture.controller.setStartFailure(true) {}
        let taken = TakenBackMessages()
        defer { taken.stop() }
        _ = await fixture.coordinator.test_dispatchCodexFallbackHead(session: session, expectedQueueID: queued[0].id, beginsSuccessorAttempt: true)
        XCTAssertEqual(fixture.startedTurns.count, 1)
        XCTAssertTrue(session.codexFallbackQueue.isEmpty)
        XCTAssertEqual(taken.itemIDs, [queued[1].optimisticUserItemID])
        XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["attempted"])
    }

    func testPhysicalFallbackRetainsOldQuietWakeAfterOriginalAndSlotRetire() async throws {
        let fixture = try await makeFixture()
        await fixture.inventory.publishCodex(revision: 1, targetCount: 1)
        let seed = fixture.session.beginRunAttempt(source: "test.fallback.seed")
        _ = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "seed", attachments: [])
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: seed, source: "test.fallback.seed.end"))
        fixture.session.runState = .completed
        seedCodexMarkerLifetimeBaseline(fixture)
        let wakeID = try prepareAutoWake(fixture)
        let claim = try XCTUnwrap(fixture.viewModel.test_linkExecution.agentSessionLinkPromptClaim(for: fixture.session, dispatchID: .autoWake(wakeID: wakeID)))
        XCTAssertTrue(claim.routineQuietCheckIn)
        let owner = try beginCodexQuietOwner(fixture, wakeID: wakeID, source: "test.fallback.original")
        let originalGate = CatalogAuthorityGate()
        fixture.controller.setStartGate(originalGate, fail: true)
        addTeardownBlock { await originalGate.open() }
        let original = Task {
            await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "", attachments: [])
        }
        await originalGate.waitUntilEntered()
        settleCodexQuietReply(fixture, owner: owner, wakeID: wakeID)
        XCTAssertTrue(fixture.session.endRunAttempt(ifCurrent: owner, source: "test.fallback.quiet.end"))
        fixture.session.runState = .completed
        let successor = fixture.session.beginRunAttempt(source: "test.fallback.successor")
        // An active owner without authoritative steer identity takes the REAL early queue path,
        // before composition/acquisition. A rejected physical steer instead settles the old wake
        // as ambiguous and cannot be used to pretend that the later fallback still owns it.
        fixture.session.runState = .running
        fixture.controller.threadRuntimeStatus = .active(activeFlags: ["turn"])
        let queued = await fixture.coordinator.test_sendCodexNativeMessage(session: fixture.session, ownership: fixture.session.activeRunOwnership ?? fixture.session.beginRunAttempt(source: "test.codex.send"), text: "physical fallback", attachments: [])
        guard case .queuedFallback = queued else { return XCTFail("expected an actual queued fallback, got \(queued)") }
        XCTAssertFalse(fixture.startedTurns.contains { $0.hasPrefix("physical fallback") }, "queue-only state cannot accept a marker")
        XCTAssertTrue(fixture.controller.steeredTurns.isEmpty)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        MonitorSupplementAssertions.assertNotPersisted(in: fixture.session)
        let fallbackGate = CatalogAuthorityGate()
        addTeardownBlock { await fallbackGate.open() }
        fixture.controller.setStartGate(fallbackGate, fail: false)
        fixture.controller.threadRuntimeStatus = .idle
        let queueID = try XCTUnwrap(fixture.session.codexFallbackQueue.first?.id)
        // The early non-steerable path is not the noActiveTurn idle-pump path. Use the existing
        // exact-head test facade to drive the real claim/route/physical fallback function.
        let pump = Task {
            await fixture.coordinator.test_dispatchCodexFallbackHead(session: fixture.session, expectedQueueID: queueID, beginsSuccessorAttempt: false)
        }
        try await AsyncTestWait.waitUntil("the queued head reaches its actual physical start") {
            fixture.startedTurns.count == 3
        }
        XCTAssertEqual(fixture.startedTurns.last, withoutQuietInvitation(AgentSessionLinkPromptComposer.decorated("physical fallback", with: claim)))
        XCTAssertNil(fixture.session.quietLedger.candidateStartKey(owner: successor))
        weak var cohort = fixture.session.oversight.pendingAutoWake?.quietMarkerProducerLifetime
        await originalGate.open()
        _ = await original.value
        fixture.session.runState = .completed
        fixture.viewModel.test_linkExecution.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: claim.dispatchID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotNil(cohort, "the physical fallback local, not its cleared in-flight entry, must retain the cohort")
        await Task { @AgentSessionActor in }.value
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
        await fallbackGate.open()
        let dispatched = await pump.value
        XCTAssertTrue(dispatched)
        XCTAssertTrue(fixture.session.liveItemIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hostMarkerIDs.contains(wakeID))
        XCTAssertTrue(fixture.session.quietLedger.hiddenSourceIDs.contains(wakeID))
    }
}
