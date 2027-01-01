import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptSecureStorage
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceContext
import XCTest

/// Live-view-model regressions for the managed cross-session `steer` transaction.
///
/// A steer rides the target's own submission routing, so these tests drive a real
/// `AgentModeViewModel` through each route it can take — an idle target, a running Claude turn, a
/// turn waiting for its next instruction — and through each refusal that must leave the target
/// byte-identical. Every case also pins the non-consumption contract: an overseer's words never
/// touch the target user's composer draft, workflow, or interview preference.
@MainActor
final class AgentSessionLinkSteerTransactionLiveTests: XCTestCase {
    // MARK: - Fixture

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let tabID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
        let providerLog: SteerProviderMessageLog
    }

    private var retainedFixtures: [(AgentModeViewModel, WorkspaceManagerViewModel)] = []

    override func tearDown() {
        retainedFixtures.removeAll()
        super.tearDown()
    }

    private func makeFixture() async throws -> Fixture {
        let providerLog = SteerProviderMessageLog()
        let tabID = UUID()
        let fileManager = WorkspaceFilesViewModel()
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false
        )
        let prompt = PromptViewModel(
            fileManager: fileManager,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1)
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: fileManager,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: "Managed steer",
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID)],
            activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace

        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            claudeControllerFactory: { _, _, _, _ in
                SteerRecordingNativeController(log: providerLog)
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retainedFixtures.append((viewModel, manager))
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).json")
        }
        await viewModel.test_ensureRuntimeBootstrapped()

        let session = await viewModel.session(for: tabID)
        // This transaction starts from an existing restored session, not an unfinished allocation.
        let sessionID = UUID()
        let installedBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installedBinding)
        try await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.hasLoadedPersistedState = true
            XCTAssertNotNil(session.operationAdmissionFailureMessage)
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            _ = try XCTUnwrap(
                session.operationAdmissionFailureMessage == nil ? session : nil,
                "The restored fixture must admit operations before exercising transaction gates"
            )
        }
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Refactor",
            isWindowClosing: false
        ))
        return Fixture(
            viewModel: viewModel,
            tabID: tabID,
            session: session,
            candidate: candidate,
            providerLog: providerLog
        )
    }

    private nonisolated static let observerEndpoint = DomainAgentSessionLinkEndpointIdentity(
        windowID: 2,
        workspaceID: UUID(),
        tabID: UUID(),
        sessionID: UUID(),
        persistentBindingGeneration: UUID(),
        bindingTransitionGeneration: 1
    )

    private nonisolated static let liveLiveness = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true,
        targetEndpointIsLive: true,
        targetWindowIsClosing: false
    )

    private nonisolated static let message = "Stop the broad refactor & keep only the <parser> fix."

    private func makeRequest(message: String = message) -> AgentSessionLinkSendRequest {
        AgentSessionLinkSendRequest(
            linkID: UUID(),
            linkGeneration: 1,
            observerEndpoint: Self.observerEndpoint,
            observerDisplayName: "Overseer",
            message: message,
            workflow: nil
        )
    }

    @AgentSessionActor
    private static func performSteer(
        viewModel: AgentModeViewModel,
        candidate: AgentSessionLinkEndpointCandidate,
        request: AgentSessionLinkSendRequest,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        commit: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        await viewModel.test_linkExecution.agentSessionLinkPerformSteer(
            to: candidate,
            request: request,
            liveness: liveness,
            commitAuthorization: commit
        )
    }

    private func steer(
        _ fixture: Fixture,
        request: AgentSessionLinkSendRequest? = nil,
        liveness: @escaping AgentSessionLinkSendLivenessProbe = { liveLiveness },
        commit: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome = { .committed }
    ) async -> AgentSessionLinkSendTransactionOutcome {
        await Self.performSteer(
            viewModel: fixture.viewModel,
            candidate: fixture.candidate,
            request: request ?? makeRequest(),
            liveness: liveness,
            commit: commit
        )
    }

    /// Puts the target mid-turn on the Claude-native steering route.
    private func makeRunning(_ fixture: Fixture) async {
        await AgentSessionActor.run {
            fixture.session.runState = .running
            fixture.session.installRunID(UUID())
            _ = fixture.session.beginRunAttempt(source: "managed-steer-test")
        }
    }

    /// Stages composer state a local user owns, so every test can prove none of it was consumed.
    private func stageComposerState(_ fixture: Fixture) async -> AgentWorkflowDefinition {
        let workflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Review",
            iconName: "checkmark",
            template: "<workflow>{{input}}</workflow>"
        )
        await AgentSessionActor.run {
            fixture.session.selectedWorkflow = workflow
        }
        fixture.viewModel.selectedWorkflow = workflow
        fixture.viewModel.interviewFirst = true
        fixture.viewModel.storeDraftText(for: fixture.tabID, "the user's own half-typed draft")
        return workflow
    }

    private func assertComposerUntouched(
        _ fixture: Fixture,
        workflow: AgentWorkflowDefinition,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let (sessionWorkflow, draftText) = await AgentSessionActor.run {
            (fixture.session.selectedWorkflow, fixture.viewModel.test_drafts.text(for: fixture.tabID))
        }
        XCTAssertEqual(sessionWorkflow, workflow, file: file, line: line)
        XCTAssertTrue(fixture.viewModel.interviewFirst, file: file, line: line)
        XCTAssertEqual(
            draftText,
            "the user's own half-typed draft",
            "an overseer's words must never enter or replace the target user's composer",
            file: file,
            line: line
        )
    }

    private nonisolated static let managedDelegation =
        "delegation=\"\(AgentSessionLinkMessageEnvelope.managementDelegation)\""

    // MARK: - Routes

    func testIdleTargetStartsATurnFramedAsManagedDirection() async throws {
        let fixture = try await makeFixture()
        let workflow = await stageComposerState(fixture)

        let outcome = await steer(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered steer, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .runStarted)
        try await AgentSessionActor.run {
            let row = try XCTUnwrap(fixture.session.items.first { $0.kind == .user })
            XCTAssertEqual(row.id, delivery.targetItemID)
            XCTAssertEqual(row.text, Self.message, "the row stores the raw words, not the envelope")
            XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, Self.observerEndpoint.sessionID)
            XCTAssertEqual(row.crossSessionAttribution?.sourceName, "Overseer")
            XCTAssertNil(row.workflow, "the target's own workflow is not applied to managed direction")
            // The idle route is the strict send transaction itself: the row was durably accepted before
            // the run started, and no steering queue was involved.
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        }
        await assertComposerUntouched(fixture, workflow: workflow)
    }

    func testRunningClaudeTurnIsSteeredThroughTheInterruptQueue() async throws {
        let fixture = try await makeFixture()
        let workflow = await stageComposerState(fixture)
        await makeRunning(fixture)
        let session = fixture.session
        // The send starts on its own as soon as the steer is accepted. A tool call still running holds
        // it, so the queued entry can be read before the provider has it.
        let toolID = UUID()
        let tools = try await AgentSessionActor.run {
            let tools = fixture.viewModel.test_runtimeHost.route.toolExecutionRuntime
            try tools.registerToolExecution(
                executionID: toolID, runID: XCTUnwrap(session.runID), connectionID: nil, toolName: "read_file", cancel: {}
            )
            return tools
        }
        defer { tools.unregisterToolExecution(executionID: toolID, countAsEnded: false) }

        let outcome = await steer(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered steer, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .queuedInterrupt)
        try await AgentSessionActor.run {
            let steering = try XCTUnwrap(fixture.session.pendingClaudeSteeringInstructions.last)
            XCTAssertTrue(steering.providerText.contains(Self.managedDelegation))
            XCTAssertTrue(steering.providerText.contains(AgentSessionLinkMessageEnvelope.escaped(Self.message)))
            XCTAssertEqual(steering.draftText, "", "a withdrawn steer must have nothing to restore into the composer")
            XCTAssertEqual(steering.optimisticUserItemID, delivery.targetItemID)
            let row = try XCTUnwrap(fixture.session.items.first { $0.id == delivery.targetItemID })
            XCTAssertEqual(row.text, Self.message)
            XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, Self.observerEndpoint.sessionID)
            XCTAssertEqual(row.crossSessionAttribution?.sourceName, "Overseer")
            XCTAssertTrue(fixture.providerLog.messages.isEmpty)
        }
        tools.unregisterToolExecution(executionID: toolID, countAsEnded: false)
        try await AsyncTestWait.waitUntil("queued steer reaches provider", timeout: 10) {
            await AgentSessionActor.run {
                !fixture.providerLog.messages.isEmpty && session.claudeSteeringFlushTask == nil
            }
        }
        await AgentSessionActor.run {
            let sent = fixture.providerLog.messages
            XCTAssertEqual(sent.count, 1)
            XCTAssertTrue(sent.allSatisfy { $0.contains(Self.managedDelegation) })
            XCTAssertTrue(sent.allSatisfy { $0.contains(AgentSessionLinkMessageEnvelope.escaped(Self.message)) })
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertEqual(session.items.count(where: { $0.id == delivery.targetItemID }), 1)
            XCTAssertFalse(session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" })
        }
        await assertComposerUntouched(fixture, workflow: workflow)
    }

    func testSteerStaysQueuedWhileChildWaitsAreSlowToEnd() async throws {
        for stop in [false, true] {
            let fixture = try await makeFixture()
            await makeRunning(fixture)
            let session = fixture.session
            let host = await AgentSessionActor.run { fixture.viewModel.test_runtimeHost }
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let registration = try await AgentSessionActor.run {
                let runID = try XCTUnwrap(session.runID)
                return host.route.toolExecutionRuntime.beginAgentRunWaitScope(
                    parentRunID: runID,
                    metadata: .init(connectionID: nil, clientName: nil, windowID: host.routeID),
                    sessionIDs: [UUID(), UUID()],
                    timeoutSeconds: 60,
                    exactPublication: { _ in
                        calls.withLock { $0 += 1 }
                        return nil
                    }
                )
            }
            guard case let .delivered(delivery) = await steer(fixture) else {
                return XCTFail("Expected a delivered steer, stop: \(stop)")
            }
            let providerText = AgentSessionLinkMessageEnvelope.escaped(Self.message)
            XCTAssertEqual(delivery.deliveryState, .queuedInterrupt)
            try await AsyncTestWait.waitUntil("child waits woken twice", timeout: 10) {
                calls.withLock { $0 } >= 4
            }
            await AgentSessionActor.run {
                XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
                XCTAssertTrue(session.items.contains { $0.id == delivery.targetItemID })
            }
            if stop {
                await fixture.viewModel.cancelAgentRun(tabID: fixture.tabID)
                try await AsyncTestWait.waitUntil("Stop withdraws the waiting steer", timeout: 10) {
                    await AgentSessionActor.run {
                        !session.runState.isActive && session.pendingClaudeSteeringInstructions.isEmpty
                    }
                }
                await AgentSessionActor.run {
                    XCTAssertFalse(fixture.providerLog.messages.contains { $0.contains(providerText) })
                    XCTAssertTrue(session.items.contains {
                        $0.kind == .system && $0.recoveryDiagnostic?.outcome == "notDispatched"
                            && $0.text.contains("was not delivered")
                    })
                }
            } else {
                await AgentSessionActor.run {
                    host.route.toolExecutionRuntime.endAgentRunWaitScope(registration.token, completion: .init(
                        reason: .cancelled, result: "cancelled", winnerSessionID: nil, pendingSessionIDs: [], errorDescription: nil
                    ))
                }
                try await AsyncTestWait.waitUntil("queued steer reaches provider", timeout: 10) {
                    fixture.providerLog.messages.contains { $0.contains(providerText) }
                }
                XCTAssertEqual(fixture.providerLog.messages.count(where: { $0.contains(providerText) }), 1)
            }
            await AgentSessionActor.run {
                host.route.toolExecutionRuntime.endAgentRunWaitScope(registration.token, completion: .init(
                    reason: .cancelled, result: "cancelled", winnerSessionID: nil, pendingSessionIDs: [], errorDescription: nil
                ))
            }
        }
    }

    /// Nothing can wake a wait whose child publication is gone, so the message must not stay behind it.
    func testSteerIsSentWhenNoChildWaitCanBeWoken() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let session = fixture.session
        let host = await AgentSessionActor.run { fixture.viewModel.test_runtimeHost }
        let registration = try await AgentSessionActor.run {
            try host.route.toolExecutionRuntime.beginAgentRunWaitScope(
                parentRunID: XCTUnwrap(session.runID),
                metadata: .init(connectionID: nil, clientName: nil, windowID: host.routeID),
                sessionIDs: [UUID()], timeoutSeconds: 600, exactPublication: { _ in nil }
            )
        }
        addTeardownBlock { @AgentSessionActor in
            host.route.toolExecutionRuntime.endAgentRunWaitScope(registration.token, completion: .init(
                reason: .cancelled, result: "cancelled", winnerSessionID: nil, pendingSessionIDs: [], errorDescription: nil
            ))
        }
        guard case .delivered = await steer(fixture) else { return XCTFail("Expected a delivered steer") }
        let providerText = AgentSessionLinkMessageEnvelope.escaped(Self.message)

        try await AsyncTestWait.waitUntil("queued steer reaches provider", timeout: 10) {
            fixture.providerLog.messages.contains { $0.contains(providerText) }
        }
        XCTAssertEqual(fixture.providerLog.messages.count(where: { $0.contains(providerText) }), 1)
    }

    func testWithdrawnClaudeInterruptsLeaveOneNoticePerSenderAfterQueueReceipts() async throws {
        let fixture = try await makeFixture()
        let workflow = await stageComposerState(fixture)
        await makeRunning(fixture)
        let session = fixture.session
        await AgentSessionActor.run {
            session.isMCPInstructionDispatchInProgress = true // Hold the flush until after acceptance.
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                session.isMCPInstructionDispatchInProgress = false
            }
        }
        let unnamed = AgentSessionLinkSendRequest(
            linkID: UUID(), linkGeneration: 1,
            observerEndpoint: .init(windowID: 3, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1),
            observerDisplayName: "  ", message: "Another instruction", workflow: nil
        )
        for request in [makeRequest(), makeRequest(message: "Second instruction"), unnamed] {
            guard case let .delivered(receipt) = await steer(fixture, request: request) else { return XCTFail("Expected queue acceptance") }
            XCTAssertEqual(receipt.deliveryState, .queuedInterrupt)
        }
        await AgentSessionActor.run {
            let links = fixture.viewModel.test_linkExecution
            links.withdrawQueuedWorkForManagedStop(session: session)
            links.withdrawQueuedWorkForManagedStop(session: session)

            XCTAssertTrue(fixture.providerLog.messages.isEmpty)
            XCTAssertFalse(session.items.contains { $0.kind == .user })
            let notices = session.items.filter { $0.kind == .system && $0.recoveryDiagnostic?.outcome == "notDispatched" }
            let shortID = AgentMonitorSessionIDFormatter.short(unnamed.observerSessionID)
            XCTAssertEqual(notices.map(\.text).sorted(), [
                "2 messages from Overseer were not delivered.", "A message from \(shortID) was not delivered."
            ])
        }
        await assertComposerUntouched(fixture, workflow: workflow)
    }

    /// Claude's withdrawn steer leaves its usual line, and the pick that waited beside it still applies.
    func testStopWithAWaitingSteerAndPickLeavesTheSameNoticeAndSwitches() async throws {
        for picks in [false, true] {
            let taken = await AgentSessionActor.run { TakenBackMessages() }
            addTeardownBlock { await taken.stop() }
            let fixture = try await makeFixture()
            let vm = fixture.viewModel, session = fixture.session
            await makeRunning(fixture)
            await AgentSessionActor.run { session.isMCPInstructionDispatchInProgress = true } // Hold the flush.
            guard case let .delivered(receipt) = await steer(fixture) else { return XCTFail("Expected queue acceptance") }
            XCTAssertEqual(receipt.deliveryState, .queuedInterrupt)
            if picks {
                let model = vm.defaultModelRaw(for: .codexExec)
                let binding = await AgentSessionActor.run { session.currentRestorationBindingToken }
                _ = await vm.test_handoff.applyPick(.init(agent: .codexExec, modelRaw: model), tabID: fixture.tabID, binding: binding)
                await AgentSessionActor.run {
                    XCTAssertNotNil(session.pendingProviderPick)
                    XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
                }
            }

            await vm.cancelAgentRun(tabID: fixture.tabID)
            try await AsyncTestWait.waitUntil("Stop and any switch end, picks: \(picks)", timeout: 10) {
                await AgentSessionActor.run {
                    !session.runState.isActive && session.pendingProviderPick == nil && vm.test_handoff.providerSwitchMutation == nil
                        && session.selectedAgent == (picks ? .codexExec : .claudeCode)
                }
            }
            await AgentSessionActor.run {
                XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
                XCTAssertFalse(session.items.contains { $0.kind == .user })
                XCTAssertEqual(
                    session.items.filter { $0.recoveryDiagnostic?.outcome == "notDispatched" }.map(\.text),
                    ["A message from Overseer was not delivered."], "picks: \(picks)"
                )
                XCTAssertEqual(taken.itemIDs, [receipt.targetItemID], "picks: \(picks)")
                XCTAssertEqual(session.draftText, "")
                XCTAssertTrue(fixture.providerLog.messages.isEmpty)
                session.isMCPInstructionDispatchInProgress = false
            }
        }
    }

    func testWaitingInstructionReceivesTheSteerAsItsNextInstruction() async throws {
        let fixture = try await makeFixture()
        let workflow = await stageComposerState(fixture)
        let session = fixture.session
        await AgentSessionActor.run {
            session.runState = .waitingForUser
            session.installRunID(UUID())
            _ = session.beginRunAttempt(source: "waiting-steer-test")
        }

        let resumed = Task { @AgentSessionActor in
            try await withCheckedThrowingContinuation { continuation in
                installInstructionWaitForTest(session: session, runtime: fixture.viewModel.test_linkExecution, continuation: continuation)
            }
        }
        try await AsyncTestWait.waitUntil("the run to wait for its next instruction") {
            await AgentSessionActor.run { session.instructionContinuation != nil }
        }

        let outcome = await steer(fixture)

        guard case let .delivered(delivery) = outcome else {
            return XCTFail("Expected a delivered steer, got \(outcome)")
        }
        XCTAssertEqual(delivery.deliveryState, .deliveredToWaitingInstruction)
        let response = try await resumed.value
        let resumedText = try XCTUnwrap(response.text)
        XCTAssertEqual(response.origin, .user)
        XCTAssertTrue(resumedText.contains(Self.managedDelegation))
        XCTAssertTrue(resumedText.contains(AgentSessionLinkMessageEnvelope.escaped(Self.message)))
        try await AgentSessionActor.run {
            let row = try XCTUnwrap(fixture.session.items.first { $0.id == delivery.targetItemID })
            XCTAssertEqual(row.crossSessionAttribution?.sourceSessionID, Self.observerEndpoint.sessionID)
        }
        await assertComposerUntouched(fixture, workflow: workflow)
    }

    func testNoncomposerContinuationUsesExplicitTextWithoutLinkOrComposerAttribution() async throws {
        let fixture = try await makeFixture()
        let workflow = await stageComposerState(fixture)
        let session = fixture.session
        await AgentSessionActor.run {
            session.runState = .waitingForUser
            session.installRunID(UUID())
            _ = session.beginRunAttempt(source: "waiting-noncomposer-test")
        }

        let resumed = Task { @AgentSessionActor in
            try await withCheckedThrowingContinuation { continuation in
                installInstructionWaitForTest(session: session, runtime: fixture.viewModel.test_linkExecution, continuation: continuation)
            }
        }
        try await AsyncTestWait.waitUntil("the noncomposer instruction continuation") {
            await AgentSessionActor.run { session.instructionContinuation != nil }
        }
        let sink = await AgentSessionActor.run { AgentSessionLinkManagedSteerSink() }
        let providerText = "<task>explicit programmatic input</task>"
        let turn = AgentNoncomposerTurn(
            endpoint: fixture.candidate.domainEndpoint,
            providerText: providerText,
            sink: sink
        )

        let submitted = await fixture.viewModel.submitNoncomposerSteer(
            tabID: fixture.tabID, session: session, displayText: providerText,
            turn: turn, route: .waitingInstruction
        )
        XCTAssertTrue(submitted)
        let outcome = await sink.awaitOutcome(timeoutSeconds: 1)
        let response = try await resumed.value

        XCTAssertEqual(outcome, .delivered(.deliveredToWaitingInstruction))
        XCTAssertEqual(response.text, providerText)
        try await AgentSessionActor.run {
            let row = try XCTUnwrap(session.items.first { $0.id == sink.appendedItemID })
            XCTAssertEqual(row.text, providerText)
            XCTAssertEqual(row.dispatchedProviderText, providerText)
            XCTAssertNil(row.crossSessionAttribution, "shared mechanics must not fabricate a link grant")
            XCTAssertNil(row.workflow, "the composer workflow remains the local user's")
            XCTAssertNil(session.mcpControlContext)
        }
        await assertComposerUntouched(fixture, workflow: workflow)
    }

    func testDelayedLocalAndManagedWaitingPreparationCannotCrossSealOrOwnerReplacement() async throws {
        for managed in [false, true] {
            for replaceOwner in [false, true] {
                let fixture = try await makeFixture()
                let session = fixture.session
                let (owner, serialGate) = await AgentSessionActor.run {
                    session.installRunID(UUID())
                    let owner = session.beginRunAttempt(source: "waiting-quiet-race")
                    session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
                    session.runState = .waitingForUser
                    return (owner, session.codexDispatchSerialGate)
                }

                let resumed = Task { @AgentSessionActor in
                    try await withCheckedThrowingContinuation { continuation in
                        installInstructionWaitForTest(session: session, runtime: fixture.viewModel.test_linkExecution, continuation: continuation)
                    }
                }
                try await AsyncTestWait.waitUntil("waiting continuation") {
                    await AgentSessionActor.run { session.instructionContinuation != nil }
                }
                let ticket = await serialGate.issueTicket()
                let admitted = await serialGate.awaitTurn(ticket)
                XCTAssertTrue(admitted)
                let sink = await AgentSessionActor.run { AgentSessionLinkManagedSteerSink() }
                if managed {
                    let submitted = await fixture.viewModel.submitNoncomposerSteer(
                        tabID: fixture.tabID, session: session, displayText: "accepted task",
                        turn: AgentNoncomposerTurn(endpoint: fixture.candidate.domainEndpoint, providerText: "accepted task", sink: sink),
                        route: .waitingInstruction
                    )
                    XCTAssertTrue(submitted)
                } else {
                    let submitted = await fixture.viewModel.submitUserTurn(text: "accepted task", tabID: fixture.tabID)
                    XCTAssertEqual(submitted, .submitted)
                }
                await AgentSessionActor.run {
                    XCTAssertNil(session.quietLedger.candidateStartKey(owner: owner), "Acceptance precedes serial/augmentation waits")
                    XCTAssertTrue(session.items.contains { $0.kind == .user })
                    if replaceOwner {
                        _ = session.beginRunAttempt(source: "replacement-owner")
                    } else {
                        session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
                    }
                }
                await serialGate.finish(ticket)
                try await AsyncTestWait.waitUntil("stale prepared row rollback") {
                    await AgentSessionActor.run { !session.items.contains { $0.kind == .user } }
                }
                let hasContinuation = await AgentSessionActor.run { session.instructionContinuation != nil }
                XCTAssertTrue(hasContinuation, "Old prepared input did not resume even the same wait/controller")
                if managed { _ = await sink.awaitOutcome(timeoutSeconds: 1) }
                await AgentSessionActor.run {
                    session.instructionContinuation?.resume(throwing: CancellationError())
                    session.instructionWait = nil
                }
                _ = try? await resumed.value
                try await AgentSessionActor.run {
                    XCTAssertEqual(session.quietLedger.facts?.ordinaryThrough, 1)
                    if replaceOwner {
                        let successor = try XCTUnwrap(session.activeRunOwnership)
                        XCTAssertTrue(session.quietLedger.isOpen(owner: successor))
                    }
                }
            }
        }
    }

    func testEnablingTurnLimitWhileWaitingInstructionSteerSuspendedInSerialGateWithdrawsWithoutResuming() async throws {
        let settings = GlobalSettingsStore.shared
        let previousLimit = settings.automaticLinkTurnLimit()
        addTeardownBlock {
            await MainActor.run {
                _ = settings.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            }
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        // 1. Unpaid steer admitted while limit == 0, then suspended in serial gate while user enables
        //    limit = 1 -> must withdraw staged row and NEVER resume the waiting continuation!
        settings.setAutomaticLinkTurnLimit(0, commit: false)
        let unpaidFixture = try await makeFixture()
        let unpaidSession = unpaidFixture.session
        let unpaidGate = await AgentSessionActor.run {
            unpaidSession.installRunID(UUID())
            _ = unpaidSession.beginRunAttempt(source: "turn-budget-steer-unpaid")
            unpaidSession.runState = .waitingForUser
            return unpaidSession.codexDispatchSerialGate
        }
        let unpaidResumed = Task { @AgentSessionActor in
            try await withCheckedThrowingContinuation { continuation in
                installInstructionWaitForTest(
                    session: unpaidSession,
                    runtime: unpaidFixture.viewModel.test_linkExecution,
                    continuation: continuation
                )
            }
        }
        try await AsyncTestWait.waitUntil("unpaid waiting continuation") {
            await AgentSessionActor.run { unpaidSession.instructionContinuation != nil }
        }
        let unpaidTicket = await unpaidGate.issueTicket()
        let unpaidAdmitted = await unpaidGate.awaitTurn(unpaidTicket)
        XCTAssertTrue(unpaidAdmitted)
        let (unpaidSink, unpaidGuard) = await AgentSessionActor.run {
            (
                AgentSessionLinkManagedSteerSink(),
                AgentSessionLinkTurnBudgetWiring.immutableDirectReleaseGuard(dispatchID: nil)
            )
        }
        let unpaidSubmitted = await unpaidFixture.viewModel.submitNoncomposerSteer(
            tabID: unpaidFixture.tabID,
            session: unpaidSession,
            displayText: "unpaid steer task",
            turn: AgentNoncomposerTurn(
                endpoint: unpaidFixture.candidate.domainEndpoint,
                providerText: "unpaid steer task",
                sink: unpaidSink,
                turnBudgetReleaseIsCurrent: unpaidGuard
            ),
            route: .waitingInstruction
        )
        XCTAssertTrue(unpaidSubmitted)
        let unpaidHasRow = await AgentSessionActor.run { unpaidSession.items.contains { $0.kind == .user } }
        XCTAssertTrue(unpaidHasRow)
        // Enable positive turn limit while suspended behind the serial gate!
        settings.setAutomaticLinkTurnLimit(1, commit: false)
        await unpaidGate.finish(unpaidTicket)
        let unpaidOutcome = await unpaidSink.awaitOutcome(timeoutSeconds: 2)
        guard case .notAccepted = unpaidOutcome else {
            return XCTFail("Expected unpaid steer suspended across limit enablement to be withdrawn, got \(unpaidOutcome)")
        }
        await AgentSessionActor.run {
            XCTAssertFalse(unpaidSession.items.contains { $0.kind == .user }, "Withdrawn steer must roll back staged row")
            XCTAssertNotNil(unpaidSession.instructionContinuation, "Withdrawn unpaid steer must NEVER resume waiting continuation")
            unpaidSession.instructionContinuation?.resume(throwing: CancellationError())
            unpaidSession.instructionWait = nil
        }
        _ = try? await unpaidResumed.value

        // 2. Paid steer: even if outer bridge unregisters `dispatchID` while suspended in the serial gate
        //    under limit = 1, the immutable payment guard lets the paid continuation resume cleanly!
        settings.setAutomaticLinkTurnLimit(1, commit: false)
        let paidFixture = try await makeFixture()
        let paidSession = paidFixture.session
        let paidGate = await AgentSessionActor.run {
            paidSession.installRunID(UUID())
            _ = paidSession.beginRunAttempt(source: "turn-budget-steer-paid")
            paidSession.runState = .waitingForUser
            return paidSession.codexDispatchSerialGate
        }
        let paidResumed = Task { @AgentSessionActor in
            try await withCheckedThrowingContinuation { continuation in
                installInstructionWaitForTest(
                    session: paidSession,
                    runtime: paidFixture.viewModel.test_linkExecution,
                    continuation: continuation
                )
            }
        }
        try await AsyncTestWait.waitUntil("paid waiting continuation") {
            await AgentSessionActor.run { paidSession.instructionContinuation != nil }
        }
        let paidTicket = await paidGate.issueTicket()
        let paidAdmitted = await paidGate.awaitTurn(paidTicket)
        XCTAssertTrue(paidAdmitted)
        let paidDispatchID = "steer:paid-\(UUID().uuidString)"
        let (paidGuard, paidSink) = await AgentSessionActor.run {
            AgentSessionLinkTurnBudgetWiring.registerPaidDirectTransaction(paidDispatchID)
            let guardFn = AgentSessionLinkTurnBudgetWiring.immutableDirectReleaseGuard(dispatchID: paidDispatchID)
            AgentSessionLinkTurnBudgetWiring.unregisterPaidDirectTransaction(paidDispatchID)
            return (guardFn, AgentSessionLinkManagedSteerSink())
        }
        let paidSubmitted = await paidFixture.viewModel.submitNoncomposerSteer(
            tabID: paidFixture.tabID,
            session: paidSession,
            displayText: "paid steer task",
            turn: AgentNoncomposerTurn(
                endpoint: paidFixture.candidate.domainEndpoint,
                providerText: "paid steer task",
                sink: paidSink,
                turnBudgetReleaseIsCurrent: paidGuard
            ),
            route: .waitingInstruction
        )
        XCTAssertTrue(paidSubmitted)
        await paidGate.finish(paidTicket)
        let paidOutcome = await paidSink.awaitOutcome(timeoutSeconds: 2)
        guard case .delivered(.deliveredToWaitingInstruction) = paidOutcome else {
            return XCTFail("Expected paid steer to resume waiting continuation, got \(paidOutcome)")
        }
        let response = try await paidResumed.value
        XCTAssertEqual(response.text, "paid steer task")
    }

    func testResidentCountsUseExactExistingBoardAndRefuseUnsettledMembership() async throws {
        let fixture = try await makeFixture()
        let endpoint = fixture.candidate.domainEndpoint
        let statuses: [AgentMonitorLinkStatus] = [.idle, .running, .awaitingUser, .unavailable]
        let rows = statuses.map { status in
            let targetID = UUID()
            let targetEndpoint = DomainAgentSessionLinkEndpointIdentity(
                windowID: 2, workspaceID: endpoint.workspaceID, tabID: UUID(), sessionID: targetID,
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            return AgentMonitorPillProps.Outbound(
                linkID: UUID(), generation: 1, targetSessionID: targetID,
                targetEndpoint: targetEndpoint, displayName: "Lane", providerDisplayName: nil,
                locationLabel: nil, status: status
            )
        }
        fixture.viewModel.agentSessionLinkPublishProjection(AgentMonitorPillProps(
            sessionID: endpoint.sessionID, endpoint: endpoint,
            outbound: rows, inbound: [], recentNotices: [], canAddReason: nil
        ), to: endpoint)
        let publishedInventory = AgentSessionLinkPublishedPromptInventory(
            endpoint: endpoint,
            inventory: .init(observerSessionID: endpoint.sessionID, linkSetRevision: 1, items: rows.map {
                .init(
                    targetSessionID: $0.targetSessionID,
                    displayName: $0.displayName,
                    capabilityNames: [],
                    reference: .init(linkID: $0.linkID, generation: $0.generation)
                )
            })
        )
        let storedProps = fixture.viewModel.monitorPillPropsByEndpoint[endpoint]
        let hold = try await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkPromptInventoryBySessionID[endpoint.sessionID] = publishedInventory
            let counts = try fixture.viewModel.test_linkExecution.mcpResidentLaneStateCounts(
                for: endpoint, hasOutboundLinks: true, props: storedProps
            )
            XCTAssertEqual(counts.idle, 1)
            XCTAssertEqual(counts.running, 1)
            XCTAssertEqual(counts.awaitingUser, 1)
            XCTAssertEqual(counts.unavailable, 1)
            XCTAssertThrowsError(try fixture.viewModel.test_linkExecution.mcpResidentLaneStateCounts(
                for: endpoint, hasOutboundLinks: false, props: storedProps
            ))
            let hold = fixture.viewModel.test_linkExecution.agentSessionLinkWithholdPromptInventory(for: endpoint)
            XCTAssertThrowsError(try fixture.viewModel.test_linkExecution.mcpResidentLaneStateCounts(
                for: endpoint, hasOutboundLinks: true, props: storedProps
            ))
            return hold
        }
        await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkReleasePromptInventoryHold(hold, for: endpoint, publishing: nil)
            fixture.viewModel.test_linkExecution.agentSessionLinkPromptInventoryBySessionID.removeValue(forKey: endpoint.sessionID)
        }
        try await AgentSessionActor.run {
            XCTAssertThrowsError(try fixture.viewModel.test_linkExecution.mcpResidentLaneStateCounts(
                for: endpoint, hasOutboundLinks: true, props: storedProps
            ))
            let zero = try fixture.viewModel.test_linkExecution.mcpResidentLaneStateCounts(
                for: endpoint, hasOutboundLinks: false, props: storedProps
            )
            XCTAssertEqual(zero.idle + zero.running + zero.awaitingUser + zero.unavailable, 0)
        }
    }

    // MARK: - Refusals leave the target untouched

    func testPendingPromptBlocksTheSteerBeforeTheFence() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        await AgentSessionActor.run {
            fixture.session.runState = .waitingForApproval
            fixture.session.enqueuePendingApproval(AgentApprovalRequest(
                requestID: .codex(.fixture(.int(7))),
                method: "item/commandExecution/requestApproval",
                kind: .commandExecution,
                threadID: "thread",
                turnID: "turn",
                itemID: "pending"
            ))
        }
        let commitCalls = OSAllocatedUnfairLock(initialState: 0)

        let outcome = await steer(fixture, commit: {
            commitCalls.withLock { $0 += 1 }
            return .committed
        })

        XCTAssertEqual(outcome, .blocked(.targetAwaitingInteraction))
        XCTAssertEqual(commitCalls.withLock { $0 }, 0, "a refusal before the fence spends no authority")
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
    }

    func testSelfCompactionPhasesRefuseBeforeSubmissionAndReleaseOrdinarySteering() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let workflow = await stageComposerState(fixture)
        for phase in AgentSelfCompactAttempt.Phase.allCases where phase != .parked {
            let state = AgentSelfCompactState(active: .init(
                idempotencyKey: "compact-\(phase.rawValue)", note: "Keep the continuation.", phase: phase
            ))
            await AgentSessionActor.run {
                fixture.session.selfCompactState = state
            }
            let commitCalls = OSAllocatedUnfairLock(initialState: 0)
            let outcome = await steer(fixture, commit: {
                commitCalls.withLock { $0 += 1 }
                return .committed
            })
            XCTAssertEqual(outcome, .blocked(.targetNotIdle), phase.rawValue)
            XCTAssertEqual(commitCalls.withLock { $0 }, 0, phase.rawValue)
            await AgentSessionActor.run {
                XCTAssertEqual(fixture.session.selfCompactState, state, "A steer must not cancel or park \(phase)")
                XCTAssertTrue(fixture.session.items.isEmpty)
                XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
                XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
            }
            XCTAssertTrue(fixture.providerLog.messages.isEmpty)
            await assertComposerUntouched(fixture, workflow: workflow)
        }
        await AgentSessionActor.run {
            fixture.session.selfCompactState = .init()
        }
        guard case let .delivered(delivery) = await steer(fixture) else {
            return XCTFail("Ordinary steering must resume after self-compaction settles")
        }
        XCTAssertEqual(delivery.deliveryState, .queuedInterrupt)
    }

    func testCompactionBeginningDuringAuthorizationRefusesWithoutMutation() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let state = AgentSelfCompactState(active: .init(
            idempotencyKey: "scheduled-at-fence", note: "Continue after compacting."
        ))
        let outcome = await steer(fixture, commit: {
            fixture.session.selfCompactState = state
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.targetNotIdle))
        await AgentSessionActor.run {
            XCTAssertEqual(fixture.session.selfCompactState, state)
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
        XCTAssertTrue(fixture.providerLog.messages.isEmpty)
    }

    func testIdleACPBackgroundSettleRefusesBeforeTheFence() async throws {
        let fixture = try await makeFixture()
        await AgentSessionActor.run {
            fixture.session.beginACPBackgroundCompactionSettle(duration: 90)
        }
        let commitCalls = OSAllocatedUnfairLock(initialState: 0)
        let outcome = await steer(fixture, commit: {
            commitCalls.withLock { $0 += 1 }
            return .committed
        })
        XCTAssertEqual(outcome, .blocked(.targetNotIdle))
        XCTAssertEqual(commitCalls.withLock { $0 }, 0)
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.isSettlingACPBackgroundCompaction)
            fixture.session.endACPBackgroundCompactionSettle()
        }
    }

    func testWithdrawnManagementAtTheFenceDeliversNothing() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)

        let outcome = await steer(fixture, commit: { .managementRevoked })

        XCTAssertEqual(outcome, .blocked(.managementRevoked))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
    }

    func testRunningProviderWithoutLiveSteeringIsUnavailable() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        // An ACP provider with no live prompt to interrupt has no managed steering route.
        await AgentSessionActor.run {
            fixture.session.selectedAgent = .cursor
        }

        let outcome = await steer(fixture)

        XCTAssertEqual(outcome, .blocked(.steerUnavailable))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingInstructions.isEmpty, "never parked in the follow-up queue")
        }
    }

    /// A run that settles while the fence is in flight is not re-routed into a deferred run start:
    /// the steer is refused as busy with nothing staged, and a retry takes the durable idle path.
    func testRunSettlingDuringTheFenceRefusesInsteadOfStartingARun() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let session = fixture.session

        let outcome = await steer(fixture, commit: {
            session.runState = .completed
            return .committed
        })

        XCTAssertEqual(outcome, .blocked(.targetBusy))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty, "no row and no run for a steer past its classification")
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
            XCTAssertTrue(fixture.session.pendingInstructions.isEmpty)
        }
    }

    func testSteerCannotFollowSuccessorAttemptOnSameWriterDuringAuthorization() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let session = fixture.session
        let original = try await AgentSessionActor.run { try XCTUnwrap(session.activeRunOwnership) }

        let outcome = await steer(fixture, commit: {
            _ = session.beginRunAttempt(source: "successor-during-managed-steer")
            return .committed
        })

        await AgentSessionActor.run {
            XCTAssertNotEqual(session.activeRunOwnership, original)
            XCTAssertEqual(outcome, .blocked(.targetBusy))
            XCTAssertTrue(session.items.isEmpty)
            XCTAssertTrue(session.pendingClaudeSteeringInstructions.isEmpty)
        }
    }

    func testStopFenceChangeDuringAuthorizationRefusesBeforePublication() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)

        let outcome = await steer(fixture, commit: {
            fixture.session.stopState.invalidateScheduledStarts()
            return .committed
        })

        XCTAssertEqual(outcome, .blocked(.targetStopped))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
    }

    func testCancelledAuthorizationWaitCannotStageManagedInput() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let gate = await AgentSessionActor.run { AgentSessionLinkStopSignal<Void>() }
        let enteredAuthorization = OSAllocatedUnfairLock(initialState: false)
        let operation = Task { @MainActor in
            await steer(fixture, commit: {
                enteredAuthorization.withLock { $0 = true }
                await gate.value()
                return .committed
            })
        }
        addTeardownBlock { @MainActor in
            operation.cancel()
            await AgentSessionActor.run { gate.finish(()) }
            _ = await operation.value
        }
        try await AsyncTestWait.waitUntil("managed authorization suspended") {
            enteredAuthorization.withLock { $0 }
        }

        operation.cancel()
        await AgentSessionActor.run { gate.finish(()) }
        let outcome = await operation.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
    }

    func testBetweenStatesRefusesAsBusy() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let beganCommit = await AgentSessionActor.run { fixture.session.runLifecycle.beginTerminalCommit() }
        XCTAssertTrue(beganCommit)

        let outcome = await steer(fixture)

        XCTAssertEqual(outcome, .blocked(.targetBusy))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
        }
    }

    func testEndpointLossAfterTheFenceDeliversNothing() async throws {
        let fixture = try await makeFixture()
        await makeRunning(fixture)
        let committed = OSAllocatedUnfairLock(initialState: false)

        let outcome = await steer(
            fixture,
            liveness: {
                committed.withLock { $0 }
                    ? AgentSessionLinkSendLiveness(
                        observerEndpointIsLive: true,
                        targetEndpointIsLive: false,
                        targetWindowIsClosing: false
                    )
                    : Self.liveLiveness
            },
            commit: {
                committed.withLock { $0 = true }
                return .committed
            }
        )

        XCTAssertEqual(outcome, .blocked(.endpointPostTarget))
        await AgentSessionActor.run {
            XCTAssertTrue(fixture.session.items.isEmpty)
            XCTAssertTrue(fixture.session.pendingClaudeSteeringInstructions.isEmpty)
        }
    }
}

// MARK: - Pure admission

// MARK: - Provider stub

/// Provider-bound text the Claude stub received, readable from the test without awaiting the actor.
final class SteerProviderMessageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(_ message: String) {
        lock.lock()
        storage.append(message)
        lock.unlock()
    }
}

/// Minimal native runtime that records every user message it is handed and touches nothing else.
private actor SteerRecordingNativeController: NativeAgentRuntimeControlling {
    private var configuration = SessionLinkNativeConfigurationFixture()
    private let log: SteerProviderMessageLog
    private let stream: AsyncStream<NativeAgentRuntimeEvent>
    private let streamContinuation: AsyncStream<NativeAgentRuntimeEvent>.Continuation
    private var activeSession = false

    init(log: SteerProviderMessageLog) {
        self.log = log
        let pair = AsyncStream<NativeAgentRuntimeEvent>.makeStream()
        stream = pair.stream
        streamContinuation = pair.continuation
    }

    var hasActiveSession: Bool {
        activeSession
    }

    var hasTurnInFlight: Bool {
        false
    }

    var events: AsyncStream<NativeAgentRuntimeEvent> {
        stream
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}

    func startOrResume(
        existingSessionID _: String?,
        model _: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        configuration.replaceProcess()
        activeSession = true
        return NativeAgentRuntimeSessionRef(sessionID: "managed-steer-stub")
    }

    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "managed-steer-stub")
    }

    func applyModelAndEffort(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        _ = configuration.apply()
    }

    func applyModelAndEffortWithProof(model _: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws -> NativeAgentRuntimeConfigurationApplication {
        configuration.apply()
    }

    func sendUserMessage(_ message: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        try configuration.validate(proof)
        log.record(message)
        return UUID()
    }

    func sendUserMessage(_ message: String) async throws -> UUID {
        log.record(message)
        return UUID()
    }

    func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }

    func shutdown() {
        activeSession = false
        configuration.replaceProcess()
    }

    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
}

/// No AgentModeViewModel, WindowState, PromptViewModel or WorkspaceManager is constructed.
@AgentSessionActor
final class AgentSessionManagedInputRuntimeTests: XCTestCase {
    private struct Fixture {
        let scope: AgentSessionRuntimeStore.Scope
        let session: AgentTabSession
        let links: AgentSessionLinkExecutionRuntime
        let candidate: AgentSessionLinkEndpointCandidate
        let tools: MCPToolExecutionRuntime
        let settings: GlobalSettingsStore
    }

    private func fixture(
        store: AgentSessionRuntimeStore? = nil,
        inputResourcesAreCurrent: @escaping @AgentSessionActor () -> Bool = { true },
        validateInputResources: (@AgentSessionActor (AgentSessionRuntimeStore.Command?) async -> Bool)? = nil,
        inputWorkspace: @escaping @AgentSessionActor (AgentTabSession) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource? = { _ in nil },
        initialThreadInput: @escaping @AgentSessionActor (AgentTabSession) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput? = { _ in
            .init(workspace: .init(store: WorkspaceFileContextStore(), lookupSource: nil), selection: .init(selectedPaths: []), promptText: nil)
        }
    ) async throws -> Fixture {
        let settings = await MainActor.run { GlobalSettingsStore.shared }
        let scope = (store ?? AgentSessionRuntimeStore()).makeScope()
        let session = scope.makeSession(tabID: UUID())
        let workspaceID = UUID(), sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.selectedAgent = .claudeCode
        scope.replaceSessions([session.tabID: session])
        let tools = MCPToolExecutionRuntime()
        let links = scope.makeLinkExecution(routeID: MCPRouteIdentityAllocator.allocateHost().routeID, commands: .init(
            isAvailable: { true }, modelAvailability: { .init() }, workspaceID: { _ in workspaceID },
            input: scope.providerInput(skillCatalog: AgentSkillCatalog(), perfRecorder: NoopAgentModePerfRecorder()),
            workspacePaths: { [] }, inputWorkspace: { session, command in
                XCTAssertTrue(command?.writer.session === session)
                XCTAssertTrue(command?.isCurrent == true)
                return try await inputWorkspace(session)
            }, initialThreadInput: { session, command in
                XCTAssertTrue(command?.writer.session === session)
                XCTAssertTrue(command?.isCurrent == true)
                return try await initialThreadInput(session)
            },
            modelDisplayName: { $0.selectedModelRaw },
            start: { _, _, _, _, _, _ in XCTFail("Active managed input must not call the legacy start adapter")
                return nil
            },
            managedInputEnvironment: { _ in
                .init(
                    workspaceID: workspaceID,
                    resourcesAreCurrent: inputResourcesAreCurrent,
                    settings: settings,
                    tools: tools,
                    validateResources: validateInputResources
                )
            }
        ), diagnostics: NoopAgentSessionLinkCatalogEventSink())
        let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let candidate = AgentSessionLinkEndpointCandidate(
            windowID: endpoint.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            isTopLevel: true, hasLoadedPersistedState: true, bindingTransitionInProgress: false,
            isClosing: false, isMCPControlled: false, isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true, displayName: "Runtime input", providerDisplayName: nil,
            locationLabel: nil, restorationReadiness: session.qualifiedRestorationReadiness
        )
        return Fixture(scope: scope, session: session, links: links, candidate: candidate, tools: tools, settings: settings)
    }

    private func environment(
        _ f: Fixture, isCurrent: @escaping @AgentSessionActor () -> Bool = { true }
    ) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        .init(workspaceID: f.candidate.workspaceID, resourcesAreCurrent: isCurrent, settings: f.settings, tools: f.tools)
    }

    private func request() -> AgentSessionLinkSendRequest {
        .init(linkID: UUID(), linkGeneration: 1, observerEndpoint: .init(
            windowID: 402, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        ), observerDisplayName: "Manager", message: "Keep the exact runtime writer", workflow: nil)
    }

    private func waiting(_ f: Fixture) async throws -> Task<UserInstructionResponse, Error> {
        f.session.runState = .waitingForUser
        f.session.installRunID(UUID())
        _ = f.session.beginRunAttempt(source: "managed-input-runtime")
        let response = Task { @AgentSessionActor in
            try await withCheckedThrowingContinuation { continuation in
                installInstructionWaitForTest(session: f.session, runtime: f.links, continuation: continuation)
            }
        }
        try await AsyncTestWait.waitUntil("runtime instruction wait") { await AgentSessionActor.run { f.session.instructionContinuation != nil } }
        return response
    }

    private static let live = AgentSessionLinkSendLiveness(
        observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false
    )

    func testWaitingManagedInputExecutesWithoutPresentationAndKeepsAttribution() async throws {
        let f = try await fixture(store: .shared)
        let response = try await waiting(f)
        addTeardownBlock { @AgentSessionActor in
            f.session.instructionContinuation?.resume(throwing: CancellationError())
            f.session.instructionWait = nil
            _ = try? await response.value
        }
        let request = request()
        let linksHost = await MainActor.run {
            let host = WindowStatesManager.shared
            XCTAssertNil(host.window(withID: f.candidate.windowID))
            return host.agentSessionLinksHost
        }
        let outcome = await linksHost.agentSessionLinkPerformSteer(
            to: f.candidate, request: request, liveness: { Self.live }, commitAuthorization: { .committed }
        )
        guard case let .delivered(delivery) = outcome else { return XCTFail("Unexpected outcome: \(outcome)") }
        let delivered = try await response.value
        XCTAssertEqual(delivery.deliveryState, .deliveredToWaitingInstruction)
        XCTAssertTrue(delivered.text?.contains(AgentSessionLinkMessageEnvelope.managementDelegation) == true)
        XCTAssertTrue(delivered.text?.contains(request.message) == true)
        let row = try XCTUnwrap(f.session.items.first { $0.id == delivery.targetItemID })
        XCTAssertEqual(row.text, request.message)
        XCTAssertEqual(row.crossSessionAttribution, request.attribution)
        await f.scope.messageDelivery.drain(for: ObjectIdentifier(f.session))
        XCTAssertFalse(f.scope.messageDelivery.hasPending())
    }

    func testResourceRevocationAtLastSecurityAwaitLeavesNoRowOrProviderEffect() async throws {
        var current = true
        let f = try await fixture(inputResourcesAreCurrent: { current })
        let response = try await waiting(f)
        let outcome = await f.links.agentSessionLinkPerformSteer(
            to: f.candidate, request: request(), liveness: { Self.live },
            commitAuthorization: { current = false
                return .committed
            }
        )
        XCTAssertEqual(outcome, .blocked(.endpointReadiness))
        XCTAssertTrue(f.session.items.isEmpty)
        XCTAssertFalse(f.scope.messageDelivery.hasPending())
        XCTAssertNotNil(f.session.instructionContinuation)
        f.session.instructionContinuation?.resume(throwing: CancellationError())
        f.session.instructionWait = nil
        _ = try? await response.value
    }

    func testSameObjectReacquisitionDuringFenceCannotAdoptANewWriter() async throws {
        let f = try await fixture()
        let response = try await waiting(f)
        let outcome = await f.links.agentSessionLinkPerformSteer(
            to: f.candidate, request: request(), liveness: { Self.live }, commitAuthorization: {
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([f.session.tabID: f.session])
                return .committed
            }
        )
        XCTAssertEqual(outcome, .blocked(.endpointReadiness))
        XCTAssertTrue(f.session.items.isEmpty)
        XCTAssertNotNil(f.session.instructionContinuation)
        f.session.instructionContinuation?.resume(throwing: CancellationError())
        f.session.instructionWait = nil
        _ = try? await response.value
    }

    func testManagedInputDrainAdapterKeepsExactSiblingAndRemovedObjectReceipts() async throws {
        let f = try await fixture()
        var sibling: AgentTabSession? = f.scope.makeSession(tabID: UUID())
        let retainedSibling = { [weak sibling] in sibling }
        let join = AgentSessionHostDrainRuntime.EffectJoin.messageInput(f.scope)
        let firstGate = AgentSessionLinkStopSignal<Void>()
        let siblingGate = AgentSessionLinkStopSignal<Void>()
        f.scope.retainMessageEffect(for: f.session) { await firstGate.value() }
        try f.scope.retainMessageEffect(for: XCTUnwrap(sibling)) { await siblingGate.value() }
        XCTAssertTrue(join.hasPending(f.session))
        XCTAssertTrue(try join.hasPending(XCTUnwrap(sibling)))
        XCTAssertTrue(join.hasPendingInScope())
        firstGate.finish(())
        await join.drain(f.session)
        XCTAssertFalse(join.hasPending(f.session))
        XCTAssertTrue(try join.hasPending(XCTUnwrap(sibling)), "One exact join cannot acknowledge its sibling")
        f.scope.replaceSessions([:])
        sibling = nil
        XCTAssertNotNil(retainedSibling(), "The actual producer must retain its exact object, not only its address")
        let drain = AgentSessionHostDrainRuntime.begin(scope: f.scope, owner: NSObject(), adapters: .init(
            managedInput: join, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in XCTFail("Removed objects are not current provider participants") },
            probe: { _, _ in XCTFail("No census cannot prove orphan producer exit")
                return true
            }
        ))
        drain.attemptRecovery()
        let pending = await drain.wait(until: .now)
        XCTAssertEqual(pending, .timedOut)
        XCTAssertFalse(f.scope.releaseWriterClaimsAfterHostDrain())
        siblingGate.finish(())
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertFalse(join.hasPendingInScope(), "Aggregate join must read the receipt table, not the live census")
        XCTAssertNil(retainedSibling(), "The completed producer must release its originating object")
    }

    func testObserverCancellationDoesNotCancelTheAdmittedProviderProducer() async throws {
        let f = try await fixture()
        let response = try await waiting(f)
        let ticket = f.session.codexDispatchSerialGate.issueTicket()
        let ownsGate = await f.session.codexDispatchSerialGate.awaitTurn(ticket)
        XCTAssertTrue(ownsGate)
        let request = request()
        let observer = Task { @AgentSessionActor in
            await f.links.agentSessionLinkPerformSteer(
                to: f.candidate, request: request, liveness: { Self.live }, commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("managed row before provider gate") { await AgentSessionActor.run { f.session.items.contains { $0.kind == .user } } }
        observer.cancel()
        let join = AgentSessionHostDrainRuntime.EffectJoin.messageInput(f.scope)
        XCTAssertTrue(join.hasPending(f.session))
        let (observationID, changes) = f.scope.observeSettlement()
        defer { f.scope.removeSettlementObserver(observationID) }
        let producerExited = expectation(description: "post-removal managed-input settlement wake")
        let wake = Task { @AgentSessionActor in
            for await _ in changes {
                if !join.hasPending(f.session) {
                    producerExited.fulfill()
                    return
                }
            }
        }
        defer { wake.cancel() }
        f.session.codexDispatchSerialGate.finish(ticket)
        let delivered = try await response.value
        let outcome = await observer.value
        guard case .delivered = outcome else { return XCTFail("Cancellation rewrote a committed effect: \(outcome)") }
        XCTAssertTrue(delivered.text?.contains(request.message) == true)
        XCTAssertEqual(f.session.items.count(where: { $0.kind == .user }), 1)
        await join.drain(f.session)
        await fulfillment(of: [producerExited], timeout: 5)
        XCTAssertFalse(join.hasPendingInScope())
    }

    func testResourceRevocationAfterRowAcceptanceWithdrawsOnlyTheUndispatchedInput() async throws {
        var current = true
        let f = try await fixture(inputResourcesAreCurrent: { current })
        let response = try await waiting(f)
        let ticket = f.session.codexDispatchSerialGate.issueTicket()
        let ownsGate = await f.session.codexDispatchSerialGate.awaitTurn(ticket)
        XCTAssertTrue(ownsGate)
        let request = request()
        let observer = Task { @AgentSessionActor in
            await f.links.agentSessionLinkPerformSteer(
                to: f.candidate, request: request, liveness: { Self.live }, commitAuthorization: { .committed }
            )
        }
        try await AsyncTestWait.waitUntil("accepted row before resource loss") { await AgentSessionActor.run { f.session.items.contains { $0.kind == .user } } }
        current = false
        f.session.codexDispatchSerialGate.finish(ticket)
        let outcome = await observer.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        await f.scope.messageDelivery.drain(for: ObjectIdentifier(f.session))
        XCTAssertTrue(f.session.items.isEmpty)
        XCTAssertNotNil(f.session.instructionContinuation, "Stale prepared input must not consume the provider wait")
        f.session.instructionContinuation?.resume(throwing: CancellationError())
        f.session.instructionWait = nil
        _ = try? await response.value
    }

    func testAsyncResourceValidationRechecksTheAcceptedWaitingInstruction() async throws {
        let gate = AgentSessionLinkStopSignal<Void>()
        var validations = 0
        var validationEntered = false
        var current = true
        weak var expectedSession: AgentTabSession?
        let f = try await fixture(
            inputResourcesAreCurrent: { current },
            validateInputResources: { command in
                XCTAssertTrue(command?.writer.session === expectedSession)
                XCTAssertTrue(command?.isCurrent == true)
                validations += 1
                guard validations == 2 else { return true }
                validationEntered = true
                await gate.value()
                return true // Resource success cannot renew the original synchronous admission.
            }
        )
        expectedSession = f.session
        let response = try await waiting(f)
        let request = request()
        let observer = Task { @AgentSessionActor in
            await f.links.agentSessionLinkPerformSteer(
                to: f.candidate, request: request, liveness: { Self.live }, commitAuthorization: { .committed }
            )
        }
        addTeardownBlock { @AgentSessionActor in
            gate.finish(())
            f.session.instructionContinuation?.resume(throwing: CancellationError())
            f.session.instructionWait = nil
            _ = await observer.value
            _ = try? await response.value
        }
        try await AsyncTestWait.waitUntil("exact resource validation suspended") { await AgentSessionActor.run { validationEntered } }
        XCTAssertEqual(f.session.items.count(where: { $0.kind == .user }), 1)
        current = false
        gate.finish(())
        let outcome = await observer.value
        XCTAssertEqual(outcome, .blocked(.steerNotAccepted))
        await f.scope.messageDelivery.drain(for: ObjectIdentifier(f.session))
        XCTAssertTrue(f.session.items.isEmpty)
        XCTAssertNotNil(f.session.instructionContinuation, "An async resource receipt must not consume a revoked instruction wait")
    }

    func testResumeRecoveryBuildsTheTranscriptWithoutPresentationAndRefusesStaleResources() async throws {
        let f = try await fixture()
        f.session.appendItem(.user("Keep this recovery witness", sequenceIndex: f.session.nextSequenceIndex))
        let outcome = await f.links.prepareResumeRecoveryHandoff(
            for: f.session, sourceTitle: "Runtime owner", environment: environment(f)
        )
        guard case let .staged(handoff) = outcome else { return XCTFail("Runtime recovery was not staged") }
        XCTAssertTrue(handoff.payload?.contains("Keep this recovery witness") == true)
        XCTAssertTrue(handoff.payload?.contains("Runtime owner") == true)
        XCTAssertEqual(f.session.pendingHandoff, handoff)
        let stale = try await fixture()
        stale.session.appendItem(.user("Do not stage", sequenceIndex: stale.session.nextSequenceIndex))
        let refused = await stale.links.prepareResumeRecoveryHandoff(
            for: stale.session, sourceTitle: "Stale", environment: environment(stale, isCurrent: { false })
        )
        guard case .refused = refused else { return XCTFail("Stale resources staged recovery") }
        XCTAssertNil(stale.session.pendingHandoff.payload)
        XCTAssertEqual(stale.session.items.count(where: { $0.kind == .user }), 1)
        let missing = try await fixture(initialThreadInput: { _ in nil })
        let unavailable = await missing.links.prepareResumeRecoveryHandoff(
            for: missing.session, sourceTitle: "Unavailable context", environment: environment(missing)
        )
        guard case .refused = unavailable else { return XCTFail("Missing bound context is not a valid empty snapshot") }
        XCTAssertNil(missing.session.pendingHandoff.payload)
    }

    func testStartupRefusesAnOriginatingCommandAfterSameObjectWriterReacquisition() async throws {
        let f = try await fixture()
        let origin = try f.scope.admit(session: f.session)
        f.scope.replaceSessions([:])
        f.scope.replaceSessions([f.session.tabID: f.session])
        XCTAssertFalse(origin.isCurrent)
        XCTAssertTrue(try f.scope.admit(session: f.session).isCurrent)
        let outcome = AgentRunStartOutcomeRecorder()
        let result = await f.links.startAgentRun(
            command: origin, initialMessage: "must not follow the new writer",
            directStartOptions: .init(), startOutcome: outcome, providerSwitchPreparation: nil
        )
        guard case .some(.failed) = result else { return XCTFail("Stale startup must refuse before its provider callback") }
        XCTAssertFalse(outcome.outcome.didStart)
        XCTAssertTrue(f.session.items.isEmpty)
    }

    func testRecoveryRequiresTheOriginalExplicitCreationCommandWithoutRestorationBypass() async throws {
        for variant in ["current", "missing-command", "reacquired", "reacquired-at-context", "cancelled-before-entry", "missing-resources"] {
            var capture: (@AgentSessionActor (AgentTabSession) -> Void)?
            let f = try await fixture(initialThreadInput: { session in
                capture?(session)
                return .init(
                    workspace: .init(store: WorkspaceFileContextStore(), lookupSource: nil),
                    selection: .init(selectedPaths: []), promptText: nil
                )
            })
            let session = f.scope.makeSession(tabID: UUID())
            let claim = AgentSessionCreationClaim(workspaceID: f.candidate.workspaceID)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: claim.workspaceID))
            let creation = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: claim.workspaceID))
            session.appendItem(.user("Preserve the creation context", sequenceIndex: session.nextSequenceIndex))
            f.scope.replaceSessions([session.tabID: session])
            let command = try f.scope.admit(session: session, requirement: .creation(creation))
            XCTAssertThrowsError(try f.scope.admit(session: session), "\(variant): ordinary restored admission must remain closed")
            let before = session.pendingHandoff
            if variant == "reacquired" {
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([session.tabID: session])
            } else if variant == "reacquired-at-context" {
                // Reentrant resource capture cannot turn the old receipt into today's writer.
                // The final staging fence must still validate the originally supplied command.
                capture = { [weak scope = f.scope] session in
                    guard let scope else { return XCTFail("The originating test scope was released") }
                    scope.replaceSessions([:])
                    scope.replaceSessions([session.tabID: session])
                }
            }
            let environment = environment(f, isCurrent: { variant != "missing-resources" })
            let supplied = variant == "missing-command" ? nil : command
            let result: AgentSessionHandoffRuntime.RecoveryResult
            if variant == "cancelled-before-entry" {
                let task = Task { @AgentSessionActor in
                    await f.links.prepareResumeRecoveryHandoff(
                        for: session, sourceTitle: "Creation owner", environment: environment, command: supplied
                    )
                }
                task.cancel()
                result = await task.value
            } else {
                result = await f.links.prepareResumeRecoveryHandoff(
                    for: session, sourceTitle: "Creation owner", environment: environment, command: supplied
                )
            }
            if variant == "current" {
                guard case let .staged(handoff) = result else {
                    XCTFail("\(variant): the actual creation capability must permit recovery")
                    continue
                }
                XCTAssertTrue(handoff.payload?.contains("Preserve the creation context") == true)
                XCTAssertEqual(session.pendingHandoff, handoff)
                XCTAssertTrue(command.isCurrent, variant)
            } else {
                guard case .refused = result else {
                    XCTFail("\(variant): recovery must not infer or reacquire creation admission")
                    continue
                }
                XCTAssertEqual(session.pendingHandoff, before, variant)
            }
            XCTAssertTrue(session.creationHandleIsCurrent(creation), variant)
            XCTAssertThrowsError(try f.scope.admit(session: session), "\(variant): staging is not configured first-save acknowledgement")
            if variant.hasPrefix("reacquired") {
                let successor = try f.scope.admit(session: session, requirement: .creation(creation))
                XCTAssertNotEqual(successor.identity, command.identity, variant)
                XCTAssertTrue(successor.isCurrent, variant)
                XCTAssertFalse(command.isCurrent, variant)
            }
        }
    }

    func testProviderInputRevalidatesItsCapturedContextInsteadOfReadingASuccessor() async throws {
        let gate = AgentSessionLinkStopSignal<Void>()
        var entered = false
        var generation = 1
        var captures = 0
        let f = try await fixture(inputWorkspace: { _ in
            captures += 1
            let captured = generation
            return .init(
                store: WorkspaceFileContextStore(), lookupSource: nil, workspacePaths: [],
                validation: .captured(isCurrent: { true }, validate: {
                    entered = true
                    await gate.value()
                    return captured == generation
                })
            )
        })
        let environment = environment(f)
        let pending = Task { @AgentSessionActor in
            await f.links.prepareProviderMessage(
                "Exact original input", session: f.session, attachments: [], taggedFiles: [],
                skipsSlashExpansion: true, environment: environment, isCurrent: { true }
            )
        }
        addTeardownBlock { @AgentSessionActor in gate.finish(())
            _ = await pending.value
        }
        try await AsyncTestWait.waitUntil("captured context validation") { await AgentSessionActor.run { entered } }
        generation += 1
        gate.finish(())
        let refused = await pending.value
        XCTAssertFalse(refused.dispatchIsCurrent())
        XCTAssertEqual(captures, 1, "A later resource check must not capture replacement context")
        let fresh = await f.links.prepareProviderMessage(
            "New explicit request", session: f.session, attachments: [], taggedFiles: [],
            skipsSlashExpansion: true, environment: environment, isCurrent: { true }
        )
        XCTAssertTrue(fresh.dispatchIsCurrent())
        XCTAssertEqual(captures, 2)
        generation += 1
        let dispatchAllowed = await fresh.validateResources?()
        XCTAssertEqual(dispatchAllowed, false, "The physical dispatch validator retains the original rendered context")
        XCTAssertEqual(captures, 2)
        XCTAssertTrue(f.session.items.isEmpty)
    }

    func testProviderInputProofDoesNotFollowAChangedResourceGeneration() async throws {
        let f = try await fixture()
        var current = true
        let environment = AgentSessionLinkExecutionRuntime.ManagedInputEnvironment(
            workspaceID: f.candidate.workspaceID, resourcesAreCurrent: { current }, settings: f.settings, tools: f.tools,
            captureProviderLaunchInput: { command in
                try .init(origin: command, workspace: .init(fallbackWorkspacePath: nil), bindings: [], resourcesAreCurrent: { current })
            }
        )
        let prepared = await f.links.prepareProviderMessage(
            "ordinary provider text", session: f.session, attachments: [], taggedFiles: [], skipsSlashExpansion: true,
            environment: environment, isCurrent: { true }
        )
        XCTAssertEqual(prepared.text, "ordinary provider text")
        XCTAssertTrue(prepared.dispatchIsCurrent())
        XCTAssertTrue(try XCTUnwrap(prepared.providerLaunchInput).isCurrent(for: f.session))
        current = false
        XCTAssertFalse(prepared.dispatchIsCurrent(), "The prepared bytes do not authorize dispatch on successor resources")
        XCTAssertFalse(try XCTUnwrap(prepared.providerLaunchInput).isCurrent(for: f.session))
        XCTAssertTrue(f.session.items.isEmpty)
    }
}
