import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

/// Switching a provider off lets the current turn finish, refuses the next one and stops the process.
@MainActor
final class ProviderTurnGateTests: XCTestCase {
    private struct Fixture {
        let vm: AgentModeViewModel
        let workspace: WorkspaceManagerViewModel
        let session: AgentTabSession
    }

    override func tearDown() async throws {
        GlobalSettingsStore.shared.setFeatures([.compatibleBackends: true, .cursor: true, .devin: true])
        try await super.tearDown()
    }

    func testProcessStopsOnceTheFinishedTurnIsTornDown() async throws {
        let f = try fixture(.claudeCodeGLM)
        let controller = MonitorFakeNativeController()
        f.session.claudeController = controller
        f.session.providerSessionID = "earlier"
        f.session.selectedModelRaw = "saved-model"
        f.vm.storeDraftText(for: f.session.tabID, "unfinished")
        let service = f.vm.runService
        let whileOn = await service.retireIdleProvider(of: f.session, in: f.vm.runtimeSessionStore)
        XCTAssertFalse(whileOn)

        let teardown = TestReleaseFence(name: "slow teardown")
        defer { teardown.release() }
        try await finishTurn(f, teardown: teardown)
        GlobalSettingsStore.shared.setFeatures([.compatibleBackends: false])
        let retirement = Task { await service.retireIdleProvider(of: f.session, in: f.vm.runtimeSessionStore) }
        await teardown.waitUntilEntered()
        let duringTeardown = await controller.shutdownCount
        XCTAssertEqual(duringTeardown, 0)
        XCTAssertTrue(f.session.claudeController === controller)

        teardown.release()
        let stopped = await retirement.value
        XCTAssertTrue(stopped)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 1)
        XCTAssertNil(f.session.claudeController)
        XCTAssertNotNil(f.session.providerSessionID, "The conversation must resume once the provider is back on")
        XCTAssertEqual(f.session.selectedAgent, .claudeCodeGLM)
        XCTAssertEqual(f.session.selectedModelRaw, "saved-model")
        XCTAssertEqual(f.session.draftText, "unfinished")
        XCTAssertFalse(f.session.isComposerSubmissionInFlight)
    }

    func testSwitchingBackOnDuringTeardownKeepsTheProcess() async throws {
        let f = try fixture(.claudeCodeGLM)
        let controller = MonitorFakeNativeController()
        f.session.claudeController = controller
        let teardown = TestReleaseFence(name: "slow teardown")
        defer { teardown.release() }
        try await finishTurn(f, teardown: teardown)
        GlobalSettingsStore.shared.setFeatures([.compatibleBackends: false])
        let service = f.vm.runService
        let started = expectation(description: "Retirement started")
        let retirement = Task {
            started.fulfill()
            return await service.retireIdleProvider(of: f.session, in: f.vm.runtimeSessionStore)
        }
        await fulfillment(of: [started], timeout: 5)
        await teardown.waitUntilEntered()

        GlobalSettingsStore.shared.setFeatures([.compatibleBackends: true])
        teardown.release()
        let stopped = await retirement.value
        XCTAssertFalse(stopped)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 0)
        XCTAssertTrue(f.session.claudeController === controller)
    }

    #if DEBUG
        func testQueuedTurnIsRefusedByNameAndItsTextReturns() async throws {
            let f = try fixture(.cursor)
            let session = f.session
            let vm = f.vm
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            let instruction = AgentTabSession.PendingInstruction(
                providerText: "next", localDraftText: "next", stopFence: AgentRunStartStopFence(session: session),
                queuedTurn: AgentQueuedComposerTurn(
                    displayText: "next", tags: [], workflow: nil,
                    workflowGeneration: session.userWorkflowSelectionMutationGeneration
                )
            )
            session.mcpFollowUpRunPending = true
            GlobalSettingsStore.shared.setFeatures([.cursor: false])
            var environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { nil }, prepareSession: { _ in },
                availabilityFailure: vm.makeRunStartEnvironment().availabilityFailure,
                bindSession: { _ in .init(sessionID: sessionID, creation: nil) },
                providerSwitchRefusal: { _ in "Unexpected switch" }, input: vm.providerInputRuntime,
                workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
                composition: { preconditionFailure("A provider that is off must not be prepared") }
            )
            environment.test_startOverride = { _, _, _ in
                XCTFail("A queued turn reached a provider that is off")
                return true
            }
            var refusal: String?
            await vm.runtimeSessionStore.continuation.startFollowUp(
                session: session, instruction: instruction,
                launch: .init { target, input, outcome in
                    _ = await vm.runtimeSessionStore.startup.start(
                        session: target, initialMessage: input.providerText,
                        directStartOptions: input.followUpOptions, startOutcome: outcome,
                        claudeCoordinator: vm.claudeCoordinator, links: vm.linkExecutionRuntime, environment: environment
                    )
                    if case let .startFailed(message) = outcome.outcome { refusal = message }
                }
            )
            XCTAssertEqual(refusal, AgentProviderKind.cursor.switchedOffMessage)
            XCTAssertNotNil(refusal)
            XCTAssertEqual(session.draftText, "next")
            XCTAssertEqual(session.selectedAgent, .cursor)
            XCTAssertFalse(session.mcpFollowUpRunPending)
        }
    #endif

    /// The switch can go off after a turn passed the availability check above.
    func testTurnAlreadyAdmittedStillNeverReachesTheProvider() async throws {
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = try harness.makeBoundSession(agent: .devin)
        let origin = try harness.startCommand(for: session)
        let recorder = AgentRunStartOutcomeRecorder()
        GlobalSettingsStore.shared.setFeatures([.devin: false])
        _ = await harness.service.prepareRun(
            tabID: session.tabID, session: session, origin: origin, workspace: harness.workspace,
            initialUserMessage: "turn", initialMessageForRun: "turn", attachments: [], startOutcome: recorder
        )
        guard case let .startFailed(message) = recorder.outcome else { return XCTFail("\(recorder.outcome)") }
        XCTAssertEqual(message, AgentProviderKind.devin.switchedOffMessage)
        XCTAssertNotNil(message)
        XCTAssertNil(session.acpController)
        XCTAssertFalse(session.runState.isActive)
        session.saveDebounceTask?.cancel()
    }

    // MARK: - Fixtures

    private func fixture(_ agent: AgentProviderKind) throws -> Fixture {
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        let tabID = UUID()
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: tabID, name: "Provider switch")
        let session = vm.session(for: tabID)
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        _ = AgentModeProcessRunIdentity.startFreshProcessRun(for: session)
        return Fixture(vm: vm, workspace: workspace, session: session)
    }

    /// Publishes the end of a turn whose cleanup waits for `teardown`.
    private func finishTurn(_ f: Fixture, teardown: TestReleaseFence) async throws {
        let ownership = f.session.beginRunAttempt(source: "test.turn")
        f.session.runState = .running
        let service = f.vm.runService
        let revision = await service.terminalCommitBarrier.commit(.init(
            binding: service.hooks.bindTerminalSession(f.session), ownership: ownership,
            expectedRunID: f.session.runID, terminalState: .completed, source: "test.turn",
            attachmentDisposition: .deleteFiles, finalizeNonCodexUsage: false, supportsFollowUp: false,
            notifyTurnComplete: false,
            prepareProviderState: { { await teardown.enterAndWait() } }
        ))
        XCTAssertNotNil(revision)
    }
}
