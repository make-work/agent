import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptCodexProvider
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
        GlobalSettingsStore.shared.setFeatures([.glmZAI: true, .cursor: true, .devin: true])
        try await super.tearDown()
    }

    func testDetectionAndCachedAvailabilityOnlyExposeEnabledSibling() {
        let features = OptionalFeatureSnapshot(stored: [
            .codex: false, .claudeCode: false, .antigravity: false, .devin: false,
            .cursor: false, .openCode: false, .grokBuild: false,
            .glmZAI: false, .kimiCode: true, .customClaudeCompatible: false
        ])
        var probes: [ClaudeCodeCompatibleBackendID] = []
        let detected = AgentModelCatalog.AvailabilityContext.detect(
            features: features,
            isAntigravityInstalled: {
                XCTFail("Disabled runtime probe")
                return true
            },
            isAntigravityCLIInstalled: {
                XCTFail("Disabled CLI probe")
                return true
            },
            isDevinInstalled: {
                XCTFail("Disabled Devin probe")
                return true
            },
            isBackendAvailable: {
                probes.append($0)
                return true
            }
        )
        let cached = AgentModelCatalog.AvailabilityContext(
            cursorAvailable: true, grokBuildAvailable: true, antigravityAvailable: true,
            antigravityCLIAvailable: true, devinAvailable: true, zaiConfigured: true,
            kimiConfigured: true, customClaudeCompatibleConfigured: true
        )
        XCTAssertEqual(probes, [.kimi])
        XCTAssertEqual(detected, .none.assumingAvailable(.kimiCode))
        XCTAssertEqual(cached.masked(by: features), detected)
    }

    func testManagedAuthenticationCannotResumeDisabledCodexPolling() async {
        actor Client: CodexModelListingClient {
            var calls = 0
            func listModels(limit _: Int) async throws -> [CodexAppServerClient.RemoteModel] {
                calls += 1
                return []
            }

            func stop() async {}
        }
        let client = Client()
        let service = CodexModelPollingService(client: client)
        await service.suspend()
        await service.suspendForManagedSignOut()
        await service.resumeAfterManagedAuthentication()
        let blocked = await service.refreshNow()
        XCTAssertEqual(blocked, .skipped)
        await service.resume()
        let allowed = await service.refreshNow()
        XCTAssertEqual(allowed, .noModelsAdvertised)
        let calls = await client.calls
        XCTAssertEqual(calls, 1)
        await service.shutdown()
    }

    func testDisabledAntigravityDoesNotWarmOrDiscover() async throws {
        struct Client: AntigravityACPModelDiscoveryClient {
            func discoverModels(workspacePath _: String?) async throws -> ACPDiscoveredSessionModels? {
                XCTFail("Disabled discovery")
                return nil
            }
        }
        let registry = AgentACPModelRegistry(dependencies: .init(
            loadAll: {
                XCTFail("Disabled warm")
                return [:]
            },
            load: { _ in
                XCTFail("Disabled load")
                return nil
            },
            save: { _, _ in XCTFail("Disabled save") }, remove: { _ in }, invalidate: { _ in }
        ))
        let service = AntigravityACPModelPollingService(client: Client(), registry: registry, logFailure: { _ in }, isEnabled: { false })
        let stream = await service.subscribe(workspacePath: nil)
        for await _ in stream {
            XCTFail("Disabled subscription")
        }
        let result = try await service.discoverOnce(workspacePath: nil)
        XCTAssertNil(result)
        guard case .cancelled = await service.refreshNow(workspacePath: nil) else { return XCTFail("Disabled refresh") }
        await service.shutdown()
    }

    func testProcessStopsOnceTheFinishedTurnIsTornDown() async throws {
        let f = try await fixture(.claudeCodeGLM)
        let controller = MonitorFakeNativeController()
        let service = await f.vm.w25_ensureRunService()
        await AgentSessionActor.run {
            f.session.claudeController = controller
            f.session.providerSessionID = "earlier"
            f.session.selectedModelRaw = "saved-model"
        }
        f.vm.storeDraftText(for: f.session.tabID, "unfinished")
        let whileOn = await Task { @AgentSessionActor in
            await service.retireIdleProvider(of: f.session, in: f.vm.test_runtimeScope)
        }.value
        XCTAssertFalse(whileOn)

        let teardown = TestReleaseFence(name: "slow teardown")
        defer { teardown.release() }
        try await finishTurn(f, teardown: teardown)
        GlobalSettingsStore.shared.setFeatures([.glmZAI: false])
        let retirement = Task { @AgentSessionActor in
            await service.retireIdleProvider(of: f.session, in: f.vm.test_runtimeScope)
        }
        await teardown.waitUntilEntered()
        let duringTeardown = await controller.shutdownCount
        XCTAssertEqual(duringTeardown, 0)
        let sameControllerDuringTeardown = await AgentSessionActor.run { f.session.claudeController === controller }
        XCTAssertTrue(sameControllerDuringTeardown)

        teardown.release()
        let stopped = await retirement.value
        XCTAssertTrue(stopped)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 1)
        await AgentSessionActor.run {
            XCTAssertNil(f.session.claudeController)
            XCTAssertNotNil(f.session.providerSessionID, "The conversation must resume once the provider is back on")
            XCTAssertEqual(f.session.selectedAgent, .claudeCodeGLM)
            XCTAssertEqual(f.session.selectedModelRaw, "saved-model")
            XCTAssertEqual(f.session.draftText, "unfinished")
            XCTAssertFalse(f.session.isComposerSubmissionInFlight)
        }
    }

    func testSwitchingBackOnDuringTeardownKeepsTheProcess() async throws {
        let f = try await fixture(.claudeCodeGLM)
        let controller = MonitorFakeNativeController()
        await AgentSessionActor.run {
            f.session.claudeController = controller
        }
        let teardown = TestReleaseFence(name: "slow teardown")
        defer { teardown.release() }
        try await finishTurn(f, teardown: teardown)
        GlobalSettingsStore.shared.setFeatures([.glmZAI: false])
        let service = await f.vm.w25_ensureRunService()
        let started = expectation(description: "Retirement started")
        let retirement = Task { @AgentSessionActor in
            started.fulfill()
            return await service.retireIdleProvider(of: f.session, in: f.vm.test_runtimeScope)
        }
        await fulfillment(of: [started], timeout: 5)
        await teardown.waitUntilEntered()

        GlobalSettingsStore.shared.setFeatures([.glmZAI: true])
        teardown.release()
        let stopped = await retirement.value
        XCTAssertFalse(stopped)
        let shutdowns = await controller.shutdownCount
        XCTAssertEqual(shutdowns, 0)
        let keptController = await AgentSessionActor.run { f.session.claudeController === controller }
        XCTAssertTrue(keptController)
    }

    #if DEBUG
        func testQueuedTurnIsRefusedByNameAndItsTextReturns() async throws {
            let f = try await fixture(.cursor)
            let session = f.session
            let vm = f.vm
            let availabilityFailure = await vm.makeRunStartEnvironment().availabilityFailure
            let providerInput = await vm.providerInputRuntimeAsync()
            let claudeCoordinator = vm.claudeCoordinator
            GlobalSettingsStore.shared.setFeatures([.cursor: false])
            try await Task { @AgentSessionActor in
                let sessionID = try XCTUnwrap(session.activeAgentSessionID)
                let instruction = AgentTabSession.PendingInstruction(
                    providerText: "next", localDraftText: "next", stopFence: AgentRunStartStopFence(session: session),
                    queuedTurn: AgentQueuedComposerTurn(
                        displayText: "next", tags: [], workflow: nil,
                        workflowGeneration: session.userWorkflowSelectionMutationGeneration
                    )
                )
                session.mcpFollowUpRunPending = true
                var environment = AgentSessionRunStartRuntime.Environment(
                    currentWorkspaceID: { nil }, prepareSession: { _ in },
                    availabilityFailure: availabilityFailure,
                    bindSession: { _ in .init(sessionID: sessionID, creation: nil) },
                    providerSwitchRefusal: { _ in "Unexpected switch" }, input: providerInput,
                    workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
                    composition: { preconditionFailure("A provider that is off must not be prepared") }
                )
                environment.test_startOverride = { _, _, _ in
                    XCTFail("A queued turn reached a provider that is off")
                    return true
                }
                var refusal: String?
                await vm.test_runtimeScope.continuation.startFollowUp(
                    session: session, instruction: instruction,
                    launch: .init { target, input, outcome in
                        _ = await vm.test_runtimeScope.startup.start(
                            session: target, initialMessage: input.providerText,
                            directStartOptions: input.followUpOptions, startOutcome: outcome,
                            claudeCoordinator: claudeCoordinator, links: vm.test_linkExecution, environment: environment
                        )
                        if case let .startFailed(message) = outcome.outcome { refusal = message }
                    }
                )
                XCTAssertEqual(refusal, AgentProviderKind.cursor.switchedOffMessage)
                XCTAssertNotNil(refusal)
                XCTAssertEqual(session.draftText, "next")
                XCTAssertEqual(session.selectedAgent, .cursor)
                XCTAssertFalse(session.mcpFollowUpRunPending)
            }.value
        }
    #endif

    /// The switch can go off after a turn passed the availability check above.
    @AgentSessionActor
    func testTurnAlreadyAdmittedStillNeverReachesTheProvider() async throws {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let session = try await harness.makeBoundSession(agent: .devin)
        let origin = try harness.startCommand(for: session)
        let recorder = AgentRunStartOutcomeRecorder()
        await MainActor.run {
            GlobalSettingsStore.shared.setFeatures([.devin: false])
        }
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

    private func fixture(_ agent: AgentProviderKind) async throws -> Fixture {
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        let tabID = UUID()
        let workspace = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(on: vm, tabID: tabID, name: "Provider switch")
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
        return Fixture(vm: vm, workspace: workspace, session: session)
    }

    /// Publishes the end of a turn whose cleanup waits for `teardown`.
    private func finishTurn(_ f: Fixture, teardown: TestReleaseFence) async throws {
        let service = await f.vm.w25_ensureRunService()
        let revision = await Task { @AgentSessionActor in
            let ownership = f.session.beginRunAttempt(source: "test.turn")
            f.session.runState = .running
            return await service.terminalCommitBarrier.commit(.init(
                binding: service.hooks.bindTerminalSession(f.session), ownership: ownership,
                expectedRunID: f.session.runID, terminalState: .completed, source: "test.turn",
                attachmentDisposition: .deleteFiles, finalizeNonCodexUsage: false, supportsFollowUp: false,
                notifyTurnComplete: false,
                prepareProviderState: { { await teardown.enterAndWait() } }
            ))
        }.value
        XCTAssertNotNil(revision)
    }
}
