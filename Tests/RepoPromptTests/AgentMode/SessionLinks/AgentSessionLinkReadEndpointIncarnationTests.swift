import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import XCTest

/// The overseen-transcript read boundary must validate the **full** endpoint incarnation.
///
/// `read` authorizes its candidate, revalidates it, and then awaits its opaque cursor resolution
/// before the page is materialized. An in-place rebind that keeps the same session UUID lands inside
/// that await while leaving `(tabID, activeAgentSessionID)` equal, so anything weaker than a full
/// incarnation comparison would serve a page from the replacement binding.
@MainActor
final class AgentSessionLinkReadEndpointIncarnationTests: XCTestCase {
    private struct Fixture {
        let viewModel: AgentModeViewModel
        /// Retained: `AgentModeViewModel.workspaceManager` is a weak reference, and the lifecycle
        /// identity this whole test is about resolves through it.
        let manager: WorkspaceManagerViewModel
        let tabID: UUID
        let sessionID: UUID
        let session: AgentModeViewModel.TabSession
        let candidate: AgentSessionLinkEndpointCandidate
    }

    private var retainedViewModels: [AgentModeViewModel] = []

    override func tearDown() {
        retainedViewModels.removeAll()
        super.tearDown()
    }

    private func makeFixture() async throws -> Fixture {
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
            name: "Cross-session read",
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
                // Never exercised: reads never touch a provider.
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retainedViewModels.append(viewModel)
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        await viewModel.test_ensureRuntimeBootstrapped()

        let session = await viewModel.session(for: tabID)
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.hasLoadedPersistedState = true
        }
        let rawSessionID = await viewModel.test_ensureSessionBoundToTab(session)
        let sessionID = try XCTUnwrap(
            rawSessionID,
            "expected a durable persistent binding"
        )
        await AgentSessionActor.run {
            session.appendItem(AgentChatItem.user("first request", sequenceIndex: session.nextSequenceIndex))
            session.appendItem(
                AgentChatItem.assistant("first response", sequenceIndex: session.nextSequenceIndex)
            )
        }
        let rawCandidate = viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Build API",
            isWindowClosing: false
        )
        let candidate = try XCTUnwrap(
            rawCandidate,
            "expected a live oversight endpoint candidate"
        )
        return Fixture(
            viewModel: viewModel,
            manager: manager,
            tabID: tabID,
            sessionID: sessionID,
            session: session,
            candidate: candidate
        )
    }

    private func page(
        _ fixture: Fixture,
        candidate: AgentSessionLinkEndpointCandidate? = nil
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
        let targetCandidate = candidate ?? fixture.candidate
        return await Task { @AgentSessionActor in
            await fixture.viewModel.test_linkExecution.agentSessionLinkTranscriptPage(
                for: targetCandidate,
                anchor: nil,
                direction: .tail,
                maxItems: 30,
                maxOutputBytes: 8000,
                readerSessionID: UUID()
            )
        }.value
    }

    // MARK: - Tests

    func testTheGrantedIncarnationStillReads() async throws {
        let fixture = try await makeFixture()
        let result = await page(fixture)
        guard case let .success(value) = result else {
            return XCTFail("expected a page, got \(result)")
        }
        XCTAssertEqual(value.items.map(\.text), ["first request", "first response"])
    }

    /// Regression: an in-place rebind keeps `(tabID, activeAgentSessionID)` but advances the binding
    /// generations. The page must refuse rather than serve the replacement incarnation.
    func testReadRefusesAfterAnInPlaceRebindOfTheSameSessionUUID() async throws {
        let fixture = try await makeFixture()

        let (activeID, reboundEndpoint) = await AgentSessionActor.run {
            let generation = fixture.session.beginPersistentBindingTransition()
            fixture.session.finishPersistentBindingTransition(generation: generation)
            return (
                fixture.session.activeAgentSessionID,
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            )
        }

        XCTAssertEqual(
            activeID,
            fixture.candidate.sessionID,
            "The weaker (tabID, sessionID) pair is deliberately still equal in this scenario"
        )
        XCTAssertNotEqual(
            reboundEndpoint,
            fixture.candidate.domainEndpoint,
            "...while the exact incarnation has changed"
        )

        let result = await page(fixture)
        guard case let .failure(reason) = result else {
            return XCTFail("expected the read to refuse, got \(result)")
        }
        XCTAssertEqual(reason, .endpointInvalidated)

        // The replacement incarnation reads on its own authority, so nothing is permanently broken.
        let rawRebound = fixture.viewModel.agentSessionLinkCandidate(
            tabID: fixture.tabID,
            sessionID: fixture.sessionID,
            tabName: "Build API",
            isWindowClosing: false
        )
        let rebound = try XCTUnwrap(rawRebound)
        guard case .success = await page(fixture, candidate: rebound) else {
            return XCTFail("the current incarnation must still be readable through its own candidate")
        }
    }

    /// Regression: the read materializes the canonical projection **off** the `@AgentSessionActor`, so an
    /// in-place rebind can land inside that suspension point rather than before it.
    ///
    /// The read proves the exact incarnation twice with one shared predicate — once to take the
    /// transcript snapshot and once before releasing the page — so a rebind concurrent with an
    /// in-flight read can never produce a page, whichever of the two proofs happens to catch it. This
    /// pins the second proof: the state it must refuse is an authorized read holding a *finished* page
    /// for an incarnation that no longer exists.
    ///
    /// Deterministic by construction, and deliberately not a race. The rebind is applied from the hook
    /// the read awaits after its page exists and before the gate decides, which is the exact state the
    /// gate would see had the rebind landed midway through the off-actor materialization — the snapshot
    /// and the pre-await proof are already behind it either way.
    ///
    /// The previous version drove this from the outside with a single `Task.yield()` and could not be
    /// made sound: under full-suite executor congestion the yielded continuation resumed only after the
    /// read had already, correctly, released its page, so the test failed on correct production
    /// behavior. A test that goes red for the right behavior is worse than no test, because the next
    /// reader assumes the gate broke and repairs the wrong thing.
    ///
    /// That the withheld page was real is proven by `testTheGrantedIncarnationStillReads`, which reads
    /// two rows out of this same fixture undisturbed — so the gate withholds a page rather than having
    /// broken `read`.
    func testReadRefusesWhenTheEndpointIsReboundWhileTheOffActorPageIsInFlight() async throws {
        let fixture = try await makeFixture()
        await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.test_afterSessionLinkTranscriptPageMaterialized = {
                @MainActor [session = fixture.session] in
                await AgentSessionActor.run {
                    let generation = session.beginPersistentBindingTransition()
                    session.finishPersistentBindingTransition(generation: generation)
                }
            }
        }

        let result = await page(fixture)

        guard case let .failure(reason) = result else {
            return XCTFail("an authorized read must not resume against a replacement incarnation")
        }
        XCTAssertEqual(reason, .endpointInvalidated)
        // Non-vacuity: the hook is the only thing in this test that rebinds, and it is called from
        // exactly one place in the read. An unchanged endpoint here would mean the window was never
        // entered and the refusal came from somewhere else.
        let endpointAfter = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertNotEqual(
            endpointAfter,
            fixture.candidate.domainEndpoint,
            "the rebind must have been applied while the read held its materialized page"
        )
    }

    func testReadRefusesWhenTheSameEndpointReacquiresItsWriterDuringMaterialization() async throws {
        let fixture = try await makeFixture()
        let originalIdentity: AgentSessionRuntimeStore.WriterIdentity = try await AgentSessionActor.run {
            let runtime = fixture.viewModel.test_linkExecution
            let original = try runtime.transcriptWriter(for: fixture.candidate).get()
            runtime.test_afterSessionLinkTranscriptPageMaterialized = { @MainActor in
                await AgentSessionActor.run {
                    original.scope.replaceSessions([:])
                    original.scope.replaceSessions([fixture.tabID: fixture.session])
                }
            }
            return original.identity
        }
        defer {
            Task { @AgentSessionActor in
                fixture.viewModel.test_linkExecution.test_afterSessionLinkTranscriptPageMaterialized = nil
            }
        }

        let result = await page(fixture)
        guard case .failure(.endpointInvalidated) = result else {
            return XCTFail("A completed page cannot transfer to a reacquired writer")
        }
        let (endpointAfter, sameSession, currentIdentity) = try await AgentSessionActor.run {
            let runtime = fixture.viewModel.test_linkExecution
            let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
            let current = try runtime.transcriptWriter(for: fixture.candidate).get()
            runtime.test_afterSessionLinkTranscriptPageMaterialized = nil
            return (endpoint, current.session === fixture.session, current.identity)
        }
        XCTAssertEqual(endpointAfter, fixture.candidate.domainEndpoint)
        XCTAssertTrue(sameSession)
        XCTAssertNotEqual(currentIdentity, originalIdentity)
        guard case let .success(rows) = await page(fixture) else {
            return XCTFail("A fresh read must succeed under the current writer")
        }
        XCTAssertEqual(rows.items.map(\.text), ["first request", "first response"])
    }

    /// The routing conversion used by tool advertisement and projection addressing must be exact.
    func testObserverEndpointRoutingIsExactAndFailsClosed() async throws {
        let fixture = try await makeFixture()
        let (routed, unrouted) = await AgentSessionActor.run {
            (
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID),
                fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: UUID())
            )
        }
        XCTAssertEqual(routed, fixture.candidate.domainEndpoint)
        XCTAssertNil(
            unrouted,
            "An unrouted tab must yield no endpoint rather than an invented one"
        )
    }
}
