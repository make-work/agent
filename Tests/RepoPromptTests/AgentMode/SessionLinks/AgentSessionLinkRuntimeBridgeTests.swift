import AppKit
import Combine
import Foundation
import MCP
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
@testable import RepoPromptPersistence
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import XCTest

/// Fails exactly the first continuity commit with the store's documented retryable admission error.
private final class OneShotContinuityWriterBusy: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    var didFire: Bool {
        lock.withLock { fired }
    }

    func beforeCommit() throws {
        let shouldThrow = lock.withLock {
            defer { fired = true }
            return !fired
        }
        if shouldThrow { throw OverseerContinuityError.writerBusy }
    }
}

/// Cross-window lifecycle bridge: synchronous first-link seeding, activation-time observation
/// ownership, serialized publication, and eager plus lazy revocation.
///
/// The bridge talks to the real `DomainAgentSessionLinkAuthority` through a fake endpoint host, so
/// two-window add/revoke/status flows are deterministic without constructing windows.
@AgentSessionActor
final class AgentSessionLinkRuntimeBridgeTests: XCTestCase {
    private var laneIntentStores: [URL: AgentSessionOversightIntentStore] = [:]

    override func setUp() {
        super.setUp()
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
    }

    func testComputerUseOrdinaryStopBlocksLinkAuthorityUntilRetirementCompletes() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture()
        let (viewModel, workspace, session, coordinator) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                shouldManageCodexTooling: false,
                codexControllerFactory: { _, _, _, _, _, _ in fatalError("Stop must not install a controller") }
            )
            let workspace = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel, tabID: fixture.target.tabID, name: "Stop ownership barrier"
            )
            let session = await viewModel.session(for: fixture.target.tabID)
            return (viewModel, workspace, session, viewModel.test_codexCoordinator)
        }.value
        session.selectedAgent = .codexExec
        session.hasLoadedPersistedState = true
        session.runState = .running
        session.beginRunAttempt(source: "armed-stop-test")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session), responses: []
        )
        let gate = TestReleaseFence(name: "ordinary Stop companion retirement before Link")
        controller.shutdownGate = gate
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.codexConversationID = "armed-thread"
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "armed-turn"), session: session, sourceController: controller)
        addTeardownBlock { @AgentSessionActor in
            gate.release()
            await coordinator.shutdownCodexSession(session)
            withExtendedLifetime(workspace) {}
        }
        await viewModel.cancelAgentRun(tabID: session.tabID)
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.codexControllerFeatureState)
        XCTAssertNotNil(session.pendingCodexComputerUseActivation, "Per-chat arming survives ordinary Stop")
        var retirementBegan = false
        var retirementCompleted = false
        fixture.host.beforeActivation = { endpoint in
            guard endpoint == fixture.target.domainEndpoint else { return }
            retirementBegan = true
            await coordinator.awaitCodexComputerUseRetirement(for: session.tabID)
            retirementCompleted = true
        }
        let acquisition = Task { await addLink(fixture) }
        addTeardownBlock { @AgentSessionActor in
            gate.release()
            _ = await acquisition.value
        }
        try await AsyncTestWait.waitUntil("Link acquisition joins retirement", timeout: 4) { retirementBegan }
        XCTAssertFalse(retirementCompleted)
        let linkedWhileRetiring = await fixture.authority.hasActiveLink(endpoint: fixture.target.domainEndpoint)
        XCTAssertFalse(linkedWhileRetiring, "Authority must not publish before the armed controller stops")
        gate.release()
        guard case .added = await acquisition.value else { return XCTFail("Link acquisition must complete after retirement") }
        XCTAssertTrue(retirementCompleted)
        XCTAssertTrue(session.isCodexComputerUseArmed)
        let linkedAfterRetirement = await fixture.authority.hasActiveLink(endpoint: fixture.target.domainEndpoint)
        XCTAssertTrue(linkedAfterRetirement)
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertEqual(controller.interruptedTurnIDs, ["armed-turn"])
    }

    func testLinkedChatCanArmAndLinkUnlinkPreserveConsent() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture()
        let (vm, workspace, session, coordinator) = await Task { @MainActor in
            let vm = AgentModeViewModel(
                testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
                shouldManageCodexTooling: false,
                codexControllerFactory: { _, _, _, _, _, _ in fatalError("Arming must not launch") },
                testCodexComputerUseCompanionReady: { true }, testCodexComputerUseReservedEntryExists: { false }
            )
            let workspace = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(on: vm, tabID: fixture.target.tabID, name: "Consent test")
            let session = await vm.session(for: fixture.target.tabID)
            return (vm, workspace, session, vm.test_codexCoordinator)
        }.value
        session.selectedAgent = .codexExec
        session.runState = .idle
        _ = try await installRestoredFixtureBinding(session, in: vm)
        let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
        fixture.host.beforeActivation = { activating in
            if activating == fixture.target.domainEndpoint { await vm.test_linkExecution.prepareForLinkActivation(endpoint) }
        }
        guard case .added = await addLink(fixture) else { return XCTFail("Link must activate") }
        let armed = await vm.armComputerUseForLocalUser(session: session)
        XCTAssertNil(armed)
        let activation = try XCTUnwrap(session.pendingCodexComputerUseActivation?.id)
        let admitted = await coordinator.test_computerUseForNextTurn(session: session)
        XCTAssertTrue(admitted)
        for _ in 0 ..< 2 {
            let currentReference = await linkReference(fixture)
            let reference = try XCTUnwrap(currentReference)
            await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
            guard case .added = await addLink(fixture) else { return XCTFail("Relink must activate") }
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
        }
        await coordinator.shutdownCodexSession(session)
        withExtendedLifetime(workspace) {}
    }

    func testBindingInvalidationRetiresInputStateEvenWithoutOversightLinks() async {
        let fixture = makeFixture()
        let endpoint = fixture.observer.domainEndpoint
        let release = fixture.bridge.acceptLocalInput(for: endpoint)
        fixture.host.candidates.removeAll { $0.domainEndpoint == endpoint }
        await fixture.bridge.invalidateBinding(windowID: endpoint.windowID, tabID: endpoint.tabID)
        await release.value // A pending forward must not recreate state after retirement.
        XCTAssertEqual(fixture.bridge.captureWaitInput(for: endpoint).generation, 0)
    }

    func testAttentionCountReadDoesNotAcknowledgeAndLastUnlinkClearsIt() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("link admission failed") }
        let result = await fixture.bridge.requestAttention(
            targetEndpoint: fixture.target.domainEndpoint, observerSessionID: fixture.observer.sessionID
        )
        XCTAssertEqual(result, .accepted(hasWaitingOn: false))
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 1)
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 1)
        XCTAssertEqual(passiveSnapshot(fixture), before, "reading must not acknowledge, refresh or re-publish")
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.target.domainEndpoint), 0)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let stopped = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID,
            linkID: reference.linkID, generation: reference.generation
        )
        XCTAssertEqual(stopped, .stopped)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 0)
    }

    /// The popover uses this editor and the bridge's payload-free readiness publisher.
    private func makeSessionIDEditor(
        _ fixture: Fixture,
        previewBox: OSAllocatedUnfairLock<Result<AgentMonitorResolvedPreview, AgentSessionLinkResolveFailure>>
    ) async -> AgentMonitorSessionIDEditor {
        await MainActor.run {
            let editor = AgentMonitorSessionIDEditor(
                readinessChanges: NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)
                    .map { _ in () }.eraseToAnyPublisher()
            )
            editor.refresh { _ in
                previewBox.withLock { $0 }
            }
            return editor
        }
    }

    private func refreshSessionIDEditorForReadiness(
        _ fixture: Fixture,
        editor: AgentMonitorSessionIDEditor,
        raw: String,
        previewBox: OSAllocatedUnfairLock<Result<AgentMonitorResolvedPreview, AgentSessionLinkResolveFailure>>
    ) async {
        let resolved = fixture.bridge.resolvePreview(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: raw,
            existingOutboundTargetIDs: []
        )
        previewBox.withLock { $0 = resolved }
        let refreshed = expectation(description: "Readiness refreshes the editor")
        let subscription = await MainActor.run {
            editor.$validationMessage.dropFirst().sink { _ in refreshed.fulfill() }
        }
        fixture.bridge.noteCandidateReadinessChanged()
        await fulfillment(of: [refreshed], timeout: 2)
        withExtendedLifetime(subscription) {}
    }

    func testSessionIDEditorRecoversUnchangedInputWhenTargetBecomesReady() async {
        let fixture = makeFixture()
        fixture.host.candidates = [fixture.observer]
        let raw = fixture.target.sessionID.uuidString
        let initialResolved = fixture.bridge.resolvePreview(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: raw,
            existingOutboundTargetIDs: []
        )
        let previewBox = OSAllocatedUnfairLock(initialState: initialResolved)
        let editor = await makeSessionIDEditor(fixture, previewBox: previewBox)
        await MainActor.run {
            editor.updateIdentifier(raw)
            XCTAssertNil(editor.preview)
            XCTAssertEqual(editor.validationMessage, AgentSessionLinkResolveFailure.notFound.uiMessage)
        }

        fixture.host.candidates.append(makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID, hasLoadedPersistedState: false
        ))
        await refreshSessionIDEditorForReadiness(fixture, editor: editor, raw: raw, previewBox: previewBox)
        await MainActor.run {
            XCTAssertNil(editor.preview)
            XCTAssertEqual(editor.validationMessage, AgentSessionLinkResolveFailure.loading.uiMessage)
        }

        fixture.host.candidates = [fixture.observer, fixture.target]
        await refreshSessionIDEditorForReadiness(fixture, editor: editor, raw: raw, previewBox: previewBox)
        await MainActor.run {
            XCTAssertEqual(editor.identifierText, raw)
            XCTAssertEqual(editor.preview?.sessionID, fixture.target.sessionID)
            XCTAssertEqual(editor.preview?.displayName, fixture.target.resolvedDisplayName)
            XCTAssertNil(editor.validationMessage)
        }
        let inventory = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(inventory.items.isEmpty, "Preview recovery must not grant oversight")
        fixture.host.candidates = [fixture.observer]
        await refreshSessionIDEditorForReadiness(fixture, editor: editor, raw: raw, previewBox: previewBox)
        let previewAfterLoss = await MainActor.run { editor.preview }
        XCTAssertNil(previewAfterLoss, "Readiness loss must invalidate a stale successful preview")
    }

    // MARK: - Fake host

    @AgentSessionActor
    final class FakeEndpointHost: AgentSessionLinkEndpointHost {
        weak var promptViewModel: AgentModeViewModel?
        var beforeActivation: ((DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        func agentSessionLinkWillActivate(_ endpoint: DomainAgentSessionLinkEndpointIdentity) async {
            await beforeActivation?(endpoint)
        }

        var candidates: [AgentSessionLinkEndpointCandidate] = [] {
            didSet {
                candidatesByEndpoint = Dictionary(candidates.map { ($0.domainEndpoint, $0) }, uniquingKeysWith: { first, _ in first })
                candidatesBySession = Dictionary(grouping: candidates, by: \.sessionID)
            }
        }

        private var candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
        private var candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]] = [:]
        /// Optional live source for existence/eligibility contract witnesses; ordinary fixtures
        /// retain their indexed value lookups and operation-count semantics.
        var resolveCurrentCandidate: ((AgentSessionLinkEndpointCandidate) -> AgentSessionLinkEndpointCandidate?)?

        private func currentCandidate(_ candidate: AgentSessionLinkEndpointCandidate) -> AgentSessionLinkEndpointCandidate? {
            if let resolveCurrentCandidate { return resolveCurrentCandidate(candidate) }
            return candidate
        }

        var allowCommunicationEligibility = false
        func agentSessionLinkIsExcludedFromOverseerMessages(
            for _: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            !allowCommunicationEligibility
        }

        var boundedCandidateVisits = 0
        var modelAvailabilityByWindow: [Int: AgentModelCatalog.AvailabilityContext] = [:]
        var beforeModelFence: (() async -> Void)?
        var afterModelFence: (() async -> Void)?
        var modelMutationCount = 0

        func agentSessionLinkModelAvailability(windowID: Int) -> AgentModelCatalog.AvailabilityContext {
            modelAvailabilityByWindow[windowID] ?? .current
        }

        func agentSessionLinkModelCandidate(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionLinkEndpointCandidate? {
            candidates.first { $0.domainEndpoint == endpoint }
        }

        func agentSessionLinkPerformSetModel(
            to _: AgentSessionLinkEndpointCandidate, modelID: String,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkModelOutcome {
            await beforeModelFence?()
            let commit = await reauthorize()
            guard commit == .committed else { return .blocked(commit.refusal) }
            await afterModelFence?()
            guard liveness().permitsDelivery else { return .blocked(.endpointInvalidated) }
            modelMutationCount += 1
            return .accepted(.init(modelID: modelID, modelRaw: "test", reasoningEffortRaw: nil, changed: true))
        }

        var laneCandidate: AgentSessionLinkEndpointCandidate?
        var laneCreationOutcome: AgentSessionLaneHostCreationOutcome?
        var laneCreationCount = 0
        var lastLaneSelection: AgentSessionLanePolicy.RoleSelection?
        var beforeLaneCreationReturn: (() async -> Void)?
        var laneCreationHandler: (
            (Int, UUID, UUID, String?, AgentSessionLanePolicy.RoleSelection)
            async throws -> AgentSessionLaneHostCreationOutcome
        )?
        var laneProvenance: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]
        var creatorLabelLookupCount = 0
        var creatorNameConsumers: [AgentModeViewModel] = []
        var creatorNameSnapshot: [UUID: String] = [:]
        /// Fires inside every creator-name publication, while the settle is still on the stack.
        /// Tests emulate the live re-entrant edge: a publish materializing bound sessions whose
        /// readiness signals used to nest another whole candidate settle.
        var onPublishCreatorNames: (() -> Void)?

        func agentSessionLinkPublishCreatorNames(_ names: [UUID: String]) {
            creatorNameSnapshot = names
            let consumers = creatorNameConsumers
            if !consumers.isEmpty {
                Task { @MainActor in
                    for consumer in consumers {
                        consumer.agentSessionLinkPublishCreatorNames(names)
                    }
                }
            }
            onPublishCreatorNames?()
        }

        func agentSessionLinkLaneCreatorLabel(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> String? {
            creatorLabelLookupCount += 1
            return "Fallback creator"
        }

        var hiddenBindingsBySessionID: [UUID: Int] = [:]
        var activeChildSessionIDsByParent: [UUID: Set<UUID>] = [:]
        var persistedActiveChildSessionIDsByParent: [UUID: Set<UUID>] = [:]
        var retirePreflightAllowed = true
        var retireCommitAllowed = true
        var beforeRetireCommit: (() async -> Void)?

        func agentSessionLinkCreateLane(
            destinationWindowID: Int,
            workspaceID: UUID,
            creatorSessionID: UUID,
            sessionName: String?,
            selection: AgentSessionLanePolicy.RoleSelection,
            workflow _: AgentWorkflowDefinition?
        ) async throws -> AgentSessionLaneHostCreationOutcome {
            laneCreationCount += 1
            lastLaneSelection = selection
            await beforeLaneCreationReturn?()
            if let laneCreationHandler {
                return try await laneCreationHandler(
                    destinationWindowID, workspaceID, creatorSessionID, sessionName, selection
                )
            }
            guard let laneCandidate, let laneCreationOutcome else {
                throw AgentSessionLaneHostUnavailable.unavailable
            }
            candidates.append(laneCandidate)
            laneProvenance[laneCandidate.domainEndpoint] = creatorSessionID
            return laneCreationOutcome
        }

        func agentSessionLinkRetireLane(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            commit: Bool,
            isStillRetirable: @escaping @AgentSessionActor () -> Bool
        ) async -> Bool {
            guard isStillRetirable() else { return false }
            if !commit {
                return retirePreflightAllowed
            }
            await beforeRetireCommit?()
            guard retireCommitAllowed, isStillRetirable() else { return false }
            candidates.removeAll { $0.domainEndpoint == endpoint }
            return true
        }

        var retireReadinessAllowed = true

        func agentSessionLinkRetirementReadiness(
            endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            retireReadinessAllowed && candidates.contains { $0.domainEndpoint == endpoint }
        }

        func agentSessionLinkLaneProvenance(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> UUID? {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return nil }
            return laneProvenance[endpoint]
        }

        func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
            laneProvenance.contains { $0.key.sessionID == sessionID && $0.value == creatorSessionID }
        }

        func agentSessionLinkBindingCount(sessionID: UUID) -> Int {
            candidates.count(where: { $0.sessionID == sessionID })
                + hiddenBindingsBySessionID[sessionID, default: 0]
        }

        func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
            UUID()
        }

        func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID) {}

        func agentSessionLinkHasActiveChildSessions(parentSessionID: UUID) -> Bool {
            activeChildSessionIDsByParent[parentSessionID]?.isEmpty == false
        }

        func agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: UUID) async -> Bool {
            persistedActiveChildSessionIDsByParent[parentSessionID]?.isEmpty == false
        }

        var snapshotOverrides: [UUID: DomainAgentSessionObservationSnapshot] = [:]
        var runFacts: [UUID: AgentRunQuietFacts] = [:]
        func agentSessionLinkRunFacts(for candidate: AgentSessionLinkEndpointCandidate, capturedStatus _: DomainAgentSessionLinkStatus) -> AgentRunQuietFacts? {
            runFacts[candidate.sessionID]
        }

        var installCountsBySession: [UUID: Int] = [:]
        var liveObservations: [UUID: () -> Void] = [:]
        var waitingOnByEndpoint: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionWaitingOn] = [:]
        /// Per-observer saved Auto-wake selections, so a test can prove which session's set a write
        /// actually read and replaced.
        var autoWakeTargetsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]
        var publishedProps: [UUID: AgentMonitorPillProps] = [:]
        var publishedPromptInventories: [UUID: AgentSessionLinkPromptInventory] = [:]
        var localInputIndexes: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRetainedLocalInputIndex] = [:]
        var localInputSnapshotReads = 0
        var localInputRecordVisits = 0
        // Real-target transport regressions forward the production view-model lookup rather than
        // constructing an independent index that never encounters transcript retention.
        var localInputSnapshotOverride: ((DomainAgentSessionLinkEndpointIdentity, Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot?)?
        func agentSessionLinkLocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
            localInputSnapshotReads += 1
            if let localInputSnapshotOverride { return localInputSnapshotOverride(endpoint, includeRecords) }
            guard candidatesByEndpoint[endpoint] != nil, let snapshot = localInputIndexes[endpoint]?.snapshot else { return nil }
            if includeRecords { localInputRecordVisits += snapshot.records.count
                return snapshot
            }
            return .init(
                epoch: snapshot.epoch,
                revision: snapshot.revision,
                producedThrough: snapshot.producedThrough,
                droppedThrough: snapshot.droppedThrough,
                records: []
            )
        }

        var transcriptPages: [UUID: AgentSessionLinkTranscriptPage] = [:]
        /// Recorded reader identity for the most recent read, so a test can prove the observer's own
        /// session ID reaches the sanitizer rather than being dropped at the host boundary.
        var lastTranscriptReaderSessionID: UUID?
        var transcriptMaterializations = 0
        /// Runs *inside* the transcript materialization, standing in for the real host's off-actor
        /// canonical projection. It is the suspension point a user's Stop can land in, so a test can
        /// revoke exactly where the read's post-await release gate has to arbitrate.
        var duringTranscriptPage: (() async -> Void)?
        /// Outcome the fake send transaction returns, plus the requests it observed.
        var sendOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.targetNotIdle)
        var sendRequests: [(candidate: AgentSessionLinkEndpointCandidate, request: AgentSessionLinkSendRequest)] = []
        var sendCommitOutcomes: [AgentSessionLinkSendCommitOutcome] = []
        /// Every liveness answer the transaction was handed, in order.
        var sendLivenessReadings: [AgentSessionLinkSendLiveness] = []
        /// Overrides the target window's teardown state without removing its candidate.
        var targetWindowIsClosing = false
        var providesStartStopFence = true
        private let fenceSession = AgentTabSession(tabID: UUID())
        var routeToolSupport: MCPRouteToolSupport = .unrestricted
        var workflowSessionPolicy = AgentWorkflowAvailability.SessionPolicy()

        func agentSessionLinkAdmitsWorkflow(_ workflow: AgentWorkflowDefinition, for _: AgentSessionLinkEndpointCandidate) -> Bool {
            AgentWorkflowAvailability.current(workflow, routeToolSupport: routeToolSupport, sessionPolicy: workflowSessionPolicy) == .available
        }

        func agentSessionLinkStartStopFence(for _: AgentSessionLinkEndpointCandidate) -> AgentRunStartStopFence? {
            providesStartStopFence ? AgentRunStartStopFence(session: fenceSession) : nil
        }

        /// When true the fake invokes the commit fence exactly as the real host does.
        var invokesSendCommit = true
        var readsLivenessAfterCommit = false
        /// Runs after the reservation exists but before the commit fence, so a test can land a
        /// revocation exactly in the window the fence is designed to arbitrate.
        var beforeSendCommit: (() async -> Void)?
        /// Runs immediately after the commit fence returned, which is the only window in which a
        /// queued entry is past its cancellation cutoff but has not settled yet.
        var afterSendCommit: (() async -> Void)?
        /// Per-session call counts, so a test can prove which projection path the UI actually uses.
        var observationSnapshotCalls: [UUID: Int] = [:]
        var statusProjectionCalls: [UUID: Int] = [:]
        var failObservationInstall = false
        /// Invoked on every candidate read so a test can simulate drift between reads.
        var onCandidatesRead: ((Int) -> Void)?
        private(set) var candidateReadCount = 0
        var exactCandidateReadCount = 0
        var uuidCandidateReadCount = 0
        var onUUIDCandidatesRead: ((Set<UUID>) -> Void)?

        func agentSessionLinkCandidate(
            for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation _: Bool
        ) -> AgentSessionLinkEndpointCandidate? {
            exactCandidateReadCount += 1
            let candidate = candidatesByEndpoint[endpoint].flatMap(currentCandidate)
            boundedCandidateVisits += candidate == nil ? 0 : 1
            return candidate?.domainEndpoint == endpoint ? candidate : nil
        }

        func agentSessionLinkCandidates(
            forSessionIDs sessionIDs: Set<UUID>, includeLocation _: Bool
        ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
            uuidCandidateReadCount += 1
            onUUIDCandidatesRead?(sessionIDs)
            return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
                let matches = (candidatesBySession[id] ?? []).compactMap(currentCandidate).filter { $0.sessionID == id }
                boundedCandidateVisits += matches.count
                return (id, matches)
            })
        }

        func agentSessionLinkCandidates(includeLocation _: Bool) -> [AgentSessionLinkEndpointCandidate] {
            candidateReadCount += 1
            onCandidatesRead?(candidateReadCount)
            return candidates.compactMap(currentCandidate)
        }

        func agentSessionLinkObservationSnapshot(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> DomainAgentSessionObservationSnapshot {
            observationSnapshotCalls[candidate.sessionID, default: 0] += 1
            return snapshotOverrides[candidate.sessionID] ?? DomainAgentSessionObservationSnapshot(
                sessionID: candidate.sessionID,
                displayName: candidate.displayName,
                providerDisplayName: candidate.providerDisplayName,
                status: .idle,
                board: .empty,
                idleForSend: true,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: "seeded",
                visibleRowCount: 2,
                lastActivityAt: Date(timeIntervalSince1970: 100)
            )
        }

        func agentSessionLinkSetWaitingOn(
            _ waitingOn: DomainAgentSessionWaitingOn?,
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return false }
            waitingOnByEndpoint[endpoint] = waitingOn
            return true
        }

        func agentSessionLinkAutoWakeTargetSessionIDs(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> Set<UUID> {
            autoWakeTargetsByEndpoint[candidate.domainEndpoint] ?? []
        }

        func agentSessionLinkSetAutoWakeTargetSessionIDs(
            _ targetSessionIDs: Set<UUID>,
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return false }
            autoWakeTargetsByEndpoint[endpoint] = targetSessionIDs
            return true
        }

        func agentSessionLinkStatusProjection(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkStatusProjection? {
            statusProjectionCalls[candidate.sessionID, default: 0] += 1
            let snapshot = snapshotOverrides[candidate.sessionID]
            return AgentSessionLinkStatusProjection(
                status: snapshot?.status ?? .idle,
                pendingInteractionKind: snapshot?.pendingInteractionKind,
                lastActivityAt: snapshot?.lastActivityAt ?? Date(timeIntervalSince1970: 100)
            )
        }

        /// Runs inside the observation install, which `addMonitorLink` performs after `activateLink`
        /// has made the grant live and before the projection refresh republishes — a point strictly
        /// inside the window a concurrently dispatching provider turn composes its supplement in.
        var duringObservationInstall: ((FakeEndpointHost) -> Void)?

        var duringSubagentCensus: (() async -> Void)?

        func agentSessionLinkRefreshSubagentCensus(for _: [AgentSessionLinkEndpointCandidate]) async {
            await duringSubagentCensus?()
        }

        func agentSessionLinkInstallObservation(
            for candidate: AgentSessionLinkEndpointCandidate,
            onChange: @escaping @AgentSessionActor () -> Void
        ) -> AgentSessionLinkObservationToken? {
            duringObservationInstall?(self)
            guard !failObservationInstall else { return nil }
            let sessionID = candidate.sessionID
            installCountsBySession[sessionID, default: 0] += 1
            liveObservations[sessionID] = onChange
            return AgentSessionLinkObservationToken { [weak self] in
                self?.liveObservations.removeValue(forKey: sessionID)
            }
        }

        /// Keyed by exact endpoint, so a test can prove a publication reached the granted
        /// incarnation rather than merely some session carrying the same UUID.
        var publishedPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] = [:]
        var publishedPropsHistoryByEndpoint: [DomainAgentSessionLinkEndpointIdentity: [AgentMonitorPillProps]] = [:]
        var publishedInventoriesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]

        func agentSessionLinkPublishProjection(
            _ props: AgentMonitorPillProps,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            publishedPropsByEndpoint[endpoint] = props
            publishedPropsHistoryByEndpoint[endpoint, default: []].append(props)
            publishedProps[endpoint.sessionID] = props
        }

        func agentSessionLinkPublishPromptInventory(
            _ inventory: AgentSessionLinkPromptInventory,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            guard promptInventoryHoldsByEndpoint[endpoint] == nil else { return }
            publishedInventoriesByEndpoint[endpoint] = inventory
            publishedPromptInventories[endpoint.sessionID] = inventory
            promptViewModel?.w25_currentRuntimeScope.linkExecution?.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        }

        /// Passive queues recorded per exact endpoint, with a publication counter: a test has to be
        /// able to prove not only *what* was published but that a presentation-only repaint published
        /// nothing at all.
        var publishedPassiveNoticesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:]
        private(set) var passiveNoticePublicationCount = 0

        func agentSessionLinkPublishPassiveStatusNotices(
            _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            passiveNoticePublicationCount += 1
            publishedPassiveNoticesByEndpoint[endpoint] = snapshot
            promptViewModel?.w25_currentRuntimeScope.linkExecution?.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        }

        /// Mirrors the real store's fence, because the bridge's contract is that a publication
        /// landing inside a withheld window is refused rather than merely overwritten later.
        var promptInventoryHoldsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
        var retractedInventoriesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]
        private var nextPromptInventoryHoldToken: UInt64 = 0

        func agentSessionLinkWithholdPromptInventory(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> UInt64? {
            nextPromptInventoryHoldToken += 1
            promptInventoryHoldsByEndpoint[endpoint] = nextPromptInventoryHoldToken
            if let inventory = publishedInventoriesByEndpoint[endpoint] {
                retractedInventoriesByEndpoint[endpoint] = inventory
                publishedInventoriesByEndpoint.removeValue(forKey: endpoint)
                publishedPromptInventories.removeValue(forKey: endpoint.sessionID)
            }
            return nextPromptInventoryHoldToken
        }

        func agentSessionLinkReleasePromptInventoryHold(
            _ token: UInt64?,
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            publishing inventory: AgentSessionLinkPromptInventory?
        ) {
            guard let token else { return }
            let ownsFence = promptInventoryHoldsByEndpoint[endpoint] == token
            if ownsFence {
                promptInventoryHoldsByEndpoint.removeValue(forKey: endpoint)
            }
            guard let value = inventory
                ?? (ownsFence ? retractedInventoriesByEndpoint[endpoint] : nil)
            else {
                return
            }
            publishedInventoriesByEndpoint[endpoint] = value
            publishedPromptInventories[endpoint.sessionID] = value
        }

        func agentSessionLinkTranscriptPage(
            for candidate: AgentSessionLinkEndpointCandidate,
            anchor: AgentSessionLinkTranscriptAnchor?,
            direction: AgentSessionLinkReadDirectionInput,
            maxItems: Int,
            maxOutputBytes: Int,
            readerSessionID: UUID?
        ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
            transcriptMaterializations += 1
            lastTranscriptReaderSessionID = readerSessionID
            await duringTranscriptPage?()
            return transcriptPages[candidate.sessionID].map { .success($0) } ?? .failure(.targetLoading)
        }

        func agentSessionLinkSendLiveness(
            observer: DomainAgentSessionLinkEndpointIdentity,
            target: DomainAgentSessionLinkEndpointIdentity
        ) -> AgentSessionLinkSendLiveness {
            let live = candidates.map(\.domainEndpoint)
            return AgentSessionLinkSendLiveness(
                observerEndpointIsLive: live.contains(observer),
                targetEndpointIsLive: live.contains(target),
                targetWindowIsClosing: targetWindowIsClosing
            )
        }

        func agentSessionLinkPerformSend(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkSendRequest,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkSendTransactionOutcome {
            sendRequests.append((candidate, request))
            sendLivenessReadings.append(liveness())
            await beforeSendCommit?()
            if invokesSendCommit {
                let commit = await commitAuthorization()
                sendCommitOutcomes.append(commit)
                await afterSendCommit?()
                guard commit == .committed else { return .blocked(commit.refusal) }
                if readsLivenessAfterCommit {
                    let postCommitLiveness = liveness()
                    sendLivenessReadings.append(postCommitLiveness)
                    if !postCommitLiveness.permitsDelivery {
                        return .blocked(.invalidated(postCommitLiveness, postCommit: true))
                    }
                }
            }
            return sendOutcome
        }

        var compactRequests: [(AgentSessionLinkEndpointCandidate, AgentSessionLinkCompactRequest)] = []
        var compactOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.targetNotIdle)

        func agentSessionLinkPerformCompact(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkCompactRequest,
            liveness _: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkSendTransactionOutcome {
            compactRequests.append((candidate, request))
            if invokesSendCommit {
                let commit = await commitAuthorization()
                sendCommitOutcomes.append(commit)
                guard commit == .committed else {
                    return .blocked(commit.refusal)
                }
            }
            return compactOutcome
        }

        var stopRequests: [(AgentSessionLinkEndpointCandidate, AgentSessionLinkStopRequest)] = []
        var routeStopToInteractionRuntime = false
        var stopResult: DomainAgentSessionLinkStopReceipt.Result = .notRunning
        var stopTeardownCompleted: Bool?
        var currentStopRunID: UUID?
        var stoppedRunIDs: [UUID] = []
        var stopLivenessReadings: [AgentSessionLinkSendLiveness] = []

        func agentSessionLinkPerformStop(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkStopRequest,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            queueHasCommittedDrain: @escaping @AgentSessionActor () -> Bool,
            withdrawInbound: @escaping @AgentSessionActor () -> Bool,
            commitAuthorization: @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkStopTransactionOutcome {
            stopRequests.append((candidate, request))
            let admissionLiveness = liveness()
            stopLivenessReadings.append(admissionLiveness)
            guard admissionLiveness.permitsDelivery else { return .blocked(.endpointInvalidated) }
            if routeStopToInteractionRuntime, let interactionRuntime {
                return await interactionRuntime.agentSessionLinkPerformStop(
                    to: candidate, request: request, liveness: liveness,
                    queueHasCommittedDrain: queueHasCommittedDrain,
                    withdrawInbound: withdrawInbound, commitAuthorization: commitAuthorization
                )
            }
            await beforeSendCommit?()
            let commit = await commitAuthorization()
            sendCommitOutcomes.append(commit)
            await afterSendCommit?()
            guard commit == .committed else { return .blocked(commit.refusal) }
            let postCommitLiveness = liveness()
            stopLivenessReadings.append(postCommitLiveness)
            guard postCommitLiveness.permitsDelivery else { return .blocked(.endpointInvalidated) }
            guard !queueHasCommittedDrain(), withdrawInbound() else { return .blocked(.targetBusy) }
            if let currentStopRunID {
                stoppedRunIDs.append(currentStopRunID)
            }
            return .settled(DomainAgentSessionLinkStopReceipt(
                requestID: request.requestID,
                targetSessionID: candidate.sessionID,
                result: stopResult,
                stopRequested: stopResult == .stopped,
                teardownCompleted: stopTeardownCompleted,
                auditStatus: .notRequired,
                settledAt: Date(timeIntervalSince1970: 2000)
            ))
        }

        /// Every snooze call the bridge actually admitted, so a test can prove a denial never reached
        /// the owning session at all rather than being refused once it got there.
        var snoozeProjectionCalls: [(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            reference: DomainAgentSessionLinkReference
        )] = []
        var snoozeMutationCalls: [(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            reference: DomainAgentSessionLinkReference,
            command: AgentSessionLinkAutoWakeSnoozeCommand,
            origin: AgentSessionLinkAutoWakeSnoozeOrigin
        )] = []
        var snoozeProjectionResult:
            Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> =
            .success(nil)
        var snoozeMutationResult:
            Result<
                AgentSessionLinkAutoWakeSnoozeMutationOutcome,
                AgentSessionLinkAutoWakeSnoozeFailure
            > = .success(AgentSessionLinkAutoWakeSnoozeMutationOutcome(
                change: .snoozed,
                projection: nil,
                currentDispatchAlreadyStarted: false
            ))

        func agentSessionLinkAutoWakeSnoozeProjection(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            expectedReference: DomainAgentSessionLinkReference
        ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
            snoozeProjectionCalls.append((endpoint, targetSessionID, expectedReference))
            return snoozeProjectionResult
        }

        func agentSessionLinkMutateAutoWakeSnooze(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            expectedReference: DomainAgentSessionLinkReference,
            command: AgentSessionLinkAutoWakeSnoozeCommand,
            origin: AgentSessionLinkAutoWakeSnoozeOrigin
        ) -> Result<
            AgentSessionLinkAutoWakeSnoozeMutationOutcome,
            AgentSessionLinkAutoWakeSnoozeFailure
        > {
            snoozeMutationCalls.append((endpoint, targetSessionID, expectedReference, command, origin))
            return snoozeMutationResult
        }

        func fireObservation(for sessionID: UUID) {
            liveObservations[sessionID]?()
        }

        // MARK: Management

        /// Real target view model the interaction calls route to, standing in for the window host.
        var interactionRuntime: AgentSessionLinkExecutionRuntime?
        var pendingInteractionOverrides: [UUID: AgentSessionLinkPendingInteractionInspection] = [:]
        var respondOutcomeOverride: ((AgentSessionLinkInteractionResponseRequest) -> AgentSessionLinkInteractionResponseOutcome)?
        /// Runs just before the bridge's final authority fence, so a test can revoke exactly there.
        var beforeInteractionAuthorize: (@AgentSessionActor @Sendable () async -> Void)?

        func agentSessionLinkPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkPendingInteractionInspection {
            if let override = pendingInteractionOverrides[candidate.sessionID] {
                return override
            }
            return interactionRuntime?.agentSessionLinkPendingInteraction(for: candidate) ?? .none
        }

        func agentSessionLinkPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate,
            matching interactionID: UUID
        ) -> AgentRunMCPSnapshot.Interaction? {
            if let override = pendingInteractionOverrides[candidate.sessionID] {
                return override.interaction?.id == interactionID ? override.interaction : nil
            }
            guard let runtime = interactionRuntime,
                  let session = runtime.agentSessionLinkLiveSession(matching: candidate),
                  let interactions = runtime.scope?.installedInteractions
            else { return nil }
            return interactions.pendingInteraction(for: session, matching: interactionID)
        }

        func agentSessionLinkRespondToPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkInteractionResponseRequest,
            authorize: @escaping @AgentSessionActor @Sendable () async -> Bool
        ) async -> AgentSessionLinkInteractionResponseOutcome {
            if let respondOutcomeOverride {
                await beforeInteractionAuthorize?()
                guard await authorize() else { return .unavailable }
                return respondOutcomeOverride(request)
            }
            guard let interactionRuntime else { return .unavailable }
            let beforeAuthorize = beforeInteractionAuthorize
            return await interactionRuntime.agentSessionLinkRespondToPendingInteraction(
                for: candidate,
                request: request,
                authorize: {
                    await beforeAuthorize?()
                    return await authorize()
                }
            )
        }
    }

    // MARK: - Tool advertisement recorder

    private final class ApprovalRecordingCodexController: CodexSessionControllerPassiveStubDefaults {
        let recorder = LifecycleRecorder()

        var events: AsyncStream<CodexNativeSessionController.Event> {
            AsyncStream { $0.finish() }
        }

        func shutdown() async {}

        func respondToServerRequest(receipt: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery {
            recorder.record("\(receipt.requestID.displayValue):\(result["decision"] as? String ?? "unknown")")
            return .written
        }
    }

    /// Records every session the bridge asks to re-advertise `agent_session_link` for.
    ///
    /// An actor because the bridge's invalidator is `@Sendable` and is awaited off the test's
    /// MainActor context. Order is preserved so a test can assert *which* endpoint was invalidated
    /// and in what sequence, not merely how many invalidations happened.
    private actor ToolAdvertisementRecorder {
        private(set) var invalidatedSessionIDs: [UUID] = []

        func record(_ sessionID: UUID) {
            invalidatedSessionIDs.append(sessionID)
        }

        func count() -> Int {
            invalidatedSessionIDs.count
        }

        func count(of sessionID: UUID) -> Int {
            invalidatedSessionIDs.count(where: { $0 == sessionID })
        }

        func drain() -> [UUID] {
            defer { invalidatedSessionIDs = [] }
            return invalidatedSessionIDs
        }
    }

    // MARK: - Fixtures

    private func makeAuthority() -> DomainAgentSessionLinkAuthority {
        DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: 1,
                processID: 1,
                mode: .app,
                createdAt: Date(timeIntervalSince1970: 0)
            ),
            now: { Date(timeIntervalSince1970: 1000) }
        )
    }

    private func makeCandidate(
        windowID: Int,
        sessionID: UUID = UUID(),
        workspaceID: UUID = UUID(),
        tabID: UUID = UUID(),
        persistentBindingGeneration: UUID? = UUID(),
        bindingTransitionGeneration: UInt64 = 1,
        hasLoadedPersistedState: Bool = true,
        bindingTransitionInProgress: Bool = false,
        isTopLevel: Bool = true,
        isClosing: Bool = false,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        roleAllowsOutboundMonitoring: Bool = true,
        displayName: String = "Session",
        providerDisplayName: String? = "Codex CLI",
        locationLabel: String? = "worktree/main",
        isDeletionInProgress: Bool = false
    ) -> AgentSessionLinkEndpointCandidate {
        // This fake models an already restored endpoint unless the caller asks for loading or
        // unbound state. The proof must identify the same incarnation as the candidate.
        let readiness: AgentSessionRestorationReadiness
        if let persistentBindingGeneration {
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: AgentPersistentSessionBindingIdentity(
                    tabID: tabID, sessionID: sessionID, generation: persistentBindingGeneration
                ),
                bindingTransitionGeneration: bindingTransitionGeneration
            )
            readiness = hasLoadedPersistedState
                ? .authoritative(token, .persistedPayloadApplied)
                : .pending(token)
        } else {
            readiness = .unbound
        }
        return AgentSessionLinkEndpointCandidate(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: sessionID,
            persistentBindingGeneration: persistentBindingGeneration,
            bindingTransitionGeneration: bindingTransitionGeneration,
            isTopLevel: isTopLevel,
            hasLoadedPersistedState: hasLoadedPersistedState,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isClosing: isClosing,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring,
            displayName: displayName,
            providerDisplayName: providerDisplayName,
            locationLabel: locationLabel,
            restorationReadiness: readiness,
            isDeletionInProgress: isDeletionInProgress
        )
    }

    /// These interaction fixtures supply the restored in-memory payload themselves. Install that
    /// payload's durable identity and current-generation proof before exercising link authority;
    /// allocating a fresh creation alone deliberately leaves ordinary operations unavailable.
    private func installRestoredFixtureBinding(
        _ session: AgentModeViewModel.TabSession,
        in viewModel: AgentModeViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> UUID {
        let sessionID = UUID()
        let installed = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installed, file: file, line: line)
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative, file: file, line: line)
        return sessionID
    }

    private struct Fixture {
        let authority: DomainAgentSessionLinkAuthority
        let host: FakeEndpointHost
        let bridge: AgentSessionLinkRuntimeBridge
        let observer: AgentSessionLinkEndpointCandidate
        let target: AgentSessionLinkEndpointCandidate
        let advertisement: ToolAdvertisementRecorder
    }

    /// LOCAL DIAGNOSTIC ONLY: warm Step2 bridge-with-indexed-fake-host refreshes.
    private func makeFixture(observerWindowID: Int = 1, targetWindowID: Int = 2) -> Fixture {
        let authority = makeAuthority()
        let host = FakeEndpointHost()
        // Re-entrancy probes install closures that capture the fixture back through its host.
        // Clearing them at teardown breaks the host → hook → fixture retain cycle for every test,
        // including ones that leave the hooks installed on a failure or early return path.
        addTeardownBlock { [host] in
            await AgentSessionActor.run {
                host.onPublishCreatorNames = nil
                host.onCandidatesRead = nil
            }
        }
        let observer = makeCandidate(windowID: observerWindowID, displayName: "Planning")
        let target = makeCandidate(windowID: targetWindowID, displayName: "Build API")
        host.candidates = [observer, target]
        let advertisement = ToolAdvertisementRecorder()
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            toolAdvertisementInvalidator: { sessionID in
                await advertisement.record(sessionID)
            },
            now: { Date(timeIntervalSince1970: 1000) }
        )
        return Fixture(
            authority: authority,
            host: host,
            bridge: bridge,
            observer: observer,
            target: target,
            advertisement: advertisement
        )
    }

    private func oversightRoute(model: AppOversightConfirmation) async -> AppDeepLinkRouter {
        await MainActor.run {
            AppDeepLinkRouter(windowStatesManager: .shared) { operations in
                await model.present(operations, showPanel: false)
            }
        }
    }

    private func oversightModel(_ fixture: Fixture) async -> AppOversightConfirmation {
        await MainActor.run {
            AppOversightConfirmation(resolve: { ids, _ in
                await AgentSessionActor.run {
                    Dictionary(grouping: fixture.host.candidates.filter { ids.contains($0.sessionID) }, by: \.sessionID)
                }
            }, authority: fixture.authority, bridge: fixture.bridge)
        }
    }

    private func oversightURL(_ fixture: Fixture, action: String, append: String = "") throws -> URL {
        try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=\(action):\(fixture.observer.sessionID):\(fixture.target.sessionID)\(append)"))
    }

    func testOversightDeepLinkRoutingDoesNotChangeAuthorityUntilConfirm() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        let reviewID = await MainActor.run {
            XCTAssertEqual(model.rows.map(\.operation.action), [.link])
            XCTAssertNil(model.rows.first?.status)
            return model.requestID
        }
        try await router.route(url: oversightURL(fixture, action: "link", append: "&unknown=1"))
        await MainActor.run {
            XCTAssertEqual(model.requestID, reviewID)
            XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        }
        let beforeAdd = await linkReference(fixture)
        XCTAssertNil(beforeAdd)
        await model.confirm(reviewID)
        let added = await linkReference(fixture)
        XCTAssertNotNil(added)
        let linkedStatus = await MainActor.run { model.rows.first?.status }
        XCTAssertEqual(linkedStatus, "Linked.")

        try await router.route(url: oversightURL(fixture, action: "unlink"))
        let (unlinkRef, unlinkReqID) = await MainActor.run { (model.rows.first?.reference, model.requestID) }
        XCTAssertEqual(unlinkRef, added)
        let beforeStop = await linkReference(fixture)
        XCTAssertEqual(beforeStop, added)
        await model.confirm(unlinkReqID)
        let stopped = await linkReference(fixture)
        XCTAssertNil(stopped)
        let unlinkedStatus = await MainActor.run { model.rows.first?.status }
        XCTAssertEqual(unlinkedStatus, "Unlinked.")
    }

    func testOversightDeepLinkConfirmRefusesReboundOrClosedEndpoints() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        for replacement in [[fixture.observer], [fixture.observer, makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID
        )]] {
            fixture.host.candidates = [fixture.observer, fixture.target]
            try await router.route(url: oversightURL(fixture, action: "link"))
            fixture.host.candidates = replacement
            let reqID = await MainActor.run { model.requestID }
            await model.confirm(reqID)
            let current = await linkReference(fixture)
            XCTAssertNil(current)
            let status = await MainActor.run { model.rows.first?.status }
            XCTAssertEqual(status, "A session changed or closed. Open the request again.")
        }
    }

    func testOversightDeepLinkWarnsOfExistingAndProposedReverseLinks() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        let reverse = "&op=link:\(fixture.target.sessionID):\(fixture.observer.sessionID)"
        try await router.route(url: oversightURL(fixture, action: "link", append: reverse))
        let (initialWarnings, replacedRequest) = await MainActor.run { (model.rows.map(\.warnsOfMutualLink), model.requestID) }
        XCTAssertEqual(initialWarnings, [true, true])
        let result = await fixture.bridge.addMonitorLink(observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint)
        XCTAssertNil(result.failureMessage)
        try await router.route(url: oversightURL(fixture, action: "link"))
        let singleWarnings = await MainActor.run { model.rows.map(\.warnsOfMutualLink) }
        XCTAssertEqual(singleWarnings, [true])
        await model.confirm(replacedRequest)
        let forward = await linkReference(fixture)
        XCTAssertNil(forward)
    }

    func testOversightDeepLinkMutualBatchUsesAdvisoryWarnings() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        let reverse = "&op=link:\(fixture.target.sessionID):\(fixture.observer.sessionID)"
        try await router.route(url: oversightURL(fixture, action: "unlink", append: reverse))
        let unlinkWarnings = await MainActor.run { model.rows.map(\.warnsOfMutualLink) }
        XCTAssertEqual(unlinkWarnings, [false, false])
        try await router.route(url: oversightURL(fixture, action: "link", append: reverse))
        let (linkWarnings, reqID) = await MainActor.run { (model.rows.map(\.warnsOfMutualLink), model.requestID) }
        XCTAssertEqual(linkWarnings, [true, true])
        await model.confirm(reqID)
        let statuses = await MainActor.run { model.rows.map(\.status) }
        XCTAssertEqual(statuses, ["Linked.", "Linked."])
    }

    func testOversightDeepLinkRequiresFreshReviewWhenReverseLinkAppears() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        let (initialWarnings, reqID1) = await MainActor.run { (model.rows.map(\.warnsOfMutualLink), model.requestID) }
        XCTAssertEqual(initialWarnings, [false])
        let reverse = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertNil(reverse.failureMessage)
        await model.confirm(reqID1)
        let before = await linkReference(fixture)
        XCTAssertNil(before)
        let reverseStatus = await MainActor.run { model.rows.first?.status }
        XCTAssertEqual(reverseStatus, "A reverse link appeared. Open the request again to review it.")
        try await router.route(url: oversightURL(fixture, action: "unlink"))
        await MainActor.run {
            XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true])
            XCTAssertEqual(model.rows.first?.status, "Not linked.")
        }
        try await router.route(url: oversightURL(fixture, action: "link"))
        let reqID2 = await MainActor.run { model.requestID }
        await model.confirm(reqID2)
        let after = await linkReference(fixture)
        XCTAssertNotNil(after)
    }

    func testOversightDeepLinkDefersLatestPreviewUntilConfirmedBatchSettles() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        let link = try oversightURL(fixture, action: "link")
        let unlink = try oversightURL(fixture, action: "unlink")
        _ = await addLink(fixture)
        await router.route(url: unlink)
        let approved = await MainActor.run { model.requestID }
        fixture.bridge.test_afterStopAdmission = {
            await router.route(url: unlink)
            await router.route(url: link)
            await MainActor.run {
                XCTAssertEqual(model.requestID, approved)
                XCTAssertTrue(model.applying)
            }
        }
        await model.confirm(approved)
        fixture.bridge.test_afterStopAdmission = nil
        await MainActor.run {
            XCTAssertNotEqual(model.requestID, approved)
            XCTAssertFalse(model.applying)
            XCTAssertEqual(model.rows.map(\.operation.action), [.link])
            XCTAssertNil(model.rows.first?.status)
        }
        let current = await linkReference(fixture)
        XCTAssertNil(current)
    }

    func testOversightDeepLinkUnloadedRowsStayDisabledAfterRestoration() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        fixture.host.candidates = []
        try await router.route(url: oversightURL(fixture, action: "link"))
        let (unloadedStatus, reqID) = await MainActor.run { (model.rows.first?.status, model.requestID) }
        XCTAssertNotNil(unloadedStatus)
        fixture.host.candidates = [fixture.observer, fixture.target]
        await model.confirm(reqID)
        let current = await linkReference(fixture)
        XCTAssertNil(current)
    }

    func testOversightDeepLinkUnlinkRefusesSuccessorGrant() async throws {
        let fixture = makeFixture()
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        _ = await addLink(fixture)
        try await router.route(url: oversightURL(fixture, action: "unlink"))
        let (rawBefore, reqID) = await MainActor.run { (model.rows.first?.reference, model.requestID) }
        let before = try XCTUnwrap(rawBefore)
        let retired = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: before
        )
        XCTAssertEqual(retired, .stopped)
        _ = await addLink(fixture)
        let successor = await linkReference(fixture)
        XCTAssertNotNil(successor)
        XCTAssertNotEqual(successor, before)
        await model.confirm(reqID)
        let current = await linkReference(fixture)
        XCTAssertEqual(current, successor)
        let status = await MainActor.run { model.rows.first?.status }
        XCTAssertEqual(status, "The link changed. Open the request again.")
    }

    private func addLink(_ fixture: Fixture) async -> AgentMonitorAddOutcome {
        await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
    }

    private struct PresentationDrainBudgetExceeded: Error {}

    /// Drains the presentation pipelines with a polling-iteration budget: a non-converging
    /// producer fails the test and stops further settled-state assertions instead of hanging.
    private func settleMonitorRefreshWithinBudget(
        _ bridge: AgentSessionLinkRuntimeBridge,
        maxYields: Int = 200_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        guard await bridge.test_settleMonitorProjectionRefresh(maxYields: maxYields) else {
            XCTFail(
                "Candidate presentation pipelines did not settle within \(maxYields) polling iterations",
                file: file,
                line: line
            )
            throw PresentationDrainBudgetExceeded()
        }
    }

    /// Reads the live link reference from the authority rather than assuming generation numbering.
    private func linkReference(
        _ fixture: Fixture,
        observer: UUID? = nil,
        target: UUID? = nil
    ) async -> DomainAgentSessionLinkReference? {
        let inventory = await fixture.authority.links(forObserver: observer ?? fixture.observer.sessionID)
        guard let item = inventory.items.first(where: {
            $0.targetSessionID == (target ?? fixture.target.sessionID)
        }) else { return nil }
        return DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
    }

    func testOverseenProviderPermissionRemainsManualUntilExplicitResponse() async throws {
        let tabID = UUID()
        let controller = ApprovalRecordingCodexController()
        let (viewModel, workspaceManager, session) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 92,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let workspaceManager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel,
                tabID: tabID,
                name: "Overseer response target"
            )
            let session = await viewModel.session(for: tabID)
            return (viewModel, workspaceManager, session)
        }.value
        defer { withExtendedLifetime(workspaceManager) {} }
        session.selectedAgent = .codexExec
        session.codexController = controller
        let sessionID = try await installRestoredFixtureBinding(session, in: viewModel)
        let target = try await MainActor.run {
            try XCTUnwrap(viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Target",
                isWindowClosing: false
            ))
        }
        let observer = makeCandidate(windowID: 91, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.test_linkExecution
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock {
            await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let inventory = await authority.links(forObserver: observer.sessionID)
        guard let item = inventory.items.first(where: { $0.targetSessionID == target.sessionID }) else {
            return XCTFail("Expected the active link reference")
        }
        let reference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
        let targetEndpoint = target.domainEndpoint
        let permission = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(102))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "fresh"
        )
        session.enqueuePendingApproval(permission)
        // Let queued main-thread observation work settle. A linked session must leave a new
        // provider permission pending until an explicit one-time response.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(session.pendingApproval, permission)
        XCTAssertTrue(controller.recorder.events.isEmpty)

        let authorized = try await authorizedTarget(
            bridge,
            operation: .monitorRespond,
            observer: observer,
            target: target
        )
        let response = try await bridge.respondToInteraction(
            target: authorized,
            request: interactionRequest(permission.id, ["response": .string("accept")])
        )
        XCTAssertEqual(response, .responded(.submitted(kind: .approval, decision: "accept")))
        try await AsyncTestWait.waitUntil("explicit one-time provider response") {
            await MainActor.run { controller.recorder.events.count == 1 }
        }
        XCTAssertEqual(controller.recorder.events, ["102:accept"])
        XCTAssertNil(session.pendingApproval)

        let stopped = await bridge.stopMonitorLink(
            observerEndpoint: observer.domainEndpoint,
            targetEndpoint: targetEndpoint,
            expectedReference: reference
        )
        XCTAssertEqual(stopped, .stopped)
    }

    // MARK: - Management delegation

    private func authorizedTarget(
        _ bridge: AgentSessionLinkRuntimeBridge,
        operation: DomainAgentSessionTargetOperation,
        observer: AgentSessionLinkEndpointCandidate,
        target: AgentSessionLinkEndpointCandidate
    ) async throws -> AgentSessionLinkRuntimeBridge.AuthorizedTarget {
        switch await bridge.authorizeTarget(
            operation: operation,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        ) {
        case let .success(authorized):
            return authorized
        case let .failure(failure):
            throw MCPError.internalError("expected an authorized target, got \(failure)")
        }
    }

    private func interactionRequest(
        _ interactionID: UUID,
        _ args: [String: Value]
    ) throws -> AgentSessionLinkInteractionResponseRequest {
        try AgentSessionLinkInteractionResponseRequest(
            interactionID: interactionID,
            payload: AgentRunMCPToolService.parseResponsePayload(args: args)
        )
    }

    private func authorizationFailure(
        _ result: Result<AgentSessionLinkRuntimeBridge.AuthorizedTarget, AgentSessionLinkRuntimeBridge.AuthorizationFailure>
    ) -> AgentSessionLinkRuntimeBridge.AuthorizationFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    func testManagedPromptProjectionRedactsDetailLabelsButPreservesChoiceLabels() async {
        let interaction = AgentRunMCPSnapshot.Interaction(
            id: UUID(), kind: .question, responseType: .decision,
            title: "api_key=private-title", prompt: "Choose", context: nil,
            allowsMultiple: nil,
            options: [.init(label: "continue", description: "token=private-description")],
            fields: [],
            details: [.init(label: "api_key=private-label", value: "secret=private-value", isCode: false)]
        )
        let projected = AgentSessionInteractionRuntime.overseerProjection(of: interaction)
        XCTAssertEqual(projected.options.map(\.label), ["continue"])
        XCTAssertFalse(projected.title?.contains("private-title") ?? false)
        XCTAssertFalse(projected.options.first?.description?.contains("private-description") ?? false)
        XCTAssertFalse(projected.details.first?.label.contains("private-label") ?? false)
        XCTAssertFalse(projected.details.first?.value.contains("private-value") ?? false)
    }

    func testTerminalWaitSurvivorFreezeAfterAuthorityHopReleasesNoState() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Expected an active link") }
        let target = try await authorizedTarget(
            fixture.bridge,
            operation: .monitorWait,
            observer: fixture.observer,
            target: fixture.target
        )
        let baseline = await fixture.bridge.terminalWaitSurvivingStates(leases: [target.lease])
        XCTAssertEqual(baseline.map(\.sessionID), [fixture.target.sessionID])

        fixture.bridge.test_afterTerminalWaitSurvivorAuthorityValidation = { [weak bridge = fixture.bridge] in
            bridge?.freezeForTermination()
        }
        let afterFreeze = await fixture.bridge.terminalWaitSurvivingStates(leases: [target.lease])
        XCTAssertTrue(fixture.bridge.isFrozenForShutdown)
        XCTAssertTrue(afterFreeze.isEmpty, "Termination after authority validation must fence survivor release")
    }

    func testManagedPromptProjectionBoundsAuthorizationWhitespaceAndRawOversize() async throws {
        let whitespace = "Authorization:" + String(repeating: " ", count: 32 * 1024)
        let interaction = AgentRunMCPSnapshot.Interaction(
            id: UUID(), kind: .question, responseType: .text,
            title: nil, prompt: whitespace, context: nil, allowsMultiple: nil,
            options: [], fields: [], details: []
        )
        let start = ProcessInfo.processInfo.systemUptime
        let projected = AgentSessionInteractionRuntime.overseerProjection(of: interaction)
        XCTAssertEqual(projected.prompt, whitespace)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
        XCTAssertFalse(AgentSessionLinkPendingInteractionInspection.rawPromptExceedsWorkLimit(interaction))

        let oversized = AgentRunMCPSnapshot.Interaction(
            id: interaction.id, kind: interaction.kind, responseType: interaction.responseType,
            title: nil, prompt: String(repeating: "api_key=private-value ", count: 16 * 1024),
            context: nil, allowsMultiple: nil, options: [], fields: [], details: []
        )
        XCTAssertTrue(AgentSessionLinkPendingInteractionInspection.rawPromptExceedsWorkLimit(oversized))
        let stub = try XCTUnwrap(AgentSessionLinkPendingInteractionInspection.tooLarge(oversized).projectedObject())
        XCTAssertEqual(stub["manual_only_reason"], .string("too_large"))
        XCTAssertEqual(stub["interaction_id"], .string(interaction.id.uuidString))
        XCTAssertNil(stub["prompt"])
    }

    @MainActor
    func testBindingTitlePublisherDropsPresenterBeforeSchedulingAndMatchesLatestActiveTab() async {
        // Negative control: the old notification-bearing chain retains the object even
        // when its eventual consumer is an unrelated window and ignores the event.
        let oldCenter = NotificationCenter()
        let oldDelivered = expectation(description: "Old notification chain delivered")
        let oldSubscription = oldCenter.publisher(for: .agentSessionBindingDidChange)
            .receive(on: RunLoop.main)
            .sink { _ in oldDelivered.fulfill() }
        weak var oldPresenter: AgentModeViewModel?
        let oldHost = { () -> AgentSessionRuntimeHost in
            let vm = AgentModeViewModel(
                testWindowID: 94,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            oldPresenter = vm
            oldCenter.post(name: .agentSessionBindingDidChange, object: vm)
            return vm.runtimeHost
        }()
        XCTAssertNotNil(oldPresenter, "The old scheduler queues the presenter-bearing Notification")
        await fulfillment(of: [oldDelivered], timeout: 2)
        oldSubscription.cancel()

        let center = NotificationCenter()
        let staleTabID = UUID()
        let latestTabID = UUID()
        var activeTabID = staleTabID
        var handledTabs: [UUID] = []
        var unrelatedHandled = 0
        var deliveredCount = 0
        let delivered = expectation(description: "Value targets delivered to both windows")
        delivered.expectedFulfillmentCount = 6
        let subscription = WindowState.sessionBindingTitleTargets(center: center).sink { target in
            deliveredCount += 1
            if target.matches(windowID: 94, activeTabID: activeTabID) { handledTabs.append(target.tabID) }
            delivered.fulfill()
        }
        let unrelated = WindowState.sessionBindingTitleTargets(center: center).sink { target in
            if target.matches(windowID: 93, activeTabID: latestTabID) { unrelatedHandled += 1 }
            delivered.fulfill()
        }
        defer { subscription.cancel()
            unrelated.cancel()
        }
        weak var presenter: AgentModeViewModel?
        let host = { () -> AgentSessionRuntimeHost in
            let vm = AgentModeViewModel(
                testWindowID: 94,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            presenter = vm
            for (windowID, tabID) in [(94, staleTabID), (94, latestTabID), (95, latestTabID)] {
                center.post(name: .agentSessionBindingDidChange, object: vm, userInfo: ["windowID": windowID, "tabID": tabID])
            }
            center.post(name: .agentSessionBindingDidChange, object: vm, userInfo: ["windowID": 94])
            return vm.runtimeHost
        }()
        defer { withExtendedLifetime((oldHost, host)) {} }
        XCTAssertEqual(deliveredCount, 0, "No main-runloop delivery occurred before the lifetime assertion")
        XCTAssertNil(presenter, "Even an unrelated window's queued title work must not retain a presenter")
        activeTabID = latestTabID
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(deliveredCount, 3, "Malformed targets are dropped before scheduling")
        XCTAssertEqual(handledTabs, [latestTabID], "Match the latest active tab at delivery, not at publication")
        XCTAssertEqual(unrelatedHandled, 0)
    }

    func testManagedRespondAnswersOnlyTheExactCurrentInteractionWithOneTimeDecisions() async throws {
        let tabID = UUID()
        let controller = ApprovalRecordingCodexController()
        weak var presenter: AgentModeViewModel?
        let (runtimeHost, workspaceManager, session, target) = try await { () async throws -> (AgentSessionRuntimeHost, WorkspaceManagerViewModel, AgentTabSession, AgentSessionLinkEndpointCandidate) in
            let (viewModel, workspaceManager, session, runtimeHost) = await Task { @MainActor in
                let viewModel = AgentModeViewModel(
                    testWindowID: 94,
                    testWorkspacePath: FileManager.default.currentDirectoryPath,
                    codexControllerFactory: { _, _, _, _, _, _ in
                        LifecycleNoopCodexController(recorder: LifecycleRecorder())
                    },
                    connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                    mcpServerEnabler: { true }
                )
                let workspaceManager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                    on: viewModel,
                    tabID: tabID,
                    name: "Managed target"
                )
                let session = await viewModel.session(for: tabID)
                return (viewModel, workspaceManager, session, viewModel.runtimeHost)
            }.value
            session.selectedAgent = .codexExec
            session.codexController = controller
            let sessionID = try await installRestoredFixtureBinding(session, in: viewModel)
            let target = try await MainActor.run {
                try XCTUnwrap(viewModel.agentSessionLinkCandidate(
                    tabID: tabID,
                    sessionID: sessionID,
                    tabName: "Target",
                    isWindowClosing: false
                ))
            }
            presenter = viewModel
            return (runtimeHost, workspaceManager, session, target)
        }()
        defer { withExtendedLifetime((runtimeHost, workspaceManager)) {} }
        XCTAssertNil(presenter, "Managed input must not retain or call a presenter")
        let observer = makeCandidate(windowID: 93, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = runtimeHost.scope.linkExecution
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock {
            await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let inventory = await authority.links(forObserver: observer.sessionID)
        guard let item = inventory.items.first(where: { $0.targetSessionID == target.sessionID }) else {
            return XCTFail("Expected the active link reference")
        }
        let reference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)

        // A new managed link may address a prompt that was already waiting.
        let approval = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(201))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "pending-before-enable"
        )
        session.enqueuePendingApproval(approval)
        let readTarget = try await authorizedTarget(
            bridge,
            operation: .monitorPoll,
            observer: observer,
            target: target
        )
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        guard let inspection = projected?[target.sessionID],
              let interaction = inspection.interaction
        else { return XCTFail("Expected the pending approval to be visible once enabled") }
        XCTAssertEqual(interaction.id, approval.id)
        XCTAssertEqual(interaction.kind, .approval)
        XCTAssertNil(inspection.manualOnlyReason)
        // Only one-time decisions are offered to an observer.
        XCTAssertEqual(interaction.options.map(\.label), ["accept", "decline", "cancel"])

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let stale = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(UUID(), ["response": .string("accept")])
        )
        XCTAssertEqual(stale, .responded(.interactionMismatch(currentInteractionID: approval.id)))
        let sessionWide = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept_for_session")])
        )
        XCTAssertEqual(sessionWide, .responded(.manualOnly(.persistentDecision)))
        let nonsense = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("maybe")])
        )
        guard case .responded(.invalid) = nonsense else { return XCTFail("Expected invalid, got \(nonsense)") }
        XCTAssertTrue(controller.recorder.events.isEmpty, "no refused answer may reach the provider")
        XCTAssertEqual(session.pendingApproval, approval)

        let accepted = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept")])
        )
        XCTAssertEqual(accepted, .responded(.submitted(kind: .approval, decision: "accept")))
        // The Codex coordinator hands the response to the provider asynchronously.
        try await AsyncTestWait.waitUntil("one request-scoped provider response") {
            await MainActor.run { !controller.recorder.events.isEmpty }
        }
        XCTAssertEqual(controller.recorder.events, ["201:accept"], "one request-scoped accept, never session-wide")
        XCTAssertNil(session.pendingApproval)
        let replay = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept")])
        )
        XCTAssertEqual(replay, .responded(.noPendingInteraction), "a resolved prompt applies nothing twice")

        // Revocation at the final fence leaves this later prompt for the target's user.
        let later = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(202))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "revoked-mid-call"
        )
        session.enqueuePendingApproval(later)
        let queued = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(203))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "queued-behind-head"
        )
        session.enqueuePendingApproval(queued)
        let queuedResponse = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(queued.id, ["response": .string("accept")])
        )
        XCTAssertEqual(
            queuedResponse,
            .responded(.submitted(kind: .approval, decision: "accept")),
            "an exact queued approval remains answerable while the FIFO head stays visible"
        )
        try await AsyncTestWait.waitUntil("queued provider response") {
            await MainActor.run { controller.recorder.events.count == 2 }
        }
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later, "the non-head response must not consume the visible head")
        XCTAssertEqual(session.pendingApprovals, [later])
        let replacementTarget = makeCandidate(
            windowID: target.windowID,
            sessionID: target.sessionID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            persistentBindingGeneration: target.persistentBindingGeneration,
            bindingTransitionGeneration: target.bindingTransitionGeneration + 1
        )
        host.candidates = [observer, replacementTarget]
        let turnedOver = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(later.id, ["response": .string("accept")])
        )
        XCTAssertEqual(turnedOver, .responded(.unavailable), "the final fence rejects endpoint turnover")
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later)
        host.candidates = [observer, target]
        // Revocation landing at the final fence applies nothing and leaves the prompt manual.
        host.beforeInteractionAuthorize = {
            _ = await bridge.stopMonitorLink(
                observerEndpoint: observer.domainEndpoint,
                targetEndpoint: target.domainEndpoint,
                expectedReference: reference
            )
        }
        let revoked = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(later.id, ["response": .string("accept")])
        )
        XCTAssertEqual(revoked, .responded(.unavailable))
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later)
        let afterStop = await bridge.authorizeTarget(
            operation: .monitorRespond,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(authorizationFailure(afterStop), .denied)
    }

    /// An ACP request with no genuine one-time allow option withholds only `accept` from an observer.
    /// Decline (one-time reject or `cancelled`) and cancel stay request-scoped, so they stay answerable.
    func testACPApprovalWithoutOneTimeAllowWithholdsOnlyAcceptFromObserver() async throws {
        let tabID = UUID()
        let (viewModel, workspaceManager, session) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 98,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let workspaceManager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel,
                tabID: tabID,
                name: "ACP target"
            )
            let session = await viewModel.session(for: tabID)
            return (viewModel, workspaceManager, session)
        }.value
        defer { withExtendedLifetime(workspaceManager) {} }
        let sessionID = try await installRestoredFixtureBinding(session, in: viewModel)
        let target = try await MainActor.run {
            try XCTUnwrap(viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Target",
                isWindowClosing: false
            ))
        }
        let observer = makeCandidate(windowID: 97, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.test_linkExecution
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock {
            await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }

        func acpApproval(_ id: String, oneTimeAllowAvailable: Bool) -> AgentApprovalRequest {
            AgentApprovalRequest(
                requestID: .acp(id),
                method: "session/request_permission",
                kind: .commandExecution,
                threadID: "acp-session",
                turnID: "acp-session",
                itemID: "tool-\(id)",
                overseerOneTimeAllowAvailable: oneTimeAllowAvailable,
                plainApproveAvailable: oneTimeAllowAvailable
            )
        }

        let restricted = acpApproval("no-once", oneTimeAllowAvailable: false)
        session.enqueuePendingApproval(restricted)
        let readTarget = try await authorizedTarget(bridge, operation: .monitorPoll, observer: observer, target: target)
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        let inspection = try XCTUnwrap(projected?[target.sessionID])
        XCTAssertNil(inspection.manualOnlyReason, "decline and cancel keep the prompt answerable")
        XCTAssertEqual(inspection.interaction?.options.map(\.label), ["decline", "cancel"])
        let object = try XCTUnwrap(inspection.projectedObject())
        XCTAssertEqual(object["respondable"], .bool(true))
        XCTAssertEqual(object["manual_only_reason"], .null)

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let accept = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(restricted.id, ["response": .string("accept")])
        )
        guard case .responded(.invalid) = accept else { return XCTFail("Expected invalid, got \(accept)") }
        XCTAssertEqual(session.pendingApproval, restricted, "a refused accept applies nothing")
        // Decline and cancel pass the observer policy and reach the ACP controller hop. This fixture
        // has no live ACP process, so that hop reports `unavailable` rather than a manual-only refusal.
        for decision in ["decline", "cancel"] {
            let outcome = try await bridge.respondToInteraction(
                target: sendTarget,
                request: interactionRequest(restricted.id, ["response": .string(decision)])
            )
            XCTAssertEqual(outcome, .responded(.unavailable), "\(decision) must not be refused as manual-only")
        }

        let open = acpApproval("once", oneTimeAllowAvailable: true)
        session.clearPendingApprovals()
        session.enqueuePendingApproval(open)
        let reprojected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        XCTAssertEqual(reprojected?[target.sessionID]?.interaction?.options.map(\.label), ["accept", "decline", "cancel"])
        XCTAssertNil(reprojected?[target.sessionID]?.manualOnlyReason)
    }

    func testQuestionRevealRequiresLiveInboundManage() async throws {
        let fixture = makeFixture()
        func revealCount(for candidate: AgentSessionLinkEndpointCandidate) async throws -> Int {
            var count = 0
            try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                interaction: makePresentationTestQuestion(),
                shouldRevealLocally: { true },
                hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: candidate.domainEndpoint) },
                reveal: { count += 1 }
            )
            return count
        }
        let unlinked = try await revealCount(for: fixture.target)
        XCTAssertEqual(unlinked, 1)
        guard case .added = await addLink(fixture), let reference = await linkReference(fixture) else {
            return XCTFail("Expected a live manage link")
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let censusReads = fixture.host.candidateReadCount
        let managed = try await revealCount(for: fixture.target)
        XCTAssertEqual(managed, 0)
        XCTAssertEqual(fixture.host.candidateReadCount, censusReads, "Question presentation must not sweep candidates")
        let outboundOnly = try await revealCount(for: fixture.observer)
        XCTAssertEqual(outboundOnly, 1)
        let reboundTarget = makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID
        )
        fixture.host.candidates = [fixture.observer, reboundTarget]
        let rebound = try await revealCount(for: reboundTarget)
        XCTAssertEqual(rebound, 1)
        let disqualifiedObserver = makeCandidate(
            windowID: fixture.observer.windowID, sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID, tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration, isMCPControlled: true
        )
        fixture.host.candidates = [disqualifiedObserver, fixture.target]
        let disqualified = try await revealCount(for: fixture.target)
        XCTAssertEqual(disqualified, 1)
        fixture.host.candidates = [fixture.target]
        let missingObserver = try await revealCount(for: fixture.target)
        XCTAssertEqual(missingObserver, 1)
        fixture.host.candidates = [fixture.observer, fixture.target]
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let revoked = try await revealCount(for: fixture.target)
        XCTAssertEqual(revoked, 1)
    }

    func testQuestionRevealAllowsObserveOnlyAndPreservesExistingSuppression() async throws {
        let fixture = makeFixture()
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true,
                pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("Watch-only activation failed") }
        var revealCount = 0
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { true },
            hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint) },
            reveal: { revealCount += 1 }
        )
        XCTAssertEqual(revealCount, 1)
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { false },
            hasIncomingManager: {
                XCTFail("Existing local suppression must short-circuit")
                return false
            },
            reveal: { XCTFail("Existing local suppression must not reveal") }
        )
    }

    func testQuestionPresentationReadsFullAccessWithdrawalWithoutReconciling() async throws {
        let fixture = makeFixture()
        let scopes = fixture.bridge.delegationScopes
        var fullAccess = true
        scopes.isGlobalAutoApproveEnabled = { fullAccess }
        let source = try XCTUnwrap(scopes.authorization.fullAccessLinkSource(observerSessionID: fixture.observer.sessionID))
        let installed = await fixture.authority.installScopeConsent(scopes.linkConsent)
        XCTAssertTrue(installed)
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint,
            capabilities: DomainAgentSessionLinkCapability.managed, sourceScopeID: source.id
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true,
                pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("Scoped activation failed") }
        let managed = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint)
        XCTAssertTrue(managed)
        fullAccess = false
        let disabled = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint)
        XCTAssertFalse(disabled)
        XCTAssertNotNil(scopes.liveScopeReadOnly(id: source.id), "Presentation must not reconcile the grant")
        fullAccess = true
        let child = makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
            persistentBindingGeneration: fixture.target.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration, isTopLevel: false
        )
        fixture.host.candidates = [fixture.observer, child]
        let childManaged = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: child.domainEndpoint)
        XCTAssertTrue(childManaged)
    }

    func testQuestionRevealRechecksLocalStateAfterManagerLookup() async throws {
        var sameTarget = true
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { sameTarget },
            hasIncomingManager: {
                sameTarget = false
                return false
            },
            reveal: { XCTFail("A replacement target must not receive a stale reveal") }
        )
    }

    func testQuestionRevealKeepsOversizedManagedQuestionsAvailableLocally() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Expected a live manage link") }

        // A single question is represented in the prompt and in its answer field.
        for (prompt, expectedReveals) in [
            ("Continue?", 0),
            (String(repeating: "Could you confirm the scope? ", count: 1400), 1),
            (String(repeating: "Could you confirm the scope? ", count: 5000), 1)
        ] {
            var revealCount = 0
            try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                interaction: makePresentationTestQuestion(prompt),
                shouldRevealLocally: { true },
                hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint) },
                reveal: { revealCount += 1 }
            )
            XCTAssertEqual(revealCount, expectedReveals, "Unexpected local reveal count for a question of size \(prompt.utf8.count)")
        }
    }

    private func makePresentationTestQuestion(_ prompt: String = "Continue?") throws -> AgentAskUserInteraction {
        try MCPAskUserToolProvider.parseAskUserInteraction(
            args: ["question": .string(prompt)], defaultTimeout: 30
        ).interaction
    }

    func testManagedRespondAnswersAMultipleChoiceQuestionAndKeepsSecretsAndHookTrustManual() async throws {
        let tabID = UUID()
        let (viewModel, workspaceManager, session) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 96,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let workspaceManager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel,
                tabID: tabID,
                name: "Question target"
            )
            let session = await viewModel.session(for: tabID)
            return (viewModel, workspaceManager, session)
        }.value
        defer { withExtendedLifetime(workspaceManager) {} }
        let sessionID = try await installRestoredFixtureBinding(session, in: viewModel)
        let (target, questionTarget) = try await MainActor.run {
            let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Target",
                isWindowClosing: false
            ))
            let questionTarget = try viewModel.resolveAgentSessionLifecycleMutationTarget(
                tabID: tabID, expectedSessionID: sessionID, intent: .askUser
            )
            return (target, questionTarget)
        }
        let observer = makeCandidate(windowID: 95, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.test_linkExecution
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock {
            await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let interaction = AgentAskUserInteraction(
            title: "Pick a scope",
            questions: [AgentAskUserQuestion(
                id: "scope",
                question: "Which files should be included?",
                options: [AgentAskUserOption(label: "Changed only"), AgentAskUserOption(label: "All relevant")],
                allowsMultiple: false,
                allowsCustom: false
            )]
        )
        var preparedPresentation = false
        var revealCount = 0
        let answered = Task { @MainActor in
            try await viewModel.askUserInteraction(
                target: questionTarget, interaction: interaction,
                preparePresentation: { command in
                    let isCurrent = await AgentSessionActor.run { command.isCurrent }
                    XCTAssertTrue(isCurrent)
                    await AgentSessionActor.run { preparedPresentation = true }
                    try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                        interaction: interaction,
                        shouldRevealLocally: { await AgentSessionActor.run { command.isCurrent } },
                        hasIncomingManager: { await bridge.hasIncomingManagerForQuestion(targetEndpoint: target.domainEndpoint) },
                        reveal: { await AgentSessionActor.run { revealCount += 1 } }
                    )
                }
            )
        }
        try await AsyncTestWait.waitUntil("the question to be pending") {
            await AgentSessionActor.run { session.askUserContinuation != nil }
        }
        XCTAssertTrue(preparedPresentation)
        XCTAssertEqual(revealCount, 0, "Managed questions must not activate the target")

        let readTarget = try await authorizedTarget(
            bridge,
            operation: .monitorPoll,
            observer: observer,
            target: target
        )
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        guard let inspection = projected?[target.sessionID],
              let visible = inspection.interaction
        else { return XCTFail("Expected the pending question to be visible") }
        XCTAssertEqual(visible.kind, .question)
        XCTAssertEqual(visible.fields.first?.options.map(\.label), ["Changed only", "All relevant"])
        XCTAssertNil(inspection.manualOnlyReason)

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let result = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(interaction.id, ["answers": .object(["scope": .string("All relevant")])])
        )
        XCTAssertEqual(result, .responded(.submitted(kind: .question, decision: "answered")))
        let answer = try await answered.value
        XCTAssertEqual(answer.answersByQuestionID["scope"]?.answers, ["All relevant"])
        XCTAssertNil(session.pendingAskUser)

        // Policy that keeps prompts with the target's own user, independent of provider.
        let secret = AgentRunMCPSnapshot.Interaction(
            id: UUID(),
            kind: .userInput,
            responseType: .structured,
            title: nil,
            prompt: "Token?",
            context: nil,
            allowsMultiple: nil,
            options: [],
            fields: [.init(id: "token", prompt: "Token?", isSecret: true, allowsOther: false, options: [])],
            details: []
        )
        let interactions = try XCTUnwrap(viewModel.test_interactions)
        XCTAssertEqual(interactions.overseerManualOnlyReason(for: secret, session: session), .secretInput)
        let hook = AgentRunMCPSnapshot.Interaction(
            id: UUID(),
            kind: .hookApproval,
            responseType: .decision,
            title: nil,
            prompt: nil,
            context: nil,
            allowsMultiple: nil,
            options: [],
            fields: [],
            details: []
        )
        XCTAssertEqual(interactions.overseerManualOnlyReason(for: hook, session: session), .hookApproval)
    }

    private func pollState(
        _ fixture: Fixture,
        observer: AgentSessionLinkEndpointCandidate? = nil,
        target: UUID? = nil
    ) async -> DomainAgentSessionLinkTargetState? {
        let lease = await fixture.authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: (observer ?? fixture.observer).domainEndpoint,
            targetSessionID: target ?? fixture.target.sessionID
        )
        guard case let .success(lease) = lease else { return nil }
        return await fixture.authority.targetState(for: lease)
    }

    /// The observer's first outbound row as the dashboard would render it.
    private func outboundRow(
        _ fixture: Fixture,
        observer: UUID? = nil
    ) -> AgentMonitorPillProps.Outbound? {
        fixture.host.publishedProps[observer ?? fixture.observer.sessionID]?.outbound.first
    }

    /// Delivers one target observation and drains both refresh paths, so assertions read settled
    /// rows rather than whichever repaint happened to be requested.
    private func publishTargetActivity(
        _ fixture: Fixture,
        status: DomainAgentSessionLinkStatus,
        activity: TimeInterval
    ) async {
        await publishActivity(fixture, for: fixture.target, status: status, activity: activity)
    }

    /// The same delivery for any overseen target, so a multi-target queue can be driven one target at
    /// a time.
    private func publishActivity(
        _ fixture: Fixture,
        for target: AgentSessionLinkEndpointCandidate,
        status: DomainAgentSessionLinkStatus,
        activity: TimeInterval
    ) async {
        fixture.host.snapshotOverrides[target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: target.sessionID,
            displayName: target.displayName,
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: activity)
        )
        fixture.host.fireObservation(for: target.sessionID)
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
    }

    // MARK: - Add and synchronous seed

    func testWaitingOnIsSelfScopedAppStampedBoundedReplaceableAndClearable() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)

        let didSet = await fixture.bridge.setWaitingOn(
            summary: "  blocked\n" + String(repeating: "é", count: 300),
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didSet)
        let first = try XCTUnwrap(fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint])
        XCTAssertEqual(first.declaredAt, Date(timeIntervalSince1970: 1000))
        XCTAssertLessThanOrEqual(first.summary.utf8.count, 280)
        XCTAssertFalse(first.summary.contains("\n"))

        let didReplace = await fixture.bridge.setWaitingOn(
            summary: "review approval",
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didReplace)
        XCTAssertEqual(
            fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint]?.summary,
            "review approval"
        )

        let didClear = await fixture.bridge.setWaitingOn(
            summary: nil,
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didClear)
        XCTAssertNil(fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint])

        let unrelated = makeCandidate(windowID: 3)
        fixture.host.candidates.append(unrelated)
        let unrelatedResult = await fixture.bridge.setWaitingOn(
            summary: "no link",
            for: unrelated.domainEndpoint
        )
        XCTAssertFalse(unrelatedResult)
    }

    func testAddSeedsTheFirstLinkBeforeItBecomesAuthorizable() async throws {
        let fixture = makeFixture()
        let outcome = await addLink(fixture)
        guard case .added = outcome else { return XCTFail("expected added, got \(outcome)") }

        // The very first authorized poll must already see a seeded snapshot; there is no window in
        // which an active link exists with no target state.
        let rawState = await pollState(fixture)
        let state = try XCTUnwrap(rawState)
        XCTAssertEqual(state.snapshot.sessionID, fixture.target.sessionID)
        XCTAssertEqual(state.snapshot.latestVisibleAssistantPreview, "seeded")
        XCTAssertEqual(state.snapshot.displayName, "Build API")
        XCTAssertFalse(state.waitCursor.isEmpty)
    }

    func testEndpointDriftAfterFinalAwaitRefusesBeforeSeeding() async {
        let fixture = makeFixture()
        fixture.bridge.test_beforeSynchronousSeed = {
            fixture.host.candidates = [fixture.observer]
        }
        let outcome = await addLink(fixture)
        XCTAssertEqual(outcome, .failed(.rebinding))
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], 0)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
    }

    func testSeedFailureRollsBackTheReservationAndLeavesNoActiveLink() async {
        let fixture = makeFixture()
        // Rebind after reservation, preserving the UUID but replacing the exact incarnation.
        fixture.bridge.test_beforeSynchronousSeed = {
            fixture.host.candidates = [fixture.observer, self.makeCandidate(
                windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
                workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
                displayName: "Replacement"
            )]
        }
        let outcome = await addLink(fixture)
        XCTAssertEqual(outcome, .failed(.rebinding))
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        let observed1 = await pollState(fixture)
        XCTAssertNil(observed1)
    }

    func testMalformedSelfAndChildTargetsAreRejectedWithSpecificReasons() async {
        let fixture = makeFixture()

        let malformed = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: "not-a-uuid"
        )
        XCTAssertEqual(malformed, .failed(.malformedIdentifier))

        let selfMonitor = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        XCTAssertEqual(selfMonitor, .failed(.selfMonitor))

        let child = makeCandidate(windowID: 3, isTopLevel: false)
        fixture.host.candidates = [fixture.observer, child]
        let childOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: child.sessionID.uuidString
        )
        XCTAssertEqual(childOutcome, .failed(.childSession))

        let observed2 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed2, 0)
    }

    func testAmbiguousTargetIsNeverSilentlyResolved() async {
        let fixture = makeFixture()
        let duplicate = makeCandidate(windowID: 3, sessionID: fixture.target.sessionID)
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]
        let observed3 = await addLink(fixture)
        XCTAssertEqual(observed3, .failed(.ambiguous))
        let observed4 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed4, 0)
    }

    func testDuplicatePairReturnsTheExistingLinkWithoutASecondGeneration() async {
        let fixture = makeFixture()
        guard case let .added(firstLinkID, _) = await addLink(fixture) else {
            return XCTFail("first add failed")
        }
        let second = await addLink(fixture)
        XCTAssertEqual(second, .alreadyLinked(linkID: firstLinkID, targetSessionID: fixture.target.sessionID))
        let observed5 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed5, 1)
    }

    func testExactAddSelectsPresentedIncarnationsAmidDuplicateUUIDsAndIsIdempotent() async throws {
        let fixture = makeFixture()
        let duplicateObserver = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning duplicate"
        )
        let duplicateTarget = makeCandidate(
            windowID: 4,
            sessionID: fixture.target.sessionID,
            displayName: "Build API duplicate"
        )
        fixture.host.candidates = [
            duplicateObserver,
            duplicateTarget,
            fixture.observer,
            fixture.target
        ]

        let first = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )
        guard case let .added(linkID, _) = first else {
            return XCTFail("exact add failed: \(first)")
        }
        let exactInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(exactInputs.outbound.items.first)
        XCTAssertEqual(item.linkID, linkID)
        XCTAssertEqual(
            exactInputs.outboundTargetEndpoints[linkID],
            fixture.target.domainEndpoint
        )
        let duplicateObserverInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateObserver.domainEndpoint
        )
        let duplicateTargetInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateTarget.domainEndpoint
        )
        XCTAssertTrue(duplicateObserverInputs.outbound.items.isEmpty)
        XCTAssertTrue(duplicateTargetInputs.inbound.items.isEmpty)

        let repeated = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertEqual(
            repeated,
            .alreadyLinked(
                linkID: linkID,
                targetSessionID: fixture.target.sessionID
            )
        )
        let afterRepeated = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(afterRepeated.outbound.items.first?.generation, item.generation)
        let activeCount = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 1)
    }

    func testExactAddRevalidatesObserverEligibilityBeforeMutatingAuthority() async {
        let fixture = makeFixture()
        let deniedObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        XCTAssertEqual(deniedObserver.domainEndpoint, fixture.observer.domainEndpoint)
        fixture.host.candidates = [deniedObserver, fixture.target]

        let outcome = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )

        XCTAssertEqual(
            outcome,
            .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason)
        )
        let activeCount = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 0)
    }

    func testExactAddRevokesWhenObserverEligibilityDriftsDuringTailAwait() async {
        let authority = makeAuthority()
        let host = FakeEndpointHost()
        let observer = makeCandidate(windowID: 1, displayName: "Planning")
        let target = makeCandidate(windowID: 2, displayName: "Build API")
        let deniedObserver = makeCandidate(
            windowID: observer.windowID,
            sessionID: observer.sessionID,
            workspaceID: observer.workspaceID,
            tabID: observer.tabID,
            persistentBindingGeneration: observer.persistentBindingGeneration,
            bindingTransitionGeneration: observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: observer.displayName ?? "Planning"
        )
        host.candidates = [observer, target]
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            toolAdvertisementInvalidator: { sessionID in
                guard sessionID == target.sessionID else { return }
                await AgentSessionActor.run {
                    host.candidates = [deniedObserver, target]
                }
            }
        )

        let outcome = await bridge.addMonitorLink(
            observerEndpoint: observer.domainEndpoint,
            targetEndpoint: target.domainEndpoint
        )

        XCTAssertEqual(outcome, .failed(.rebinding))
        let activeCount = await authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 0, "tail drift must revoke the grant before Add reports failure")
    }

    func testForkInheritanceMintsFreshDirectLinksWithoutTransitiveTargetsAndIsIdempotent() async throws {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        let transitiveTarget = makeCandidate(windowID: 4, displayName: "Transitive target")
        fixture.host.candidates = [fixture.observer, fixture.target, child, transitiveTarget]

        guard case let .added(parentLinkID, _) = await addLink(fixture) else {
            return XCTFail("parent add failed")
        }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.target.sessionID,
            rawTargetSessionID: transitiveTarget.sessionID.uuidString
        ) else {
            return XCTFail("transitive setup add failed")
        }

        let first = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(
            first,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 1,
                alreadyLinkedCount: 0,
                skippedCount: 0
            )
        )
        let childInputs = await fixture.authority.projectionInputs(forEndpoint: child.domainEndpoint)
        XCTAssertEqual(childInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertTrue(childInputs.inbound.items.isEmpty)
        let childLinkID = try XCTUnwrap(childInputs.outbound.items.first?.linkID)
        XCTAssertNotEqual(childLinkID, parentLinkID, "Inheritance must mint a fresh grant reference.")
        XCTAssertFalse(
            childInputs.outbound.items.contains { $0.targetSessionID == transitiveTarget.sessionID },
            "Only the parent's direct outbound inventory is inherited."
        )
        XCTAssertFalse(
            childInputs.outbound.items.contains { $0.targetSessionID == fixture.observer.sessionID },
            "Handoff does not synthesize a child-to-parent link."
        )

        let repeated = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )
        XCTAssertEqual(
            repeated,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 0,
                alreadyLinkedCount: 1,
                skippedCount: 0
            )
        )
        let repeatedInventory = await fixture.authority.links(forObserver: child.sessionID)
        XCTAssertEqual(repeatedInventory.items.count, 1)
        XCTAssertEqual(repeatedInventory.items.first?.linkID, childLinkID)
    }

    func testForkInheritanceUsesTheCapturedExactParentWhenItsSessionUUIDIsDuplicated() async {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        fixture.host.candidates = [fixture.observer, fixture.target, child]
        guard case .added = await addLink(fixture) else { return XCTFail("parent add failed") }
        let duplicateParent = makeCandidate(
            windowID: 4,
            sessionID: fixture.observer.sessionID,
            displayName: "Duplicate parent incarnation"
        )
        fixture.host.candidates.append(duplicateParent)

        let summary = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(
            summary,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 1,
                alreadyLinkedCount: 0,
                skippedCount: 0
            )
        )
        let childInputs = await fixture.authority.projectionInputs(forEndpoint: child.domainEndpoint)
        XCTAssertEqual(childInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        let duplicateInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateParent.domainEndpoint
        )
        XCTAssertTrue(duplicateInputs.outbound.items.isEmpty)
    }

    func testForkInheritanceSkipsAnAmbiguousFrozenTargetAndContinuesBestEffort() async {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        let secondTarget = makeCandidate(windowID: 4, displayName: "Second target")
        fixture.host.candidates = [fixture.observer, fixture.target, child, secondTarget]
        guard case .added = await addLink(fixture) else { return XCTFail("first parent add failed") }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: secondTarget.sessionID.uuidString
        ) else {
            return XCTFail("second parent add failed")
        }

        let duplicate = makeCandidate(
            windowID: 5,
            sessionID: fixture.target.sessionID,
            displayName: "Ambiguous replacement"
        )
        fixture.host.candidates.append(duplicate)

        let summary = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(summary.consideredCount, 2)
        XCTAssertEqual(summary.addedCount, 1)
        XCTAssertEqual(summary.alreadyLinkedCount, 0)
        XCTAssertEqual(summary.skippedCount, 1)
        let childInventory = await fixture.authority.links(forObserver: child.sessionID)
        XCTAssertEqual(childInventory.items.map(\.targetSessionID), [secondTarget.sessionID])
    }

    // MARK: - Observation ownership

    func testSecondObserverJoinsWithoutReinstallingTargetObservation() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed: \(second)") }

        // Activation-time `installsTargetObservation` is the authority: the joining observer must not
        // install a second observation or a second publication chain.
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)
        let observed6 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed6, 1)
    }

    /// Regression: a joining observer must not overwrite the installing chain's dedupe state.
    ///
    /// `activateLink` deliberately ignores the seed of an activation that joins an existing target
    /// record. Recording that ignored seed as "already published" made the installing chain's next
    /// rebuild compare equal and be dropped, so `change_sequence` never advanced and every `poll` and
    /// `wait` stayed on the pre-join snapshot until an unrelated mutation.
    func testJoiningObserverDoesNotSuppressTheTargetsNextPublication() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)
        XCTAssertEqual(seeded.snapshot.status, .idle)

        // The target moves on *before* the second observer joins, so the seed the joining activation
        // computes is strictly newer than what the authority stored.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed: \(second)") }

        // The installing chain now rebuilds the same live state it had while the join happened.
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(
            updated.snapshot.status,
            .running,
            "The joining observer's ignored seed must not mask the installing chain's publication"
        )
        XCTAssertGreaterThan(
            updated.changeSequence,
            seeded.changeSequence,
            "A stranded dedupe value freezes change_sequence and strands every parked wait"
        )
        let rawJoined = await pollState(fixture, observer: secondObserver)
        let joined = try XCTUnwrap(rawJoined)
        XCTAssertEqual(joined.snapshot.status, .running)
    }

    /// Regression: monitor authority is endpoint-bound, so a duplicate live incarnation of the
    /// granted observer session UUID inherits nothing.
    func testDuplicateObserverIncarnationInheritsNoGrantAdvertisementOrPublication() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window holds the same session UUID: a different tab, a different persistent
        // binding, and no grant of its own.
        let duplicate = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]

        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: duplicate.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        let duplicateInventory = await fixture.bridge
            .inventory(forObserverEndpoint: duplicate.domainEndpoint)
        XCTAssertEqual(duplicateInventory.failure, .denied)
        let duplicateAdvertised = await fixture.bridge
            .hasActiveOutboundLink(observerEndpoint: duplicate.domainEndpoint)
        XCTAssertFalse(duplicateAdvertised)

        // The granted incarnation is unaffected: the duplicate's denial must not revoke anything.
        let granted = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(granted.success)

        // Publication is addressed to exact incarnations, so the duplicate is never handed the
        // granted incarnation's rows or its agent-facing prompt inventory.
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]?
                .outbound.map(\.targetSessionID),
            [fixture.target.sessionID],
            "The granted incarnation still renders its own outbound row"
        )
        // The sparse pass does not publish authoritative empty inventories to untouched rows.
        // Exercise the real UI default, rather than treating a missing publication as an empty one.
        let displayed = AgentModeViewModel.monitorPillProps(
            sessionID: duplicate.sessionID,
            published: fixture.host.publishedPropsByEndpoint[duplicate.domainEndpoint],
            eligibility: duplicate.eligibilityInput,
            roleAllowsOutboundMonitoring: duplicate.roleAllowsOutboundMonitoring
        )
        XCTAssertEqual(displayed.outbound.count, 0, "A duplicate must render no inherited outbound rows")
        XCTAssertEqual(displayed.inbound.count, 0, "The UI default must not invent another incarnation's inbound rows")
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: duplicate.domainEndpoint)?.linkedObserverCount, 0)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[duplicate.domainEndpoint], "Reading UI defaults must not authoritatively project an unlinked row")
        XCTAssertNil(fixture.host.publishedInventoriesByEndpoint[duplicate.domainEndpoint], "UI defaults must never publish an agent inventory")
    }

    func testObservationIsTornDownOnlyAfterTheLastInboundLink() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        guard let first = await linkReference(fixture),
              let other = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing link references") }

        await fixture.bridge.revokeLink(linkID: first.linkID, generation: first.generation)
        XCTAssertNotNil(
            fixture.host.liveObservations[fixture.target.sessionID],
            "observation torn down while another inbound link remained"
        )

        await fixture.bridge.revokeLink(linkID: other.linkID, generation: other.generation)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
        let observed7 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed7, 0)
    }

    // MARK: - Serialized publication

    func testObservationPublishesMonotonicallyAndAdvancesChangeSequence() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(updated.snapshot.status, .running)
        XCTAssertFalse(updated.snapshot.idleForSend)
        XCTAssertGreaterThan(updated.changeSequence, seeded.changeSequence)
    }

    func testARepublishAfterReinstallIsNeverRejectedAsStale() async throws {
        // The source publication sequence is never reset per target record, so a chain that is torn
        // down and reinstalled continues above the previous high-water mark.
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        guard let first = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: first.linkID, generation: first.generation)
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }

        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .awaitingUser,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 9,
            lastActivityAt: Date(timeIntervalSince1970: 300)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(updated.snapshot.status, .awaitingUser)
        XCTAssertEqual(updated.snapshot.pendingInteractionKind, .approval)
        XCTAssertGreaterThan(updated.changeSequence, seeded.changeSequence)
    }

    /// Regression: a second live incarnation of the *target's* session UUID must not revoke the
    /// granted link.
    ///
    /// Publication used to resolve its target with an exactly-one-UUID-match lookup, so opening a
    /// duplicate incarnation anywhere in the process made that lookup ambiguous, and the bridge read
    /// the ambiguity as `.targetIdentityDrift` and revoked a link that had not drifted at all.
    func testDuplicateTargetIncarnationDoesNotRevokeTheGrantedLink() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window opens the same session UUID. The granted incarnation is untouched.
        let duplicate = makeCandidate(
            windowID: fixture.target.windowID + 10,
            sessionID: fixture.target.sessionID,
            displayName: "Build API (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "still here",
            visibleRowCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 400)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "a duplicate incarnation is not drift")
        let rawState = await pollState(fixture)
        let state = try XCTUnwrap(rawState)
        XCTAssertEqual(
            state.snapshot.status,
            .running,
            "the granted incarnation must keep publishing through the duplicate's lifetime"
        )
    }

    /// Regression: projection peers are resolved by exact incarnation, not by first-wins session UUID.
    ///
    /// With a `[sessionID: candidate]` map an arbitrary incarnation won, so an outbound row could
    /// show a duplicate's provider/location/status and an inbound row a duplicate's name.
    func testProjectionRowsDescribeTheGrantedIncarnationNotADuplicate() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Duplicates of *both* endpoints, each with deliberately different renderable facts.
        var duplicateTarget = makeCandidate(
            windowID: fixture.target.windowID + 10,
            sessionID: fixture.target.sessionID,
            displayName: "Build API (duplicate)"
        )
        duplicateTarget = AgentSessionLinkEndpointCandidate(
            windowID: duplicateTarget.windowID,
            workspaceID: duplicateTarget.workspaceID,
            tabID: duplicateTarget.tabID,
            sessionID: duplicateTarget.sessionID,
            persistentBindingGeneration: duplicateTarget.persistentBindingGeneration,
            bindingTransitionGeneration: duplicateTarget.bindingTransitionGeneration,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Build API (duplicate)",
            providerDisplayName: "Claude Code",
            locationLabel: "worktree/duplicate",
            restorationReadiness: duplicateTarget.restorationReadiness
        )
        let duplicateObserver = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        // Ordered so a first-wins UUID map would pick the duplicates.
        fixture.host.candidates = [duplicateObserver, duplicateTarget, fixture.observer, fixture.target]
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]
        )
        let outbound = try XCTUnwrap(observerProps.outbound.first)
        XCTAssertEqual(
            outbound.providerDisplayName,
            "Codex CLI",
            "the row must describe the granted target incarnation"
        )
        XCTAssertEqual(outbound.locationLabel, "worktree/main")
        XCTAssertEqual(outbound.lastActivityAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(
            outbound.targetRoute,
            AgentSessionDeepLinkRoute(
                windowID: fixture.target.windowID,
                workspaceID: fixture.target.workspaceID,
                tabID: fixture.target.tabID,
                sessionID: fixture.target.sessionID
            )
        )

        let targetProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint]
        )
        XCTAssertEqual(
            targetProps.inbound.first?.displayName,
            "Planning",
            "the inbound row must name the granted observer incarnation"
        )
    }

    func testTargetMenuProjectsMultipleLinkedObserversAndExactPeerEndpoints() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        let availableObserver = makeCandidate(windowID: 4, displayName: "Review")
        fixture.host.candidates = [
            fixture.observer,
            fixture.target,
            secondObserver,
            availableObserver
        ]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: secondObserver.sessionID,
                  rawTargetSessionID: fixture.target.sessionID.uuidString
              ), case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: availableObserver.domainEndpoint,
                  targetEndpoint: fixture.observer.domainEndpoint
              )
        else {
            return XCTFail("setup links failed")
        }
        await fixture.bridge.test_settleProjections()

        let targetProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint]
        )
        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertEqual(menu.targetEndpoint, fixture.target.domainEndpoint)
        XCTAssertEqual(
            Set(menu.linkedObservers.map(\.observerEndpoint)),
            [fixture.observer.domainEndpoint, secondObserver.domainEndpoint]
        )
        XCTAssertEqual(menu.availableObservers.map(\.observerEndpoint), [availableObserver.domainEndpoint])
        XCTAssertTrue(menu.linkedObservers.allSatisfy { option in
            guard case .linked(_, peerCurrentlyEligible: true) = option.relationship else {
                return false
            }
            return true
        })
        XCTAssertEqual(Set(targetProps.inbound.map(\.observerEndpoint)), [
            fixture.observer.domainEndpoint,
            secondObserver.domainEndpoint
        ])
        XCTAssertEqual(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]?
                .outbound.first?.targetEndpoint,
            fixture.target.domainEndpoint
        )
    }

    func testRepeatedCreatorRowReadsDoNotDiscoverCandidates() async throws {
        let tabID = UUID()
        let (viewModel, manager, session) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 92,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let manager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel, tabID: tabID, name: "Row read fixture"
            )
            let session = await viewModel.session(for: tabID)
            return (viewModel, manager, session)
        }.value
        defer { withExtendedLifetime(manager) {} }
        let rawSessionID = await viewModel.test_ensureSessionBoundToTab(session)
        let sessionID = try XCTUnwrap(rawSessionID)
        let creator = makeCandidate(windowID: 93, displayName: "Remote creator")
        session.createdByOverseerSessionID = creator.sessionID
        await viewModel.test_installLiveSession(session)
        let host = FakeEndpointHost()
        host.candidates = [creator]
        host.creatorNameConsumers = [viewModel]
        AgentSessionLinkRuntimeBridge.shared.attach(host: host)
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        await AgentSessionLinkRuntimeBridge.shared.test_settleProjections() // Also ends the refresh that attach started.
        AgentSessionLinkRuntimeBridge.shared.noteCandidateReadinessChanged()
        await AgentSessionLinkRuntimeBridge.shared.test_settleMonitorProjectionRefresh()
        // A late signal from the new window may add a scan to one round. Row reads that scan add one to every round.
        var scans = 0
        for _ in 0 ..< 3 {
            let readsBefore = host.candidateReadCount
            await MainActor.run {
                for _ in 0 ..< 100 {
                    XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label, "Remote creator")
                    XCTAssertEqual(viewModel.agentSidebarLaneCreator(
                        tabID: tabID,
                        expectedSessionID: sessionID,
                        names: viewModel.sidebarCreatorDisplayNames,
                        archived: true
                    )?.sessionID, creator.sessionID)
                }
            }
            await AgentSessionLinkRuntimeBridge.shared.test_settleMonitorProjectionRefresh()
            scans = host.candidateReadCount - readsBefore
            if scans == 0 { break }
        }
        XCTAssertEqual(scans, 0, "Settled row reads must not enumerate app-wide candidates")
    }

    func testCreatorNameSourceRenameCloseAndReappearanceArePresentationOnly() async {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        await fixture.bridge.test_settleProjections() // Install the initial coherent catalog, as attach does.
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let reads = fixture.host.candidateReadCount
        fixture.bridge.noteCreatorNameSourceChanged(windowID: fixture.observer.windowID, sources: [
            fixture.observer.tabID: .init(
                workspaceID: fixture.observer.workspaceID,
                sessionID: fixture.observer.sessionID,
                name: "  Renamed creator  "
            )
        ])
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Renamed creator")
        XCTAssertEqual(fixture.host.candidateReadCount, reads, "A name delta must not reconstruct candidates")
        // Close immediately, before a deferred rebuild can see the renamed source.
        fixture.host.candidates = [fixture.target]
        fixture.bridge.noteTopologyMayHaveChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Renamed creator")
        XCTAssertEqual(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)?.createdByLabel,
            "Renamed creator"
        )
        XCTAssertTrue(fixture.host.publishedPromptInventories.isEmpty)
        let replacement = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Live replacement"
        )
        fixture.host.candidates = [replacement, fixture.target]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.host.creatorNameSnapshot[replacement.sessionID], "Live replacement")
    }

    // MARK: - Candidate presentation coalescing

    /// A readiness burst must collapse into one queued settle: restore-time binding signals used
    /// to each run a full synchronous candidate scan + name publication on the caller's stack.
    func testCandidateReadinessBurstSettlesOnceAndPublishesLatestNames() async throws {
        let fixture = makeFixture()
        for _ in 0 ..< 64 {
            fixture.bridge.noteCandidateReadinessChanged()
        }
        let late = makeCandidate(windowID: 3, displayName: "Late arrival")
        fixture.host.candidates = [fixture.observer, fixture.target, late]
        fixture.bridge.noteCandidateReadinessChanged()
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(
            fixture.host.candidateReadCount, 1,
            "65 signals in one turn must cost one candidate settle, not 65"
        )
        XCTAssertEqual(
            fixture.host.creatorNameSnapshot[late.sessionID], "Late arrival",
            "The coalesced settle rereads live candidates, so the latest names are published"
        )
    }

    /// A signal landing while a publication is still on the stack must re-arm exactly one more
    /// settle — and that settle must never run nested inside the publication.
    func testCandidateReadinessSignalDuringPublicationReArmsOnce() async throws {
        let fixture = makeFixture()
        var fired = false
        var nestedReads = 0
        var insidePublish = false
        fixture.host.onCandidatesRead = { _ in
            if insidePublish { nestedReads += 1 }
        }
        fixture.host.onPublishCreatorNames = {
            // The live edge: a publish reaches pills/session materialization, which signals
            // readiness again. One extra settle must be scheduled for a later turn, not nested.
            guard !fired else { return }
            fired = true
            insidePublish = true
            fixture.bridge.noteCandidateReadinessChanged()
            insidePublish = false
        }
        fixture.bridge.noteCandidateReadinessChanged()
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(
            fixture.host.candidateReadCount, 2,
            "A mid-settle signal must re-arm exactly one more settle"
        )
        XCTAssertEqual(nestedReads, 0, "No settle may run inside another settle's publication")
    }

    /// Restore-scale regression: ~300 sessions over 32 windows, where each publication
    /// materializes a few bound sessions that signal readiness again. Pre-coalesce, every signal
    /// nested a full settle on the main thread; now each publication burst re-arms one settle.
    func testCandidateReadinessStormAtRestoreScaleSettlesOncePerBurstWithoutNesting() async throws {
        let fixture = makeFixture()
        var candidates = [fixture.observer, fixture.target]
        for index in 0 ..< 300 {
            candidates.append(makeCandidate(
                windowID: 3 + index % 32,
                displayName: "Chat \(index)"
            ))
        }
        fixture.host.candidates = candidates

        let materializations = 64
        let perPublish = 4
        var materializationsRemaining = materializations
        var nestedReads = 0
        var insidePublish = false
        fixture.host.onCandidatesRead = { _ in
            if insidePublish { nestedReads += 1 }
        }
        fixture.host.onPublishCreatorNames = {
            // Each live publication can materialize a few bound sessions (status-pill reads
            // reaching session materialization); each one signals readiness again.
            let fired = min(perPublish, materializationsRemaining)
            materializationsRemaining -= fired
            for _ in 0 ..< fired {
                insidePublish = true
                fixture.bridge.noteCandidateReadinessChanged()
                insidePublish = false
            }
        }

        for _ in 0 ..< 96 {
            fixture.bridge.noteCandidateReadinessChanged()
        }
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(nestedReads, 0, "Settles must not nest inside publications")
        XCTAssertEqual(
            materializationsRemaining, 0,
            "The storm must exercise all publication-triggered signals"
        )
        // One settle absorbs the initial burst; each publication-triggered burst re-arms exactly
        // one more, so the count is pinned to the fixture's own constants.
        let bursts = (materializations + perPublish - 1) / perPublish
        XCTAssertEqual(
            fixture.host.candidateReadCount, 1 + bursts,
            "Coalescing must collapse each burst into exactly one settle"
        )
    }

    /// Link operations must not depend on the queued presentation pass: a signal followed by an
    /// add without a drain establishes the same link as before coalescing — including when the
    /// deferred publication itself mutates candidates and signals again.
    func testLinkOperationImmediatelyAfterReadinessSignalIsUnaffectedByQueuedSettle() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        let midFlight = makeCandidate(windowID: 4, displayName: "Published mid-flight")
        var publicationMutated = false
        fixture.host.onPublishCreatorNames = {
            // The live edge: a publish can materialize sessions and signal again while a link
            // operation is concurrently in flight against the authority.
            guard !publicationMutated else { return }
            publicationMutated = true
            fixture.host.candidates.append(midFlight)
            fixture.bridge.noteCandidateReadinessChanged()
        }
        fixture.bridge.noteCandidateReadinessChanged()
        // No drain: the operation must not wait for the queued settle to run first.
        guard case .added = await addLink(fixture) else {
            return XCTFail("addMonitorLink behind a queued settle must still succeed")
        }
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Planning")
        XCTAssertEqual(
            fixture.host.creatorNameSnapshot[midFlight.sessionID], "Published mid-flight",
            "The deferred publication's own signal must still land exactly once"
        )
        XCTAssertNotNil(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
    }

    /// A producer that re-arms readiness on every publication keeps `pending` true at every poll —
    /// the drain must report `false` after its budget instead of waiting indefinitely — then
    /// converge once the producer is removed.
    func testBoundedDrainReportsNonConvergenceAndRecoversAfterProducerStops() async throws {
        let fixture = makeFixture()
        fixture.host.onPublishCreatorNames = { fixture.bridge.noteCandidateReadinessChanged() }
        fixture.bridge.noteCandidateReadinessChanged()
        let settled = await fixture.bridge.test_settleMonitorProjectionRefresh(maxYields: 64)
        XCTAssertFalse(
            settled,
            "A producer that re-signals on every publish must exhaust the drain budget"
        )
        fixture.host.onPublishCreatorNames = nil
        try await settleMonitorRefreshWithinBudget(fixture.bridge)
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Planning")
    }

    func testCreatorSoleLinkedObserverNameDeltaRepaintsMenuWithoutAuthorityOrPassiveChanges() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        guard case .added = await addLink(fixture) else { return XCTFail("setup link failed") }
        await fixture.bridge.test_settleProjections()
        let before = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertTrue(before.creatorIsOverseer)
        XCTAssertEqual(before.linkedObservers.map(\.displayName), ["Planning"])
        let authorityBefore = await fixture.authority.snapshot()
        let inventoriesBefore = fixture.host.publishedInventoriesByEndpoint
        let passiveBefore = fixture.host.passiveNoticePublicationCount
        let renamed = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            displayName: "Renamed sole overseer"
        )
        fixture.host.candidates = [renamed, fixture.target]
        let readsBefore = fixture.host.candidateReadCount
        fixture.bridge.noteCreatorNameSourceChanged(windowID: renamed.windowID, sources: [
            renamed.tabID: .init(workspaceID: renamed.workspaceID, sessionID: renamed.sessionID, name: "Renamed sole overseer")
        ])
        XCTAssertEqual(fixture.host.candidateReadCount, readsBefore, "The source delta must not discover candidates inline")
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let after = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint])
        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertTrue(menu.creatorIsOverseer)
        XCTAssertEqual(menu.linkedObservers.map(\.displayName), ["Renamed sole overseer"])
        XCTAssertEqual(menu.inboundObserverNames, ["Renamed sole overseer"])
        XCTAssertEqual(after.inbound.map(\.displayName), ["Renamed sole overseer"])
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoriesBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passiveBefore)
        let authorityAfter = await fixture.authority.snapshot()
        XCTAssertEqual(authorityAfter, authorityBefore)
    }

    func testCreatorFiftyRowsAcrossThreeWindowConsumersHaveBoundedSettledReads() async throws {
        let consumers = await Task { @MainActor in
            var created: [AgentModeViewModel] = []
            for id in 1 ... 3 {
                let vm = AgentModeViewModel(
                    testWindowID: 90 + id,
                    testWorkspacePath: FileManager.default.currentDirectoryPath,
                    codexControllerFactory: { _, _, _, _, _, _ in
                        LifecycleNoopCodexController(recorder: LifecycleRecorder())
                    },
                    connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                    mcpServerEnabler: { true }
                )
                await vm.test_ensureRuntimeBootstrapped()
                created.append(vm)
            }
            return created
        }.value
        let host = FakeEndpointHost()
        let creators = (0 ..< 3).map { makeCandidate(windowID: 91 + $0, displayName: "Creator \($0)") }
        host.candidates = creators
        host.creatorNameConsumers = consumers
        var rows: [(AgentModeViewModel, UUID, UUID, String)] = []
        for index in 0 ..< 50 {
            let consumer = consumers[index % 3]
            let tabID = UUID()
            let sessionID = UUID()
            let session = await Task { @MainActor in await consumer.session(for: tabID) }.value
            session.createdByOverseerSessionID = creators[index % 3].sessionID
            _ = await consumer.test_installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                updateWorkspaceMetadata: false
            )
            await consumer.test_installLiveSession(session)
            rows.append((consumer, tabID, sessionID, "Creator \(index % 3)"))
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        bridge.noteCandidateReadinessChanged()
        await bridge.test_settleMonitorProjectionRefresh()
        let readsBefore = host.candidateReadCount
        // Predeclared generous Debug budget: 30 trials of 50 active + 50 archive memory reads,
        // each trial under one second. These are in-process consumers without workspace managers
        // or registered windows: this measures the bounded label getter, not owner updates or UI.
        // Both active/archive getters now avoid the lifecycle/menu workspace walk entirely.
        let immutableRows = rows
        let durations = await MainActor.run {
            var durations: [Double] = []
            for _ in 0 ..< 30 {
                let start = Date.timeIntervalSinceReferenceDate
                for (consumer, tabID, sessionID, name) in immutableRows {
                    XCTAssertEqual(consumer.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label, name)
                    XCTAssertEqual(consumer.agentSidebarLaneCreator(
                        tabID: tabID,
                        expectedSessionID: sessionID,
                        names: consumer.sidebarCreatorDisplayNames,
                        archived: true
                    )?.label, name)
                }
                durations.append(Date.timeIntervalSinceReferenceDate - start)
            }
            return durations
        }
        XCTAssertEqual(host.candidateReadCount, readsBefore)
        XCTAssertLessThan(try XCTUnwrap(durations.max()), 1.0)
        let sorted = durations.sorted()
        print("CREATOR_ROW_MEMORY_STRESS trials=30 rows=50 consumers=3 median_ms=\(sorted[15] * 1000) p95_ms=\(sorted[28] * 1000) additional_candidate_reads=\(host.candidateReadCount - readsBefore)")
    }

    func testCreatorKnownTabProvenancePreservesFreshAndHydratedNilAndIndexOwnership() async throws {
        let tabID = UUID()
        let sessionID = UUID()
        let indexedCreator = UUID()
        let freshCreator = UUID()
        let (viewModel, manager, first) = try await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 92, testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in }, mcpServerEnabler: { true }
            )
            let manager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel, tabID: tabID, name: "Provenance"
            )
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
            let entry = AgentSessionIndexEntry(
                id: sessionID, tabID: tabID, name: "Archived lane", savedAt: Date(timeIntervalSince1970: 0),
                itemCount: 0, autoEditEnabled: false, createdByOverseerSessionID: indexedCreator,
                hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
            viewModel.test_installSessionIndexSnapshot([sessionID: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)
            let first = await viewModel.session(for: tabID)
            return (viewModel, manager, first)
        }.value
        defer { withExtendedLifetime(manager) {} }
        first.createdByOverseerSessionID = freshCreator
        first.hasLoadedPersistedState = false
        _ = await viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: first, updateWorkspaceMetadata: false)
        await viewModel.test_installLiveSession(first)
        let firstCreator = await MainActor.run {
            viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.sessionID
        }
        XCTAssertEqual(firstCreator, freshCreator)
        let secondTabID = UUID()
        let second = await Task { @MainActor in await viewModel.session(for: secondTabID) }.value
        XCTAssertEqual(viewModel.test_runtimeScope.bindingRejection(sessionID, on: second), .conflictingWriter)
        let rejectedBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: second, updateWorkspaceMetadata: false
        )
        XCTAssertNil(rejectedBinding)
        second.createdByOverseerSessionID = indexedCreator
        await viewModel.test_installLiveSession(second)
        // A refused second writer cannot impersonate the first row's provenance.
        XCTAssertNil(second.persistentSessionBindingIdentity)
        await MainActor.run {
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.sessionID, freshCreator)
            XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: secondTabID, expectedSessionID: sessionID))
        }
        first.hasLoadedPersistedState = true
        first.createdByOverseerSessionID = nil
        await viewModel.test_installLiveSession(first)
        await MainActor.run {
            XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID))
            viewModel.test_removeSession(tabID: tabID)
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID, archived: true)?.sessionID, indexedCreator)
            viewModel.test_setActiveWorkspaceIDForSessionIndex(UUID())
            XCTAssertNil(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID, archived: true))
        }
    }

    func testCreatorWorkspaceReplacementSignalsArchiveAndFencesLatePublication() async throws {
        let tabID = UUID()
        let (viewModel, manager, session) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: -1, testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in }, mcpServerEnabler: { true }
            )
            let manager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel, tabID: tabID, name: "Name owner"
            )
            let session = await viewModel.session(for: tabID)
            return (viewModel, manager, session)
        }.value
        defer { withExtendedLifetime(manager) {} }
        let rawSessionID = await viewModel.test_ensureSessionBoundToTab(session)
        let sessionID = try XCTUnwrap(rawSessionID)
        session.createdByOverseerSessionID = sessionID
        await viewModel.test_installLiveSession(session)
        let endpoint = try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: tabID))
        let creator = makeCandidate(
            windowID: endpoint.windowID,
            sessionID: sessionID,
            workspaceID: endpoint.workspaceID,
            tabID: tabID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            displayName: "Original"
        )
        let host = FakeEndpointHost()
        host.candidates = [creator]
        host.creatorNameConsumers = [viewModel]
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        bridge.noteCandidateReadinessChanged()
        await bridge.test_settleProjections()
        await bridge.test_settleMonitorProjectionRefresh()
        try await AsyncTestWait.waitUntil("initial creator name settles on main actor") {
            await MainActor.run { viewModel.sidebarCreatorDisplayNames[sessionID] == "Original" }
        }
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: .agentSessionLinkOverseerProjectionDidChange,
            object: viewModel,
            queue: nil
        ) { _ in notifications.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(token) }
        let reads = host.candidateReadCount
        let propsBefore = await MainActor.run {
            let before = viewModel.monitorPillPropsByEndpoint
            // Exercise whole-array reload/sync replacement, not an explicit rename notification.
            var replacement = manager.workspaces
            replacement[0].composeTabs[0].name = "Reloaded creator"
            manager.workspaces = replacement
            return before
        }
        try await AsyncTestWait.waitUntil("reloaded creator name settles") { notifications.withLock { $0 } == 1 }
        XCTAssertEqual(host.candidateReadCount, reads)
        let stale = AgentMonitorPillProps(
            sessionID: sessionID,
            endpoint: endpoint,
            outbound: [],
            inbound: [],
            recentNotices: [],
            canAddReason: nil
        )
        XCTAssertNotNil(host.agentSessionLinkCandidate(for: endpoint, includeLocation: false), "The name fixture must prove the actual VM endpoint")
        await MainActor.run {
            XCTAssertEqual(viewModel.monitorPillPropsByEndpoint, propsBefore)
            XCTAssertEqual(notifications.withLock { $0 }, 1, "Archived/unlinked rows need a settled signal even with equal exact props")
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(
                tabID: tabID,
                expectedSessionID: sessionID,
                names: viewModel.sidebarCreatorDisplayNames,
                archived: true
            )?.label, "Reloaded creator")
            viewModel.agentSessionLinkPublishProjection(stale, to: endpoint)
            XCTAssertEqual(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)?.createdByLabel, "Reloaded creator")
        }
        session.hasLoadedPersistedState = true
        session.createdByOverseerSessionID = nil
        await viewModel.test_installLiveSession(session)
        await MainActor.run {
            viewModel.agentSessionLinkPublishProjection(stale, to: endpoint)
            XCTAssertNil(viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)?.creatorSessionID)
        }
        // Same UUID, new incarnation cannot inherit the old exact menu.
        _ = await viewModel.test_installPersistentSessionBinding(sessionID: nil, on: session, updateWorkspaceMetadata: false)
        _ = await viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session, updateWorkspaceMetadata: false)
        let menuAfterRebind = await MainActor.run {
            viewModel.agentSidebarOversightMenuProps(tabID: tabID, expectedSessionID: sessionID)
        }
        XCTAssertNil(menuAfterRebind)
    }

    func testCreatorProjectionUsesSuppliedLiveNamesWithoutFallbackDiscovery() async throws {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        await fixture.bridge.test_settleProjections() // Install the initial coherent catalog, as attach does.
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let menu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(menu.createdByLabel, "Planning")
        XCTAssertEqual(
            fixture.host.creatorLabelLookupCount,
            0,
            "Supplied live creator names must not trigger fallback discovery"
        )
    }

    func testTargetMenuOffersOnlyExistingOverseersButRetainsUnavailableLinkedObserver() async throws {
        let fixture = makeFixture()
        let existingOverseer = makeCandidate(windowID: 3, displayName: "Existing overseer")
        let ordinaryLane = makeCandidate(windowID: 4, displayName: "Ordinary lane")
        fixture.host.candidates = [
            fixture.observer,
            fixture.target,
            existingOverseer,
            ordinaryLane
        ]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ), case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: existingOverseer.domainEndpoint,
            targetEndpoint: fixture.observer.domainEndpoint
        ) else {
            return XCTFail("setup links failed")
        }
        await fixture.bridge.test_settleProjections()
        XCTAssertTrue(try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[existingOverseer.domainEndpoint]
        ).isOverseer)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[ordinaryLane.domainEndpoint], "Unlinked UI defaults are not authoritative projections")

        // Keep the authority relationship but remove its live candidate. This is the unlink path that
        // must survive an observer closing or otherwise becoming unavailable.
        fixture.host.candidates = [fixture.target, existingOverseer, ordinaryLane]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        let menu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(menu.linkedObservers.map(\.observerEndpoint), [fixture.observer.domainEndpoint])
        guard case .linked(_, peerCurrentlyEligible: false) = menu.linkedObservers.first?.relationship else {
            return XCTFail("the unavailable linked observer must remain visible for unlink")
        }
        XCTAssertEqual(
            menu.availableObservers.map(\.displayName),
            ["Existing overseer"],
            "ordinary live Agent lanes must not appear as Add choices"
        )
    }

    func testSidebarAddFailsClosedWhenPresentedOverseerLosesItsFinalLinkBeforeActivation() async throws {
        let fixture = makeFixture()
        let newTarget = makeCandidate(windowID: 3, displayName: "New target")
        fixture.host.candidates = [fixture.observer, fixture.target, newTarget]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }
        await fixture.bridge.test_settleProjections()
        let presentedMenu = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: newTarget.domainEndpoint)
        )
        XCTAssertEqual(
            presentedMenu.availableObservers.map(\.observerEndpoint),
            [fixture.observer.domainEndpoint]
        )
        let currentReference = await linkReference(fixture)
        let existingReference = try XCTUnwrap(currentReference)
        let pair = AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: newTarget.sessionID
        )
        var revokedDuringAdd = false
        fixture.bridge.test_afterReservationBeforeActivation = { pendingPair in
            guard pendingPair == pair, !revokedDuringAdd else { return }
            revokedDuringAdd = true
            let disposition = await fixture.authority.revoke(
                linkID: existingReference.linkID,
                generation: existingReference.generation,
                reason: .userRequested
            )
            guard case .revoked = disposition else {
                return XCTFail("expected the former overseer's final link to revoke")
            }
        }

        let outcome = await fixture.bridge.addSidebarMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: newTarget.domainEndpoint
        )

        XCTAssertTrue(revokedDuringAdd)
        XCTAssertEqual(
            outcome,
            .rejected(message: AgentSessionLinkRuntimeBridge.existingOverseerRequiredMessage)
        )
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        let remainsOverseer = await fixture.authority.hasActiveOutboundLink(
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertFalse(remainsOverseer)
    }

    /// The inbound `Session ID…` sheet resolves a session that is not an overseer yet and the
    /// general establishment path accepts it — the same Add the observer-side "Oversee" menu
    /// uses — so the new overseer's tools are advertised with the first link.
    func testLinkOverseerBySessionIDAcceptsNonOverseerEligibleSession() async throws {
        let fixture = makeFixture()

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(resolution, .success(.candidate(fixture.observer)))

        // Bridge-level half of the sheet flow: the general exact-endpoint Add the sheet submit
        // calls (VM `addAgentOversightLink`). Sheet→callback routing is covered separately.
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("general Add of a zero-link overseer should succeed")
        }
        await fixture.bridge.test_settleProjections()
        let outbound = await fixture.authority.hasActiveOutboundLink(
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertTrue(outbound)
        try await AsyncTestWait.waitUntil("new overseer advertised") {
            await fixture.advertisement.count(of: fixture.observer.sessionID) >= 1
        }
    }

    func testLinkOverseerBySessionIDResolvesExistingOverseer() async {
        let fixture = makeFixture()
        let secondTarget = makeCandidate(windowID: 3, displayName: "Second target")
        fixture.host.candidates = [fixture.observer, fixture.target, secondTarget]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: secondTarget.sessionID
        )
        XCTAssertEqual(resolution, .success(.candidate(fixture.observer)))
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: secondTarget.domainEndpoint
        ) else {
            return XCTFail("existing overseer should accept another target")
        }
    }

    func testLinkOverseerBySessionIDRefusesIneligibleSession() async {
        let fixture = makeFixture()
        let mcpControlled = makeCandidate(
            windowID: 3, isMCPControlled: true, displayName: "Controlled"
        )
        let mcpOriginated = makeCandidate(
            windowID: 4, isMCPOriginated: true, displayName: "MCP originated"
        )
        let roleDenied = makeCandidate(
            windowID: 5, roleAllowsOutboundMonitoring: false, displayName: "Role denied"
        )
        let child = makeCandidate(
            windowID: 6, isTopLevel: false, displayName: "Child"
        )
        fixture.host.candidates = [
            fixture.observer, fixture.target, mcpControlled, mcpOriginated, roleDenied, child
        ]

        for session in [mcpControlled, mcpOriginated, roleDenied, child] {
            let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
                rawSessionID: session.sessionID.uuidString,
                excludingTargetSessionID: fixture.target.sessionID
            )
            XCTAssertEqual(
                resolution,
                .failure(AgentOversightResolutionMessage(
                    message: AgentSessionLinkEndpointEligibility.roleDeniedReason
                )),
                "\(session.displayName) must stay refused"
            )
            let outcome = await fixture.bridge.addMonitorLink(
                observerEndpoint: session.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint
            )
            switch outcome {
            case .added, .alreadyLinked:
                return XCTFail("\(session.displayName) must stay refused at Add time")
            case .failed, .rejected:
                break
            }
        }
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testLinkOverseerBySessionIDAlreadyLinkedResolvesDone() async {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }

        let resolution = await fixture.bridge.resolveSidebarOverseerCandidate(
            rawSessionID: fixture.observer.sessionID.uuidString,
            excludingTargetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(resolution, .success(.alreadyLinked))
    }

    func testExactStopUnlinksOnlyTheSelectedObserverFromAMultiObserverTarget() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, secondObserver, fixture.target]
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ), case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: secondObserver.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup links failed")
        }
        let firstInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let firstItem = try XCTUnwrap(firstInputs.outbound.items.first)
        let firstReference = DomainAgentSessionLinkReference(
            linkID: firstItem.linkID,
            generation: firstItem.generation
        )

        let outcome = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: firstReference
        )

        XCTAssertEqual(outcome, .stopped)
        let stoppedInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let survivingInputs = await fixture.authority.projectionInputs(
            forEndpoint: secondObserver.domainEndpoint
        )
        let targetInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertTrue(stoppedInputs.outbound.items.isEmpty)
        XCTAssertEqual(survivingInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(targetInputs.inbound.items.map(\.observerSessionID), [secondObserver.sessionID])
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)
    }

    func testExactStopRejectsMismatchedGrantEndpointsWithoutMutation() async throws {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup add failed")
        }
        let inputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(inputs.outbound.items.first)
        let reference = DomainAgentSessionLinkReference(
            linkID: item.linkID,
            generation: item.generation
        )
        let wrongObserver = makeCandidate(
            windowID: 9,
            sessionID: fixture.observer.sessionID,
            displayName: "Wrong observer incarnation"
        )
        let wrongTarget = makeCandidate(
            windowID: 10,
            sessionID: fixture.target.sessionID,
            displayName: "Wrong target incarnation"
        )
        let authorityBefore = await fixture.authority.snapshot()

        let observerMismatch = await fixture.bridge.stopMonitorLink(
            observerEndpoint: wrongObserver.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: reference
        )
        let targetMismatch = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: wrongTarget.domainEndpoint,
            expectedReference: reference
        )

        let staleMessage = "That oversight relationship is no longer active."
        XCTAssertEqual(observerMismatch, .failed(message: staleMessage))
        XCTAssertEqual(targetMismatch, .failed(message: staleMessage))
        let authorityAfter = await fixture.authority.snapshot()
        let activeGrant = await fixture.authority.activeGrant(for: reference)
        XCTAssertEqual(authorityAfter, authorityBefore)
        XCTAssertEqual(activeGrant?.observer, fixture.observer.domainEndpoint)
        XCTAssertEqual(activeGrant?.target, fixture.target.domainEndpoint)
    }

    func testDeadObserverCanBeUnlinkedFromTheTargetsAuthorityRecordedGrant() async throws {
        let fixture = makeFixture()
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else {
            return XCTFail("setup add failed")
        }
        let inputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(inputs.outbound.items.first)
        let reference = DomainAgentSessionLinkReference(
            linkID: item.linkID,
            generation: item.generation
        )
        // Do not run a stale-endpoint sweep. The menu captured this exact authority relationship
        // while the observer was live; Stop must not require that candidate to remain available.
        fixture.host.candidates = [fixture.target]

        let outcome = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: reference
        )

        XCTAssertEqual(outcome, .stopped)
        let activeGrant = await fixture.authority.activeGrant(for: reference)
        let targetInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertNil(activeGrant)
        XCTAssertTrue(targetInputs.inbound.items.isEmpty)
    }

    func testCandidateReadinessRepaintsMenusWithoutPromptInventoryPassiveSamplesOrAuthorityChanges() async throws {
        let fixture = makeFixture()
        let otherTarget = makeCandidate(
            windowID: 3,
            roleAllowsOutboundMonitoring: false,
            displayName: "Other target"
        )
        fixture.host.candidates.append(otherTarget)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: otherTarget.domainEndpoint
        ) else {
            return XCTFail("setup link failed")
        }
        await fixture.bridge.test_settleProjections()
        let before = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertEqual(before.availableObservers.map(\.observerEndpoint), [fixture.observer.domainEndpoint])
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 1)
        let inventoryBefore = fixture.host.publishedInventoriesByEndpoint
        let passivePublicationsBefore = fixture.host.passiveNoticePublicationCount
        let authorityBefore = await fixture.authority.snapshot()

        let loadingObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            hasLoadedPersistedState: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        fixture.host.candidates = [loadingObserver, fixture.target, otherTarget]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        let repainted = try XCTUnwrap(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)
        )
        XCTAssertTrue(repainted.availableObservers.isEmpty)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 0, "Candidate readiness invalidates the census without an authority revision")
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoryBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passivePublicationsBefore)
        let authorityAfter = await fixture.authority.snapshot()
        XCTAssertEqual(authorityAfter, authorityBefore)

        fixture.host.candidates = [fixture.observer, fixture.target, otherTarget]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: fixture.target.domainEndpoint)?.availableObserverCount, 1, "Readiness recovery also invalidates the census at the same authority revision")
        let recoveredAuthority = await fixture.authority.snapshot()
        XCTAssertEqual(recoveredAuthority, authorityBefore)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventoryBefore)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, passivePublicationsBefore)
    }

    func testClosingWindowInvalidatesWarmCensusAfterClosingFlagChanges() async throws {
        let (previousAutoStart, window, windowID) = await MainActor.run {
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            return (previousAutoStart, window, window.windowID)
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        let fixture = makeFixture(observerWindowID: windowID, targetWindowID: windowID + 100)
        fixture.bridge.attach(host: fixture.host)
        guard case .added = await addLink(fixture) else { return XCTFail("setup link failed") }
        await fixture.bridge.test_settleProjections()
        let otherTarget = makeCandidate(windowID: windowID + 200)
        fixture.host.candidates.append(otherTarget)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1)

        let productionSignal = AgentSessionLinkCandidateReadinessSignal.onChange
        var closingValuesAtEmission: [Bool] = []
        AgentSessionLinkCandidateReadinessSignal.onChange = { sessionID in
            XCTAssertNil(sessionID)
            closingValuesAtEmission.append(window.isClosingSnapshot)
            productionSignal?(sessionID) // Exercise attach's real synchronous routing, not a test invalidator.
        }
        // Model exact lookup becoming absent without notifying the bridge ourselves.
        fixture.host.candidates.removeAll { $0.domainEndpoint == fixture.observer.domainEndpoint }
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1, "Negative control: a warm census is stale until the owner emits")
        await MainActor.run { window.beginClose() }
        try await AsyncTestWait.waitUntil("closing signal fires") { !closingValuesAtEmission.isEmpty }
        XCTAssertEqual(closingValuesAtEmission.first, true, "A pre-flip emission would re-cache the closing observer")
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 0)
        let emissionCount = closingValuesAtEmission.count
        await MainActor.run { window.beginClose() }
        await Task.yield()
        XCTAssertEqual(closingValuesAtEmission.count, emissionCount, "Repeated close does not re-emit")
    }

    func testRemovingLinkedObserverSessionInvalidatesWarmCensusBeforeBindingEndedHop() async throws {
        let host = FakeEndpointHost()
        let observer = makeCandidate(windowID: 92)
        let target = makeCandidate(windowID: 93)
        let otherTarget = makeCandidate(windowID: 94)
        let (vm, session) = await Task { @MainActor in
            let vm = AgentModeViewModel(
                testWindowID: observer.windowID,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            await vm.test_ensureRuntimeBootstrapped()
            let session = await vm.session(for: observer.tabID)
            return (vm, session)
        }.value
        _ = await vm.test_installPersistentSessionBinding(sessionID: observer.sessionID, on: session, updateWorkspaceMetadata: false)
        host.candidates = [observer, target, otherTarget]
        host.resolveCurrentCandidate = { candidate in
            candidate.domainEndpoint == observer.domainEndpoint && vm.test_session(for: observer.tabID) == nil ? nil : candidate
        }
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        guard case let .added(linkID, _) = await bridge.addMonitorLink(
            observerEndpoint: observer.domainEndpoint, targetEndpoint: target.domainEndpoint
        ) else { return XCTFail("setup link failed") }
        addTeardownBlock { @MainActor in
            let remaining = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
            if let owned = remaining.items.first(where: { $0.linkID == linkID }) {
                await bridge.revokeLink(linkID: owned.linkID, generation: owned.generation)
            }
            await bridge.test_settleProjections()
        }
        await bridge.test_settleProjections()
        let inventory = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
        let item = try XCTUnwrap(inventory.items.first { $0.linkID == linkID })
        XCTAssertEqual(bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 1)

        vm.test_runtimeHost.w25_removeSessionSync(tabID: observer.tabID) // real sessions.removeValue and didSet
        XCTAssertNil(host.agentSessionLinkCandidate(for: observer.domainEndpoint, includeLocation: false))
        // No await, manual invalidation, or catalog refresh may heal this witness.
        XCTAssertEqual(bridge.sidebarOversightSummary(for: otherTarget.domainEndpoint)?.availableObserverCount, 0)
        XCTAssertEqual(bridge.sidebarOversightSummary(for: target.domainEndpoint)?.linkedObserverCount, 1, "The stored membership has not yet been asynchronously retired")
        await bridge.revokeLink(linkID: item.linkID, generation: item.generation)
        await bridge.test_settleProjections()
    }

    func testEachObserverEligibilityAndIncarnationInputInvalidatesWarmCensus() async throws {
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        // Closing-window existence and sessions.removeValue are exercised by the boundary tests
        // above; authority membership revisions retain the existing 250-row revocation witness.
        for input in ["durable-binding", "hydration", "parentage", "mcp-control", "mcp-origin", "binding-transition", "deletion", "role-policy", "binding-incarnation", "session-identity"] {
            let fixture = makeFixture()
            let observer = fixture.observer
            let session = AgentModeViewModel.TabSession(tabID: observer.tabID)
            session.beginPersistentBindingTransition()
            try session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID, generation: XCTUnwrap(observer.persistentBindingGeneration), workspaceID: observer.workspaceID))
            let scope = AgentSessionRuntimeStore().makeScope()
            scope.replaceSessions([session.tabID: session])
            let controlIdentity = try controlWriterIdentity(for: session, scope: scope)
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let registration = await AgentRunSessionStore.register(sessionID: observer.sessionID)
            addTeardownBlock { await AgentRunSessionStore.cleanup(registration: registration) }
            func context(_ kind: AgentModelCatalog.TaskLabelKind) -> AgentModeViewModel.AgentMCPControlContext {
                .init(
                    sessionID: observer.sessionID, activationID: UUID(), writerIdentity: controlIdentity, registration: registration,
                    currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                    originatingConnectionID: nil,
                    interactionTransport: .mcp(sessionID: observer.sessionID, originatingConnectionID: nil),
                    suppressUserNotifications: true, forceAutoEditEnabled: false,
                    autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: kind, autoEditOverride: nil
                )
            }
            if input == "role-policy" { session.mcpControlContext = context(.pair) }
            fixture.host.resolveCurrentCandidate = { [self] candidate in
                guard candidate.domainEndpoint == observer.domainEndpoint else { return candidate }
                var current = makeCandidate(
                    windowID: observer.windowID, sessionID: session.activeAgentSessionID ?? observer.sessionID,
                    workspaceID: observer.workspaceID, tabID: observer.tabID,
                    persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
                    bindingTransitionGeneration: session.bindingTransitionGeneration,
                    hasLoadedPersistedState: session.hasLoadedPersistedState,
                    bindingTransitionInProgress: session.bindingTransitionInProgress,
                    isTopLevel: session.parentSessionID == nil,
                    isMCPControlled: input != "role-policy" && session.mcpControlContext != nil,
                    isMCPOriginated: session.isMCPOriginated,
                    roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(taskLabelKind: session.mcpControlContext?.taskLabelKind),
                    isDeletionInProgress: AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: observer.sessionID)
                )
                current.restorationReadiness = session.qualifiedRestorationReadiness
                return current
            }
            // For role-policy alone, mask the independently tested MCP-control predicate so a
            // task-label-only change has to invalidate the census even when control presence is equal.
            fixture.bridge.attach(host: fixture.host)
            guard case .added = await addLink(fixture) else { return XCTFail("setup failed for \(input)") }
            await fixture.bridge.test_settleProjections()
            let target = makeCandidate(windowID: 3)
            fixture.host.candidates.append(target)
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 1, input)
            var deletion: AgentSessionDeletionRegistry.AttemptToken?
            switch input {
            case "durable-binding": session.installPersistentSessionBinding(nil)
            case "hydration": session.hasLoadedPersistedState = false
            case "parentage": session.parentSessionID = UUID()
            case "mcp-control": session.mcpControlContext = context(.pair)
            case "mcp-origin": session.isMCPOriginated = true
            case "binding-transition": session.beginPersistentBindingTransition()
            case "deletion": deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: observer.sessionID)
            case "role-policy": session.mcpControlContext = context(.explore)
            case "binding-incarnation": session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID))
            default: session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: UUID()))
            }
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 0, "\(input) must invalidate synchronously, without a test-issued readiness call or async revocation")
            if let deletion {
                AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion)
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 1, "Deletion rollback must invalidate too")
            }
            await fixture.bridge.test_settleMonitorProjectionRefresh()
        }
    }

    // MARK: - Activity high-water

    func testActivityHighWaterObservedByOneSeenActionIsRetainedForEveryExactTargetObserver() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let secondOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = secondOutcome,
              let firstReference = await linkReference(fixture),
              let secondReference = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing active links") }

        XCTAssertNotEqual(firstReference, secondReference)

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: firstReference
        )
        XCTAssertEqual(markedSeen, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first?.hasUnreadActivity,
            false
        )

        // A later regressed sample cannot hide the high-water from the other observer.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .idle,
            board: .empty,
            idleForSend: true,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 50)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleMonitorProjectionRefresh()

        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.outbound.first?.lastActivityAt,
            Date(timeIntervalSince1970: 200)
        )
        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.outbound.first?.hasUnreadActivity,
            true,
            "the other exact observer must still compare its own baseline with the target high-water"
        )
    }

    // MARK: - Unread since seen

    func testSeenUsesPollAuthorization() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }
        await publishTargetActivity(fixture, status: .running, activity: 200)

        var observedOperations: [DomainAgentSessionTargetOperation] = []
        fixture.bridge.test_observeSeenAuthorizationOperation = { operation in
            observedOperations.append(operation)
        }

        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_observeSeenAuthorizationOperation = nil

        XCTAssertEqual(markedSeen, .marked)
        XCTAssertEqual(observedOperations, [.monitorPoll])
    }

    func testSeenCommitsPostValidationActivityAndDeniesAReboundTarget() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        let settledDuringValidation = Date(timeIntervalSince1970: 200)
        fixture.bridge.test_duringFinalSeenLeaseValidation = {
            fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
                sessionID: fixture.target.sessionID,
                displayName: "Build API",
                providerDisplayName: "Codex CLI",
                status: .running,
                board: .empty,
                idleForSend: false,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil,
                visibleRowCount: 1,
                lastActivityAt: settledDuringValidation
            )
            await Task.yield()
        }

        let markedSeen = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = nil
        XCTAssertEqual(markedSeen, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.lastActivityAt, settledDuringValidation)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)

        let reboundTarget = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration + 1,
            displayName: "Build API (rebound)"
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = {
            fixture.host.candidates = [fixture.observer, reboundTarget]
            await Task.yield()
        }
        let deniedAfterRebind = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        fixture.bridge.test_duringFinalSeenLeaseValidation = nil
        guard case .failed = deniedAfterRebind else {
            return XCTFail("a target rebound during final validation must deny Seen")
        }
    }

    func testUnreadBaselinesReadThenTracksStrictlyNewerActivityUntilAcknowledged() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        // The first authoritative row baselines against current activity: work the target did before
        // the user was granted oversight is not something they missed.
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        XCTAssertEqual(outboundRow(fixture)?.lastActivityAt, Date(timeIntervalSince1970: 100))

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        // Repainting an unread row is not review. Only an explicit acknowledgement clears it, which
        // is why opening or scrolling the dashboard changes nothing here.
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        let marked = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(marked, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)

        let repeated = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(repeated, .alreadySeen)

        // A regressed sample cannot re-flag activity the user already acknowledged.
        await publishTargetActivity(fixture, status: .idle, activity: 150)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        await publishTargetActivity(fixture, status: .running, activity: 300)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)
    }

    func testMarkSeenIsScopedToTheExactObserverAndReference() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let secondOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = secondOutcome,
              let firstReference = await linkReference(fixture),
              let secondReference = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing active links") }

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)
        XCTAssertEqual(outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity, true)

        let marked = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: firstReference
        )
        XCTAssertEqual(marked, .marked)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
        XCTAssertEqual(
            outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity,
            true,
            "acknowledgement is observer-local: one overseer cannot clear another's signal"
        )

        // Another observer's live reference is not a proof of this observer's grant.
        guard case .failed = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: secondReference
        ) else {
            return XCTFail("a foreign reference unexpectedly acknowledged this observer's row")
        }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture, observer: secondObserver.sessionID)?.hasUnreadActivity, true)
    }

    // MARK: - Passive status notices

    private func passiveSnapshot(
        _ fixture: Fixture,
        observer: AgentSessionLinkEndpointCandidate? = nil
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        fixture.host.publishedPassiveNoticesByEndpoint[(observer ?? fixture.observer).domainEndpoint]
    }

    private func passiveTransitions(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?
    ) -> [String] {
        snapshot?.entries.map { "\($0.fromStatus.rawValue)->\($0.toStatus.rawValue)" } ?? []
    }

    /// Collection is an always-on property of a live, eligible direct link, so there is nothing to
    /// switch on: settling the authoritative pass is the whole setup.
    private func settlePassive(_ fixture: Fixture) async {
        await fixture.bridge.test_settleMonitorProjectionRefresh()
    }

    func testFirstDirectLinkBaselinesSilentlyAndOnlyTheAuthoritativePassSamplesTransitions() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await settlePassive(fixture)

        // The observer never asked for this and the dashboard switch is a different setting entirely,
        // so it stays off while collection runs.
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )
        let baseline = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertTrue(baseline.isEnabled)
        XCTAssertTrue(baseline.isDeliverable)
        XCTAssertTrue(baseline.entries.isEmpty, "the first link is not a claim that past work is news")

        // Ordinary Idle -> Running churn is never narrated.
        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), [])

        await publishTargetActivity(fixture, status: .idle, activity: 300)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])
        let entry = try XCTUnwrap(passiveSnapshot(fixture)?.entries.first)
        XCTAssertEqual(entry.targetSessionID, fixture.target.sessionID)
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(
            entry.displayName,
            inventory.items.first?.displayName,
            "a queued notice is agent-facing, so it carries the grant's name and not a live substitute"
        )

        // The presentation-only repaint reads exactly the live status the rows do, so it is the path
        // that must not narrate: change status, repaint, and prove nothing was sampled or published.
        let publications = fixture.host.passiveNoticePublicationCount
        let settledRevision = try XCTUnwrap(passiveSnapshot(fixture)?.queueRevision)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .awaitingUser,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 400)
        )
        fixture.bridge.requestMonitorLocationRefresh(
            forExactTargetEndpoints: [fixture.target.domainEndpoint]
        )
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(outboundRow(fixture)?.status, .awaitingUser, "the repaint did render the change")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        XCTAssertEqual(passiveSnapshot(fixture)?.queueRevision, settledRevision)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])

        // The next authoritative pass observes the same change from the *unadvanced* baseline, which
        // is what proves the repaint left the reducer's state alone rather than merely staying quiet.
        // First-to-final coalescing then reports the whole still-pending interval, so the surviving
        // entry opens at `running` — where the interval began — rather than at the intermediate idle.
        await publishTargetActivity(fixture, status: .awaitingUser, activity: 400)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->waiting"])
    }

    /// An observer with no direct outbound link publishes no queue at all, so an unrelated endpoint
    /// cannot be handed one by the always-on pass.
    func testAnObserverWithNoDirectLinkGetsNoQueue() async {
        let fixture = makeFixture()
        await settlePassive(fixture)
        XCTAssertTrue(fixture.host.publishedPassiveNoticesByEndpoint.isEmpty)
    }

    func testPassiveQueueFollowsMembershipAndClearsWhenTheLastLinkGoesAway() async {
        let fixture = makeFixture()
        let secondTarget = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondTarget]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: fixture.observer.sessionID,
                  rawTargetSessionID: secondTarget.sessionID.uuidString
              ),
              let secondReference = await linkReference(fixture, target: secondTarget.sessionID),
              let firstReference = await linkReference(fixture)
        else { return XCTFail("missing active links") }

        await settlePassive(fixture)
        for target in [fixture.target, secondTarget] {
            await publishActivity(fixture, for: target, status: .running, activity: 200)
            await publishActivity(fixture, for: target, status: .idle, activity: 300)
        }
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.count, 2)
        XCTAssertEqual(
            passiveSnapshot(fixture)?.linkSetRevision,
            fixture.host.publishedPromptInventories[fixture.observer.sessionID]?.linkSetRevision,
            "a queue that cannot be matched to the current inventory can never be delivered"
        )

        let stoppedSecond = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: secondTarget.sessionID,
            linkID: secondReference.linkID,
            generation: secondReference.generation
        )
        XCTAssertEqual(stoppedSecond, .stopped)
        XCTAssertEqual(
            passiveSnapshot(fixture)?.entries.map(\.targetSessionID),
            [fixture.target.sessionID],
            "a revoked target's pending notice is pruned rather than left deliverable"
        )
        XCTAssertEqual(
            passiveSnapshot(fixture)?.linkSetRevision,
            fixture.host.publishedPromptInventories[fixture.observer.sessionID]?.linkSetRevision
        )

        // Losing the last link publishes one terminal empty snapshot and drops the reducer, so no
        // backlog can survive hidden and start narrating again when a later link is added.
        let stoppedFirst = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: fixture.target.sessionID,
            linkID: firstReference.linkID,
            generation: firstReference.generation
        )
        XCTAssertEqual(stoppedFirst, .stopped)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(passiveSnapshot(fixture)?.isEnabled, false)
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.isEmpty, true)
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // Re-adding a link restarts collection automatically, on a *fresh* queue epoch: the new
        // relationship baselines silently and then narrates its own changes rather than resuming the
        // retired queue's history.
        let retiredEpoch = passiveSnapshot(fixture)?.queueEpoch
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(passiveSnapshot(fixture)?.isEnabled, true)
        XCTAssertNotEqual(passiveSnapshot(fixture)?.queueEpoch, retiredEpoch)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), [])
        XCTAssertEqual(
            fixture.host.publishedProps[fixture.observer.sessionID]?.autoWakeOnUpdatesEnabled,
            false,
            "the persisted setting is untouched by link churn"
        )
        await publishTargetActivity(fixture, status: .running, activity: 400)
        await publishTargetActivity(fixture, status: .idle, activity: 500)
        XCTAssertEqual(
            passiveTransitions(passiveSnapshot(fixture)),
            ["running->idle"],
            "the fresh relationship collects from its own baseline"
        )
    }

    func testSparseRefreshRetiresMissingPassiveOwnerWithoutTouchingLiveSibling() async throws {
        let fixture = makeFixture()
        let sibling = makeCandidate(windowID: 3, displayName: "Live observer")
        fixture.host.candidates.append(sibling)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: sibling.domainEndpoint,
                  targetEndpoint: fixture.target.domainEndpoint
              )
        else { return XCTFail("missing active links") }
        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)
        let retired = try XCTUnwrap(passiveSnapshot(fixture))
        let receipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: retired)

        // Close an exact observer while another observer keeps the same target live. Its missing
        // candidate prevents ordinary last-link projection reconciliation from clearing the queue.
        fixture.host.candidates = [fixture.target, sibling]
        await fixture.bridge.invalidate(endpoint: fixture.observer.domainEndpoint, reason: .observerEndpointInvalidated)
        await fixture.authority.clearRecentRevocationNotices(forEndpoint: fixture.observer.domainEndpoint)
        let liveQueue = try XCTUnwrap(passiveSnapshot(fixture, observer: sibling))
        let fullReads = fixture.host.candidateReadCount
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.target.sessionID])
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "Sparse cleanup must not enumerate global candidates")
        XCTAssertEqual(passiveSnapshot(fixture, observer: sibling), liveQueue, "Unrelated live ownership and its queued edge remain intact")

        let publications = fixture.host.passiveNoticePublicationCount
        fixture.bridge.applyPassiveMonitorNoticeReceipt(receipt, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications, "A delayed receipt must find no retired reducer to republish")
        XCTAssertEqual(passiveSnapshot(fixture), retired, "Nothing may publish to the closed incarnation")
    }

    func testPassiveReceiptAppliesOncePerQueueRevisionAndRepublishesImmediately() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)

        let claimed = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(claimed.entries.count, 1)
        let receipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: claimed)
        let publications = fixture.host.passiveNoticePublicationCount

        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        let reduced = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertTrue(reduced.entries.isEmpty)
        XCTAssertGreaterThan(reduced.queueRevision, claimed.queueRevision)
        XCTAssertEqual(
            fixture.host.passiveNoticePublicationCount,
            publications + 1,
            "the reduced queue must be republished before a second natural dispatch can reclaim it"
        )

        // Duplicate delivery of the same batch, and a receipt addressed to an endpoint that holds no
        // queue, both change nothing.
        let afterAcceptancePublications = fixture.host.passiveNoticePublicationCount
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(passiveSnapshot(fixture), reduced)
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, afterAcceptancePublications, "Duplicate acceptance is not a new publication")
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertNil(fixture.host.publishedPassiveNoticesByEndpoint[fixture.target.domainEndpoint])

        // A status that changed after the batch was claimed stays owed: the stale receipt cannot
        // acknowledge an edge it never carried.
        await publishTargetActivity(fixture, status: .awaitingUser, activity: 400)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["idle->waiting"])
        fixture.bridge.applyPassiveMonitorNoticeReceipt(
            receipt,
            observerEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["idle->waiting"])
    }

    func testPassiveQueueIsScopedToTheExactObserverIncarnation() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: secondObserver.sessionID,
                  rawTargetSessionID: fixture.target.sessionID.uuidString
              )
        else { return XCTFail("missing active links") }

        await settlePassive(fixture)
        await publishTargetActivity(fixture, status: .running, activity: 200)
        await publishTargetActivity(fixture, status: .idle, activity: 300)
        XCTAssertEqual(passiveTransitions(passiveSnapshot(fixture)), ["running->idle"])
        XCTAssertEqual(
            passiveTransitions(passiveSnapshot(fixture, observer: secondObserver)),
            ["running->idle"],
            "each overseer collects on its own behalf, from its own baseline"
        )
        XCTAssertEqual(
            fixture.host.publishedProps[secondObserver.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // The tab rebinds: the retired incarnation's queue is dropped, and the replacement baselines
        // fresh rather than resuming a backlog it was never granted.
        let retiredQueue = passiveSnapshot(fixture)
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID(),
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target, secondObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: rebound.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else { return XCTFail("re-add from the replacement incarnation failed") }

        // The replacement incarnation collects on its own behalf, from its own baseline and its own
        // queue epoch. What must never happen is inheriting the retired incarnation's backlog.
        let reboundQueue = fixture.host.publishedPassiveNoticesByEndpoint[rebound.domainEndpoint]
        XCTAssertEqual(reboundQueue?.entries.isEmpty, true)
        XCTAssertNotEqual(reboundQueue?.queueEpoch, retiredQueue?.queueEpoch)
        XCTAssertEqual(
            fixture.host.publishedProps[rebound.sessionID]?.autoWakeOnUpdatesEnabled,
            false
        )

        // Nothing publishes to the *retired* endpoint again: its queue was dropped rather than left
        // paused, so a completion the replacement never subscribed to cannot reach it.
        await publishTargetActivity(fixture, status: .running, activity: 400)
        await publishTargetActivity(fixture, status: .idle, activity: 500)
        XCTAssertEqual(
            passiveSnapshot(fixture),
            retiredQueue,
            "the retired incarnation's last snapshot is the last thing it ever received"
        )
    }

    // MARK: - Auto-wake snooze routing

    /// The bridge owns routing, not policy: it re-proves the exact observer incarnation and the exact
    /// outbound link generation, then hands the decision to the live owning session.
    func testAutoWakeSnoozeMutationRoutesOnlyForTheExactCurrentObserverLinkAndTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let liveReference = await linkReference(fixture)
        let reference = try XCTUnwrap(liveReference)

        let accepted = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .set(durationSeconds: 1200),
            origin: .agent
        )
        guard case .success = accepted else {
            return XCTFail("an exact current pairing must reach the owning observer session")
        }
        XCTAssertEqual(fixture.host.snoozeMutationCalls.count, 1)
        let routed = try XCTUnwrap(fixture.host.snoozeMutationCalls.first)
        XCTAssertEqual(routed.endpoint, fixture.observer.domainEndpoint)
        XCTAssertEqual(routed.targetSessionID, fixture.target.sessionID)
        XCTAssertEqual(routed.reference, reference)
        XCTAssertEqual(routed.command, .set(durationSeconds: 1200))
        XCTAssertEqual(routed.origin, .agent)

        // A superseded generation is a different lane, and the target must be the one the reference
        // actually names.
        for stale in [
            DomainAgentSessionLinkReference(
                linkID: reference.linkID,
                generation: reference.generation &+ 1
            ),
            DomainAgentSessionLinkReference(linkID: UUID(), generation: reference.generation)
        ] {
            let refused = await fixture.bridge.mutateAutoWakeSnooze(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID,
                expectedReference: stale,
                command: .clear,
                origin: .user
            )
            XCTAssertEqual(snoozeFailure(refused), .staleReference)
        }
        let wrongTarget = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.observer.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(wrongTarget), .staleReference)

        // An in-place rebind keeps the session UUID while advancing the endpoint's generations.
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            sessionID: fixture.observer.sessionID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration &+ 1
        )
        let rebound = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: superseded,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(rebound), .observerUnavailable)

        XCTAssertEqual(
            fixture.host.snoozeMutationCalls.count,
            1,
            "every refusal is decided at the bridge; none of them reached a session"
        )
    }

    /// The read is routed under the identical fence and stays observational.
    func testAutoWakeSnoozeProjectionIsRoutedAndRefusedAfterRevocationOrFreeze() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let liveReference = await linkReference(fixture)
        let reference = try XCTUnwrap(liveReference)
        let expected = AgentSessionLinkAutoWakeSnoozeProjection(
            expiresAt: Date(timeIntervalSince1970: 2000),
            remainingSeconds: 540,
            origin: .user
        )
        fixture.host.snoozeProjectionResult = .success(expected)

        let read = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        guard case let .success(projection) = read else {
            return XCTFail("an exact current pairing must reach the owning observer session")
        }
        XCTAssertEqual(projection, expected)
        XCTAssertEqual(fixture.host.snoozeProjectionCalls.count, 1)

        // A revoked link has no current generation to speak for, in either direction.
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let afterRevocation = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(snoozeFailure(afterRevocation), .staleReference)
        let mutationAfterRevocation = await fixture.bridge.mutateAutoWakeSnooze(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference,
            command: .clear,
            origin: .user
        )
        XCTAssertEqual(snoozeFailure(mutationAfterRevocation), .staleReference)

        fixture.bridge.freezeForTermination()
        let afterFreeze = await fixture.bridge.autoWakeSnoozeProjection(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: reference
        )
        XCTAssertEqual(snoozeFailure(afterFreeze), .shuttingDown)
        XCTAssertEqual(fixture.host.snoozeProjectionCalls.count, 1)
    }

    private func snoozeFailure(
        _ result: Result<some Any, AgentSessionLinkAutoWakeSnoozeFailure>
    ) -> AgentSessionLinkAutoWakeSnoozeFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    // MARK: - Unlink and fresh-link recovery

    /// Undo restores the Auto-wake selection from the *observer's* saved set, whichever row it was
    /// offered on.
    ///
    /// An inbound Unlink is presented on the overseen session's row, and that session's projection
    /// carries its own selections rather than its observer's. Basing recovery on the invoking props
    /// would write the wrong session's set back onto the observer, so both directions resolve the
    /// observer by session ID instead.
    func testRestoringAnUndoneSelectionUnionsOntoTheObserversOwnSavedSet() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let unrelatedTarget = UUID()
        fixture.host.autoWakeTargetsByEndpoint[fixture.observer.domainEndpoint] = [unrelatedTarget]
        // Decoy: the overseen session's own selection must never become the union's base.
        let decoy = UUID()
        fixture.host.autoWakeTargetsByEndpoint[fixture.target.domainEndpoint] = [decoy]

        XCTAssertFalse(
            fixture.bridge.autoWakeTargetSelection(observerSessionID: fixture.observer.sessionID)
                .contains(fixture.target.sessionID),
            "a permanent unlink leaves the observer without this target selected"
        )

        let outcome = await fixture.bridge.restoreAutoWakeTargetSelection(
            targetSessionID: fixture.target.sessionID,
            observerSessionID: fixture.observer.sessionID
        )
        guard case .changed = outcome else {
            return XCTFail("expected the restore to change the observer's saved selection")
        }
        XCTAssertEqual(
            fixture.host.autoWakeTargetsByEndpoint[fixture.observer.domainEndpoint],
            [unrelatedTarget, fixture.target.sessionID],
            "the restore is additive against the observer's current set"
        )
        XCTAssertEqual(
            fixture.host.autoWakeTargetsByEndpoint[fixture.target.domainEndpoint],
            [decoy],
            "the overseen session's own selection is neither read as the base nor written"
        )
    }

    /// The dashboard's Undo is not a restoration API: it runs the ordinary Add with the captured
    /// session pair, so the recovered relationship is a new link that inherits nothing.
    func testUnlinkThenUndoStyleReAddCreatesAFreshLinkCarryingNoSeenState() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture),
              let oldReference = await linkReference(fixture)
        else { return XCTFail("missing active link") }

        await publishTargetActivity(fixture, status: .running, activity: 200)
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, true)

        func stop() async -> AgentMonitorStopOutcome {
            await fixture.bridge.stopMonitorLink(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID,
                linkID: oldReference.linkID,
                generation: oldReference.generation
            )
        }

        // Revocation is immediate and complete before any recovery is offered.
        let stopped = await stop()
        XCTAssertEqual(stopped, .stopped)
        XCTAssertEqual(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.isEmpty, true)
        let clearedReference = await linkReference(fixture)
        XCTAssertNil(clearedReference)

        // `.alreadyStopped` does not prove *this* action performed the removal, which is exactly why
        // the dashboard offers no recovery for it.
        let repeatedStop = await stop()
        XCTAssertEqual(repeatedStop, .alreadyStopped)

        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ), let newReference = await linkReference(fixture) else {
            return XCTFail("undo-style re-add failed")
        }
        XCTAssertNotEqual(newReference, oldReference)

        let recovered = outboundRow(fixture)
        XCTAssertEqual(
            recovered?.hasUnreadActivity,
            false,
            "a fresh link baselines current activity instead of inheriting the retired one's state"
        )
        XCTAssertEqual(recovered?.lastActivityAt, Date(timeIntervalSince1970: 200))

        // Seen addressed to the retired reference cannot reach the replacement.
        guard case .failed = await fixture.bridge.markMonitorActivitySeen(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID,
            expectedReference: oldReference
        ) else {
            return XCTFail("a retired reference unexpectedly acknowledged the replacement link")
        }
        XCTAssertEqual(outboundRow(fixture)?.hasUnreadActivity, false)
    }

    /// Regression: closing a *duplicate* incarnation's tab must not revoke the granted one's link.
    ///
    /// The `sessions` teardown hook used to escalate one removed tab to a UUID-wide
    /// `invalidateSession`, so an unrelated window closing a tab that merely reused the same session
    /// UUID revoked a grant the user had authorized elsewhere.
    func testClosingADuplicateIncarnationsTabLeavesTheGrantedLinkIntact() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window opens the same observer session UUID as its own incarnation, holding no
        // grant of its own.
        let duplicate = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]
        await fixture.bridge.test_settleProjections()

        // The duplicate's tab closes. Its endpoint is gone; the granted one is untouched.
        fixture.host.candidates = [fixture.observer, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: duplicate.windowID,
            tabID: duplicate.tabID,
            reason: .tabClosed
        )

        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "an ungranted duplicate's teardown must revoke nothing")
        let granted = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(granted.success, "the authorized incarnation still holds its grant")
    }

    /// The tab-close hook is `(window, tab)`-scoped: it revokes only that incarnation's grants.
    func testTabCloseRevokesOnlyThatWindowAndTabsIncarnation() async {
        let fixture = makeFixture()
        let otherObserver = makeCandidate(windowID: 7, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, otherObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: otherObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else { return XCTFail("second add failed") }

        // Only the first observer's tab goes away.
        fixture.host.candidates = [fixture.target, otherObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID,
            reason: .tabClosed
        )

        let survivors = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(
            survivors.items.map(\.observerSessionID),
            [otherObserver.sessionID],
            "an unrelated window's grant on the same target must survive"
        )
        let notices = await fixture.authority.recentRevocationNotices(
            forEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(notices.first?.reason, .tabClosed)
    }

    func testTargetIdentityDriftRevokesInsteadOfPublishing() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Same session ID, new binding generation: a different incarnation that must never inherit
        // the existing grant.
        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration
        )
        fixture.host.candidates = [fixture.observer, rebound]
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let observed8 = await pollState(fixture)
        XCTAssertNil(observed8)
        let observed9 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed9, 0)
    }

    // MARK: - Revocation and projections

    func testAddPublishesProjectionsAtBothEndpoints() async throws {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        XCTAssertEqual(observerProps.outbound.map(\.linkID), [linkID])
        XCTAssertEqual(observerProps.outbound.first?.displayName, "Build API")
        XCTAssertEqual(observerProps.outbound.first?.status, .idle)
        XCTAssertTrue(observerProps.inbound.isEmpty)
        XCTAssertTrue(observerProps.isOverseer)
        XCTAssertNil(observerProps.canAddReason)

        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertEqual(targetProps.inbound.map(\.linkID), [linkID])
        XCTAssertEqual(targetProps.inbound.first?.displayName, "Planning")
        XCTAssertTrue(targetProps.outbound.isEmpty)
        XCTAssertTrue(targetProps.hasInbound)
    }

    func testSidebarObserverCensusIsLinearAcross250RowsAndReusedByUnchangedRenders() async throws {
        let fixture = makeFixture()
        let observers = (0 ..< 250).map { makeCandidate(windowID: 1, displayName: "Observer \($0)") }
        let targets = (0 ..< 250).map { makeCandidate(windowID: 2, displayName: "Target \($0)") }
        fixture.host.candidates = observers + targets
        for (observer, target) in zip(observers, targets) {
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: observer.domainEndpoint, targetEndpoint: target.domainEndpoint
            ) else { return XCTFail("scale link failed") }
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let discoveryReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount
        let visits = fixture.host.boundedCandidateVisits
        for (observer, target) in zip(observers, targets) {
            let summary = try XCTUnwrap(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint))
            XCTAssertEqual(summary.availableObserverCount, 249)
            XCTAssertEqual(summary.linkedObserverCount, 1)
            XCTAssertEqual(summary.inboundObserverNames, [observer.resolvedDisplayName])
        }
        XCTAssertEqual(fixture.host.candidateReadCount, discoveryReads, "Closed rows never discover the population")
        XCTAssertEqual(fixture.host.exactCandidateReadCount - exactReads, 1000, "250 shared observer reads plus three exact reads per row, not 62,500 observer reads")
        XCTAssertEqual(fixture.host.boundedCandidateVisits - visits, 1250)
        let reusedExactReads = fixture.host.exactCandidateReadCount
        let reusedVisits = fixture.host.boundedCandidateVisits
        for _ in 0 ..< 3 {
            for target in targets {
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: target.domainEndpoint)?.availableObserverCount, 249)
            }
        }
        XCTAssertEqual(fixture.host.exactCandidateReadCount - reusedExactReads, 2250, "Unchanged renders do not rebuild the observer census")
        XCTAssertEqual(fixture.host.boundedCandidateVisits - reusedVisits, 3000)
        XCTAssertEqual(fixture.host.candidateReadCount, discoveryReads)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: observers[0].domainEndpoint)?.availableObserverCount, 249, "Semantic self is excluded even for an outbound-only row")

        let inputs = await fixture.authority.projectionInputs(forEndpoint: observers[0].domainEndpoint)
        let item = try XCTUnwrap(inputs.outbound.items.first)
        await fixture.bridge.revokeLink(linkID: item.linkID, generation: item.generation)
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[0].domainEndpoint)?.availableObserverCount, 249)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[0].domainEndpoint)?.linkedObserverCount, 0)
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: targets[1].domainEndpoint)?.availableObserverCount, 248, "A new membership revision cannot reuse the old census")
    }

    func testStatusWorkIsBoundedAndFresh() async {
        for windowCount in [3] {
            let fixture = makeFixture()
            let identity: (Int) -> UUID = { index in
                UUID(uuidString: String(format: "00000000-0000-0000-0000-%012X", index + 1))!
            }
            let candidates = (0 ..< 60).map { index in
                makeCandidate(
                    windowID: index % windowCount + 1, sessionID: identity(index),
                    workspaceID: identity(2000 + index % windowCount), tabID: identity(3000 + index),
                    persistentBindingGeneration: identity(5000 + index), displayName: "Task \(index % 7)"
                )
            }
            // Install links before the unrelated population so activation setup is not the work
            // under test. The subsequent settled topology pass sees all 60 real fake addresses.
            fixture.host.candidates = Array(candidates.prefix(50))
            for observerIndex in 0 ..< 10 {
                for lane in 0 ..< 4 {
                    let target = candidates[10 + observerIndex * 4 + lane]
                    fixture.host.laneProvenance[target.domainEndpoint] = candidates[observerIndex].sessionID
                    guard case .added = await fixture.bridge.addMonitorLink(
                        observerSessionID: candidates[observerIndex].sessionID,
                        rawTargetSessionID: target.sessionID.uuidString
                    ) else { return XCTFail("scale link failed") }
                }
            }
            fixture.host.candidates = candidates
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(fixture.host.publishedPropsByEndpoint.count, 50, "Only linked endpoints, not the 60 candidate population, are projected")
            let fullReads = fixture.host.candidateReadCount
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(fixture.host.candidateReadCount - fullReads, 2)
            let menus = Dictionary(uniqueKeysWithValues: candidates.prefix(10).map { candidate in
                (candidate.domainEndpoint, fixture.bridge.sidebarOversightSummary(for: candidate.domainEndpoint))
            })
            let reads = fixture.host.candidateReadCount
            let visits = fixture.host.boundedCandidateVisits
            for target in candidates[10 ..< 50] {
                fixture.host.snapshotOverrides[target.sessionID] = DomainAgentSessionObservationSnapshot(
                    sessionID: target.sessionID, displayName: target.displayName, providerDisplayName: "Codex CLI",
                    status: .awaitingUser, board: .empty, idleForSend: false, pendingInteractionKind: nil,
                    latestVisibleAssistantPreview: nil, visibleRowCount: 5, lastActivityAt: Date(timeIntervalSince1970: 200)
                )
                fixture.host.fireObservation(for: target.sessionID)
            }
            await fixture.bridge.test_settleTargetPublications()
            let sequence = fixture.bridge.test_sourcePublicationSequence(for: candidates[10].sessionID)
            fixture.host.fireObservation(for: candidates[10].sessionID)
            await fixture.bridge.test_settleTargetPublications()
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: candidates[10].sessionID), sequence, "Equal snapshots must not allocate sequences")
            await fixture.bridge.test_refreshStatus(sessionIDs: Set(candidates.prefix(10).map(\.sessionID)))
            XCTAssertEqual(fixture.host.candidateReadCount, reads, "No discovery at \(windowCount) windows / 40 links")
            XCTAssertLessThanOrEqual(fixture.host.boundedCandidateVisits - visits, 300, "Count underlying candidates, not just query calls")
            for observer in candidates.prefix(10) {
                let props = fixture.host.publishedPropsByEndpoint[observer.domainEndpoint]
                XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: observer.domainEndpoint), menus[observer.domainEndpoint] ?? nil)
                let inventory = fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint]
                XCTAssertEqual(inventory?.items.map(\.createdByYou), Array(repeating: true, count: 4))
                XCTAssertEqual(Set(inventory?.items.map(\.displayName) ?? []), Set(props?.outbound.map(\.displayName) ?? []))
                XCTAssertEqual(props?.outbound.map(\.status), Array(repeating: .awaitingUser, count: 4))
                XCTAssertEqual(passiveTransitions(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint]), Array(repeating: "idle->waiting", count: 4))
            }
            // Ambiguity introduced after authority awaits must remove the provenance claim.
            fixture.host.onUUIDCandidatesRead = { ids in
                if ids.contains(candidates[10].sessionID) {
                    fixture.host.candidates.append(candidates[10])
                }
            }
            await fixture.bridge.test_refreshStatus(sessionIDs: [candidates[0].sessionID])
            fixture.host.onUUIDCandidatesRead = nil
            XCTAssertEqual(fixture.host.candidateReadCount, reads)
            XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[candidates[0].domainEndpoint]?.items.first?.createdByYou, false)
        }
    }

    func testRetiredCallbackCannotSampleOrRemoveSuccessorIncludingSameEndpoint() async throws {
        for sameEndpoint in [true, false] {
            let fixture = makeFixture()
            guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
            let oldCallback = try XCTUnwrap(fixture.host.liveObservations[fixture.target.sessionID])
            let authorized = try await authorizedTarget(fixture.bridge, operation: .monitorPoll, observer: fixture.observer, target: fixture.target)
            let gate = TestReleaseFence(name: "retained originating chain")
            defer { gate.release() }
            fixture.host.duringSubagentCensus = { await gate.enterAndWait() }
            // The census retains the OLD chain across this gate. The callback must reject object
            // identity, not merely rely on weak deallocation or equality of endpoint generations.
            let census = Task { @MainActor in await fixture.bridge.refreshLaneBoardCensus(for: [authorized]) }
            guard await gate.waitUntilEntered() else { return }
            let successor = sameEndpoint ? fixture.target : makeCandidate(
                windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
                workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
                bindingTransitionGeneration: fixture.target.bindingTransitionGeneration + 1
            )
            fixture.host.candidates = [fixture.observer, successor]
            fixture.bridge.test_reinstallObservation(for: successor)
            // A missing current candidate would make an unguarded old callback remove the successor.
            fixture.host.candidates = [fixture.observer]
            let fullReads = fixture.host.candidateReadCount
            let exactReads = fixture.host.exactCandidateReadCount
            let uuidReads = fixture.host.uuidCandidateReadCount
            let samples = fixture.host.observationSnapshotCalls
            let sequence = fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID)
            oldCallback()
            XCTAssertEqual(fixture.host.candidateReadCount, fullReads)
            XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads)
            XCTAssertEqual(fixture.host.uuidCandidateReadCount, uuidReads)
            XCTAssertEqual(fixture.host.observationSnapshotCalls, samples)
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID), sequence)
            XCTAssertNotNil(fixture.host.liveObservations[successor.sessionID])
            gate.release()
            await census.value
            fixture.host.duringSubagentCensus = nil
            XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads, "An old census must not query or touch its successor either")
            fixture.host.candidates.append(successor)
            let successorSnapshots = fixture.host.observationSnapshotCalls[successor.sessionID, default: 0]
            fixture.host.fireObservation(for: successor.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            // A valid unchanged-pair publication now fans out even with nil facts. Count the actual
            // producer frame, not downstream candidate reads; stale callback/census checks above stay exact.
            XCTAssertEqual(fixture.host.observationSnapshotCalls[successor.sessionID, default: 0], successorSnapshots + 1, "The successor must retain its own observation")
            XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: successor.sessionID), (sequence ?? 0) + 1)
        }
    }

    func testCensusReadCompletesWhileTheProjectionIsSuspended() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Could not establish a link") }
        await fixture.bridge.test_settleTargetPublications()
        let target = try await authorizedTarget(fixture.bridge, operation: .monitorWait, observer: fixture.observer, target: fixture.target)
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 9, ordinaryThrough: 8)
        let gate = TestReleaseFence(name: "downstream presentation")
        fixture.bridge.test_afterPresentationSnapshot = { await gate.enterAndWait() }
        defer {
            fixture.bridge.test_afterPresentationSnapshot = nil
            gate.release()
        }
        let completed = expectation(description: "target publication releases the wait preflight")
        let census = Task {
            await fixture.bridge.refreshLaneBoardCensus(for: [target])
            completed.fulfill()
        }
        guard await gate.waitUntilEntered() else { return }
        await fulfillment(of: [completed], timeout: 3)
        gate.release()
        await census.value
    }

    func testCensusKnownAbsenceDoesNotRediscoverOrSample() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let target = try await authorizedTarget(fixture.bridge, operation: .monitorPoll, observer: fixture.observer, target: fixture.target)
        fixture.host.candidates = [fixture.observer]
        let fullReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount
        let samples = fixture.host.observationSnapshotCalls
        let sequence = fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID)
        await fixture.bridge.refreshLaneBoardCensus(for: [target])
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads + 1, "Known absence must not retry the exact lookup either")
        XCTAssertEqual(fixture.host.observationSnapshotCalls, samples)
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
        await fixture.bridge.test_settleProjections()
        let count = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(count, 0, "Actual current-chain absence still revokes the drifted grant")
    }

    func testLazyMenusMatchPureChoicesAndClosedRowsObserveAvailabilityWithoutProjection() async throws {
        let fixture = makeFixture()
        let third = makeCandidate(windowID: 3, displayName: "Planning")
        fixture.host.candidates.append(third)
        XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint), "No default before the first coherent catalog")
        await fixture.bridge.test_settleProjections()
        var observedCounts: [Int] = []
        let cancellable = NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange)
            .sink { _ in
                observedCounts.append(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint)?.availableObserverCount ?? -1)
            }
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 1)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[third.domainEndpoint])
        XCTAssertNil(fixture.host.publishedInventoriesByEndpoint[third.domainEndpoint])
        let reads = fixture.host.candidateReadCount
        let initialSummary = fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint)
        let menuResolutions = await MainActor.run {
            var count = 0
            let row = AgentSessionRow(
                title: "Third", isActive: false, isPinned: false, isMCPControlled: false, runState: .idle,
                threadDepth: 0, onSelectionGesture: { _ in .ignored }, onSelect: {}, onTogglePin: {},
                onDelete: {}, onRename: { _ in },
                resolveSidebarOversightSummary: { initialSummary },
                resolveSidebarOversightMenu: {
                    count += 1
                    return nil
                },
                sessionIDCopyAction: .init(sessionID: third.sessionID, clipboardWriter: { _ in })
            )
            _ = row.body
            return count
        }
        XCTAssertEqual(menuResolutions, 0, "Rendering may not materialize choices")
        XCTAssertEqual(fixture.host.candidateReadCount, reads, "Summary must not discover all chats")
        for candidate in fixture.host.candidates {
            let inputs = await fixture.authority.projectionInputs(forEndpoint: candidate.domainEndpoint)
            let expected = AgentSidebarOversightMenuProjection.make(target: candidate, inputs: inputs, candidates: fixture.host.candidates)
            let opened = fixture.bridge.sidebarOversightMenu(for: candidate.domainEndpoint)
            XCTAssertEqual(opened, expected)
            XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: candidate.domainEndpoint)?.availableObserverCount, opened?.availableObservers.count)
            let actualNative = try NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(XCTUnwrap(opened), busyKeys: [], actions: .init()))
            let expectedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(expected, busyKeys: [], actions: .init()))
            func nativeSignature(_ menu: NSMenu) -> [String] {
                menu.items.flatMap { item in
                    ["\(item.title)|\(item.isEnabled)|\(item.state.rawValue)|\(item.accessibilityLabel() ?? "")|\(item.accessibilityValue() ?? "")|\(item.accessibilityHelp() ?? "")"]
                        + (item.submenu.map(nativeSignature) ?? [])
                }
            }
            XCTAssertEqual(nativeSignature(actualNative), nativeSignature(expectedNative), "Mark/hover/context use this same native builder")
        }
        // Continuity diagnostics must not turn fresh, explicitly approved menu choices into a veto.
        let openedObserver = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.observer.domainEndpoint))
        let blocked = AgentSessionOversightPersistencePresentation(availability: .blocked("Persistence blocked"))
        let displayed = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID, published: nil,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring, persistence: blocked
        )
        let overlaid = openedObserver.withObserverIneligibleReason(displayed.canAddReason)
        XCTAssertEqual(overlaid.availableTargets, openedObserver.availableTargets)
        let blockedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(overlaid, busyKeys: [], actions: .init()))
        let blockedChoices = try XCTUnwrap(blockedNative.items.first { $0.title == AgentOversightUICopy.overseeNewTitle })
        let submenu = try XCTUnwrap(blockedChoices.submenu)
        XCTAssertNil(blocked.addBlockerMessage)
        let unblockedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(openedObserver, busyKeys: [], actions: .init()))
        let unblockedChoices = try XCTUnwrap(unblockedNative.items.first { $0.title == AgentOversightUICopy.overseeNewTitle }?.submenu)
        XCTAssertEqual(submenu.items.map(\.title), unblockedChoices.items.map(\.title))
        XCTAssertEqual(submenu.items.map(\.isEnabled), unblockedChoices.items.map(\.isEnabled))
        XCTAssertEqual(blockedChoices.accessibilityValue() as? String, AgentOversightUICopy.overseeMenuAccessibilityValue(overseeingCount: overlaid.linkedTargets.count, availableCount: overlaid.availableTargets.count))
        let tracked = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        let trackedNative = NSMenu.stableMenu(from: AgentSessionRow.sidebarOversightMenuItems(tracked, busyKeys: [], actions: .init()))
        let trackedTitles = trackedNative.items.map(\.title)
        let renamed = makeCandidate(
            windowID: fixture.observer.windowID, sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID, tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            displayName: "Renamed", locationLabel: "another/worktree"
        )
        fixture.host.candidates = [renamed, fixture.target, third]
        let fresh = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        XCTAssertEqual(fresh.availableObservers.first?.displayName, "Renamed")
        XCTAssertNotEqual(fresh, tracked, "The next opening is fresh, while a tracked root stays immutable")
        XCTAssertEqual(trackedNative.items.map(\.title), trackedTitles)
        let loading = makeCandidate(
            windowID: renamed.windowID, sessionID: renamed.sessionID,
            workspaceID: renamed.workspaceID, tabID: renamed.tabID,
            persistentBindingGeneration: renamed.persistentBindingGeneration,
            bindingTransitionGeneration: renamed.bindingTransitionGeneration,
            hasLoadedPersistedState: false, displayName: renamed.resolvedDisplayName,
            locationLabel: renamed.locationLabel
        )
        fixture.host.candidates = [loading, fixture.target, third]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 0, "An active but ineligible observer invalidates closed rows")
        fixture.host.candidates = [renamed, fixture.target, third]
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        XCTAssertEqual(observedCounts.last, 0, "Final outbound removal invalidates closed rows")
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[third.domainEndpoint])
        withExtendedLifetime(cancellable) {}
        // A catalog belongs to its attached host, including across an in-flight authority hop.
        let replacementHost = FakeEndpointHost()
        replacementHost.candidates = [renamed, fixture.target, third]
        fixture.bridge.test_afterPresentationSnapshot = {
            fixture.bridge.test_afterPresentationSnapshot = nil
            fixture.bridge.attach(host: replacementHost)
            XCTAssertNil(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
            XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: third.domainEndpoint))
        }
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        await fixture.bridge.test_settleProjections() // The old-host transaction is rejected.
        await fixture.bridge.test_settleProjections() // Join the replacement host's serialized pass.
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertNotNil(fixture.bridge.sidebarOversightMenu(for: third.domainEndpoint))
        XCTAssertNil(replacementHost.publishedInventoriesByEndpoint[third.domainEndpoint])
    }

    func testRefreshAbandonsPublicationsWhenFrozenAfterStatusCollection() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleCandidateAvailabilityNotifications()
        let gate = TestReleaseFence(name: "status collection completed")
        defer { gate.release() }
        fixture.bridge.test_afterMonitorProjection = { await gate.enterAndWait() }
        let refresh = Task { @MainActor in
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        }
        guard await gate.waitUntilEntered() else { return }
        fixture.bridge.freezeForTermination()
        let props = fixture.host.publishedPropsByEndpoint
        let inventories = fixture.host.publishedInventoriesByEndpoint
        let passive = fixture.host.publishedPassiveNoticesByEndpoint
        gate.release()
        await refresh.value
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint, props)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint, inventories)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint, passive)
        XCTAssertNil(fixture.bridge.sidebarOversightSummary(for: fixture.observer.domainEndpoint))
    }

    func testSparseCatalogClearsEvictedNoticesAndSerializedEqualRevisionDismissal() async throws {
        let fixture = makeFixture()
        let observers = (0 ..< 34).map { makeCandidate(windowID: 1, displayName: "Observer \($0)") }
        let targets = (0 ..< 34).map { makeCandidate(windowID: 2, displayName: "Target \($0)") }
        let survivingTarget = makeCandidate(windowID: 3, displayName: "Surviving target")
        let survivingObserver = makeCandidate(windowID: 4, displayName: "Surviving observer")
        fixture.host.candidates = observers + targets + [survivingTarget, survivingObserver]
        guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: observers[0].domainEndpoint, targetEndpoint: survivingTarget.domainEndpoint),
              case .added = await fixture.bridge.addMonitorLink(observerEndpoint: survivingObserver.domainEndpoint, targetEndpoint: targets[0].domainEndpoint)
        else { return XCTFail("surviving links setup failed") }
        for index in observers.indices {
            guard case let .added(linkID, _) = await fixture.bridge.addMonitorLink(observerEndpoint: observers[index].domainEndpoint, targetEndpoint: targets[index].domainEndpoint) else { return XCTFail("setup add failed") }
            let inventory = await fixture.authority.links(forObserverEndpoint: observers[index].domainEndpoint)
            let item = try XCTUnwrap(inventory.items.first { $0.linkID == linkID })
            await fixture.bridge.revokeLink(linkID: linkID, generation: item.generation)
        }
        let outboundOwner = observers[0].domainEndpoint
        let inboundOwner = targets[0].domainEndpoint
        let outboundInputs = await fixture.authority.projectionInputs(forEndpoint: outboundOwner)
        let inboundInputs = await fixture.authority.projectionInputs(forEndpoint: inboundOwner)
        XCTAssertEqual(outboundInputs.notices, [])
        XCTAssertEqual(inboundInputs.notices, [])
        let outboundProps = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[outboundOwner])
        let inboundProps = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[inboundOwner])
        XCTAssertEqual(outboundProps.recentNotices, [], "Eviction clears notices even while outbound membership retains the owner")
        XCTAssertEqual(inboundProps.recentNotices, [], "Inbound-only retained owners need the same clear")
        XCTAssertEqual(outboundProps.outbound.map(\.targetEndpoint), [survivingTarget.domainEndpoint])
        XCTAssertEqual(outboundProps.inbound, [])
        XCTAssertEqual(inboundProps.outbound, [])
        XCTAssertEqual(inboundProps.inbound.map(\.observerEndpoint), [survivingObserver.domainEndpoint])
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[outboundOwner], AgentSessionLinkPromptInventory(outboundInputs.outbound), "Surviving authoritative inventory and revision remain intact")
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[inboundOwner], AgentSessionLinkPromptInventory(inboundInputs.outbound))
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint[observers[1].domainEndpoint]?.recentNotices, [], "An unlinked evicted bucket still receives its final empty props")
        let endpoint = try XCTUnwrap(targets.last?.domainEndpoint)
        let revision = await fixture.authority.snapshot().authorityRevision
        fixture.bridge.test_afterPresentationSnapshot = {
            fixture.bridge.test_afterPresentationSnapshot = nil
            await fixture.authority.clearRecentRevocationNotices(forEndpoint: endpoint)
            fixture.bridge.test_enqueueProjectionRefresh(sessionIDs: [endpoint.sessionID])
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [endpoint.sessionID])
        let finalRevision = await fixture.authority.snapshot().authorityRevision
        XCTAssertEqual(finalRevision, revision, "Dismissal has no authority revision bump")
        XCTAssertEqual(fixture.host.publishedPropsByEndpoint[endpoint]?.recentNotices, [])
        let input = await fixture.authority.projectionInputs(forEndpoint: endpoint)
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[endpoint]?.linkSetRevision, input.outbound.linkSetRevision, "Final clear uses authority inventories, never UI defaults")
    }

    func testFullProjectionRefreshReadsCandidatesIndependentlyOfOpenChatCount() async {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.candidates += (0 ..< 200).map { makeCandidate(windowID: 3 + $0 % 3, displayName: "Chat \($0)") }
        let readsBefore = fixture.host.candidateReadCount
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        XCTAssertLessThan(
            fixture.host.candidateReadCount - readsBefore,
            50,
            "A full refresh must not re-read every candidate once per candidate"
        )
        XCTAssertEqual(fixture.host.publishedInventoriesByEndpoint[fixture.observer.domainEndpoint]?.items.first?.createdByYou, true)

        let duplicate = makeCandidate(windowID: 6, sessionID: fixture.target.sessionID, displayName: "Duplicate target")
        fixture.host.onUUIDCandidatesRead = { ids in
            // The fresh census runs after this observer's final authority hop.
            if ids.contains(fixture.target.sessionID) {
                fixture.host.candidates.append(duplicate)
            }
        }
        await fixture.bridge.test_settleProjections()
        fixture.host.onUUIDCandidatesRead = nil
        XCTAssertEqual(
            fixture.host.publishedInventoriesByEndpoint[fixture.observer.domainEndpoint]?.items.first?.createdByYou,
            false,
            "Pass-local presentation indexes must not supply pre-hop UUID uniqueness to prompt provenance"
        )
    }

    func testRevokeClearsBothProjectionsAndLeavesEndpointRelativeNotices() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertTrue(observerProps.outbound.isEmpty)
        XCTAssertTrue(targetProps.inbound.isEmpty)
        XCTAssertEqual(observerProps.recentNotices.first?.message, "Oversight of Build API ended: the relationship was unlinked.")
        XCTAssertEqual(
            targetProps.recentNotices.first?.message,
            "Planning no longer oversees this session: the relationship was unlinked."
        )
        let observed10 = await pollState(fixture)
        XCTAssertNil(observed10)
    }

    func testRevokedGenerationNeverResurrects() async {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)

        // A second revoke of the same generation is a no-op, and re-adding mints a new link.
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        guard case let .added(newLinkID, _) = await addLink(fixture) else { return XCTFail("re-add failed") }
        XCTAssertNotEqual(newLinkID, linkID)
        let observed11 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed11, 1)
    }

    // MARK: - Lifecycle invalidation

    func testWindowCloseRevokesLinksAndTearsDownObservation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        fixture.host.candidates = [fixture.observer]
        await fixture.bridge.invalidateWindow(fixture.target.windowID, reason: .windowClosed)

        let observed12 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed12, 0)
        let observed13 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed13, 0)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testWorkspaceSwitchRevokesOnlyThatWindowsLinks() async {
        let fixture = makeFixture()
        let thirdObserver = makeCandidate(
            windowID: 3,
            workspaceID: fixture.target.workspaceID,
            displayName: "Docs"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, thirdObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: thirdObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        // Window 1 switches away; window 3 stays on the same workspace and keeps its link.
        await fixture.bridge.invalidateWorkspace(
            fixture.observer.workspaceID,
            windowID: fixture.observer.windowID,
            reason: .workspaceSwitched
        )

        let observed14 = await pollState(fixture)
        XCTAssertNil(observed14)
        let observed15 = await pollState(fixture, observer: thirdObserver)
        XCTAssertNotNil(observed15)
    }

    func testSessionDeletionRevokesEveryIncarnation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.candidates = [fixture.observer]
        await fixture.bridge.invalidateSession(fixture.target.sessionID, reason: .sessionDeleted)
        let observed16 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed16, 0)
    }

    func testLazySweepRevokesEndpointsThatDisappearedWithoutAnEagerHook() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // No lifecycle hook fires: the observer's window simply stops reporting the endpoint.
        fixture.host.candidates = [fixture.target]
        await fixture.bridge.revalidateLiveEndpoints()

        let observed17 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed17, 0)
        let observed18 = await pollState(fixture)
        XCTAssertNil(observed18)
    }

    // MARK: - Incarnation-scoped teardown (audit issue 3)

    func testSweepingAStaleIncarnationNeverTearsDownTheNewerChainForTheSameSessionUUID() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let staleTargetEndpoint = fixture.target.domainEndpoint

        // The target rebinds in place: same session UUID, new incarnation E2. The observer re-adds,
        // so E2 owns a live chain while E1 is still remembered.
        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration &+ 1,
            displayName: "Build API"
        )
        fixture.host.candidates = [fixture.observer, rebound]
        await fixture.bridge.invalidate(endpoint: staleTargetEndpoint, reason: .targetIdentityDrift)
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }
        XCTAssertNotNil(fixture.host.liveObservations[fixture.target.sessionID])

        // A later sweep must not act on E1 at all: it was pruned on revocation, and teardown is
        // incarnation-scoped even if it had not been.
        await fixture.bridge.revalidateLiveEndpoints()

        XCTAssertNotNil(
            fixture.host.liveObservations[fixture.target.sessionID],
            "stale incarnation tore down the live chain for the same session UUID"
        )
        let state = await pollState(fixture)
        XCTAssertNotNil(state, "live link revoked by a stale incarnation sweep")
    }

    // MARK: - Snapshot dedupe (audit issue 4)

    func testIdenticalRepublicationsDoNotAdvanceChangeSequence() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)

        // Simulates the replay burst every new `@Published` subscription emits: many wakes, no state
        // change. None of them may advance `change_sequence` or wake a parked waiter.
        for _ in 0 ..< 5 {
            fixture.host.fireObservation(for: fixture.target.sessionID)
        }
        await fixture.bridge.test_settleProjections()

        let rawAfter = await pollState(fixture)
        let after = try XCTUnwrap(rawAfter)
        XCTAssertEqual(after.changeSequence, seeded.changeSequence)

        // A real change still gets through.
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "working",
            visibleRowCount: 5,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawChanged = await pollState(fixture)
        let changed = try XCTUnwrap(rawChanged)
        XCTAssertEqual(changed.snapshot.status, .running)
        XCTAssertGreaterThan(changed.changeSequence, seeded.changeSequence)
    }

    // MARK: - Observer-side binding changes (audit issue 2)

    func testLinklessPillEndpointCanCreateFirstExactLink() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        let props = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID,
            published: nil,
            currentEndpoint: fixture.observer.domainEndpoint,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring
        )
        XCTAssertTrue(props.canAdd)
        XCTAssertFalse(props.isOverseer)
        let outcome = try await fixture.bridge.addMonitorLink(
            observerEndpoint: XCTUnwrap(props.endpoint),
            targetEndpoint: fixture.target.domainEndpoint
        )
        guard case .added = outcome else { return XCTFail("First exact Add failed: \(outcome)") }
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 1)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID
        )))
    }

    func testAddIsSavedAfterRetryableWriterBusyDefersTheFirstCommit() async throws {
        let fixture = makeFixture()
        let gate = OneShotContinuityWriterBusy()
        let directory = try installLaneIntentStore(fixture, beforeCommit: { try gate.beforeCommit() })
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(gate.didFire, "The first commit must have met bounded store admission contention")
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID
        )), "A retryable writerBusy defers the save to the store's own retry; it does not lose the intent")
    }

    func testLinklessPillEndpointCapturedBeforeConsentRejectsSameSessionRebind() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        let captured = AgentModeViewModel.monitorPillProps(
            sessionID: fixture.observer.sessionID,
            published: nil,
            currentEndpoint: fixture.observer.domainEndpoint,
            eligibility: fixture.observer.eligibilityInput,
            roleAllowsOutboundMonitoring: fixture.observer.roleAllowsOutboundMonitoring
        )
        // Model a consent dialog remaining open while the same UUID gets a new incarnation.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID()
        )
        fixture.host.candidates = [rebound, fixture.target]
        let outcome = try await fixture.bridge.addMonitorLink(
            observerEndpoint: XCTUnwrap(captured.endpoint),
            targetEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertEqual(outcome, .rejected(message: AgentSessionLinkResolveFailure.rebinding.uiMessage))
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.isEmpty, "Stale consent must not leave a durable intent")
    }

    func testObserverRebindRevokesItsOutboundLink() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // The observer tab stays alive but rebinds to a different session: `sessions.didSet` sees no
        // removal, so only the binding seam can catch this.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let state = await pollState(fixture)
        XCTAssertNil(state)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.observedTargetCount, 0)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testObserverBindingGenerationChangeAloneRevokes() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Same session UUID, new persistent binding generation: a different incarnation that must not
        // inherit the grant.
        let rebound = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: UUID(),
            displayName: "Planning"
        )
        fixture.host.candidates = [rebound, fixture.target]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let state = await pollState(fixture)
        XCTAssertNil(state)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testBindingChangeInOneWindowLeavesAnotherWindowsLinkToTheSameTargetIntact() async {
        let fixture = makeFixture()
        let otherObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, otherObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: otherObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        let reboundObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            displayName: "Planning"
        )
        fixture.host.candidates = [reboundObserver, fixture.target, otherObserver]
        await fixture.bridge.invalidateBinding(
            windowID: fixture.observer.windowID,
            tabID: fixture.observer.tabID
        )

        let revoked = await pollState(fixture)
        XCTAssertNil(revoked)
        let survivor = await pollState(fixture, observer: otherObserver)
        XCTAssertNotNil(survivor, "an unrelated window's link was revoked by a binding change")
        // The target's observation must survive because an inbound link remains.
        XCTAssertNotNil(fixture.host.liveObservations[fixture.target.sessionID])
    }

    func testBindingInvalidationChecksOnlyMatchingKnownEndpoints() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let catalogReads = fixture.host.candidateReadCount
        let exactReads = fixture.host.exactCandidateReadCount

        await fixture.bridge.invalidateBinding(windowID: 99, tabID: UUID())
        XCTAssertEqual(fixture.host.candidateReadCount, catalogReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads)

        await fixture.bridge.invalidateBinding(windowID: fixture.observer.windowID, tabID: fixture.observer.tabID)
        XCTAssertEqual(fixture.host.candidateReadCount, catalogReads)
        XCTAssertEqual(fixture.host.exactCandidateReadCount, exactReads + 1)
        let state = await pollState(fixture)
        XCTAssertNotNil(state)
    }

    // MARK: - Observer rejection messages (audit issue 6)

    func testObserverLifecycleReasonsStaySpecificWhileRoleDenialStaysGeneric() async {
        let loading = makeFixture()
        loading.host.candidates = [
            makeCandidate(
                windowID: loading.observer.windowID,
                sessionID: loading.observer.sessionID,
                workspaceID: loading.observer.workspaceID,
                tabID: loading.observer.tabID,
                persistentBindingGeneration: loading.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: loading.observer.bindingTransitionGeneration,
                hasLoadedPersistedState: false
            ),
            loading.target
        ]
        let loadingOutcome = await addLink(loading)
        XCTAssertEqual(loadingOutcome, .rejected(message: AgentSessionLinkResolveFailure.loading.uiMessage))

        let rebinding = makeFixture()
        rebinding.host.candidates = [
            makeCandidate(
                windowID: rebinding.observer.windowID,
                sessionID: rebinding.observer.sessionID,
                workspaceID: rebinding.observer.workspaceID,
                tabID: rebinding.observer.tabID,
                persistentBindingGeneration: rebinding.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: rebinding.observer.bindingTransitionGeneration,
                bindingTransitionInProgress: true
            ),
            rebinding.target
        ]
        let rebindingOutcome = await addLink(rebinding)
        XCTAssertEqual(rebindingOutcome, .rejected(message: AgentSessionLinkResolveFailure.rebinding.uiMessage))

        // A child observer must not learn *why* it was refused beyond the generic role sentence.
        let child = makeFixture()
        child.host.candidates = [
            makeCandidate(
                windowID: child.observer.windowID,
                sessionID: child.observer.sessionID,
                workspaceID: child.observer.workspaceID,
                tabID: child.observer.tabID,
                persistentBindingGeneration: child.observer.persistentBindingGeneration ?? UUID(),
                bindingTransitionGeneration: child.observer.bindingTransitionGeneration,
                isTopLevel: false
            ),
            child.target
        ]
        let childOutcome = await addLink(child)
        XCTAssertEqual(childOutcome, .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason))

        // An observer with no live binding at all is indistinguishable from a role denial.
        let absent = makeFixture()
        absent.host.candidates = [absent.target]
        let absentOutcome = await addLink(absent)
        XCTAssertEqual(absentOutcome, .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason))
    }

    // MARK: - Preview

    func testResolvePreviewDoesNotGrantAnything() async {
        let fixture = makeFixture()
        let preview = fixture.bridge.resolvePreview(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString,
            existingOutboundTargetIDs: []
        )
        guard case let .success(resolved) = preview else { return XCTFail("preview failed") }
        XCTAssertEqual(resolved.displayName, "Build API")
        XCTAssertEqual(resolved.status, .idle)
        XCTAssertEqual(resolved.fullID, fixture.target.sessionID.uuidString)

        // Knowing and resolving a UUID is never authority.
        let observed19 = await pollState(fixture)
        XCTAssertNil(observed19)
        let observed20 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed20, 0)
    }

    func testPreviewReportsSelfAndDuplicateBeforeResolution() async {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: fixture.observer.sessionID.uuidString,
                existingOutboundTargetIDs: []
            ).failure,
            .selfMonitor
        )
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: fixture.target.sessionID.uuidString,
                existingOutboundTargetIDs: [fixture.target.sessionID]
            ).failure,
            .alreadyMonitoring
        )
    }

    func testPreviewReportsUnavailableStatusForAnUnresolvableTarget() async {
        let fixture = makeFixture()
        XCTAssertEqual(
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: UUID().uuidString,
                existingOutboundTargetIDs: []
            ).failure,
            .notFound
        )
    }

    // MARK: - Status projection cost

    func testMonitorRowStatusUsesTheNarrowProjectionAndNeverTheFullSnapshot() async {
        let fixture = makeFixture()
        // Three outbound rows: the old path built one full snapshot per row per refresh.
        let extraTargets = (0 ..< 2).map { makeCandidate(windowID: 10 + $0, displayName: "Target \($0)") }
        fixture.host.candidates.append(contentsOf: extraTargets)
        _ = await addLink(fixture)
        for target in extraTargets {
            _ = await fixture.bridge.addMonitorLink(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: target.sessionID.uuidString
            )
        }
        await fixture.bridge.test_settleProjections()

        let observer = fixture.observer.sessionID
        XCTAssertEqual(fixture.host.publishedProps[observer]?.outbound.count, 3)

        let snapshotsBefore = fixture.host.observationSnapshotCalls
        let statusBefore = fixture.host.statusProjectionCalls[fixture.target.sessionID] ?? 0

        await fixture.bridge.revalidateLiveEndpoints()

        // Row *rendering* still reads only the narrow projection. The authoritative pass does build
        // one observation snapshot per outbound target, because the lane sample carries the redacted
        // preview and send readiness the row knows nothing about — but it must never build more than
        // one per target per pass, and the presentation-only repaint below builds none.
        let snapshotDelta = fixture.host.observationSnapshotCalls.reduce(into: 0) { total, entry in
            total += entry.value - (snapshotsBefore[entry.key] ?? 0)
        }
        XCTAssertLessThanOrEqual(
            snapshotDelta,
            3,
            "one observation snapshot per outbound target per authoritative pass, and no more"
        )
        XCTAssertGreaterThan(
            fixture.host.statusProjectionCalls[fixture.target.sessionID] ?? 0,
            statusBefore,
            "Oversee rows must read status through the narrow projection"
        )
    }

    func testTargetPublicationStillUsesTheFullRedactedSnapshot() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let before = fixture.host.observationSnapshotCalls[fixture.target.sessionID] ?? 0

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "streaming",
            visibleRowCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 200)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        // The agent-facing path is unchanged: `poll` still receives the redacted preview.
        XCTAssertGreaterThan(fixture.host.observationSnapshotCalls[fixture.target.sessionID] ?? 0, before)
        let state = await pollState(fixture)
        XCTAssertEqual(state?.snapshot.latestVisibleAssistantPreview, "streaming")
        XCTAssertEqual(state?.snapshot.status, .running)
    }

    // MARK: - Operation-time observer capability

    /// Same endpoint incarnation, different capability: the identity check alone cannot see this.
    private func replaceObserver(
        _ fixture: Fixture,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        roleAllowsOutboundMonitoring: Bool = true,
        bindingTransitionInProgress: Bool = false
    ) {
        let mutated = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration ?? UUID(),
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        XCTAssertEqual(
            mutated.domainEndpoint,
            fixture.observer.domainEndpoint,
            "The capability change must not move the endpoint incarnation, or the test proves nothing"
        )
        fixture.host.candidates = fixture.host.candidates.map {
            $0.sessionID == fixture.observer.sessionID ? mutated : $0
        }
    }

    func testObserverCapturedByExternalMCPControlLosesItsGrantAtOperationTime() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        var authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(authorized.success)

        replaceObserver(fixture, isMCPControlled: true)

        authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        // Atomically revoked, not merely denied: a later retry must not find the grant intact.
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testRoleDeniedObserverLosesItsGrantAtOperationTime() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        replaceObserver(fixture, roleAllowsOutboundMonitoring: false)

        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorRead,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testDisqualifiedObserverIncarnationDoesNotRevokeLiveSiblingGrants() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else {
            return XCTFail("first exact observer link was not created")
        }
        let siblingObserver = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning sibling"
        )
        let siblingTarget = makeCandidate(windowID: 4, displayName: "Sibling target")
        fixture.host.candidates.append(contentsOf: [siblingObserver, siblingTarget])
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: siblingObserver.domainEndpoint,
            targetEndpoint: siblingTarget.domainEndpoint
        ) else {
            return XCTFail("sibling exact observer link was not created")
        }

        let disqualified = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        fixture.host.candidates = fixture.host.candidates.map {
            $0.domainEndpoint == fixture.observer.domainEndpoint ? disqualified : $0
        }

        let denied = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(denied.failure, .denied)
        let disqualifiedInventory = await fixture.authority.links(
            forObserverEndpoint: fixture.observer.domainEndpoint
        )
        let siblingInventory = await fixture.authority.links(
            forObserverEndpoint: siblingObserver.domainEndpoint
        )
        XCTAssertTrue(disqualifiedInventory.isEmpty)
        XCTAssertEqual(
            siblingInventory.items.map(\.targetSessionID),
            [siblingTarget.sessionID],
            "one disqualified incarnation must not revoke another exact incarnation's grants"
        )
    }

    func testTargetlessListIsAlsoReCheckedAgainstObserverCapability() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let granted = await fixture.bridge.inventory(forObserverEndpoint: fixture.observer.domainEndpoint)
        XCTAssertNotNil(granted.success)

        replaceObserver(fixture, isMCPOriginated: true)

        // `list` presents no per-target proof, so it needs its own re-check or it stays callable.
        let denied = await fixture.bridge.inventory(forObserverEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(denied.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty)
    }

    func testMomentaryObserverStateDeniesButKeepsTheGrant() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        replaceObserver(fixture, bindingTransitionInProgress: true)

        let denied = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(denied.failure, .denied)
        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertFalse(outbound.isEmpty, "A rebinding observer must not lose a healthy link")

        // Settling restores access without re-adding.
        replaceObserver(fixture)
        let restored = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(restored.success)
    }

    func testLosingOutboundCapabilityKeepsTheSessionMonitorableByOthers() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)

        // A third session monitors our observer. Being observed requires no outbound eligibility.
        let watcher = makeCandidate(windowID: 3, displayName: "Watcher")
        fixture.host.candidates.append(watcher)
        let inboundAdd = await fixture.bridge.addMonitorLink(
            observerSessionID: watcher.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        guard case .added = inboundAdd else {
            return XCTFail("Expected the watcher link to be created, got \(inboundAdd)")
        }

        replaceObserver(fixture, isMCPControlled: true)
        _ = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )

        let outbound = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(outbound.isEmpty, "Outbound oversight must end")
        let inbound = await fixture.authority.links(forTarget: fixture.observer.sessionID)
        XCTAssertEqual(
            inbound.items.map(\.observerSessionID),
            [watcher.sessionID],
            "Losing the ability to oversee must not stop the session from being overseen"
        )
    }

    // MARK: - Atomic idle-only send

    private func authorizedSendTarget(
        _ fixture: Fixture
    ) async -> AgentSessionLinkRuntimeBridge.AuthorizedTarget? {
        await fixture.bridge.authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ).success
    }

    private func delivered(
        state: DomainAgentSessionLinkDeliveryState = .runStarted,
        runState: String = "running"
    ) -> AgentSessionLinkSendTransactionOutcome {
        .delivered(AgentSessionLinkSendDelivery(
            targetItemID: UUID(),
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: state,
            resultingRunState: runState
        ))
    }

    /// The observer's live candidate supplies identity and the badge name — and nothing else.
    ///
    /// The user's exact direct grant is the delegation, so a send carries no proof about what started
    /// the caller's own turn. What must still hold is that every delivery is structurally attributed
    /// to the exact granted incarnation, which is what stops an observer from speaking anonymously.
    func testSendPassesObserverIdentityAndNameToTheTargetTransactionWithNoCallerTurnProof() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1"
        )

        guard case .receipt = outcome else {
            return XCTFail("A grant-authorized send into an idle target must deliver: \(outcome)")
        }
        let request = try XCTUnwrap(fixture.host.sendRequests.first?.request)
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.observerDisplayName, "Planning")
        XCTAssertEqual(request.message, "ship it")
        XCTAssertEqual(request.attribution.sourceSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.attribution.linkID, target.lease.linkID)
    }

    func testInFlightSendUsesItsValidatedHostAcrossAttachmentRefresh() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        fixture.host.readsLivenessAfterCommit = true
        let replacement = FakeEndpointHost()
        replacement.targetWindowIsClosing = true
        fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
            bridge.attach(host: replacement)
        }

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "continue",
            idempotencyKey: "host-refresh"
        )

        guard case .receipt = outcome else {
            return XCTFail("An unchanged exact endpoint must survive host attachment refresh: \(outcome)")
        }
        XCTAssertEqual(fixture.host.sendLivenessReadings.count, 2)
        XCTAssertTrue(fixture.host.sendLivenessReadings.allSatisfy(\.permitsDelivery))
    }

    func testActivityWriteFailureDoesNotAffectAcceptedSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("link-activity.sqlite")
        let recorder = AgentSessionLinkActivityRecorder(databaseURL: url, interval: .seconds(1))
        let fixture = makeFixture()
        fixture.bridge.installActivityRecorder(recorder)
        _ = await addLink(fixture)
        let itemID = UUID()
        fixture.host.sendOutcome = .delivered(.init(
            targetItemID: itemID,
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))
        let resolved = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolved)
        guard case let .receipt(delivery) = await fixture.bridge.send(
            target: target, message: "ship it", idempotencyKey: "recorder-first", workflowReference: nil
        ) else { return XCTFail("Expected the target's delivery receipt") }
        XCTAssertEqual(delivery.targetItemID, itemID.uuidString)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let scheduled = await recorder.scheduled
            if FileManager.default.fileExists(atPath: url.path), !scheduled { break }
            guard ContinuousClock.now < deadline else { return XCTFail("Accepted send did not flush activity") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let db = try SessionCatalogDatabase(url: url)
        let bindings: [SessionCatalogDatabase.Binding] = [.text(target.lease.linkID.uuidString)]
        let timestampQuery = "SELECT cast(last_instruction_at AS INTEGER) FROM link_activity WHERE link_id = ?"
        XCTAssertEqual(try db.integer(timestampQuery, bindings), 2000)
        try db.execute("BEGIN IMMEDIATE")
        defer { try? db.execute("ROLLBACK") }
        fixture.host.sendOutcome = .delivered(.init(
            targetItemID: UUID(),
            acceptedAt: Date(timeIntervalSince1970: 3000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))
        guard case let .receipt(second) = await fixture.bridge.send(
            target: target, message: "continue", idempotencyKey: "recorder-locked", workflowReference: nil
        ) else { return XCTFail("The target must deliver even when activity cannot be written") }
        XCTAssertEqual(second.acceptedAt.timeIntervalSince1970, 3000)
        let flushDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !recorder.hasBufferedActivity(for: target.lease.activityLink) {
            guard ContinuousClock.now < flushDeadline else { return XCTFail("Accepted send did not enqueue activity") }
            try await Task.sleep(for: .milliseconds(10))
        }
        while await recorder.scheduled {
            guard ContinuousClock.now < flushDeadline else { return XCTFail("Recorder failed to settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try db.integer(timestampQuery, bindings), 2000)
        XCTAssertEqual(fixture.host.sendRequests.count, 2)
    }

    func testDeliveredSendRetainsAStableReceiptAndReplaysItForADuplicateRetry() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let itemID = UUID()
        fixture.host.sendOutcome = .delivered(AgentSessionLinkSendDelivery(
            targetItemID: itemID,
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: .runStarted,
            resultingRunState: "running"
        ))

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(first) = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected a delivery receipt") }
        XCTAssertEqual(first.targetItemID, itemID.uuidString)
        XCTAssertEqual(first.deliveryState, .runStarted)
        XCTAssertFalse(first.duplicate)

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case let .receipt(replay) = await fixture.bridge.send(
            target: retryTarget,
            message: "ship it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, first.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A duplicate retry must never reach the target transaction again"
        )
    }

    func testSetModelValidatesOriginalLeaseInsideHostHopWithoutCandidateSweep() async throws {
        for revokeBeforeFence in [true, false] {
            let fixture = makeFixture()
            _ = await addLink(fixture)
            let resolved = await fixture.bridge.authorizeTarget(
                operation: .monitorSetModel, observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            let target = try XCTUnwrap(resolved.success)
            let referenceValue = await linkReference(fixture)
            let reference = try XCTUnwrap(referenceValue)
            let revoke: () async -> Void = {
                _ = await fixture.authority.revoke(linkID: reference.linkID, generation: reference.generation, reason: .userRequested)
            }
            if revokeBeforeFence {
                fixture.host.beforeModelFence = revoke
            } else {
                fixture.host.afterModelFence = revoke
            }
            let reads = fixture.host.candidateReadCount
            let result = await fixture.bridge.setModel(target: target, modelID: "claudeCode:test")
            if revokeBeforeFence {
                guard case .blocked(.linkRevoked) = result else { return XCTFail("Original lease must fail at final host hop") }
            } else {
                guard case .accepted = result else { return XCTFail("Already-authorized synchronous commit must settle") }
            }
            XCTAssertEqual(fixture.host.modelMutationCount, revokeBeforeFence ? 0 : 1)
            XCTAssertEqual(fixture.host.candidateReadCount, reads, "set_model must use exact memory lookups, not sweep endpoints")
        }
    }

    func testSetModelPostFenceEndpointReplacementCannotMutate() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolved = await fixture.bridge.authorizeTarget(
            operation: .monitorSetModel, observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(resolved.success)
        fixture.host.afterModelFence = { fixture.host.candidates.removeAll { $0.sessionID == fixture.target.sessionID } }
        guard case .blocked(.endpointInvalidated) = await fixture.bridge.setModel(target: target, modelID: "claudeCode:test") else {
            return XCTFail("Endpoint lost during the final hop must fail closed")
        }
        XCTAssertEqual(fixture.host.modelMutationCount, 0)
    }

    // MARK: - Compaction

    private func authorizedCompactTarget(
        _ fixture: Fixture
    ) async -> AgentSessionLinkRuntimeBridge.AuthorizedTarget? {
        await fixture.bridge.authorizeTarget(
            operation: .monitorCompact,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ).success
    }

    func testCompactionIsAuthorizedByTheSendGrantAndCarriesExactObserverAttribution() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.compactOutcome = delivered()

        let resolved = await authorizedCompactTarget(fixture)
        let target = try XCTUnwrap(resolved, "the send_when_idle grant authorizes compact")
        XCTAssertEqual(target.lease.capability, .sendWhenIdle)
        guard case .receipt = await fixture.bridge.compact(target: target, idempotencyKey: "compact-1") else {
            return XCTFail("Expected an accepted compaction receipt")
        }
        let request = try XCTUnwrap(fixture.host.compactRequests.first?.1)
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(request.observerDisplayName, "Planning")
        XCTAssertEqual(request.attribution.linkID, target.lease.linkID)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty, "A compaction is never routed as a message")
    }

    func testCompactionRetriesReplayTheReceiptAndSendKeysNeverDoubleAsCompactKeys() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.compactOutcome = delivered()
        fixture.host.sendOutcome = delivered()

        let first = await authorizedCompactTarget(fixture)
        guard case let .receipt(receipt) = try await fixture.bridge.compact(
            target: XCTUnwrap(first),
            idempotencyKey: "compact-1"
        ) else { return XCTFail("Expected a receipt") }
        let retry = await authorizedCompactTarget(fixture)
        guard case let .receipt(replay) = try await fixture.bridge.compact(
            target: XCTUnwrap(retry),
            idempotencyKey: "compact-1"
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, receipt.targetItemID)
        XCTAssertEqual(fixture.host.compactRequests.count, 1, "A duplicate retry never reaches the target again")

        let sendTarget = await authorizedSendTarget(fixture)
        _ = try await fixture.bridge.send(target: XCTUnwrap(sendTarget), message: "hello", idempotencyKey: "shared-key")
        let compactTarget = await authorizedCompactTarget(fixture)
        let conflict = try await fixture.bridge.compact(target: XCTUnwrap(compactTarget), idempotencyKey: "shared-key")
        XCTAssertEqual(conflict, .rejected(.idempotencyConflict))
        XCTAssertEqual(fixture.host.compactRequests.count, 1)
    }

    func testSameKeyWithDifferentTextConflictsAndDeliversNothing() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        _ = await fixture.bridge.send(target: target, message: "first", idempotencyKey: "key-1")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let conflict = await fixture.bridge.send(
            target: retryTarget,
            message: "second",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(conflict, .rejected(.idempotencyConflict))
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A conflicting key must deliver neither the new nor the old payload"
        )
    }

    func testIntentionallyRepeatedMessageIsDeliverableUnderANewKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        for key in ["key-1", "key-2"] {
            let resolvedTarget = await authorizedSendTarget(fixture)
            let target = try XCTUnwrap(resolvedTarget)
            guard case .receipt = await fixture.bridge.send(
                target: target,
                message: "status?",
                idempotencyKey: key
            ) else { return XCTFail("Expected \(key) to deliver") }
        }
        XCTAssertEqual(fixture.host.sendRequests.count, 2)
    }

    /// Revocation that wins the commit fence must leave the target untouched. The fake host runs the
    /// real fence, so this exercises the same ordering production uses.
    func testManualRevocationBeforeTheCommitFenceCancelsWithoutMutatingTheTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        fixture.host.sendOutcome = delivered()
        fixture.host.invokesSendCommit = true
        // Revoke inside the reservation-to-commit window: the fence, not the pre-reservation lease
        // check, has to be what refuses.
        fixture.host.beforeSendCommit = { [authority = fixture.authority] in
            _ = await authority.revoke(
                linkID: reference.linkID,
                generation: reference.generation,
                reason: .userRequested
            )
        }

        let outcome = await fixture.bridge.send(
            target: target,
            message: "too late",
            idempotencyKey: "key-1"
        )

        XCTAssertEqual(outcome, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "A send cancelled at the fence must retain no receipt to replay."
        )
    }

    /// Winning the fence lets an already-authorized send settle even though Stop follows, and the
    /// stored receipt survives only as long as its generation can still be referenced.
    func testCommitBeforeManualRevocationSettlesExactlyOnce() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        fixture.host.sendOutcome = delivered()

        guard case .receipt = await fixture.bridge.send(
            target: target,
            message: "in time",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the committed send to settle") }

        _ = await fixture.authority.revoke(
            linkID: reference.linkID,
            generation: reference.generation,
            reason: .userRequested
        )
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "Revocation releases the ledger slots owned by that generation"
        )
    }

    /// A refusal must not burn the key: the observer fixes the target's state and retries.
    func testBlockedSendReleasesTheReservationSoTheSameKeyCanRetry() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = .blocked(.targetNotIdle)

        let resolvedBusyTarget = await authorizedSendTarget(fixture)
        let busyTarget = try XCTUnwrap(resolvedBusyTarget)
        let busyOutcome = await fixture.bridge.send(
            target: busyTarget,
            message: "now?",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(busyOutcome, .blocked(.targetNotIdle))
        let inFlight = await fixture.authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, 0, "A refused send must not hold a ledger slot")

        fixture.host.sendOutcome = delivered()
        let resolvedIdleTarget = await authorizedSendTarget(fixture)
        let idleTarget = try XCTUnwrap(resolvedIdleTarget)
        guard case .receipt = await fixture.bridge.send(
            target: idleTarget,
            message: "now?",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the retry to deliver") }
    }

    /// A run start that fails after durable persistence keeps the row and reports the state, so the
    /// observer polls instead of re-delivering.
    func testRunStartFailureAfterDurableAcceptanceStillProducesAStableReceipt() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered(state: .runStartFailed, runState: "failed")

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(receipt) = await fixture.bridge.send(
            target: target,
            message: "go",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected a receipt") }
        XCTAssertEqual(receipt.deliveryState, .runStartFailed)
        XCTAssertEqual(receipt.resultingRunState, "failed")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let replayOutcome = await fixture.bridge.send(
            target: retryTarget,
            message: "go",
            idempotencyKey: "key-1"
        )
        guard case let .receipt(replay) = replayOutcome else {
            return XCTFail("Expected the stored run_start_failed receipt to replay")
        }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.deliveryState, .runStartFailed)
        XCTAssertEqual(fixture.host.sendRequests.count, 1)
    }

    // MARK: - Stop

    func testInFlightStopUsesItsValidatedHostAcrossAttachmentRefresh() async throws {
        enum Scenario: CaseIterable {
            case stable, swapped, detachedAfterCommit, missingAtEntry, closing, rebound
        }
        for scenario in Scenario.allCases {
            let fixture = makeFixture()
            defer { fixture.host.afterSendCommit = nil }
            _ = await addLink(fixture)
            fixture.host.stopResult = .stopped
            let runID = UUID()
            fixture.host.currentStopRunID = runID
            let authorized = await fixture.bridge.authorizeTarget(
                operation: .monitorStop,
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            let target = try XCTUnwrap(authorized.success)
            let replacement = FakeEndpointHost()
            replacement.targetWindowIsClosing = true
            switch scenario {
            case .stable:
                break
            case .swapped:
                fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
                    bridge.attach(host: replacement)
                }
            case .detachedAfterCommit:
                fixture.host.afterSendCommit = { [bridge = fixture.bridge] in
                    // The bridge's weak attachment becomes nil when this temporary host dies.
                    bridge.attach(host: FakeEndpointHost())
                }
            case .missingAtEntry:
                fixture.bridge.attach(host: FakeEndpointHost())
            case .closing:
                fixture.host.afterSendCommit = { fixture.host.targetWindowIsClosing = true }
            case .rebound:
                fixture.host.afterSendCommit = {
                    fixture.host.candidates.removeAll { $0.domainEndpoint == fixture.target.domainEndpoint }
                }
            }

            let outcome = await fixture.bridge.stop(target: target, idempotencyKey: "host-refresh")
            switch scenario {
            case .stable, .swapped, .detachedAfterCommit:
                guard case let .receipt(receipt) = outcome else {
                    XCTFail("\(scenario): unchanged exact endpoints must survive attachment refresh: \(outcome)")
                    continue
                }
                XCTAssertEqual(receipt.result, .stopped, "\(scenario)")
                XCTAssertEqual(fixture.host.stoppedRunIDs, [runID], "\(scenario)")
                XCTAssertEqual(fixture.host.stopLivenessReadings.count, 2, "\(scenario)")
                XCTAssertTrue(fixture.host.stopLivenessReadings.allSatisfy(\.permitsDelivery), "\(scenario)")
            case .missingAtEntry:
                XCTAssertEqual(outcome, .rejected(.denied))
                XCTAssertTrue(fixture.host.stopRequests.isEmpty)
                XCTAssertTrue(fixture.host.stoppedRunIDs.isEmpty)
            case .closing, .rebound:
                XCTAssertEqual(outcome, .blocked(.endpointInvalidated), "\(scenario)")
                XCTAssertEqual(fixture.host.stopLivenessReadings.count, 2, "\(scenario)")
                XCTAssertTrue(fixture.host.stoppedRunIDs.isEmpty, "\(scenario)")
            }
            XCTAssertTrue(replacement.stopRequests.isEmpty, "Never retarget Stop to the new attachment")
        }
    }

    func testStopUsesOneTargetInvocationPerKeyAndReplaysStoredReceipt() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let first = await fixture.bridge.stop(target: target, idempotencyKey: "stop-once")
        guard case let .receipt(receipt) = first else { return XCTFail("expected Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        let replay = await fixture.bridge.stop(target: target, idempotencyKey: "stop-once")
        guard case let .receipt(duplicate) = replay else { return XCTFail("expected duplicate receipt") }
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(duplicate.requestID, receipt.requestID)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        XCTAssertEqual(fixture.host.stopRequests.first?.1.observerDisplayName, "Planning")
    }

    func testTimedOutStopReceiptCannotRetargetASuccessorRunOnDuplicateKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.stopResult = .stopped
        fixture.host.stopTeardownCompleted = false
        let firstRunID = UUID()
        fixture.host.currentStopRunID = firstRunID
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        guard case let .receipt(first) = await fixture.bridge.stop(
            target: target, idempotencyKey: "teardown-timeout"
        ) else { return XCTFail("expected timeout receipt") }
        XCTAssertEqual(first.result, .stopped)
        XCTAssertEqual(first.teardownCompleted, false)

        // The same endpoint now owns another run; replay must not invoke the host again.
        let successorRunID = UUID()
        fixture.host.currentStopRunID = successorRunID
        fixture.host.stopTeardownCompleted = true
        guard case let .receipt(replay) = await fixture.bridge.stop(
            target: target, idempotencyKey: "teardown-timeout"
        ) else { return XCTFail("expected retained receipt") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.requestID, first.requestID)
        XCTAssertEqual(replay.teardownCompleted, false)
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
        XCTAssertEqual(fixture.host.stoppedRunIDs, [firstRunID])
        XCTAssertNotEqual(fixture.host.stoppedRunIDs.last, successorRunID)
    }

    func testStopRevokedBeforeAuthorityFenceNeverMutatesTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        fixture.host.beforeSendCommit = {
            _ = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: reference
            )
        }
        let result = await fixture.bridge.stop(target: target, idempotencyKey: "revoked-stop")
        XCTAssertEqual(result, .blocked(.linkRevoked))
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
    }

    func testStopRevokedAfterAuthorityFenceStillSettlesAdmittedRequest() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        let target = try XCTUnwrap(authorized.success)
        let currentReference = await linkReference(fixture)
        let reference = try XCTUnwrap(currentReference)
        fixture.host.afterSendCommit = {
            _ = await fixture.authority.revoke(
                linkID: reference.linkID,
                generation: reference.generation,
                reason: .userRequested
            )
        }
        let result = await fixture.bridge.stop(target: target, idempotencyKey: "revoke-after-fence")
        guard case let .receipt(receipt) = result else { return XCTFail("committed Stop should finish") }
        XCTAssertEqual(receipt.result, .notRunning)
        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.committed])
        XCTAssertEqual(fixture.host.stopRequests.count, 1)
    }

    func testIdleStopImmediatelyWithdrawsQueuedInboundSend() async throws {
        let tabID = UUID()
        let (viewModel, workspaceManager, session) = await Task { @MainActor in
            let viewModel = AgentModeViewModel(
                testWindowID: 92,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let workspaceManager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
                on: viewModel, tabID: tabID, name: "Idle Stop target"
            )
            let session = await viewModel.session(for: tabID)
            return (viewModel, workspaceManager, session)
        }.value
        defer { withExtendedLifetime(workspaceManager) {} }
        session.selectedAgent = .claudeCode
        let sessionID = try await installRestoredFixtureBinding(session, in: viewModel)
        let rawTarget = await MainActor.run {
            viewModel.agentSessionLinkCandidate(
                tabID: tabID, sessionID: sessionID, tabName: "Target", isWindowClosing: false
            )
        }
        let target = try XCTUnwrap(rawTarget)
        let observer = makeCandidate(windowID: 91, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.test_linkExecution
        host.routeStopToInteractionRuntime = true
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        addTeardownBlock { @MainActor in
            WindowStatesManager.shared.attachAgentSessionLinkBridge()
        }
        let fixture = Fixture(
            authority: AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority,
            host: host, bridge: bridge, observer: observer, target: target,
            advertisement: ToolAdvertisementRecorder()
        )
        guard case .added = await addLink(fixture) else { return XCTFail("Expected exact link") }
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        let pendingBeforeStop = await pendingSend(fixture)
        XCTAssertNotNil(pendingBeforeStop?.pending)

        let authorized = await bridge.authorizeTarget(
            operation: .monitorStop,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        )
        let stopTarget = try XCTUnwrap(authorized.success)
        guard case let .receipt(receipt) = await bridge.stop(
            target: stopTarget, idempotencyKey: "idle-stop-withdraw"
        ) else { return XCTFail("Expected idle Stop receipt") }
        XCTAssertEqual(receipt.result, .notRunning)
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "Idle Stop must withdraw the queued send before returning")
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.targetStopped))
        XCTAssertEqual(host.sendRequests.count, 1, "Stop must not dispatch queued text")
    }

    // MARK: - Per-message workflow

    /// The ledger has to answer before a workflow is looked up, which is what lets a retry stay
    /// idempotent across a workflow the user renamed or deleted in between.
    ///
    /// Proved through the conflict branch on purpose: the second call names a workflow that cannot
    /// resolve, so `idempotency_conflict` rather than a workflow error is only possible if the digest
    /// was compared first.
    func testWorkflowSelectorBelongsToTheDeliveryIdentityAndIsComparedBeforeResolution() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case .receipt = await fixture.bridge.send(
            target: target,
            message: "ship it",
            idempotencyKey: "key-1",
            workflowReference: nil
        ) else { return XCTFail("Expected the plain send to deliver") }

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        let conflict = await fixture.bridge.send(
            target: retryTarget,
            message: "ship it",
            idempotencyKey: "key-1",
            workflowReference: .name("A workflow that does not exist \(UUID().uuidString)")
        )

        XCTAssertEqual(
            conflict,
            .rejected(.idempotencyConflict),
            "Same key and text under a different workflow is a different payload, not a retry"
        )
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A conflicting key must deliver neither payload"
        )
    }

    /// A workflow that stops existing after delivery must not turn a legitimate retry into an error:
    /// the stored receipt is replayed without any lookup at all.
    func testDuplicateRetryReplaysWithoutResolvingAWorkflowThatIsGone() async throws {
        let wasHidden = await MainActor.run {
            let store = AgentWorkflowStore.shared
            let wasHidden = store.isBuiltInHidden(.deepPlan)
            store.setBuiltInVisibility(.deepPlan, isVisible: true)
            return wasHidden
        }
        addTeardownBlock { @MainActor in
            AgentWorkflowStore.shared.setBuiltInVisibility(.deepPlan, isVisible: !wasHidden)
        }

        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()
        let reference = AgentWorkflowReference.name(AgentWorkflow.deepPlan.displayName)
        XCTAssertNotNil(reference.resolved(), "precondition: the workflow resolves before delivery")

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(first) = await fixture.bridge.send(
            target: target,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: reference
        ) else { return XCTFail("Expected the workflow send to deliver") }
        XCTAssertFalse(first.duplicate)
        XCTAssertEqual(
            fixture.host.sendRequests.first?.request.workflow,
            AgentWorkflow.deepPlan.definition,
            "The resolved one-shot workflow must reach the target transaction"
        )

        // The workflow disappears between the delivery and the retry.
        await MainActor.run {
            AgentWorkflowStore.shared.setBuiltInVisibility(.deepPlan, isVisible: false)
        }
        XCTAssertNil(reference.resolved(), "precondition: the workflow no longer resolves")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case let .receipt(replay) = await fixture.bridge.send(
            target: retryTarget,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: reference
        ) else { return XCTFail("Expected the stored receipt to replay") }
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.targetItemID, first.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "A duplicate retry must never reach the target transaction again"
        )
    }

    /// A workflow nothing answers to is a caller mistake: nothing is delivered, nothing is staged,
    /// and the key stays free for a corrected retry.
    func testUnresolvableWorkflowRefusesWithoutTouchingTheTargetOrBurningTheKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        fixture.host.sendOutcome = delivered()

        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        let outcome = await fixture.bridge.send(
            target: target,
            message: "plan it",
            idempotencyKey: "key-1",
            workflowReference: .id("missing-workflow")
        )

        XCTAssertEqual(outcome, .workflowUnavailable(reference: "missing-workflow"))
        XCTAssertTrue(fixture.host.sendRequests.isEmpty, "Nothing may reach the target transaction")
        let inFlight = await fixture.authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, 0, "The abandoned reservation must not hold a ledger slot")

        let resolvedRetryTarget = await authorizedSendTarget(fixture)
        let retryTarget = try XCTUnwrap(resolvedRetryTarget)
        guard case .receipt = await fixture.bridge.send(
            target: retryTarget,
            message: "plan it",
            idempotencyKey: "key-1"
        ) else { return XCTFail("Expected the corrected retry to deliver under the same key") }
    }

    // MARK: - One pending send per link generation

    /// The queue slot as this observer's own `poll` would report it.
    private func pendingSend(
        _ fixture: Fixture
    ) async -> AgentSessionLinkPendingSendProjection? {
        guard let target = await authorizedSendTarget(fixture) else { return nil }
        return fixture.bridge.pendingSendProjection(for: target.lease)
    }

    /// Lets the bridge's detached drain tasks run.
    ///
    /// Drains are deliberately event-driven and detached — a readiness publication *schedules* one
    /// rather than awaiting it, which is what keeps the design free of timers — so a test has to give
    /// those tasks a turn. Condition-based and bounded rather than a sleep, so it returns the instant
    /// the state settles and cannot pass by waiting long enough.
    private func settleDrains(until condition: @AgentSessionActor () async -> Bool) async {
        for _ in 0 ..< 500 {
            if await condition() {
                return
            }
            await Task.yield()
        }
    }

    /// Mutable capture for a hook that runs inside the send transaction.
    private final class QueueOutcomeBox {
        var value: AgentSessionLinkRuntimeBridge.QueueOutcome?
    }

    private func queueSend(
        _ fixture: Fixture,
        message: String = "ship it",
        key: String = "key-1",
        workflowReference: AgentWorkflowReference? = nil,
        replacePending: Bool = false
    ) async -> AgentSessionLinkRuntimeBridge.QueueOutcome? {
        guard let target = await authorizedSendTarget(fixture) else { return nil }
        return await fixture.bridge.queueSend(
            target: target,
            message: message,
            idempotencyKey: key,
            workflowReference: workflowReference,
            replacePending: replacePending
        )
    }

    /// Models a target that refuses before the authorization fence.
    ///
    /// This is the ordinary busy case, and the fence placement is the point: the real transaction
    /// evaluates readiness at admission and returns long before it commits anything, so the entry is
    /// still cancellable and parks for the next readiness event.
    private func stageBusyTarget(_ fixture: Fixture) {
        fixture.host.invokesSendCommit = false
        fixture.host.sendOutcome = .blocked(.targetNotIdle)
    }

    /// Models a target that accepts, including the commit fence the cancellation cutoff hangs off.
    private func stageReadyTarget(_ fixture: Fixture) {
        fixture.host.invokesSendCommit = true
        fixture.host.sendOutcome = delivered()
    }

    /// `when_sendable` is not a second delivery mechanism: a target that is already ready takes the
    /// message through the ordinary send path, in the same call, with the ordinary receipt.
    func testQueuedSendDeliversImmediatelyWhenTheTargetAlreadyAcceptsIt() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)

        let outcome = await queueSend(fixture)

        guard case let .send(.receipt(receipt)) = outcome else {
            return XCTFail("Expected an immediate delivery, got \(String(describing: outcome))")
        }
        XCTAssertFalse(receipt.duplicate)
        XCTAssertEqual(fixture.host.sendRequests.count, 1)
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "A delivered message must leave nothing queued")
        XCTAssertEqual(
            projection?.lastResult?.outcome,
            .delivered(receipt),
            "The terminal outcome stays readable through poll until the next queue mutation"
        )
    }

    func testTheSenderLearnsThatAnAcceptedMessageWasTakenBack() async throws {
        let fixture = makeFixture()
        fixture.bridge.attach(host: fixture.host)
        addTeardownBlock { await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() } }
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        let maybeTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(maybeTarget)
        guard case let .receipt(dropped) = await fixture.bridge.send(target: target, message: "first", idempotencyKey: "key-1") else {
            return XCTFail("Expected a receipt")
        }
        fixture.host.sendOutcome = delivered()
        guard case let .receipt(kept) = await fixture.bridge.send(target: target, message: "second", idempotencyKey: "key-2") else {
            return XCTFail("Expected a receipt")
        }
        XCTAssertNotEqual(dropped.targetItemID, kept.targetItemID)

        // A local message taken back belongs to no link.
        await fixture.bridge.reportMessageTakenBack(UUID())
        var projection = await pendingSend(fixture)
        XCTAssertNil(projection?.lastResult)

        try AgentSessionLinkInvalidationSink.messageTakenBack?(XCTUnwrap(UUID(uuidString: dropped.targetItemID)))
        await settleDrains { await self.pendingSend(fixture)?.lastResult != nil }
        projection = await pendingSend(fixture)
        let fields = try AgentSessionLinkResponseRenderer.pendingSendFields(XCTUnwrap(projection), targetSessionID: fixture.target.sessionID)
        XCTAssertEqual(fields["last_pending_send_result"], .object([
            "result": .string("steer_not_accepted"),
            "session_id": .string(fixture.target.sessionID.uuidString),
            "delivered": .bool(false),
            "retryable": .bool(false),
            "detail": .string("Not delivered. Other messages you sent around the same time may also have been dropped. Check the session before resending with a new idempotency_key."),
            "idempotency_key": .string("key-1"),
            "settled_at": .string(AgentMCPToolHelpers.timestamp(Date(timeIntervalSince1970: 1000)))
        ]))

        let requests = fixture.host.sendRequests.count
        let replay = await fixture.bridge.send(target: target, message: "first", idempotencyKey: "key-1")
        XCTAssertEqual(replay, .receipt(dropped.markedDuplicate()), "The old key keeps its receipt")
        XCTAssertEqual(fixture.host.sendRequests.count, requests, "The old key sends nothing")
        guard case let .receipt(again) = await fixture.bridge.send(target: target, message: "first", idempotencyKey: "key-3") else {
            return XCTFail("Expected a new key to send")
        }
        XCTAssertFalse(again.duplicate)
    }

    private func withdrawFullAccess(_ fixture: Fixture, restore: Bool) {
        let scopes = fixture.bridge.delegationScopes
        scopes.isGlobalAutoApproveEnabled = { false }
        scopes.reconcileGlobalAutoApprove()
        if restore {
            scopes.isGlobalAutoApproveEnabled = { true }
            // Reissue actual elevation, not just the setting: a capability-only check would pass.
            XCTAssertTrue(scopes.authorization.elevatesLinkCapabilities(observerSessionID: fixture.observer.sessionID))
        }
    }

    func testVersion1ManagedFramingCannotBorrowRestoredFullAccessAtCommit() async {
        for drained in [false, true] {
            let fixture = makeFixture()
            let observer = fixture.observer.domainEndpoint
            let target = fixture.target.domainEndpoint
            guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
                observer: observer, target: target, capabilities: DomainAgentSessionLinkCapability.version1
            ), case .activated = await fixture.authority.activateLink(
                reservation: reservation, initialSnapshot: fixture.host.agentSessionLinkObservationSnapshot(for: fixture.target),
                sourcePublicationSequence: 1
            ) else { return XCTFail("Expected a restricted link") }

            // Send itself is native. A separate Manage authorization supplies only the framing proof.
            fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { true }
            guard case .success = await fixture.bridge.authorizeTarget(
                operation: .monitorSteer, observerEndpoint: observer, targetSessionID: target.sessionID,
                allowLinkEstablishment: false
            ), let send = await authorizedSendTarget(fixture) else { return XCTFail("Expected elevated Manage and native send") }
            XCTAssertEqual(send.lease.capability, .sendWhenIdle)
            if drained {
                stageBusyTarget(fixture)
                let queued = await queueSend(fixture)
                XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
                XCTAssertTrue(fixture.bridge.hasPendingSend(on: send.lease.reference))
            }
            stageReadyTarget(fixture)
            defer { fixture.host.beforeSendCommit = nil }
            fixture.host.beforeSendCommit = {
                fixture.host.beforeSendCommit = nil
                self.withdrawFullAccess(fixture, restore: true)
            }
            if drained {
                fixture.bridge.notePendingSendReadiness(forTargetSession: target.sessionID)
                await settleDrains { !fixture.bridge.hasPendingSend(on: send.lease.reference) }
                XCTAssertFalse(fixture.bridge.hasPendingSend(on: send.lease.reference))
                let projection = fixture.bridge.pendingSendProjection(for: send.lease)
                XCTAssertEqual(projection.lastResult?.outcome, .failed(.managementRevoked))
            } else {
                let result = await fixture.bridge.send(target: send, message: "ship it", idempotencyKey: "key-1")
                XCTAssertEqual(result, .blocked(.managementRevoked))
            }
            XCTAssertEqual(fixture.host.sendRequests.last?.request.framing, .management)
            XCTAssertEqual(fixture.host.sendCommitOutcomes, [.managementRevoked])
            let ledger = await fixture.authority.snapshot()
            XCTAssertEqual(ledger.inFlightSendCount, 0)
            XCTAssertEqual(ledger.retainedSendOutcomeCount, 0)

            // A fresh reservation can use the new elevation or send ordinary coordination without it.
            if !drained { withdrawFullAccess(fixture, restore: false) }
            guard case let .receipt(receipt) = await fixture.bridge.send(
                target: send, message: "ship it", idempotencyKey: "key-1"
            ) else { return XCTFail("The refused key must remain reusable") }
            XCTAssertFalse(receipt.duplicate)
            XCTAssertEqual(fixture.host.sendRequests.last?.request.framing, drained ? .management : .coordination)
            XCTAssertEqual(fixture.host.sendCommitOutcomes, [.managementRevoked, .committed])
        }
    }

    func testQueuedObserveSendCannotBorrowRestoredFullAccessAtIdleOrCommit() async throws {
        for withdrawAtCommit in [false, true] {
            let fixture = makeFixture()
            try await installTypedFixture(fixture, level: .observe)
            fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { true }
            stageBusyTarget(fixture)
            let queued = await queueSend(fixture)
            XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
            let reference = await linkReference(fixture)
            let original = try XCTUnwrap(reference)
            XCTAssertTrue(fixture.bridge.hasPendingSend(on: original))
            XCTAssertEqual(fixture.host.sendRequests.count, 1, "Only the initial busy probe")

            if withdrawAtCommit {
                fixture.host.beforeSendCommit = {
                    fixture.host.beforeSendCommit = nil
                    self.withdrawFullAccess(fixture, restore: true)
                }
            } else {
                withdrawFullAccess(fixture, restore: true)
            }
            stageReadyTarget(fixture)
            fixture.bridge.notePendingSendReadiness(forTargetSession: fixture.target.sessionID)
            await settleDrains { !fixture.bridge.hasPendingSend(on: original) }
            XCTAssertFalse(fixture.bridge.hasPendingSend(on: original))
            XCTAssertEqual(fixture.host.sendRequests.count, withdrawAtCommit ? 2 : 1)
            XCTAssertEqual(fixture.host.sendCommitOutcomes.count, withdrawAtCommit ? 1 : 0)
            XCTAssertFalse(fixture.host.sendCommitOutcomes.contains(.committed))
            let ledger = await fixture.authority.snapshot()
            XCTAssertEqual(ledger.inFlightSendCount, 0)
            XCTAssertEqual(ledger.retainedSendOutcomeCount, 0)

            guard case let .send(.receipt(receipt)) = await queueSend(fixture) else {
                return XCTFail("A fresh request can reuse the unspent key under the new grant")
            }
            XCTAssertFalse(receipt.duplicate)
            XCTAssertEqual(fixture.host.sendCommitOutcomes.last, .committed)
            let current = await linkReference(fixture)
            XCTAssertEqual(current, original)
        }
    }

    func testReadOnlySubscriptionSettlesQueuedSendWithoutSpendingTheKey() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        fixture.host.sendOutcome = .blocked(.targetSubscriptionReadOnly)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = .init(
            sessionID: fixture.target.sessionID,
            displayName: fixture.target.displayName,
            providerDisplayName: "Codex CLI",
            status: .idle,
            board: .init(
                runOutcome: .none, failureReason: nil,
                sendBlockers: [AgentSessionLinkSendFailure.targetSubscriptionReadOnly.rawValue],
                subagentRunning: 0, subagentFinished: 0
            ),
            idleForSend: false, pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
            visibleRowCount: 1, lastActivityAt: Date(timeIntervalSince1970: 2000)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await settleDrains { await self.pendingSend(fixture)?.lastResult != nil }
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.targetSubscriptionReadOnly))
        let ledger = await fixture.authority.snapshot()
        XCTAssertEqual(ledger.inFlightSendCount, 0)
        XCTAssertEqual(ledger.retainedSendOutcomeCount, 0)

        stageReadyTarget(fixture)
        await publishTargetActivity(fixture, status: .idle, activity: 2001)
        guard case let .send(.receipt(receipt)) = await queueSend(fixture) else {
            return XCTFail("A refused key may be used after the target becomes writable")
        }
        XCTAssertFalse(receipt.duplicate)
    }

    func testMissingStartStopFenceRejectsQueuedSendBeforeAdmission() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        fixture.host.providesStartStopFence = false

        let outcome = await queueSend(fixture)
        XCTAssertEqual(outcome, .send(.blocked(.endpointStopFence)))
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
    }

    func testQueuedClaimFailureRemainsVisibleAfterDeferredDrain() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        fixture.host.invokesSendCommit = true
        fixture.host.sendOutcome = .blocked(.endpointClaim)
        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains { await (self.pendingSend(fixture))?.lastResult != nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.endpointClaim))
        XCTAssertEqual(fixture.host.sendCommitOutcomes.last, .committed)
    }

    func testStopWithdrawalRetainsTargetStoppedOnlyForTheExactTargetEndpoint() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID()
        ).domainEndpoint
        XCTAssertTrue(fixture.bridge.withdrawCancellableInboundPendingSends(to: rebound))
        let wrongEndpointProjection = await pendingSend(fixture)
        XCTAssertNotNil(wrongEndpointProjection?.pending)

        XCTAssertTrue(fixture.bridge.withdrawCancellableInboundPendingSends(
            to: fixture.target.domainEndpoint
        ))
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .failed(.targetStopped))
        XCTAssertEqual(fixture.host.sendRequests.count, 1, "Stop never re-dispatches queued text")
    }

    /// The field case: the target is busy, so the message waits and lands on the next readiness
    /// publication rather than on a retry loop.
    func testBusyTargetHoldsOneEntryAndDeliversOnTheNextReadinessPublication() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)

        let queued = await queueSend(fixture, message: "review the diff")
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        let queuedProjection = await pendingSend(fixture)
        let pending = try XCTUnwrap(queuedProjection?.pending)
        XCTAssertEqual(pending.idempotencyKey, "key-1")
        XCTAssertEqual(pending.messagePreview, "review the diff")
        XCTAssertEqual(pending.queuedAt, Date(timeIntervalSince1970: 1000))
        XCTAssertNil(queuedProjection?.lastResult)

        // Nothing is retried until the target actually reports it can take the message.
        stageReadyTarget(fixture)
        XCTAssertEqual(fixture.host.sendRequests.count, 1, "No polling between events")

        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        // The host records entry before the asynchronous commit and receipt publication finish.
        await settleDrains { await self.pendingSend(fixture)?.lastResult != nil }
        let projection = await pendingSend(fixture)

        XCTAssertNil(projection?.pending, "The entry must be consumed by the delivery")
        guard case .delivered = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Expected the retained outcome to be the delivery receipt")
        }
        XCTAssertEqual(projection?.lastResult?.idempotencyKey, "key-1")
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "Exactly one redelivery attempt, triggered by the readiness publication"
        )
        XCTAssertEqual(fixture.host.sendRequests.last?.request.message, "review the diff")
    }

    /// Queue admission is decided by the grant and the slot, not by what started the caller's turn.
    ///
    /// The exact granted observer incarnation is still required — a drifted one may not install an
    /// entry — but there is no caller-origin predicate left for admission to consult.
    func testQueueAdmissionIsGrantAuthorizedWithoutAnyCallerTurnProof() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)

        let outcome = await queueSend(fixture)

        XCTAssertEqual(outcome, .queued(replaced: false, duplicate: false))
        let projection = await pendingSend(fixture)
        XCTAssertNotNil(projection?.pending)
    }

    /// A queued entry freezes identity, payload, and workflow — and captures no observer-turn state.
    ///
    /// The drain therefore has nothing about the caller to recapture or compare, and a message the
    /// user asked for cannot be refused merely because of when the target happened to free up.
    func testQueuedDeliveryCapturesNoObserverTurnStateAndDrainsOnReadiness() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let queued = await queueSend(fixture)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))

        stageReadyTarget(fixture)
        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains {
            guard !fixture.host.sendRequests.isEmpty else { return false }
            return await self.pendingSend(fixture)?.pending == nil
        }

        let delivered = try? XCTUnwrap(fixture.host.sendRequests.last?.request)
        XCTAssertEqual(delivered?.observerEndpoint, fixture.observer.domainEndpoint)
        XCTAssertEqual(delivered?.message, "ship it")
        let drained = await pendingSend(fixture)
        XCTAssertNil(drained?.pending)
    }

    /// One slot, and a second key has to say so explicitly.
    func testSecondKeyNeedsReplacePendingAndReplacementSwapsTheEntryAtomically() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let first = await queueSend(fixture, message: "first", key: "key-1")
        XCTAssertEqual(first, .queued(replaced: false, duplicate: false))

        let occupied = await queueSend(fixture, message: "second", key: "key-2")
        XCTAssertEqual(
            occupied,
            .result(.pendingSendExists),
            "A different key must not silently displace the message already queued"
        )
        let unchanged = await pendingSend(fixture)
        XCTAssertEqual(unchanged?.pending?.idempotencyKey, "key-1")

        let replaced = await queueSend(
            fixture,
            message: "second",
            key: "key-2",
            replacePending: true
        )
        XCTAssertEqual(replaced, .queued(replaced: true, duplicate: false))
        let projection = await pendingSend(fixture)
        let pending = try XCTUnwrap(projection?.pending)
        XCTAssertEqual(pending.idempotencyKey, "key-2")
        XCTAssertEqual(pending.messagePreview, "second")
    }

    /// Same key, same payload is a retry of the entry that already exists; same key, different
    /// payload is a conflict that queues neither.
    func testSameKeyReplaysAndADifferentPayloadUnderThatKeyConflicts() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "first", key: "key-1")

        let replay = await queueSend(fixture, message: "first", key: "key-1")
        XCTAssertEqual(replay, .queued(replaced: false, duplicate: true))
        let conflict = await queueSend(fixture, message: "changed", key: "key-1")
        XCTAssertEqual(conflict, .send(.rejected(.idempotencyConflict)))
        let projection = await pendingSend(fixture)
        let pending = try XCTUnwrap(projection?.pending)
        XCTAssertEqual(
            pending.messagePreview,
            "first",
            "A conflicting call must leave the queued message exactly as it was"
        )
    }

    /// A same-key retry must not re-resolve anything: the entry already holds the workflow it was
    /// admitted with, and a user who renamed that template in the meantime has not changed the
    /// instruction they authorized.
    func testIdempotentQueueRetryDoesNotReResolveAWorkflowThatIsGone() async {
        let wasHidden = await MainActor.run {
            let store = AgentWorkflowStore.shared
            let wasHidden = store.isBuiltInHidden(.deepPlan)
            store.setBuiltInVisibility(.deepPlan, isVisible: true)
            return wasHidden
        }
        addTeardownBlock { @MainActor in
            AgentWorkflowStore.shared.setBuiltInVisibility(.deepPlan, isVisible: !wasHidden)
        }

        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let reference = AgentWorkflowReference.name(AgentWorkflow.deepPlan.displayName)
        let queued = await queueSend(fixture, workflowReference: reference)
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        let admitted = await pendingSend(fixture)
        XCTAssertEqual(
            admitted?.pending?.workflow,
            AgentWorkflow.deepPlan.definition,
            "Admission resolves the workflow once and freezes it"
        )

        await MainActor.run {
            AgentWorkflowStore.shared.setBuiltInVisibility(.deepPlan, isVisible: false)
        }
        XCTAssertNil(reference.resolved(), "precondition: the workflow no longer resolves")

        let retry = await queueSend(fixture, workflowReference: reference)
        XCTAssertEqual(retry, .queued(replaced: false, duplicate: true))
        let afterRetry = await pendingSend(fixture)
        XCTAssertEqual(afterRetry?.pending?.workflow, AgentWorkflow.deepPlan.definition)
    }

    /// A replacement is validated in full before it is installed, so a bad one is a no-op rather than
    /// a way to silently drop the message the user already queued.
    func testFailedReplacementLeavesTheOriginalEntryUntouched() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "first", key: "key-1")

        let outcome = await queueSend(
            fixture,
            message: "second",
            key: "key-2",
            workflowReference: .id("missing-workflow"),
            replacePending: true
        )

        XCTAssertEqual(outcome, .send(.workflowUnavailable(reference: "missing-workflow")))
        let original = await pendingSend(fixture)
        fixture.host.routeToolSupport = .none
        let refusal = await queueSend(
            fixture,
            message: "replacement",
            key: "key-3",
            workflowReference: .id(AgentWorkflow.review.canonicalID),
            replacePending: true
        )
        XCTAssertEqual(refusal, .send(.blocked(.workflowUnavailable)))
        fixture.host.routeToolSupport = .unrestricted
        fixture.host.workflowSessionPolicy = .init(isParented: true)
        let parentedRefusal = await queueSend(
            fixture,
            message: "parented replacement",
            key: "key-4",
            workflowReference: .id(AgentWorkflow.refactor.canonicalID),
            replacePending: true
        )
        XCTAssertEqual(parentedRefusal, .send(.blocked(.workflowUnavailable)))
        let projection = await pendingSend(fixture)
        let pending = try XCTUnwrap(projection?.pending)
        XCTAssertEqual(pending.idempotencyKey, "key-1")
        XCTAssertEqual(pending.messagePreview, "first")
        XCTAssertEqual(pending.revision, original?.pending?.revision)
        stageReadyTarget(fixture)
        guard case let .send(.receipt(delivered)) = await queueSend(fixture, message: "first", key: "key-1"),
              case let .send(.receipt(replayed)) = await queueSend(fixture, message: "first", key: "key-1")
        else { return XCTFail("Expected delivery and replay of the original instruction") }
        XCTAssertEqual(fixture.host.sendRequests.last?.request.message, "first")
        XCTAssertTrue(replayed.duplicate)
        XCTAssertEqual(delivered.targetItemID, replayed.targetItemID)
    }

    func testCancelMatchesTheCurrentEntryByKey() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)

        let resolvedEmptyTarget = await authorizedSendTarget(fixture)
        let emptyTarget = try XCTUnwrap(resolvedEmptyTarget)
        let notPending = await fixture.bridge.cancelPendingSend(
            target: emptyTarget,
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(notPending, .result(.notPending))

        _ = await queueSend(fixture, key: "key-1")
        let resolvedStaleTarget = await authorizedSendTarget(fixture)
        let staleTarget = try XCTUnwrap(resolvedStaleTarget)
        let mismatch = await fixture.bridge.cancelPendingSend(
            target: staleTarget,
            idempotencyKey: "key-0"
        )
        XCTAssertEqual(
            mismatch,
            .result(.pendingSendMismatch),
            "A stale cancel must not remove a message it does not name"
        )
        let survived = await pendingSend(fixture)
        XCTAssertNotNil(survived?.pending)

        let resolvedCancelTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedCancelTarget)
        let cancelled = await fixture.bridge.cancelPendingSend(
            target: target,
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(cancelled, .result(.cancelled))
        let afterCancel = await pendingSend(fixture)
        XCTAssertNil(afterCancel?.pending)
        XCTAssertTrue(fixture.host.sendRequests.count <= 1, "Cancelling delivers nothing")
    }

    /// Cancelling is a queue mutation under the same grant, so it needs the exact granted incarnation
    /// and the exact key — and nothing about the caller's own turn.
    ///
    /// A drifted or duplicate observer incarnation is still refused; that fence is what stops another
    /// live copy of the same session UUID from discarding a queue it never held the lease for.
    func testCancelIsGrantAuthorizedButStillRequiresTheExactObserverIncarnation() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, key: "key-1")

        let resolvedCancelTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedCancelTarget)

        // Cancelling under the grant succeeds with no condition on the caller's own turn, and it is
        // still purely a queue mutation: the cancel itself reaches no target transaction. (Admission
        // already made one refused drain attempt against the busy target; the cancel adds none.)
        let attemptsBeforeCancel = fixture.host.sendRequests.count
        let cancelled = await fixture.bridge.cancelPendingSend(target: target, idempotencyKey: "key-1")
        XCTAssertEqual(cancelled, .result(.cancelled))
        let afterCancel = await pendingSend(fixture)
        XCTAssertNil(afterCancel?.pending)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            attemptsBeforeCancel,
            "A cancel must deliver nothing"
        )

        // A drifted observer incarnation is still refused: the exact granted identity remains the
        // fence, and it invalidates the grant rather than mutating a queue it never held.
        _ = await queueSend(fixture, key: "key-2")
        let resolvedAgainTarget = await authorizedSendTarget(fixture)
        let resolvedAgain = try XCTUnwrap(resolvedAgainTarget)
        fixture.host.candidates = [fixture.target]
        let refused = await fixture.bridge.cancelPendingSend(
            target: resolvedAgain,
            idempotencyKey: "key-2"
        )
        XCTAssertEqual(refused, .send(.rejected(.denied)))
    }

    /// Before the cutoff, a cancel wins outright: the delivery unwinds with no transcript mutation at
    /// all, exactly as a manual revocation in the same window does.
    func testCancelBeforeTheCommitCutoffStopsTheDeliveryEntirely() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self, let target = await authorizedSendTarget(fixture) else { return }
            _ = await fixture.bridge.cancelPendingSend(target: target, idempotencyKey: "key-1")
        }

        let outcome = await queueSend(fixture, key: "key-1")

        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.linkRevoked])
        XCTAssertEqual(
            outcome,
            .send(.rejected(.denied)),
            "The entry the caller asked about no longer exists"
        )
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "A delivery stopped before the fence must retain no receipt"
        )
    }

    /// After the cutoff, a cancel is answered truthfully rather than optimistically, and the delivery
    /// settles on its own terms.
    func testCancelAfterTheCommitCutoffReportsTooLateAndTheDeliverySettles() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageReadyTarget(fixture)
        let cancelOutcome = QueueOutcomeBox()
        fixture.host.afterSendCommit = { [weak self] in
            guard let self, let target = await authorizedSendTarget(fixture) else { return }
            cancelOutcome.value = await fixture.bridge.cancelPendingSend(
                target: target,
                idempotencyKey: "key-1"
            )
        }

        let outcome = await queueSend(fixture, key: "key-1")

        XCTAssertEqual(fixture.host.sendCommitOutcomes, [.committed])
        XCTAssertEqual(cancelOutcome.value, .result(.tooLate))
        guard case .send(.receipt) = outcome else {
            return XCTFail("The committed delivery must still settle, got \(String(describing: outcome))")
        }
        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        guard case .delivered = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Settlement owns the result once the cutoff is crossed")
        }
    }

    /// A queued message belongs to the exact grant that admitted it. Stopping oversight ends it, and
    /// re-adding the same pair starts empty rather than inheriting authority the user removed.
    func testUnlinkDiscardsTheEntryAndReAddingTheSamePairStartsEmpty() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, key: "key-1")
        let queued = await pendingSend(fixture)
        XCTAssertNotNil(queued?.pending)

        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        _ = await addLink(fixture)

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "A re-added pair must not inherit a queued message")
        XCTAssertNil(projection?.lastResult, "Nor the outcome the previous generation retained")
        stageReadyTarget(fixture)
        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains { fixture.host.sendRequests.count > 1 }
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "Nothing may be delivered against the new generation"
        )
    }

    /// Queued sends are pre-authorization for a delivery the user is not present for, so quitting
    /// ends them rather than carrying them across a relaunch.
    func testTerminationFreezeDiscardsQueuedSends() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, key: "key-1")
        let queued = await pendingSend(fixture)
        XCTAssertNotNil(queued?.pending)
        let resolvedCancelTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedCancelTarget)

        fixture.bridge.freezeForTermination()

        let afterFreeze = await pendingSend(fixture)
        XCTAssertNil(afterFreeze?.pending)
        let refused = await fixture.bridge.queueSend(
            target: target,
            message: "ship it",
            idempotencyKey: "key-2",
            workflowReference: nil,
            replacePending: false
        )
        XCTAssertEqual(refused, .send(.rejected(.shuttingDown)))
    }

    /// A rejection the drain can never resolve ends the entry with a retained, non-retryable outcome
    /// rather than parking it forever against something that can only be re-rejected.
    func testAKeyTakenByAConflictingImmediateSendEndsTheQueuedEntryTruthfully() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "queued text", key: "key-1")

        // An immediate send spends the same key on different text, so the ledger permanently holds a
        // receipt whose payload identity the queued entry can never match.
        stageReadyTarget(fixture)
        let resolvedImmediateTarget = await authorizedSendTarget(fixture)
        let immediate = try XCTUnwrap(resolvedImmediateTarget)
        guard case .receipt = await fixture.bridge.send(
            target: immediate,
            message: "different text",
            idempotencyKey: "key-1"
        ) else { return XCTFail("precondition: the immediate send must deliver") }

        await publishTargetActivity(fixture, status: .idle, activity: 2000)
        await settleDrains { await self.pendingSend(fixture)?.pending == nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending)
        XCTAssertEqual(projection?.lastResult?.outcome, .rejected(.idempotencyConflict))
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "The queued text must never be delivered under a key that means something else"
        )
    }

    /// Settlement — not readiness — is what releases an entry parked behind an in-flight send.
    ///
    /// Nothing about the *target* changes while another send under the same key settles, so no
    /// readiness publication is coming to retrigger this drain. Without the ledger's own settlement
    /// trigger the entry would wait forever behind a send that already finished.
    func testAnEntryParkedBehindAnInFlightSendUnderItsKeyDrainsWhenThatSendSettles() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        _ = await queueSend(fixture, message: "review the diff", key: "key-1")
        let admittedParkReason = await pendingSend(fixture)?.pending?.parkReason
        XCTAssertEqual(
            admittedParkReason,
            .targetReadiness,
            "precondition: a busy target parks the entry on the readiness event"
        )

        // An immediate retry of the very same delivery holds the ledger key the queued entry drains
        // under. From inside that reservation window the key is genuinely in flight, so the drain
        // this readiness publication schedules must park on the send rather than fail the entry.
        stageReadyTarget(fixture)
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self else { return }
            await publishTargetActivity(fixture, status: .idle, activity: 2000)
            await settleDrains {
                await self.pendingSend(fixture)?.pending?.parkReason == .sendInProgress
            }
        }

        let resolvedTarget = await authorizedSendTarget(fixture)
        let immediate = try XCTUnwrap(resolvedTarget)
        guard case let .receipt(receipt) = await fixture.bridge.send(
            target: immediate,
            message: "review the diff",
            idempotencyKey: "key-1"
        ) else { return XCTFail("precondition: the immediate send must deliver") }
        XCTAssertFalse(receipt.duplicate)

        await settleDrains { await self.pendingSend(fixture)?.pending == nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(
            projection?.pending,
            "The settlement trigger must release an entry no readiness event would have retried"
        )
        XCTAssertEqual(projection?.lastResult?.idempotencyKey, "key-1")
        guard case let .delivered(settled) = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Expected the parked entry to settle on the delivery that overtook it")
        }
        XCTAssertTrue(settled.duplicate, "The queued text already landed under this key")
        XCTAssertEqual(settled.targetItemID, receipt.targetItemID)
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "The parked entry must not reach the target transaction a second time"
        )
    }

    // MARK: Mid-drain trigger fence

    /// Mutable capture for the entry state a hook observes from inside the drain.
    private final class MissedTriggerBox {
        var value: Set<AgentSessionLinkPendingSend.ParkReason>?
    }

    /// The readiness edge a drain races is the only one its park will ever wait for.
    ///
    /// A drain reads the target once, at its start, and decides how to park several awaits later. A
    /// publication that lands inside that window finds an entry that is not `.pending`, so it has
    /// nothing to schedule — and with no timer and no polling behind the queue, dropping it strands
    /// the message for good.
    func testAReadinessEdgeThatLandsMidDrainIsNotLostByThePark() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self else { return }
            // The re-drain the fence owes must find a target that now accepts the message.
            fixture.host.beforeSendCommit = { [weak self] in self?.stageReadyTarget(fixture) }
            // The target reports it is ready while this drain is already `.draining`.
            await publishTargetActivity(fixture, status: .idle, activity: 2000)
        }

        let queued = await queueSend(fixture, message: "review the diff", key: "key-1")

        XCTAssertEqual(
            queued,
            .queued(replaced: false, duplicate: false),
            "precondition: the drain that raced the edge still parked the entry"
        )
        await settleDrains { await self.pendingSend(fixture)?.pending == nil }

        let projection = await pendingSend(fixture)
        XCTAssertNil(projection?.pending, "the edge that landed mid-drain must still be consumed")
        guard case .delivered = try XCTUnwrap(projection?.lastResult?.outcome) else {
            return XCTFail("Expected the re-drain to deliver the queued message")
        }
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            2,
            "exactly one re-drain, caused by the edge the first drain raced — not a retry loop"
        )
        XCTAssertEqual(fixture.host.sendRequests.last?.request.message, "review the diff")
    }

    /// A settlement that lands mid-drain is captured on the same fence, and releases only a park it
    /// actually frees.
    ///
    /// Both halves matter. The capture is what stops an entry parked on the ledger from waiting for a
    /// slot that was freed while it was suspended; the reason match is what stops a drain's own
    /// settlement from re-driving every other draining entry, which would be a livelock rather than a
    /// fence. This also covers the reservation the workflow-unavailable path releases: it stages no
    /// target work at all, so the trigger it fires is the only evidence it settled the ledger.
    func testASettlementEdgeThatLandsMidDrainIsRecordedAndReleasesOnlyAMatchingPark() async {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        stageBusyTarget(fixture)
        let recorded = MissedTriggerBox()
        fixture.host.beforeSendCommit = { [weak self] in
            guard let self else { return }
            fixture.host.beforeSendCommit = nil
            guard let target = await authorizedSendTarget(fixture) else { return }
            // A second key reserves and releases a ledger slot on this link while the queued entry is
            // `.draining`, without ever reaching the target transaction.
            let unavailable = await fixture.bridge.send(
                target: target,
                message: "unrelated",
                idempotencyKey: "key-2",
                workflowReference: .id("missing-workflow")
            )
            XCTAssertEqual(unavailable, .workflowUnavailable(reference: "missing-workflow"))
            recorded.value = await pendingSend(fixture)?.pending?.missedDrainTriggers
        }

        let queued = await queueSend(fixture, message: "review the diff", key: "key-1")

        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        XCTAssertEqual(
            recorded.value,
            [.sendInProgress, .ledgerSaturated],
            "a reservation released on this link must be recorded, not dropped, on a draining entry"
        )
        let projection = await pendingSend(fixture)
        XCTAssertEqual(projection?.pending?.parkReason, .targetReadiness)
        XCTAssertEqual(
            projection?.pending?.missedDrainTriggers,
            [],
            "the record is spent by the park it raced, whether or not it released it"
        )
        await settleDrains { fixture.host.sendRequests.count > 1 }
        XCTAssertEqual(
            fixture.host.sendRequests.count,
            1,
            "a settlement must not re-drive an entry that is waiting on target readiness"
        )
    }

    /// The fence's own rule, including the ledger interleavings the transaction stack cannot stage:
    /// a park only re-drives itself when the exact edge it is waiting for already passed.
    func testMidDrainTriggerRecordReleasesOnlyTheParkItMatchesAndIsSpentEitherWay() async {
        var entry = slotEntry(key: "a", digest: "d1", phase: .pending)
        let otherLink = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)

        func note(settledOn settled: DomainAgentSessionLinkReference) {
            entry.beginDrainWindow()
            XCTAssertEqual(entry.phase, .draining)
            entry.noteMissedDrainTriggers(AgentSessionLinkPendingSend.parkReasonsReleased(
                bySendSettlementOn: settled,
                forEntryOn: entry.reference
            ))
        }

        // Same-link settlement: releases this link's in-flight-send park and the authority-wide one.
        note(settledOn: entry.reference)
        XCTAssertTrue(entry.park(reason: .ledgerSaturated))
        XCTAssertEqual(entry.phase, .pending)
        XCTAssertEqual(entry.parkReason, .ledgerSaturated)
        XCTAssertTrue(entry.missedDrainTriggers.isEmpty, "the record is consumed by the park that used it")
        note(settledOn: entry.reference)
        XCTAssertTrue(entry.park(reason: .sendInProgress))

        // The same edge against a park it does not free: the readiness publication this entry now
        // waits for has not happened yet and will be delivered normally.
        note(settledOn: entry.reference)
        XCTAssertFalse(entry.park(reason: .targetReadiness))
        XCTAssertTrue(entry.missedDrainTriggers.isEmpty, "a record that releases nothing is still spent")

        // Another link's settlement frees an authority-wide slot but not this link's in-flight send.
        note(settledOn: otherLink)
        XCTAssertFalse(entry.park(reason: .sendInProgress))
        note(settledOn: otherLink)
        XCTAssertTrue(entry.park(reason: .ledgerSaturated))

        // Readiness is the one trigger that is not park-reason specific: proof the target moved is
        // worth re-evaluating whatever the entry parked on.
        for reason in [
            AgentSessionLinkPendingSend.ParkReason.targetReadiness,
            .sendInProgress,
            .ledgerSaturated
        ] {
            entry.beginDrainWindow()
            entry.noteMissedDrainTriggers(
                AgentSessionLinkPendingSend.parkReasonsReleasedByTargetReadiness
            )
            XCTAssertTrue(entry.park(reason: reason))
        }
    }

    // MARK: Slot arbitration

    private func slotEntry(key: String, digest: String, phase: AgentSessionLinkPendingSend.Phase) -> AgentSessionLinkPendingSend {
        let targetEndpoint = makeCandidate(windowID: 2).domainEndpoint
        return AgentSessionLinkPendingSend(
            revision: UUID(),
            lease: .init(
                leaseID: UUID(), runtimeID: UUID(), runtimeGeneration: 1,
                linkID: UUID(), linkGeneration: 1, capability: .sendWhenIdle,
                observer: makeCandidate(windowID: 1).domainEndpoint, target: targetEndpoint,
                issuedAt: Date(timeIntervalSince1970: 1000)
            ),
            message: "queued",
            idempotencyKey: key,
            requestDigest: digest,
            workflow: nil,
            queuedAt: Date(timeIntervalSince1970: 1000),
            phase: phase
        )
    }

    func testPendingSendMatchesOnlyItsCapturedTargetIncarnation() async {
        let entry = slotEntry(key: "k", digest: "d", phase: .pending)
        let exact = entry.targetEndpoint
        let rebound = makeCandidate(
            windowID: exact.windowID,
            sessionID: exact.sessionID,
            workspaceID: exact.workspaceID,
            tabID: exact.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: exact.bindingTransitionGeneration
        ).domainEndpoint
        XCTAssertTrue(entry.addresses(exact))
        XCTAssertFalse(entry.addresses(rebound), "A reused session UUID cannot inherit a queued send")
    }

    /// The arbitration runs twice per admission — once before anything is resolved and again after
    /// those awaits — so it has to be one rule rather than two approximations of one.
    func testSlotArbitrationCoversEveryAdmissionCase() async {
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: nil,
                idempotencyKey: "a",
                requestDigest: "d1",
                replacePending: false
            ),
            .install(replaced: false)
        )
        let entry = slotEntry(key: "a", digest: "d1", phase: .pending)
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "a",
                requestDigest: "d1",
                replacePending: false
            ),
            .replay(revision: entry.revision)
        )
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "a",
                requestDigest: "d2",
                replacePending: true
            ),
            .conflict,
            "replace_pending must not turn a same-key payload change into a replacement"
        )
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "b",
                requestDigest: "d2",
                replacePending: false
            ),
            .occupied
        )
        XCTAssertEqual(
            AgentSessionLinkPendingSend.slotDecision(
                current: entry,
                idempotencyKey: "b",
                requestDigest: "d2",
                replacePending: true
            ),
            .install(replaced: true)
        )
        for phase in [AgentSessionLinkPendingSend.Phase.committing, .committed] {
            XCTAssertEqual(
                AgentSessionLinkPendingSend.slotDecision(
                    current: slotEntry(key: "a", digest: "d1", phase: phase),
                    idempotencyKey: "b",
                    requestDigest: "d2",
                    replacePending: true
                ),
                .tooLate,
                "An entry past its cutoff cannot be displaced"
            )
        }
    }

    func testSendFromADriftedObserverIsDeniedWithoutReachingTheTarget() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)
        let resolvedTarget = await authorizedSendTarget(fixture)
        let target = try XCTUnwrap(resolvedTarget)
        // The observer's incarnation changes after the lease was issued.
        fixture.host.candidates = [fixture.target]

        let driftedOutcome = await fixture.bridge.send(
            target: target,
            message: "hi",
            idempotencyKey: "key-1"
        )
        XCTAssertEqual(driftedOutcome, .rejected(.denied))
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
    }

    func testLocalInputBridgeReadProofConsumptionAndRevocationLeaveWakeSnapshotUnchanged() async throws {
        let fixture = makeFixture()
        fixture.host.localInputIndexes[fixture.target.domainEndpoint] = AgentSessionLinkRetainedLocalInputIndex()
        guard case .added = await addLink(fixture) else { return XCTFail("link setup failed") }
        await publishStatus(fixture, .running, at: 1001)
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        let authorityBeforeStamp = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let passiveBeforeStamp = try agentSessionLinkEvidenceBytes((before, before.wakeEligibilityFingerprint))
        fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(
            AgentChatItem.user("Research only; do not edit.", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        XCTAssertEqual(passiveSnapshot(fixture), before, "retained input is not an observation publisher")
        let authorityAfterStamp = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let afterStamp = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(authorityAfterStamp, authorityBeforeStamp)
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((afterStamp, afterStamp.wakeEligibilityFingerprint)), passiveBeforeStamp)
        await publishStatus(fixture, .idle, at: 1002)
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        XCTAssertTrue(decoration.fragment.contains("Research only; do not edit."))
        let authorityBeforeProof = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let statusBeforeProof = try agentSessionLinkEvidenceBytes((snapshot, snapshot.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot)))
        let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertTrue(proof)
        let publications = fixture.host.passiveNoticePublicationCount
        XCTAssertTrue(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        XCTAssertEqual(passiveSnapshot(fixture), snapshot)
        let authorityAfterProof = try await agentSessionLinkEvidenceBytes(fixture.authority.snapshot())
        let afterProof = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(authorityAfterProof, authorityBeforeProof)
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((afterProof, afterProof.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: afterProof))), statusBeforeProof)
        print("LOCAL_INPUT_AUTHORITY_BYTE_TRACE stamp=identical proof_handoff=identical authority_bytes=\(authorityBeforeProof.count) status_wake_receipt_bytes=\(statusBeforeProof.count)")
        XCTAssertNil(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let revokedProof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertFalse(revokedProof)
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        guard case .added = await addLink(fixture) else { return XCTFail("relink failed") }
        await publishStatus(fixture, .running, at: 1003)
        await publishStatus(fixture, .idle, at: 1004)
        let regranted = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let rebaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: regranted, passiveNotices: passiveSnapshot(fixture)))
        XCTAssertNil(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: regranted, baseline: rebaseline), "relink is not catch-up")
    }

    func testLocalInputKnownRevocationRetiresDisclosureBeforeDurableSettlementHop() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.localInputIndexes[fixture.target.domainEndpoint] = .init()
        guard case .added = await addLink(fixture) else { return XCTFail("link setup failed") }
        await publishStatus(fixture, .running, at: 1001)
        fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(
            .user("Already proved; now revoked.", sequenceIndex: 0, userInputOrigin: .localComposer), at: 0
        )
        await publishStatus(fixture, .idle, at: 1002)
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let baseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
        let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline))
        let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
        XCTAssertTrue(proof)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let bytes = try agentSessionLinkEvidenceBytes((snapshot, snapshot.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot)))
        let gate = TestReleaseFence(name: "known revocation before durable settlement")
        fixture.bridge.test_beforeDurableIntentSettlement = { _ in await gate.enterAndWait() }
        let revoke = Task { @MainActor in await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation) }
        defer { gate.release()
            fixture.bridge.test_beforeDurableIntentSettlement = nil
            revoke.cancel()
        }
        let entered = await gate.waitUntilEntered()
        guard entered else { return XCTFail("revocation must reach existing durable settlement seam") }
        XCTAssertFalse(fixture.bridge.localInputContentIsCurrent(decoration, observer: fixture.observer.domainEndpoint))
        XCTAssertFalse(fixture.bridge.consumeLocalInputHandoff(decoration, observer: fixture.observer.domainEndpoint))
        let during = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(try agentSessionLinkEvidenceBytes((during, during.wakeEligibilityFingerprint, AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: during))), bytes)
        gate.release()
        await revoke.value
    }

    func testLocalInputWarm30PreparationDeltaWithTenSaturatedLinksAnd300Chats() async throws {
        let fixture = makeFixture()
        let targets = [fixture.target] + (1 ..< 10).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Alpha \($0)") }
        let unrelated = (0 ..< 289).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Unrelated \($0)") }
        fixture.host.candidates = [fixture.observer] + targets + unrelated
        let text = String(repeating: "<&'\"e\u{301}", count: 120)
        for target in targets {
            fixture.host.localInputIndexes[target.domainEndpoint] = .init()
            guard case .added = await fixture.bridge.addMonitorLink(observerSessionID: fixture.observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else { return XCTFail("ten-link setup") }
            let local = Fixture(
                authority: fixture.authority,
                host: fixture.host,
                bridge: fixture.bridge,
                observer: fixture.observer,
                target: target,
                advertisement: fixture.advertisement
            )
            await publishStatus(local, .running, at: 1001)
            for row in 0 ..< 16 {
                fixture.host.localInputIndexes[target.domainEndpoint]?.settle(.user(text, sequenceIndex: row, userInputOrigin: .localComposer), at: row)
            }
            await publishStatus(local, .idle, at: 1002)
        }
        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let snapshot = try XCTUnwrap(passiveSnapshot(fixture))
        let epoch = AgentSessionLinkPromptEpoch(endpoint: fixture.observer.domainEndpoint, allowsSupplement: true)
        let census = fixture.host.candidateReadCount
        let materializations = fixture.host.transcriptMaterializations
        let recordVisits = fixture.host.localInputRecordVisits
        var baselineTimes: [Double] = [], decoratedTimes: [Double] = [], proofTimes: [Double] = []
        var lastClaim: AgentSessionLinkOutboundPromptClaim?
        func prepare(decorated: Bool) throws -> Double {
            let store = AgentSessionLinkOutboundPromptClaimStore()
            let dispatch = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
            let start = ProcessInfo.processInfo.systemUptime
            if decorated {
                fixture.host.localInputIndexes[fixture.target.domainEndpoint]?.settle(.user(text, sequenceIndex: 100, userInputOrigin: .localComposer), at: 100)
            }
            let outcome = store.claimOutcome(
                dispatchID: dispatch,
                epoch: epoch,
                inventory: inventory,
                passiveNotices: snapshot,
                decorateLocalInputs: { baseline in
                    decorated ? fixture.bridge.localInputDecoration(observer: fixture.observer.domainEndpoint, inventory: inventory, baseline: baseline) : nil
                },
                render: AgentSessionLinkPrompts.rendered
            )
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let claim = try XCTUnwrap(outcome.claim)
            if decorated {
                let decoration = try XCTUnwrap(claim.localInput)
                XCTAssertLessThanOrEqual(decoration.markupDeltaBytes, 4096)
                XCTAssertEqual(decoration.requirements.count, 10)
                lastClaim = claim
            }
            return elapsed
        }
        for _ in 0 ..< 5 {
            _ = try prepare(decorated: false)
            _ = try prepare(decorated: true)
        }
        for sample in 0 ..< 30 {
            // Alternate ordering to avoid crediting cache/thermal drift to either variant.
            if sample.isMultiple(of: 2) {
                try baselineTimes.append(prepare(decorated: false))
                try decoratedTimes.append(prepare(decorated: true))
            } else {
                let decorated = try prepare(decorated: true)
                try baselineTimes.append(prepare(decorated: false))
                decoratedTimes.append(decorated)
            }
            let decoration = try XCTUnwrap(lastClaim?.localInput)
            let start = ProcessInfo.processInfo.systemUptime
            let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: fixture.observer.domainEndpoint)
            proofTimes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertTrue(proof)
        }
        func distribution(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return "p50=\(sorted[14]) p95=\(sorted[28]) max=\(sorted[29])"
        }
        let deltas = zip(decoratedTimes, baselineTimes).map { $0.0 - $0.1 }
        print("LOCAL_INPUT_WARM30 mode=Debug chats=300 windows=3 links=10 records_per_target=16 candidates=40 warmups=5 samples=30 units=ms baseline[\(distribution(baselineTimes))] decorated[\(distribution(decoratedTimes))] delta[\(distribution(deltas))] authority[\(distribution(proofTimes))] budget_p95_delta=5")
        XCTAssertEqual(fixture.host.candidateReadCount, census)
        XCTAssertEqual(fixture.host.transcriptMaterializations, materializations)
        XCTAssertLessThanOrEqual(fixture.host.localInputRecordVisits - recordVisits, (35 + 30) * 10 * 16)
        print("LOCAL_INPUT_WARM30 full_hot_census=0 transcript_materializations=0 bounded_record_visits=\(fixture.host.localInputRecordVisits - recordVisits)")
    }

    func testLocalInputRealScale300ChatsThreeWindowsThreeObserversTenLinksNoHotCensus() async throws {
        let fixture = makeFixture()
        let observers = [fixture.observer, makeCandidate(windowID: 2, displayName: "Delta"), makeCandidate(windowID: 3, displayName: "Echo")]
        let targets = [fixture.target] + (1 ..< 10).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Alpha \($0)") }
        let unrelated = (0 ..< 287).map { makeCandidate(windowID: $0 % 3 + 1, displayName: "Unrelated \($0)") }
        fixture.host.candidates = observers + targets + unrelated
        for target in targets {
            fixture.host.localInputIndexes[target.domainEndpoint] = AgentSessionLinkRetainedLocalInputIndex()
        }
        for (position, target) in targets.enumerated() {
            let result = await fixture.bridge.addMonitorLink(observerSessionID: observers[position % 3].sessionID, rawTargetSessionID: target.sessionID.uuidString)
            guard case .added = result else { return XCTFail("setup link failed") }
        }
        for target in targets {
            let localFixture = Fixture(
                authority: fixture.authority,
                host: fixture.host,
                bridge: fixture.bridge,
                observer: fixture.observer,
                target: target,
                advertisement: fixture.advertisement
            )
            await publishStatus(localFixture, .running, at: 1001)
            await publishStatus(localFixture, .idle, at: 1002)
        }
        let baselines = try observers.map { observer -> (AgentSessionLinkEndpointCandidate, AgentSessionLinkPromptInventory, AgentSessionLinkPromptRenderResult) in
            let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[observer.sessionID])
            let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
            return (observer, inventory, AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot)))
        }
        let censusBefore = fixture.host.candidateReadCount
        let readsBefore = fixture.host.localInputSnapshotReads
        let visitsBefore = fixture.host.localInputRecordVisits
        let started = ProcessInfo.processInfo.systemUptime
        for turn in 0 ..< 100 {
            for target in targets {
                fixture.host.localInputIndexes[target.domainEndpoint]?.settle(
                    AgentChatItem.user("Correction \(turn): research only", sequenceIndex: turn, userInputOrigin: .localComposer), at: turn
                )
            }
            for (observer, inventory, baseline) in baselines {
                let decoration = try XCTUnwrap(fixture.bridge.localInputDecoration(observer: observer.domainEndpoint, inventory: inventory, baseline: baseline))
                let proof = await fixture.bridge.proveLocalInputRead(decoration, observer: observer.domainEndpoint)
                XCTAssertTrue(proof)
                XCTAssertTrue(fixture.bridge.consumeLocalInputHandoff(decoration, observer: observer.domainEndpoint))
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let reads = fixture.host.localInputSnapshotReads - readsBefore
        let visits = fixture.host.localInputRecordVisits - visitsBefore
        print("LOCAL_INPUT_SCALE chats=300 windows=3 observers=3 links=10 turns=100 seconds=\(elapsed) target_reads=\(reads) bounded_record_visits=\(visits) full_hot_census=\(fixture.host.candidateReadCount - censusBefore)")
        XCTAssertEqual(fixture.host.candidateReadCount, censusBefore)
        XCTAssertEqual(reads, 3000, "ten target-local reads per harvest/preproof/handoff, independent of 300 chats")
        XCTAssertLessThanOrEqual(visits, reads * 16)
    }

    // MARK: - Two-window add/revoke/status integration

    /// Publishes one target status and settles the projection pass it triggers.
    private func publishStatus(
        _ fixture: Fixture,
        _ status: DomainAgentSessionLinkStatus,
        pendingInteraction: DomainAgentSessionLinkPendingInteractionKind? = nil,
        pendingApprovalID: UUID? = nil,
        preview: String? = nil,
        at seconds: TimeInterval
    ) async {
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle && pendingInteraction == nil,
            pendingInteractionKind: pendingInteraction,
            pendingApprovalID: pendingApprovalID,
            latestVisibleAssistantPreview: preview,
            visibleRowCount: Int(seconds),
            lastActivityAt: Date(timeIntervalSince1970: seconds)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()
    }

    /// The whole point of the feature: one add in window 1 must leave window 2's Oversee rows, the
    /// observer's agent-facing inventory, and the authority's grant describing the same membership.
    ///
    /// `testAddPublishesProjectionsAtBothEndpoints` already covers the UI rows. This adds the
    /// agent-facing half: nothing else proves the bridge publishes the prompt inventory the
    /// supplement renders from, so a regression there would silently stop teaching the observer
    /// about a monitor the UI still shows.
    func testTwoWindowAddPublishesUIRowsAndPromptInventoryFromOneMembershipRevision() async throws {
        let fixture = makeFixture()
        guard case let .added(linkID, _) = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertEqual(observerProps.outbound.map(\.linkID), [linkID])
        XCTAssertEqual(targetProps.inbound.map(\.linkID), [linkID])

        let inventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(inventory.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(inventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertGreaterThan(inventory.linkSetRevision, 0)
        XCTAssertFalse(inventory.isEmpty)

        // Being observed grants the target nothing, so its own outbound inventory stays empty at the
        // never-acknowledged revision and can never owe it a supplement.
        let targetInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.target.sessionID])
        XCTAssertTrue(targetInventory.isEmpty)
        XCTAssertEqual(targetInventory.linkSetRevision, 0)
    }

    /// Either endpoint may stop the link. The target's Stop button revokes with the `linkID` and
    /// `generation` carried on its **inbound** row, so this drives revocation from exactly that data
    /// rather than from the observer's outbound row.
    func testTargetInitiatedStopFromItsInboundRowClearsBothEndpoints() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        let targetProps = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        let inboundRow = try XCTUnwrap(targetProps.inbound.first)
        await fixture.bridge.revokeLink(linkID: inboundRow.linkID, generation: inboundRow.generation)
        await fixture.bridge.test_settleProjections()

        let clearedObserver = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID])
        let clearedTarget = try XCTUnwrap(fixture.host.publishedProps[fixture.target.sessionID])
        XCTAssertTrue(clearedObserver.outbound.isEmpty)
        XCTAssertTrue(clearedTarget.inbound.isEmpty)
        XCTAssertEqual(
            clearedObserver.recentNotices.first?.message,
            "Oversight of Build API ended: the relationship was unlinked."
        )
        XCTAssertEqual(
            clearedTarget.recentNotices.first?.message,
            "Planning no longer oversees this session: the relationship was unlinked."
        )
        let stateAfterRevoke = await pollState(fixture)
        XCTAssertNil(stateAfterRevoke)
    }

    /// A revoked last link must publish an empty inventory at a *new* revision: that revision change
    /// is the only signal that owes the observer its single closing supplement.
    func testRevokingTheLastLinkPublishesAnEmptyInventoryAtANewRevision() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let active = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()

        let ended = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertTrue(ended.isEmpty)
        XCTAssertGreaterThan(ended.linkSetRevision, active.linkSetRevision)
    }

    /// Re-adding oversight after the last link was revoked must never leave a published inventory
    /// that says "empty" while the replacement grant is already live and callable.
    ///
    /// Pins the R7-A sequence: an inventory the observer already accepted, a final revocation that
    /// publishes empty, then a replacement activation. `activateLink` commits the grant inside the
    /// authority actor while `addMonitorLink` is suspended on the hop, so between that instant and
    /// the projection refresh the observer is genuinely linked. A dispatch composing its supplement
    /// there against the still-empty published inventory renders the *terminal* revocation notice —
    /// "you are no longer overseeing any session", "the tool is no longer available to you" — both
    /// already false, since `hasActiveOutboundLink` answers `true` and the tool is advertised again.
    ///
    /// The observation install is the assertion point because the bridge performs it after
    /// activation and before the refresh, i.e. strictly inside that window. What must hold there is
    /// that the published inventory is never a claimable *lie*: it is either withheld outright, or it
    /// already names the new target. Never empty-while-linked.
    func testReAddingAfterTheLastRevocationNeverPublishesAnEmptyInventoryWhileLinked() async throws {
        let fixture = makeFixture()
        let observerEndpoint = fixture.observer.domainEndpoint
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        await fixture.bridge.test_settleProjections()
        let revoked = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observerEndpoint])
        XCTAssertTrue(revoked.isEmpty, "precondition: the closing inventory is published empty")

        var enteredWindow = false
        var publishedInWindow: AgentSessionLinkPromptInventory?
        fixture.host.duringObservationInstall = { host in
            enteredWindow = true
            publishedInWindow = host.publishedInventoriesByEndpoint[observerEndpoint]
        }
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }

        // Guards the assertion below against passing because the window was never reached.
        XCTAssertTrue(enteredWindow, "the post-activation window was never entered")
        if let publishedInWindow {
            XCTAssertEqual(
                publishedInWindow.items.map(\.targetSessionID),
                [fixture.target.sessionID],
                "an inventory published while the grant is live must name it"
            )
        }
        let settled = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observerEndpoint])
        XCTAssertEqual(settled.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertGreaterThan(settled.linkSetRevision, revoked.linkSetRevision)
    }

    /// Status churn on the target must never advance the observer's link-set revision: if it did,
    /// every streamed chunk on a busy target would re-inject an oversight supplement.
    func testTargetStatusTransitionsNeverAdvanceTheObserverLinkSetRevision() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let seeded = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])

        await publishStatus(fixture, .running, preview: "working", at: 200)
        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        await publishStatus(fixture, .idle, preview: "done", at: 400)

        let after = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        XCTAssertEqual(after.linkSetRevision, seeded.linkSetRevision)
        XCTAssertEqual(after.items.map(\.targetSessionID), [fixture.target.sessionID])
    }

    /// The observer's poll snapshot and Oversee row must follow the full user-visible arc, and each
    /// distinct state must advance `change_sequence` so a parked `wait` wakes on every one of them.
    func testObserverFollowsRunningThenAwaitingUserThenIdleAndWakesOnEachTransition() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let rawSeeded = await pollState(fixture)
        let seededState = try XCTUnwrap(rawSeeded)
        XCTAssertEqual(seededState.snapshot.status, .idle)

        await publishStatus(fixture, .running, preview: "working", at: 200)
        let rawRunning = await pollState(fixture)
        let running = try XCTUnwrap(rawRunning)
        XCTAssertEqual(running.snapshot.status, .running)
        XCTAssertFalse(running.snapshot.idleForSend)
        XCTAssertGreaterThan(running.changeSequence, seededState.changeSequence)
        let runningRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(runningRow.status, .running)

        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        let rawAwaiting = await pollState(fixture)
        let awaiting = try XCTUnwrap(rawAwaiting)
        XCTAssertEqual(awaiting.snapshot.status, .awaitingUser)
        XCTAssertEqual(awaiting.snapshot.pendingInteractionKind, .approval)
        XCTAssertFalse(awaiting.snapshot.idleForSend)
        XCTAssertGreaterThan(awaiting.changeSequence, running.changeSequence)
        let awaitingRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(awaitingRow.status, .awaitingUser)

        await publishStatus(fixture, .idle, preview: "done", at: 400)
        let rawIdle = await pollState(fixture)
        let idle = try XCTUnwrap(rawIdle)
        XCTAssertEqual(idle.snapshot.status, .idle)
        XCTAssertNil(idle.snapshot.pendingInteractionKind)
        XCTAssertTrue(idle.snapshot.idleForSend)
        XCTAssertGreaterThan(idle.changeSequence, awaiting.changeSequence)
        let idleRow = try XCTUnwrap(fixture.host.publishedProps[fixture.observer.sessionID]?.outbound.first)
        XCTAssertEqual(idleRow.status, .idle)
    }

    func testApprovalPromotionWithSameCoarseStateAdvancesObservation() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let firstApprovalID = UUID()
        let secondApprovalID = UUID()

        await publishStatus(
            fixture,
            .awaitingUser,
            pendingInteraction: .approval,
            pendingApprovalID: firstApprovalID,
            at: 300
        )
        let firstState = await pollState(fixture)
        let first = try XCTUnwrap(firstState)
        XCTAssertEqual(first.snapshot.pendingApprovalID, firstApprovalID)

        await publishStatus(
            fixture,
            .awaitingUser,
            pendingInteraction: .approval,
            pendingApprovalID: secondApprovalID,
            at: 300
        )
        let secondState = await pollState(fixture)
        let second = try XCTUnwrap(secondState)
        XCTAssertEqual(second.snapshot.pendingInteractionKind, .approval)
        XCTAssertEqual(second.snapshot.pendingApprovalID, secondApprovalID)
        XCTAssertGreaterThan(
            second.changeSequence,
            first.changeSequence,
            "same-kind approval promotion is a real observation change, not a no-op refresh"
        )
    }

    // MARK: - Cross-window tool advertisement isolation

    /// Advertisement notifications one membership change produces.
    ///
    /// Two, on purpose: the add/revoke path notifies inline, and the change feed notifies again when
    /// it delivers the matching authority event. The inline call is what keeps the notification alive
    /// when the feed's bounded buffer drops an event; the feed call is what still covers transitions
    /// the bridge did not initiate itself, such as the stale-endpoint sweep. Both are idempotent
    /// `tools/list` notifications, so the cost of the overlap is one redundant refresh and the cost of
    /// dropping either is an observer stuck advertising the wrong catalog.
    private static let invalidationsPerMembershipChange = 2

    /// Waits for at least `count` advertisement invalidations, then returns everything recorded.
    private func awaitInvalidations(
        _ fixture: Fixture,
        count: Int,
        _ description: String
    ) async throws -> [UUID] {
        try await AsyncTestWait.waitUntil(description) {
            await fixture.advertisement.count() >= count
        }
        return await fixture.advertisement.drain()
    }

    /// Drains every invalidation recorded so far, fencing against **both** notification sources.
    ///
    /// The inline and feed notifications are not ordered against each other, so counting alone cannot
    /// prove nothing earlier is still in flight — the count can be reached by two notifications for a
    /// late change while an earlier feed event is still queued. Adding a link for an unrelated
    /// observer and waiting for *its* feed notification restores the proof: the feed is a serial
    /// `for await` loop, so its notification for the fence event cannot arrive before its notification
    /// for anything enqueued ahead of it.
    ///
    /// Returns everything recorded up to the fence, with the fence's own notifications removed.
    private func drainInvalidationsBehindFence(_ fixture: Fixture) async throws -> [UUID] {
        let fence = makeCandidate(windowID: 97, displayName: "Fence")
        let fenceTarget = makeCandidate(windowID: 98, displayName: "Fence target")
        fixture.host.candidates.append(contentsOf: [fence, fenceTarget])
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fence.sessionID,
            rawTargetSessionID: fenceTarget.sessionID.uuidString
        ) else {
            XCTFail("fence link add failed")
            return []
        }
        try await AsyncTestWait.waitUntil("both fence invalidations") {
            await fixture.advertisement.count(of: fence.sessionID)
                >= Self.invalidationsPerMembershipChange
        }
        return await fixture.advertisement.drain().filter { $0 != fence.sessionID && $0 != fenceTarget.sessionID }
    }

    /// The first inbound link advertises the self-scoped waiting declaration to the target; the last
    /// revocation removes it. Both endpoints therefore refresh exactly at those membership edges.
    func testAddAndRevokeInvalidateObserverAndTargetsToolAdvertisement() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        let afterAdd = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both add invalidations"
        )
        XCTAssertEqual(Set(afterAdd), [fixture.observer.sessionID, fixture.target.sessionID])

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)

        let afterRevoke = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both revoke invalidations"
        )
        XCTAssertEqual(Set(afterRevoke), [fixture.observer.sessionID, fixture.target.sessionID])
    }

    /// The inline notification is the half that survives a dropped change-feed event, so it has to
    /// land without the feed running at all.
    func testMembershipChangesInvalidateAdvertisementWithoutTheChangeFeed() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let afterAdd = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(afterAdd),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "an add with no feed running must re-advertise both endpoints"
        )

        guard let reference = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let afterRevoke = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(afterRevoke),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "a last revoke with no feed running must re-advertise both endpoints"
        )
    }

    /// The stale-endpoint sweep is a self-repair path, so it must not be the one membership mutation
    /// that still depends on the lossy feed to re-advertise. Runs with the feed stopped, so the
    /// inline notification is the whole assertion.
    func testStaleEndpointSweepReAdvertisesWithoutTheChangeFeed() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = await fixture.advertisement.drain()

        // No lifecycle hook fires: the observer's window simply stops reporting the endpoint.
        fixture.host.candidates = [fixture.target]
        await fixture.bridge.revalidateLiveEndpoints()

        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(recorded),
            [fixture.observer.sessionID, fixture.target.sessionID],
            "the sweep revoked the grant without telling both affected endpoints to re-advertise"
        )
    }

    /// Adding a link to a target that rebound in place makes the authority revoke the previous
    /// incarnation's inbound links from inside `reserveLink`. Those belong to a *different* observer,
    /// which loses its grant and must be re-advertised on the same call rather than through the feed.
    func testReAddingAReboundTargetReAdvertisesTheDispossessedObserver() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = await fixture.advertisement.drain()

        let rebound = makeCandidate(
            windowID: fixture.target.windowID,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration &+ 1,
            displayName: "Build API"
        )
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, secondObserver, rebound]

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("expected added, got \(second)") }

        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(
            Set(recorded),
            [fixture.observer.sessionID, secondObserver.sessionID, fixture.target.sessionID],
            "the rebound did not re-advertise every endpoint whose tool availability changed"
        )
        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "only the new observer's link survives the drift")
        let survivor = await linkReference(fixture, observer: secondObserver.sessionID)
        XCTAssertNotNil(survivor)
    }

    func testCommunicationReadinessRollbackDoesNotInvalidateObservationCatalog() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture, count: Self.invalidationsPerMembershipChange * 2, "both add invalidations"
        )

        // Model the two peer samples from a reversible deletion. Both change the peer
        // index, but neither changes the outbound grant.
        let observer = fixture.observer.domainEndpoint
        let target = fixture.target.domainEndpoint
        let endpoints = Set([observer, target])
        await fixture.authority.updateCommunicationEligibility([observer.sessionID: observer, target.sessionID: target])
        let suspended = await fixture.authority.updateCommunicationEligibility([observer.sessionID: nil])
        let restored = await fixture.authority.updateCommunicationEligibility([observer.sessionID: observer])
        XCTAssertEqual(suspended, endpoints)
        XCTAssertEqual(restored, endpoints)
        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(recorded, [], "Delayed peer readiness must not supersede a fresh tools/list")
    }

    /// A target running, asking for approval, and going idle changes nobody's grant, so it must
    /// produce no `list_changed` traffic at all.
    ///
    /// Proven by ordering: the three status events are enqueued ahead of the fence, so draining behind
    /// the fence would surface anything they emitted.
    func testTargetStatusChangeNeverInvalidatesAnyToolAdvertisement() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both add invalidations"
        )

        await publishStatus(fixture, .running, preview: "working", at: 200)
        await publishStatus(fixture, .awaitingUser, pendingInteraction: .approval, at: 300)
        await publishStatus(fixture, .idle, preview: "done", at: 400)

        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(
            recorded,
            [],
            "status churn re-advertised a catalog; a status change grants nothing"
        )
    }

    /// Only the new observer and the shared target change membership.
    func testASecondObserverInvalidatesBothChangedEndpointsButNotTheFirstObserver() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both first-add invalidations"
        )

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        let recorded = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both second-add invalidations"
        )
        XCTAssertEqual(Set(recorded), [secondObserver.sessionID, fixture.target.sessionID])

        // Each observer's inventory names the shared target without referencing the other observer.
        await fixture.bridge.test_settleProjections()
        let firstInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[fixture.observer.sessionID])
        let secondInventory = try XCTUnwrap(fixture.host.publishedPromptInventories[secondObserver.sessionID])
        XCTAssertEqual(firstInventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(secondInventory.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertEqual(secondInventory.observerSessionID, secondObserver.sessionID)
    }

    /// A duplicate add creates no second generation, so it changes no grant set and must not emit a
    /// redundant `list_changed` to the observer that already holds the link.
    func testDuplicateAddDoesNotReAdvertise() async throws {
        let fixture = makeFixture()
        fixture.bridge.test_startChangeFeed()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        _ = try await awaitInvalidations(
            fixture,
            count: Self.invalidationsPerMembershipChange * 2,
            "both add invalidations"
        )

        guard case .alreadyLinked = await addLink(fixture) else { return XCTFail("expected alreadyLinked") }

        let recorded = try await drainInvalidationsBehindFence(fixture)
        XCTAssertEqual(
            recorded,
            [],
            "the duplicate add re-advertised despite creating no new grant"
        )
    }

    func testBulkRevokeEventRefreshesEveryProjectionAndAdvertisement() async {
        let fixture = makeFixture()
        let other = makeCandidate(windowID: 3)
        fixture.host.candidates.append(other)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: fixture.observer.domainEndpoint, targetEndpoint: other.domainEndpoint
              ) else { return XCTFail("Expected two outbound grants") }
        _ = await fixture.advertisement.drain()
        let events = await fixture.authority.changeEvents()
        await fixture.authority.invalidateSession(sessionID: fixture.observer.sessionID, reason: .tabClosed)
        await fixture.authority.finishShutdown() // Bound the feed even if revocation failed to publish.
        var iterator = events.makeAsyncIterator()
        guard let event = await iterator.next(), event.kind == .revoked,
              case let .sessions(ids) = await fixture.bridge.scope(for: event) else { return XCTFail("Missing bulk event") }
        let expected: Set<UUID> = [fixture.observer.sessionID, fixture.target.sessionID, other.sessionID]
        XCTAssertEqual(ids, expected)
        await fixture.bridge.invalidateToolAdvertisement(for: event)
        let recorded = await fixture.advertisement.drain()
        XCTAssertEqual(Set(recorded), expected)
    }

    // MARK: - Overseer-created lanes

    func testRoleLaneCreationUsesDestinationAvailabilityWithoutSubstitution() async throws {
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .cursor)
        defer { registry.test_reset(providerID: .cursor) }
        let cursorModel = AgentModelOption(
            rawValue: AgentModel.cursorAuto.rawValue, displayName: "Auto", description: nil, isDefault: true
        )
        XCTAssertTrue(registry.updateDiscoveredModels(
            .init(options: [cursorModel], currentModelRaw: cursorModel.rawValue), for: .cursor
        ))

        let originalProfile = await MainActor.run {
            GlobalSettingsStore.shared.globalAgentModelsProfile()
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setGlobalAgentModelsProfile(
                originalProfile,
                contextBuilderWriteIntent: .preserveExistingOwnership
            )
        }
        let scenarios: [(name: String, agent: AgentProviderKind, model: String, connected: Bool)] = [
            ("connected Grok", .grokBuild, AgentModel.defaultModel.rawValue, true),
            ("connected Cursor", .cursor, cursorModel.rawValue, true),
            ("disconnected Grok", .grokBuild, AgentModel.defaultModel.rawValue, false),
            ("disconnected Codex", .codexExec, AgentModel.gpt61SolHigh.rawValue, false)
        ]
        for scenario in scenarios {
            let fixture = makeFixture()
            try installLaneIntentStore(fixture)
            guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
            let lane = prepareCreatedLane(fixture)
            let available = AgentModelCatalog.AvailabilityContext(
                claudeCodeAvailable: false,
                codexAvailable: scenario.agent == .codexExec,
                openCodeAvailable: false,
                cursorAvailable: scenario.agent == .cursor,
                grokBuildAvailable: scenario.agent == .grokBuild
            )
            // Opposite states distinguish the destination window from the observer window.
            fixture.host.modelAvailabilityByWindow[fixture.observer.windowID] = scenario.connected ? .none : available
            fixture.host.modelAvailabilityByWindow[fixture.target.windowID] = scenario.connected ? available : .none
            var profile = originalProfile
            profile.mcpAgentRoleOverrides = ["pair": AgentModelSelectionID(
                agentRaw: scenario.agent.rawValue, modelRaw: scenario.model
            ).rawValue]
            let updatedProfile = profile
            await MainActor.run {
                GlobalSettingsStore.shared.setGlobalAgentModelsProfile(
                    updatedProfile,
                    contextBuilderWriteIntent: .preserveExistingOwnership
                )
            }

            let receipt = await fixture.bridge.createLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: scenario.name)
            ) {
                .available(AgentSessionLaneDestination(windowID: fixture.target.windowID, workspaceID: fixture.target.workspaceID, workspaceName: "Destination"))
            }
            if scenario.connected {
                XCTAssertEqual(receipt.result, .created, "\(scenario.name): a valid destination pin must create the lane")
                XCTAssertEqual(receipt.sessionID, lane.sessionID, scenario.name)
                XCTAssertEqual(fixture.host.laneCreationCount, 1, scenario.name)
                XCTAssertEqual(fixture.host.lastLaneSelection?.agentRaw, scenario.agent.rawValue, "\(scenario.name): no provider substitution")
                XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, scenario.model, "\(scenario.name): no model substitution")
            } else {
                XCTAssertEqual(receipt.reason, .roleUnavailable, "\(scenario.name): unavailable destination pins must fail closed")
                XCTAssertNil(receipt.sessionID, scenario.name)
                XCTAssertEqual(fixture.host.laneCreationCount, 0, "\(scenario.name): refuse before allocation")
                XCTAssertNil(fixture.host.lastLaneSelection, scenario.name)
            }
        }
    }

    @discardableResult
    private func installLaneIntentStore(
        _ fixture: Fixture,
        mode: AgentSessionOversightPersistenceMode = .enabled,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent(
                AgentSessionOversightIntentStore.backupsDirectoryName, isDirectory: true
            ),
            mode: mode,
            beforeCommit: beforeCommit
        )
        laneIntentStores[directory] = store
        fixture.bridge.installIntentStore(store)
        return directory
    }

    /// Durable read-back must follow a retryable save failure (for example bounded-admission
    /// `writerBusy` under CI load) into the store's own scheduled retry. The production
    /// `serializationBarrier` deliberately awaits only the current attempt so termination never
    /// waits on a retry loop. This adds no attempt: it awaits the store's own tasks until nothing
    /// queued remains scheduled, and a store whose failures persist keeps it waiting.
    private func awaitOutboxSettled(_ store: AgentSessionOversightIntentStore) async {
        while let task = await store.test_outboxProgressTask {
            await task.value
        }
    }

    private func savedLaneIntents(
        in directory: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> [AgentSessionOversightIntent] {
        guard let original = laneIntentStores[directory] else {
            XCTFail("No installed lane continuity store", file: file, line: line)
            return []
        }
        await awaitOutboxSettled(original)
        let saveState = await original.saveState
        let saveDiagnostic = await original.diagnostic
        XCTAssertEqual(saveState, "saved", "Lane continuity was not saved: \(saveDiagnostic ?? "no diagnostic")", file: file, line: line)
        let liveIntents = await original.allIntents()
        let restored = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.backupsDirectoryName),
            mode: .enabled
        )
        let load = await restored.loadForLaunch()
        guard case .ready = load else {
            let loadDiagnostic = await restored.diagnostic
            XCTFail("Saved lane continuity did not load (\(load)): \(loadDiagnostic ?? "no diagnostic")", file: file, line: line)
            return []
        }
        let restoredIntents = await restored.allIntents()
        XCTAssertEqual(restoredIntents, liveIntents, "Saved lane continuity differs from the original store's live intents", file: file, line: line)
        return restoredIntents
    }

    private func laneRequest(_ fixture: Fixture, key: String = "create-1", message: String? = nil)
        -> AgentSessionLaneCreateRequest
    {
        AgentSessionLaneCreateRequest(
            idempotencyKey: key, role: "pair", sessionName: "New lane",
            message: message, workflowReference: nil
        )
    }

    private func createLane(
        _ fixture: Fixture,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        request: AgentSessionLaneCreateRequest,
        workspaceName: String = "Original destination"
    ) async -> AgentSessionLaneCreateReceipt {
        await fixture.bridge.createLane(observerEndpoint: observerEndpoint, request: request) {
            .available(AgentSessionLaneDestination(windowID: fixture.observer.windowID, workspaceID: fixture.observer.workspaceID, workspaceName: workspaceName))
        }
    }

    private func prepareCreatedLane(_ fixture: Fixture, saved: Bool = true) -> AgentSessionLinkEndpointCandidate {
        var lane = makeCandidate(windowID: 3, displayName: "New lane")
        let token = AgentSessionRestorationBindingToken(
            bindingIdentity: AgentPersistentSessionBindingIdentity(
                tabID: lane.tabID, sessionID: lane.sessionID,
                generation: lane.persistentBindingGeneration!
            ),
            bindingTransitionGeneration: lane.bindingTransitionGeneration
        )
        lane.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
        fixture.host.laneCandidate = lane
        fixture.host.laneCreationOutcome = saved
            ? .created(sessionID: lane.sessionID, tabID: lane.tabID, bindingToken: token)
            : .creationIncomplete(sessionID: lane.sessionID, tabID: lane.tabID)
        return lane
    }

    func testUnknownLaneWorkflowRefusesBeforeHostAllocation() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let request = AgentSessionLaneCreateRequest(
            idempotencyKey: "unknown-workflow",
            role: "pair",
            sessionName: "Lane",
            message: "Investigate",
            workflowReference: .name("Invesitgate")
        )
        let receipt = await createLane(fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request)
        XCTAssertEqual(receipt.reason, .workflowUnavailable)
        XCTAssertNil(receipt.sessionID)
        XCTAssertFalse(receipt.linked)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    private func installTypedFixture(_ fixture: Fixture, level: DomainAgentSessionLinkLevel) async throws {
        let a = fixture.observer.domainEndpoint, b = fixture.target.domainEndpoint
        await fixture.authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
        let state = await fixture.authority.pairState(between: a, and: b)
        var seeds: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionLinkObservationSeed] = [:]
        if level != .messages {
            seeds[b] = .init(endpoint: b, snapshot: fixture.host.agentSessionLinkObservationSnapshot(for: fixture.target), sourcePublicationSequence: 1)
        }
        _ = try await fixture.authority.applyPairEdit(expected: XCTUnwrap(state), edit: .restore(level: level), seedsByTarget: seeds)
    }

    func testNeitherEndOfMessagesOrObserveAloneCanCreateLaneButIndependentInboundManageQualifies() async throws {
        for level in [DomainAgentSessionLinkLevel.messages, .observe] {
            let fixture = makeFixture()
            try await installTypedFixture(fixture, level: level)
            for caller in [fixture.observer, fixture.target] {
                let refused = await createLane(
                    fixture,
                    observerEndpoint: caller.domainEndpoint,
                    request: laneRequest(fixture, key: caller.sessionID.uuidString)
                )
                XCTAssertEqual(refused.reason, .denied)
            }
            XCTAssertEqual(fixture.host.laneCreationCount, 0)
            let manager = makeCandidate(windowID: 3)
            fixture.host.candidates.append(manager)
            guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: manager.domainEndpoint, targetEndpoint: fixture.target.domainEndpoint)
            else { return XCTFail("independent management grant failed") }
            let admitted = await createLane(fixture, observerEndpoint: fixture.target.domainEndpoint, request: laneRequest(fixture))
            XCTAssertEqual(admitted.reason, .hostUnavailable)
            XCTAssertEqual(fixture.host.laneCreationCount, 1)
        }
    }

    func testFullAccessWithoutActivationCannotBypassLaneAddLinkRequirement() async throws {
        let fixture = makeFixture()
        fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { true }
        try await installTypedFixture(fixture, level: .observe)
        let lane = prepareCreatedLane(fixture)
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: laneRequest(fixture, message: "Do work")
        )
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testExplicitSidebarAddFromObserverCreatesOnlyTheRequestedManageDirection() async throws {
        let fixture = makeFixture()
        try await installTypedFixture(fixture, level: .observe)
        let other = makeCandidate(windowID: 3)
        fixture.host.candidates.append(other)
        let observer = fixture.observer.domainEndpoint
        guard case .added = await fixture.bridge.addSidebarMonitorLink(observerEndpoint: observer, targetEndpoint: other.domainEndpoint)
        else { return XCTFail("Explicit user Add should accept an existing outbound observer") }
        let original = await fixture.authority.pairState(between: observer, and: fixture.target.domainEndpoint)
        let added = await fixture.authority.pairState(between: observer, and: other.domainEndpoint)
        XCTAssertEqual(original?.grants.values.first?.level, .observe)
        XCTAssertEqual(added?.grants.values.first?.level, .manage)
    }

    /// Load the saved inventory, but activate only the creator's direction. Waiting rows
    /// deliberately have neither a live reference nor a projection on the bridge.
    private func installSavedLane(
        _ fixture: Fixture,
        level: DomainAgentSessionLinkLevel,
        waiting: AgentSessionOversightIntent? = nil,
        terminal: Bool = false
    ) async throws -> (AgentSessionOversightIntentStore, AgentSessionOversightIntentToken, DomainAgentSessionLinkReference) {
        let directory = try installLaneIntentStore(fixture, mode: .dormant)
        let store = try XCTUnwrap(laneIntentStores[directory])
        let db = OverseerContinuityStore(databaseURL: directory.appendingPathComponent("Overseer/continuity.sqlite"), profile: "temporary-overseer")
        let direction = AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID, level: level
        )
        for intent in [direction, waiting].compactMap(\.self) {
            let a = intent.observerSessionID.uuidString, b = intent.targetSessionID.uuidString
            let payload: Data = switch intent.level {
            case .messages:
                try JSONSerialization.data(withJSONObject: ["version": 2, "level": "messages", "lowID": a, "highID": b] as [String: Any])
            case .observe:
                try JSONSerialization.data(withJSONObject: ["version": 2, "level": "observe", "holderID": a, "subjectID": b] as [String: Any])
            case .manage:
                try JSONEncoder().encode(intent)
            }
            let row = OverseerContinuityRow(
                kind: .link, id: intent.continuityID, ownerID: a, anchorID: b, payload: payload, terminal: terminal && intent == waiting
            )
            _ = try db.commit(operationID: UUID(), origin: "fixture", mutations: [.put(row, expectedRevision: nil)])
        }
        _ = await store.loadForLaunch()
        let ready = await store.readyLaunchLoad
        let load = try XCTUnwrap(ready)
        XCTAssertEqual(load.invalidRowCount, 0)
        let token = try XCTUnwrap(load.allLinkTokens[direction])
        if let waiting { XCTAssertEqual(load.allLinkTokens[waiting] == nil, terminal) }
        try await installTypedFixture(fixture, level: level)
        let live = await linkReference(fixture)
        let reference = try XCTUnwrap(live)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.bridge.bookkeepingByReference[reference] = await .init(
            pair: direction, token: token, assertionGeneration: store.assertionGeneration(for: direction),
            observerEndpoint: fixture.observer.domainEndpoint, targetEndpoint: fixture.target.domainEndpoint
        )
        return (store, token, reference)
    }

    func testStorelessLaneRetirementRefusalInsideStopIsNotAlreadyStopped() async throws {
        let fixture = makeFixture()
        XCTAssertNil(fixture.bridge.intentStore)
        guard case .added = await addLink(fixture) else { return XCTFail("Expected creator link") }
        let observer = fixture.observer.domainEndpoint, target = fixture.target.domainEndpoint
        fixture.host.laneProvenance[target] = observer.sessionID
        let original = await linkReference(fixture)
        fixture.bridge.test_afterStopAdmission = {
            fixture.bridge.test_afterStopAdmission = nil
            // A second relationship appears after both bridge prechecks, before authority commit.
            do {
                try await self.installTypedFixture(fixture, level: .messages)
            } catch {
                XCTFail("Could not install concurrent Messages grant: \(error)")
            }
        }
        let outcome = await fixture.bridge.retireLane(observerEndpoint: observer, targetSessionID: target.sessionID)
        XCTAssertEqual(outcome, .notRetired(sessionID: target.sessionID, reason: .stopFailed))
        let current = await linkReference(fixture)
        let state = await fixture.authority.pairState(between: observer, and: target)
        XCTAssertEqual(current, try XCTUnwrap(original))
        XCTAssertEqual(state?.grants.count, 2)
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
    }

    func testObserveLaneRetirementLosesOriginalManageProofAtPrecheckAndInsideStop() async throws {
        for duringStop in [false, true] {
            for restore in [false, true] {
                let fixture = makeFixture()
                let (store, token, original) = try await installSavedLane(fixture, level: .observe)
                fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { true }
                var reachedCutoff = false
                let withdraw: @AgentSessionActor () async -> Void = {
                    reachedCutoff = true
                    self.withdrawFullAccess(fixture, restore: restore)
                }
                if duringStop {
                    fixture.bridge.test_afterStopAdmission = withdraw
                } else {
                    fixture.bridge.test_afterRetireRelationshipPrecheck = withdraw
                }
                let outcome = await fixture.bridge.retireLane(
                    observerEndpoint: fixture.observer.domainEndpoint, targetSessionID: fixture.target.sessionID
                )
                fixture.bridge.test_afterRetireRelationshipPrecheck = nil
                fixture.bridge.test_afterStopAdmission = nil
                XCTAssertTrue(reachedCutoff)
                XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: duringStop ? .stopFailed : .managementNotGranted))
                let current = await linkReference(fixture)
                let saved = await store.isCurrent(token)
                XCTAssertEqual(current, original)
                XCTAssertTrue(saved)
                XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
                if restore {
                    let fresh = await fixture.bridge.retireLane(
                        observerEndpoint: fixture.observer.domainEndpoint, targetSessionID: fixture.target.sessionID
                    )
                    XCTAssertEqual(fresh, .retired(sessionID: fixture.target.sessionID))
                    await awaitOutboxSettled(store)
                }
            }
        }
    }

    func testSavedMessagesBlockRetirementWithMissingEndpointOrWaitingSameCounterpart() async throws {
        for sameCounterpart in [false, true] {
            let fixture = makeFixture()
            let waiting = AgentSessionOversightIntent(
                observerSessionID: fixture.target.sessionID,
                targetSessionID: sameCounterpart ? fixture.observer.sessionID : UUID(), level: .messages
            )
            let (store, token, original) = try await installSavedLane(fixture, level: .manage, waiting: waiting)
            fixture.bridge.test_afterRetireRelationshipPrecheck = { XCTFail("Saved peer must veto before preflight") }
            let outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint, targetSessionID: fixture.target.sessionID
            )
            XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount))
            let current = await linkReference(fixture)
            let saved = await store.isCurrent(token)
            let peer = await store.token(for: waiting)
            XCTAssertEqual(current, original)
            XCTAssertTrue(saved)
            XCTAssertNotNil(peer)
            XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        }
    }

    func testWaitingReverseDirectionBlocksAtSecondFenceButTerminalGuardDoesNot() async throws {
        for reassert in [false, true] {
            let fixture = makeFixture()
            let reverse = AgentSessionOversightIntent(observerSessionID: fixture.target.sessionID, targetSessionID: fixture.observer.sessionID)
            let (store, token, original) = try await installSavedLane(fixture, level: .manage, waiting: reverse, terminal: true)
            if reassert {
                fixture.bridge.test_afterRetireRelationshipPrecheck = {
                    let inserted = await store.insert(reverse)
                    XCTAssertEqual(inserted.outcome, .applied)
                }
            }
            let outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint, targetSessionID: fixture.target.sessionID
            )
            await awaitOutboxSettled(store)
            let current = await linkReference(fixture)
            let saved = await store.isCurrent(token)
            if reassert {
                XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount))
                XCTAssertEqual(current, original)
            } else {
                XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
                XCTAssertNil(current)
            }
            XCTAssertEqual(saved, reassert)
            XCTAssertEqual(fixture.host.candidates.contains(fixture.target), reassert)
        }
    }

    func testRetirementCannotIgnoreSameCounterpartMessagesAtEitherFence() async throws {
        for late in [false, true] {
            let fixture = makeFixture()
            fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await addLink(fixture) else { return XCTFail("seed failed") }
            if late {
                fixture.bridge.test_afterRetireRelationshipPrecheck = {
                    fixture.bridge.test_afterRetireRelationshipPrecheck = nil
                    do { try await self.installTypedFixture(fixture, level: .messages) }
                    catch { XCTFail("fixture insertion failed: \(error)") }
                }
            } else {
                try await installTypedFixture(fixture, level: .messages)
            }
            let outcome = await fixture.bridge.retireLane(observerEndpoint: fixture.observer.domainEndpoint, targetSessionID: fixture.target.sessionID)
            XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount))
            let state = await fixture.authority.pairState(between: fixture.observer.domainEndpoint, and: fixture.target.domainEndpoint)
            XCTAssertEqual(state?.grants.count, 2)
        }
    }

    func testLaneWithoutContinuityStoreStillReachesHostAdmission() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .hostUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "Missing continuity is not a live admission veto")
    }

    func testMissingLaneCreationHostHasDistinctRefusalFromDestinationUnavailable() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "missing-host")
        )
        XCTAssertEqual(receipt.result, .refused)
        XCTAssertEqual(receipt.reason, .hostUnavailable)
        XCTAssertNil(receipt.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneCreationJoinsInFlightAndReplaysBoundedReceiptWithoutSecondAllocation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "host creation entered")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let request = laneRequest(fixture)
        var first: AgentSessionLaneCreateReceipt?
        var second: AgentSessionLaneCreateReceipt?
        let completed = expectation(description: "joined creation completed")
        completed.expectedFulfillmentCount = 2
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: request
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        let beforeDurableProof = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(beforeDurableProof.items.isEmpty, "Add must wait for the host's first-save proof")
        Task { @MainActor in
            second = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: request,
                workspaceName: "Changed while creating"
            )
            completed.fulfill()
        }
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
        XCTAssertEqual(first?.sessionID, lane.sessionID)
        XCTAssertEqual(second?.sessionID, lane.sessionID)
        XCTAssertEqual(first?.workspaceName, "Original destination")
        XCTAssertEqual(second?.workspaceName, first?.workspaceName)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        let replay = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: request,
            workspaceName: "Changed before replay"
        )
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(replay.workspaceName, first?.workspaceName)
        let conflict = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "different")
        )
        XCTAssertEqual(conflict.reason, .idempotencyConflict)
    }

    func testLaneKeyIsClaimedBeforeAuthorizationCanSuspend() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "claim is installed")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterLaneCreationClaim = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "both same-key callers settle")
        completed.expectedFulfillmentCount = 2
        var first: AgentSessionLaneCreateReceipt?
        var joined: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        Task { @MainActor in
            joined = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        let conflict = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "different payload")
        )
        XCTAssertEqual(conflict.reason, .idempotencyConflict)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.sessionID, lane.sessionID)
        XCTAssertEqual(joined?.sessionID, lane.sessionID)
        XCTAssertEqual(joined?.duplicate, true)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneFreezeCancelsClaimBeforeTransactionRegistration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let entered = expectation(description: "claimed before registration")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterLaneCreationClaim = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "frozen claim settled")
        var receipt: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        fixture.bridge.freezeForTermination()
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(receipt?.reason, .shuttingDown)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLanePreallocationRefusalCanRetrySameKey() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let refused = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "retry"),
            resolveDestination: { .unavailable(.callerWindowHasNoWorkspace) }
        )
        XCTAssertEqual(refused.reason, .destinationUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        try installLaneIntentStore(fixture)
        _ = prepareCreatedLane(fixture)
        let retried = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "retry")
        )
        XCTAssertEqual(retried.result, .created)
        XCTAssertFalse(retried.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneDestinationRefusalCanRetrySameKeyAfterWorkspaceReturns() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let request = laneRequest(fixture, key: "workspace-retry")
        let unavailable = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .unavailable(.callerWindowHasNoWorkspace) }
        )
        XCTAssertEqual(unavailable.reason, .destinationUnavailable)
        let resumed = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: request
        )
        XCTAssertEqual(resumed.result, .created)
        XCTAssertFalse(resumed.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneSaveFailureNeverCallsAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture, saved: false)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .saveFailed)
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertEqual(receipt.workspaceName, "Original destination")
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertEqual(inbound.items.count, 0)
        let replay = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture),
            workspaceName: "Changed before tombstone replay"
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(replay.workspaceName, receipt.workspaceName)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "an incomplete key cannot allocate again")
    }

    func testAllocatedKeyTombstoneLimitIsPerEndpoint() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture, saved: false)
        for index in 0 ..< 256 {
            let receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "incomplete-\(index)")
            )
            XCTAssertEqual(receipt.result, .creationIncomplete)
        }
        let full = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "incomplete-257")
        )
        XCTAssertEqual(full.reason, .ledgerFull)
        let other = await createLane(
            fixture,
            observerEndpoint: fixture.target.domainEndpoint,
            request: laneRequest(fixture, key: "other-endpoint")
        )
        XCTAssertEqual(other.result, .creationIncomplete)
        XCTAssertEqual(fixture.host.laneCreationCount, 257)
    }

    func testLaneBindingWithoutAuthoritativeFirstSaveCannotBeLinked() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        var lane = prepareCreatedLane(fixture)
        lane.restorationReadiness = .unbound
        fixture.host.laneCandidate = lane
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneReadinessRegressionAfterReservationRollsBackAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.bridge.test_afterReservationBeforeActivation = { pair in
            guard pair.targetSessionID == lane.sessionID,
                  let index = fixture.host.candidates.firstIndex(where: { $0.sessionID == lane.sessionID })
            else { return }
            var regressed = fixture.host.candidates[index]
            regressed.restorationReadiness = .pending(
                regressed.restorationReadiness.bindingToken!
            )
            fixture.host.candidates[index] = regressed
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneObserverPendingAtEntryRefusesBeforeAllocationAndCanRetryAfterRestoration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let token = try XCTUnwrap(fixture.observer.restorationReadiness.bindingToken)
        fixture.host.candidates[0].restorationReadiness = .pending(token)
        let request = laneRequest(fixture, key: "observer-hydration")

        // Existing link authority cannot substitute for the caller's missing payload proof.
        let refused = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(refused.result, .refused)
        XCTAssertEqual(refused.reason, .denied)
        XCTAssertNil(refused.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        XCTAssertFalse(fixture.host.candidates.contains { $0.sessionID == lane.sessionID })
        let beforeRestoration = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(beforeRestoration.items.isEmpty)

        fixture.host.candidates[0].restorationReadiness = .authoritative(token, .persistedPayloadApplied)
        let created = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(created.result, .created)
        XCTAssertTrue(created.linked)
        XCTAssertEqual(created.sessionID, lane.sessionID)
        XCTAssertFalse(created.duplicate, "Pre-allocation refusal must not spend the request key")
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testLaneReadyObserverBecomingTerminalAfterReservationTombstonesAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let token = try XCTUnwrap(fixture.observer.restorationReadiness.bindingToken)
        var reservationReached = false
        fixture.bridge.test_afterReservationBeforeActivation = { pair in
            guard pair.targetSessionID == lane.sessionID else { return }
            reservationReached = true
            fixture.host.candidates[0].restorationReadiness = .terminal(token, .loadFailed)
        }
        let request = laneRequest(fixture, key: "observer-terminal")
        let receipt = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertTrue(reservationReached, "The observer must become unavailable after allocation and reservation")
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)

        let replay = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint, request: request
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertEqual(replay.reason, .addFailed)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(replay.sessionID, lane.sessionID)
        XCTAssertEqual(fixture.host.laneCreationCount, 1, "An allocated request stays tombstoned after readiness loss")
    }

    func testPublishedHydrationFailureSpendsKeyAndReplayCannotAllocateAgain() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-published-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let publishedTabID = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        let (window, windowID, destination, elsewhere) = await Task { @MainActor in
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState()
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            await window.workspaceManager.awaitInitialized()
            let destination = window.workspaceManager.createWorkspace(
                name: "Lane replay destination", repoPaths: [root.path], ephemeral: true
            )
            let elsewhere = window.workspaceManager.createWorkspace(
                name: "Lane replay elsewhere", repoPaths: [root.path], ephemeral: true
            )
            await window.workspaceManager.switchWorkspace(
                to: destination, saveState: false, reason: "laneReplayTest"
            )
            let originalTabs = Set(destination.composeTabs.map(\.id))
            window.agentModeViewModel.test_setAfterDurableChildTabCreation {
                let createdTabID = window.workspaceManager.activeWorkspace?.composeTabs.first(where: {
                    !originalTabs.contains($0.id)
                })?.id
                publishedTabID.withLock { $0 = createdTabID }
                await window.workspaceManager.switchWorkspace(
                    to: elsewhere, saveState: false, reason: "interruptLaneHydration"
                )
            }
            return (window, window.windowID, destination, elsewhere)
        }.value
        let cleanup: @MainActor () async -> Void = {
            window.agentModeViewModel.test_setAfterDurableChildTabCreation(nil)
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            try? FileManager.default.removeItem(at: root)
        }
        fixture.host.laneCreationHandler = { windowID, workspaceID, creatorID, name, selection in
            try await WindowStatesManager.shared.agentSessionLinkCreateLane(
                destinationWindowID: windowID, workspaceID: workspaceID,
                creatorSessionID: creatorID, sessionName: name, selection: selection
            )
        }
        let request = laneRequest(fixture, key: "published-hydration-failure")
        let first = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .available(.init(windowID: windowID, workspaceID: destination.id, workspaceName: destination.name)) }
        )
        XCTAssertEqual(first.result, .creationIncomplete)
        XCTAssertNotNil(first.sessionID)
        XCTAssertEqual(first.reason, .saveFailed)
        let capturedTabID = publishedTabID.withLock { $0 }
        XCTAssertNotNil(capturedTabID)
        await Task { @MainActor in
            XCTAssertEqual(window.workspaceManager.activeWorkspaceID, elsewhere.id)
            let retainedDestination = window.workspaceManager.workspaces.first { $0.id == destination.id }
            XCTAssertEqual(retainedDestination?.composeTabs.count(where: {
                $0.activeAgentSessionID == first.sessionID
            }), 1)
            XCTAssertEqual(capturedTabID, retainedDestination?.composeTabs.first(where: {
                $0.activeAgentSessionID == first.sessionID
            })?.id)
        }.value
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        await Task { @MainActor in
            await window.workspaceManager.switchWorkspace(
                to: destination, saveState: false, reason: "restoreLaneDestination"
            )
            window.agentModeViewModel.test_setAfterDurableChildTabCreation(nil)
        }.value
        let replay = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint, request: request,
            resolveDestination: { .available(.init(windowID: windowID, workspaceID: destination.id, workspaceName: destination.name)) }
        )
        XCTAssertEqual(replay.result, .creationIncomplete)
        XCTAssertEqual(replay.sessionID, first.sessionID)
        XCTAssertTrue(replay.duplicate)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        await MainActor.run {
            let restoredDestination = window.workspaceManager.workspaces.first { $0.id == destination.id }
            XCTAssertEqual(restoredDestination?.composeTabs.count(where: {
                $0.activeAgentSessionID == first.sessionID
            }), 1)
        }
        await cleanup()
    }

    func testLaneSameSessionRebindAfterHostSaveCannotAdoptReplacementProof() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.host.beforeLaneCreationReturn = {
            var replacement = self.makeCandidate(
                windowID: lane.windowID, sessionID: lane.sessionID,
                workspaceID: lane.workspaceID, tabID: lane.tabID,
                persistentBindingGeneration: UUID(),
                bindingTransitionGeneration: lane.bindingTransitionGeneration + 1,
                displayName: lane.displayName ?? "New lane"
            )
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: AgentPersistentSessionBindingIdentity(
                    tabID: replacement.tabID, sessionID: replacement.sessionID,
                    generation: replacement.persistentBindingGeneration!
                ),
                bindingTransitionGeneration: replacement.bindingTransitionGeneration
            )
            replacement.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
            fixture.host.laneCandidate = replacement
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.reason, .addFailed)
        XCTAssertFalse(receipt.linked)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneAdmitsExactAdvertisedAntigravityModelOnlyWhenDestinationIsAvailable() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let windowID = fixture.observer.windowID
        let availability = AgentModelCatalog.AvailabilityContext.none.assumingAvailable(.antigravity)
        let catalog = AgentModelCatalogRuntime.shared
        let model = "fixture-gemini-low"
        XCTAssertTrue(catalog.record([
            AgentModelOption(rawValue: model, displayName: "Fixture Gemini", description: nil, isDefault: true)
        ], for: .antigravity, generation: catalog.productionGeneration(for: .antigravity)))
        defer { catalog.invalidate(.antigravity) }
        XCTAssertEqual(try catalog.selection("antigravity:\(model)", availability: availability).storedModelRaw, model)

        for (key, modelID, destinationAvailability) in [
            ("unadvertised", "antigravity:fixture-gemini-high", availability),
            ("unavailable", "antigravity:\(model)", .none),
            ("available", "antigravity:\(model)", availability)
        ] {
            fixture.host.modelAvailabilityByWindow[windowID] = destinationAvailability
            let receipt = await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: .init(idempotencyKey: key, role: nil, modelID: modelID, sessionName: nil, message: nil, workflowReference: nil)
            )
            if key == "available" {
                XCTAssertEqual(receipt.result, .created, "Unexpected refusal: \(receipt.reason as Any)")
                XCTAssertTrue(receipt.linked)
                XCTAssertEqual(fixture.host.laneCreationCount, 1)
                XCTAssertEqual(fixture.host.lastLaneSelection?.agentRaw, "antigravity")
                XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, model)
                XCTAssertNil(fixture.host.lastLaneSelection?.reasoningEffortRaw)
                XCTAssertTrue(fixture.host.sendRequests.isEmpty)
            } else {
                XCTAssertEqual(receipt.reason, .modelUnavailable, key)
                XCTAssertEqual(fixture.host.laneCreationCount, 0, key)
            }
        }
    }

    func testLaneModelRefusalDiagnosticEmitsOnlyFixedFields() async {
        typealias Diagnostic = AgentSessionLaneModelRefusalDiagnostic
        let cases: [(Diagnostic.Stage, Diagnostic.Reason, String)] = [
            (
                .initialResolution,
                .admission(.invalidID),
                "stage=initial_resolution reason=model_id_invalid"
            ),
            (
                .initialResolution,
                .admission(.unavailable),
                "stage=initial_resolution reason=model_agent_unavailable"
            ),
            (
                .initialResolution,
                .admission(.catalogueUnavailable),
                "stage=initial_resolution reason=model_catalog_unavailable"
            ),
            (
                .preAllocationRevalidation,
                .admission(.unadvertised),
                "stage=pre_allocation_revalidation reason=model_not_advertised"
            ),
            (
                .preAllocationRevalidation,
                .selectionChanged,
                "stage=pre_allocation_revalidation reason=model_selection_changed"
            )
        ]
        for (stage, reason, expected) in cases {
            var lines: [String] = []
            Diagnostic.record(stage: stage, reason: reason) { lines.append($0) }
            XCTAssertEqual(lines, ["Lane model refused \(expected)"])
        }
    }

    func testCrossWindowAntigravityLaneRequiresCurrentAdvertisedIndex() async throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        XCTAssertNotEqual(lane.windowID, fixture.observer.windowID)

        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let (listing, destination, destinationAvailability) = await MainActor.run {
            let listing = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { true },
                antigravityCLIInstalledProvider: { false },
                devinRuntimeInstalledProvider: { false }
            )
            let destination = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
                antigravityRuntimeInstalledProvider: { true },
                antigravityCLIInstalledProvider: { false },
                devinRuntimeInstalledProvider: { false }
            )
            return (listing, destination, destination.agentAvailability)
        }
        fixture.host.modelAvailabilityByWindow[fixture.observer.windowID] = .some(.none)
        fixture.host.modelAvailabilityByWindow[lane.windowID] = destinationAvailability
        let catalog = AgentModelCatalogRuntime.shared
        let registry = catalog.acpRegistry
        registry.test_reset(providerID: .antigravity)
        defer { registry.test_reset(providerID: .antigravity) }
        let raw = "gemini-3.8-flash-low"
        let id = "antigravity:\(raw)"
        let option = AgentModelOption(rawValue: raw, displayName: "Fixture Flash", description: nil, isDefault: true)
        XCTAssertTrue(registry.updateDiscoveredModels(.init(options: [option], currentModelRaw: raw), for: .antigravity))

        func listModels() async {
            let availability = await MainActor.run { listing.agentModeAvailabilityContext }
            let entry = AgentModelCatalog.discoveryAgents(availability: availability).first { $0.agent == .antigravity }
            XCTAssertTrue(entry?.models.contains { $0.modelID == id } == true)
        }
        func create(_ key: String) async -> AgentSessionLaneCreateReceipt {
            await fixture.bridge.createLane(observerEndpoint: fixture.observer.domainEndpoint, request: .init(
                idempotencyKey: key, role: nil, modelID: id, sessionName: nil, message: nil, workflowReference: nil
            )) {
                .available(.init(windowID: lane.windowID, workspaceID: lane.workspaceID, workspaceName: "Destination"))
            }
        }

        await listModels()
        catalog.invalidate(.antigravity)
        let currentDestAvailability = await MainActor.run { destination.agentAvailability }
        XCTAssertThrowsError(try catalog.selection(id, availability: currentDestAvailability)) {
            XCTAssertEqual($0 as? AgentModelCatalogRuntime.AdmissionError, .catalogueUnavailable)
        }
        let refused = await create("invalidated")
        XCTAssertEqual(refused.reason, .modelUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)

        await listModels()
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = { catalog.invalidate(.antigravity) }
        let revalidationRefusal = await create("invalidated-during-admission")
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = nil
        XCTAssertEqual(revalidationRefusal.reason, .modelUnavailable)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)

        await listModels()
        let accepted = await create("republished")
        XCTAssertEqual(accepted.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        XCTAssertEqual(fixture.host.lastLaneSelection?.modelRaw, raw)
    }

    func testLaneCreationWritesIntentInDormantPersistenceMode() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture, mode: .dormant)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture)
        )
        XCTAssertEqual(receipt.result, .created)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertTrue(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: lane.sessionID
        )))
    }

    func testLaneFirstTaskUsesOrdinaryAttributedSendAfterLiveAdd() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, message: "Build the API")
        )
        XCTAssertEqual(receipt.result, .created)
        XCTAssertEqual(receipt.firstTask, .delivered)
        XCTAssertTrue(receipt.linked)
        let request = try XCTUnwrap(fixture.host.sendRequests.first?.request)
        XCTAssertEqual(request.message, "Build the API")
        XCTAssertEqual(request.observerSessionID, fixture.observer.sessionID)
        XCTAssertEqual(fixture.host.sendRequests.first?.candidate.sessionID, lane.sessionID)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testCreatedLaneFirstTaskCanRequestAttentionFromItsCrossWindowCreator() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        // The creator starts inbound-only: creation must establish its first outbound baseline.
        let seed = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.target.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        guard case .added = seed else { return XCTFail("seed link failed") }
        XCTAssertNil(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        let lane = prepareCreatedLane(fixture)
        XCTAssertNotEqual(lane.windowID, fixture.observer.windowID)
        XCTAssertNotEqual(lane.workspaceID, fixture.observer.workspaceID)
        stageReadyTarget(fixture)
        var attentionResult: AgentSessionLinkRuntimeBridge.AttentionRequestDisposition?
        fixture.host.beforeSendCommit = {
            attentionResult = await fixture.bridge.requestAttention(
                targetEndpoint: lane.domainEndpoint,
                observerSessionID: fixture.observer.sessionID
            )
        }
        let created = await fixture.bridge.createLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "create-and-attend", message: "Do the first task")
        ) {
            .available(AgentSessionLaneDestination(windowID: lane.windowID, workspaceID: lane.workspaceID, workspaceName: "Original destination"))
        }
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(created.firstTask, .delivered)
        XCTAssertEqual(attentionResult, .accepted(hasWaitingOn: false))
        let notices = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        XCTAssertEqual(notices.attentionRequests.map(\.targetSessionID), [lane.sessionID])
        let inverse = await fixture.authority.authorizeRequestAttention(
            requesterEndpoint: lane.domainEndpoint,
            liveEndpoints: Set(fixture.host.candidates.map(\.domainEndpoint))
        )
        XCTAssertEqual(notices.attentionRequests.first?.reference, try inverse.get().reference)
        let outbound = await fixture.authority.hasActiveOutboundLink(observerEndpoint: lane.domainEndpoint)
        XCTAssertFalse(outbound, "attention does not create a reverse grant")
    }

    func testCreatedLaneCanRetireAfterFirstTaskTurn() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let created = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "create-then-retire", message: "Run the first turn")
        )
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(created.firstTask, .delivered)
        XCTAssertEqual(fixture.host.sendRequests.first?.candidate.sessionID, lane.sessionID)
        let retired = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: lane.sessionID
        )
        XCTAssertEqual(retired, .retired(sessionID: lane.sessionID))
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
        XCTAssertFalse(fixture.host.candidates.contains(where: { $0.sessionID == lane.sessionID }))
    }

    func testLaneFreezeDuringDurableCreationKeepsSessionButNeverAdds() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        let entered = expectation(description: "lane save is suspended")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "frozen creation settles")
        var outcome: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            outcome = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture)
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        fixture.bridge.freezeForTermination()
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome?.result, .creationIncomplete)
        XCTAssertEqual(outcome?.reason, .shuttingDown)
        XCTAssertEqual(outcome?.sessionID, lane.sessionID)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneCreationCannotLinkAfterSoleDirectGrantStopsDuringHostSave() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture),
              let reference = await linkReference(fixture)
        else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        fixture.host.beforeLaneCreationReturn = {
            let stop = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: reference
            )
            XCTAssertEqual(stop, .stopped)
        }
        let receipt = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "revoked-before-add", message: "Do work")
        )
        XCTAssertEqual(receipt.result, .creationIncomplete)
        XCTAssertEqual(receipt.sessionID, lane.sessionID)
        XCTAssertFalse(receipt.linked)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneDeletionDuringCreationKeepsSavedSessionUnlinkedAndStartsNoTask() async throws {
        AgentSessionDeletionRegistry.shared.test_reset()
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let lane = prepareCreatedLane(fixture)
        var deletion: AgentSessionDeletionRegistry.AttemptToken?
        fixture.host.beforeLaneCreationReturn = {
            do {
                deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: lane.sessionID)
            } catch {
                XCTFail("Deletion admission failed: \(error)")
                return
            }
        }
        let completed = expectation(description: "creation settles after deletion begins")
        var receipt: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            receipt = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, message: "Must not dispatch")
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        if let deletion {
            AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion)
        }
        AgentSessionDeletionRegistry.shared.test_reset()
        XCTAssertEqual(receipt?.result, .creationIncomplete)
        XCTAssertEqual(receipt?.sessionID, lane.sessionID)
        XCTAssertFalse(receipt?.linked ?? true)
        XCTAssertTrue(fixture.host.sendRequests.isEmpty)
        let inbound = await fixture.authority.links(forTarget: lane.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testConcurrentLaneCapAdmissionCountsInFlightCreations() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let admitted = expectation(description: "eight creations entered the host")
        admitted.expectedFulfillmentCount = 8
        var releases: [CheckedContinuation<Void, Never>] = []
        fixture.host.beforeLaneCreationReturn = {
            admitted.fulfill()
            await withCheckedContinuation { releases.append($0) }
        }
        let completed = expectation(description: "frozen admitted creations settled")
        completed.expectedFulfillmentCount = 8
        for index in 0 ..< 8 {
            Task { @MainActor in
                _ = await createLane(
                    fixture,
                    observerEndpoint: fixture.observer.domainEndpoint,
                    request: laneRequest(fixture, key: "cap-\(index)")
                )
                completed.fulfill()
            }
        }
        await fulfillment(of: [admitted], timeout: 4)
        let refused = expectation(description: "over-cap attempt refuses without waiting for a host save")
        var ninth: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            ninth = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "cap-9")
            )
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 3)
        XCTAssertEqual(ninth?.reason, .ledgerFull)
        XCTAssertEqual(fixture.host.laneCreationCount, 8)
        fixture.bridge.freezeForTermination()
        for release in releases {
            release.resume()
        }
        await fulfillment(of: [completed], timeout: 4)
    }

    func testOneRemainingLaneSlotAdmitsOnlyOneOfTwoOverlappingCreators() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let existing = makeCandidate(windowID: 20 + index)
            fixture.host.candidates.append(existing)
            fixture.host.laneProvenance[existing.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: existing.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let entered = expectation(description: "one allocation entered")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            entered.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "admitted creation settled")
        var first: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "one-slot-first")
            )
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 3)
        let second = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "one-slot-second")
        )
        XCTAssertEqual(second.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
    }

    func testFinalLaneAuthorizationRecountsSettledCompetingReservation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let lane = makeCandidate(windowID: 220 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let allocating = expectation(description: "competitor owns the final slot")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeLaneCreationReturn = {
            fixture.host.beforeLaneCreationReturn = nil
            allocating.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let competitor = Task { @MainActor in
            await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "final-slot-competitor")
            )
        }
        await fulfillment(of: [allocating], timeout: 3)
        var authorizationInterleaved = false
        fixture.bridge.test_beforeLaneCapCallerValidation = {
            fixture.bridge.test_beforeLaneCapCallerValidation = nil
            authorizationInterleaved = true
            release?.resume()
            release = nil
            _ = await competitor.value
            // Completion publishes lane 12 and releases its reservation while the other
            // request still holds an inventory of 11. Its last authorization may suspend.
            _ = self.prepareCreatedLane(fixture)
        }
        let refused = await createLane(
            fixture, observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "final-slot-stale-inventory")
        )
        XCTAssertTrue(authorizationInterleaved, "must finish the competitor during final authorization")
        // Settle even if admission skips the seam, so a failed witness cannot leak a parked task.
        release?.resume()
        release = nil
        let created = await competitor.value
        XCTAssertEqual(created.result, .created)
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(refused.laneCount, AgentSessionLanePolicy.agentSessionLaneMaximumCount)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testDuplicateLaneIncarnationDoesNotFreeACreatorSlot() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        var firstLane: AgentSessionLinkEndpointCandidate?
        for index in 0 ..< AgentSessionLanePolicy.agentSessionLaneMaximumCount {
            let lane = makeCandidate(windowID: 70 + index)
            if firstLane == nil {
                firstLane = lane
            }
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        let original = try XCTUnwrap(firstLane)
        fixture.host.candidates.append(makeCandidate(windowID: 90, sessionID: original.sessionID))
        _ = prepareCreatedLane(fixture)
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "duplicate-target")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        fixture.host.candidates.removeAll { $0.domainEndpoint == original.domainEndpoint }
        let staleGrant = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "stale-target-binding")
        )
        XCTAssertEqual(staleGrant.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
        guard let reference = await linkReference(fixture, target: original.sessionID) else {
            return XCTFail("linked lane reference missing")
        }
        let stopped = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: original.domainEndpoint,
            expectedReference: reference
        )
        XCTAssertEqual(stopped, .stopped)
        let retried = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "stale-target-binding")
        )
        XCTAssertEqual(retried.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 1)
    }

    func testCreatorIncarnationsShareSettledLaneCap() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let sibling = makeCandidate(windowID: 91, sessionID: fixture.observer.sessionID)
        fixture.host.candidates.append(sibling)
        for index in 0 ..< AgentSessionLanePolicy.agentSessionLaneMaximumCount {
            let lane = makeCandidate(windowID: 100 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            let creator = index.isMultiple(of: 2) ? fixture.observer : sibling
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: creator.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "duplicate-creator")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testExternalActivationDuringCapInventoryForcesRecount() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 1) {
            let lane = makeCandidate(windowID: 120 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        let external = makeCandidate(windowID: 129)
        fixture.host.candidates.append(external)
        fixture.host.laneProvenance[external.domainEndpoint] = fixture.observer.sessionID
        _ = prepareCreatedLane(fixture)
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = {
            fixture.bridge.test_afterLaneCapInventoryBeforeRevision = nil
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: external.domainEndpoint
            ) else { XCTFail("external Add failed")
                return
            }
        }
        let refused = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "external-add")
        )
        XCTAssertEqual(refused.reason, .laneLimitReached)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLaneCapChurnCancellationSettlesWithinTimeBudget() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        _ = prepareCreatedLane(fixture)
        let churnTargets = (0 ..< 4).map { makeCandidate(windowID: 180 + $0) }
        fixture.host.candidates.append(contentsOf: churnTargets)
        var churnCount = 0
        fixture.bridge.test_afterLaneCapInventoryBeforeRevision = {
            guard churnCount < churnTargets.count else { return }
            let target = churnTargets[churnCount]
            churnCount += 1
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: target.domainEndpoint
            ) else { XCTFail("authority churn Add failed")
                return
            }
            if churnCount == 3 {
                fixture.bridge.freezeForTermination()
            }
        }
        let done = expectation(description: "cancelled cap inventory settled")
        var outcome: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            let receipt = await createLane(
                fixture, observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "churn-cancel")
            )
            outcome = receipt
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(outcome?.reason, .shuttingDown)
        XCTAssertEqual(fixture.host.laneCreationCount, 0)
    }

    func testLinkedLaneInFirstSendIsNotCountedAgainAsReservation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        for index in 0 ..< (AgentSessionLanePolicy.agentSessionLaneMaximumCount - 2) {
            let lane = makeCandidate(windowID: 140 + index)
            fixture.host.candidates.append(lane)
            fixture.host.laneProvenance[lane.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: lane.domainEndpoint
            ) else { return XCTFail("seed lane \(index) failed") }
        }
        _ = prepareCreatedLane(fixture)
        stageReadyTarget(fixture)
        let sending = expectation(description: "first lane linked and entered attributed send")
        var release: CheckedContinuation<Void, Never>?
        fixture.host.beforeSendCommit = {
            fixture.host.beforeSendCommit = nil
            sending.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let completed = expectation(description: "first creation settled")
        var first: AgentSessionLaneCreateReceipt?
        Task { @MainActor in
            first = await createLane(
                fixture,
                observerEndpoint: fixture.observer.domainEndpoint,
                request: laneRequest(fixture, key: "first-send", message: "First task")
            )
            completed.fulfill()
        }
        await fulfillment(of: [sending], timeout: 3)
        _ = prepareCreatedLane(fixture)
        let second = await createLane(
            fixture,
            observerEndpoint: fixture.observer.domainEndpoint,
            request: laneRequest(fixture, key: "last-slot")
        )
        XCTAssertEqual(second.result, .created)
        XCTAssertEqual(fixture.host.laneCreationCount, 2)
        release?.resume()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(first?.result, .created)
    }

    func testLaneRetirementStopsBareAndStashesWithinTimeBudget() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let completed = expectation(description: "retirement settles without pair-lane self-deadlock")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 0)
        XCTAssertFalse(fixture.host.candidates.contains(fixture.target))
    }

    func testLaneRetirementRefusesLaneWithRunningChildSession() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.activeChildSessionIDsByParent[fixture.target.sessionID] = [UUID()]
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseChildren))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testLaneRetirementRefusesUnindexedPersistedActiveChild() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        fixture.host.persistedActiveChildSessionIDsByParent[fixture.target.sessionID] = [UUID()]
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseDiskChild))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetireRemovesDurableRowAfterFencedUnchangedAddBumpedAssertion() async throws {
        let fixture = makeFixture()
        let directory = try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let inserted = expectation(description: "unchanged assertion committed")
        var release: CheckedContinuation<Void, Never>?
        fixture.bridge.test_afterAddInsertionBeforeEstablishment = { pair in
            guard pair.targetSessionID == fixture.target.sessionID else { return }
            inserted.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let addCompleted = expectation(description: "racing Add settled")
        Task { @MainActor in
            _ = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint
            )
            addCompleted.fulfill()
        }
        await fulfillment(of: [inserted], timeout: 3)
        let retirementDone = expectation(description: "retirement settles despite the paused Add")
        var retired: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            retired = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            retirementDone.fulfill()
        }
        await fulfillment(of: [retirementDone], timeout: 3)
        XCTAssertEqual(retired, .retired(sessionID: fixture.target.sessionID))
        release?.resume()
        await fulfillment(of: [addCompleted], timeout: 3)
        let saved = await savedLaneIntents(in: directory)
        XCTAssertFalse(saved.contains(AgentSessionOversightIntent(
            observerSessionID: fixture.observer.sessionID,
            targetSessionID: fixture.target.sessionID
        )))
    }

    func testLaneRetirementRefusesBusyAndOtherRelationshipsWithoutStopping() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.host.retirePreflightAllowed = false
        let busy = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(busy, .notRetired(sessionID: fixture.target.sessionID, reason: .laneBusy))
        fixture.host.retirePreflightAllowed = true
        let other = makeCandidate(windowID: 4)
        fixture.host.candidates.append(other)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerEndpoint: other.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        ) else { return XCTFail("second link failed") }
        let inUse = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(inUse, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 2)
    }

    func testLaneRetirementRequiresCreatorProvenanceAndUniqueLiveIncarnation() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let ordinary = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(ordinary, .notRetired(sessionID: fixture.target.sessionID, reason: .notRetirable))
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        let duplicate = makeCandidate(
            windowID: 5,
            sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID,
            tabID: fixture.target.tabID,
            persistentBindingGeneration: UUID()
        )
        fixture.host.candidates.append(duplicate)
        let ambiguous = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(ambiguous, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseBindings))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetirementRejectsDuplicateBindingInInactiveWorkspace() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.host.hiddenBindingsBySessionID[fixture.target.sessionID] = 1
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseBindings))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertEqual(inbound.items.count, 1)
    }

    func testRetiringFenceRejectsLaneAsObserverAtFinalCutoff() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let other = makeCandidate(windowID: 44)
        fixture.host.candidates.append(other)
        var racedAdd: AgentMonitorAddOutcome?
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            racedAdd = await fixture.bridge.addMonitorLink(
                observerEndpoint: fixture.target.domainEndpoint,
                targetEndpoint: other.domainEndpoint
            )
        }
        let completed = expectation(description: "retirement settles after observer-side race")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        if case .failed(.closing) = racedAdd {} else {
            XCTFail("retiring observer Add was not fenced")
        }
        XCTAssertEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
        XCTAssertTrue(outbound.items.isEmpty)
    }

    func testRetiringFenceRejectsSecondIncarnationOfLaneAsObserver() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let other = makeCandidate(windowID: 44)
        fixture.host.candidates.append(other)
        var racedAdd: AgentMonitorAddOutcome?
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            let duplicate = self.makeCandidate(
                windowID: 45, sessionID: fixture.target.sessionID,
                displayName: "Second incarnation"
            )
            fixture.host.candidates.append(duplicate)
            racedAdd = await fixture.bridge.addMonitorLink(
                observerEndpoint: duplicate.domainEndpoint,
                targetEndpoint: other.domainEndpoint
            )
            fixture.host.candidates.removeAll { $0.domainEndpoint == duplicate.domainEndpoint }
        }
        _ = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        if case .failed(.closing) = racedAdd {} else {
            XCTFail("second incarnation escaped the retirement fence: \(String(describing: racedAdd))")
        }
        let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
        XCTAssertTrue(outbound.items.isEmpty)
    }

    func testLaneStashRefusalAfterStopReportsUnlinkedNotStashed() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let transcript = AgentSessionLinkTranscriptPage(
            items: [AgentSessionLinkTranscriptItem(
                itemID: UUID().uuidString, sequenceIndex: 0, role: .assistant,
                text: "Retained transcript", toolName: nil, toolStatus: nil,
                attachmentNote: nil, timestamp: Date(timeIntervalSince1970: 100)
            )],
            nextAnchor: nil, hasMore: false, cursorReset: false, cursorResetReason: nil,
            omittedThinkingCount: 0, truncated: false, outputUTF8Bytes: 19
        )
        fixture.host.transcriptPages[fixture.target.sessionID] = transcript
        fixture.host.beforeRetireCommit = { fixture.host.retireCommitAllowed = false }
        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(outcome, .unlinkedNotStashed(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        XCTAssertEqual(fixture.host.transcriptPages[fixture.target.sessionID]?.items.first?.text, "Retained transcript")
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
    }

    func testLaneRetirementWithUnsavedUnlinkReportsUnlinkedNotStashed() async throws {
        let fixture = makeFixture()
        let gate = TestOversightWriteGate()
        try installLaneIntentStore(fixture, beforeCommit: { try gate.check() })
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        await fixture.bridge.intentStore?.serializationBarrier()
        gate.failsNextWrites = true

        let outcome = await fixture.bridge.retireLane(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )

        XCTAssertEqual(outcome, .unlinkedNotStashed(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
        XCTAssertTrue(inbound.items.isEmpty)
        gate.failsNextWrites = false
        await fixture.bridge.intentStore?.retrySaving()
    }

    func testUserStopAndReAddAfterRetireAuthorizationNeverStashesReplacementGeneration() async throws {
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        let originalReference = await linkReference(fixture)
        let original = try XCTUnwrap(originalReference)
        fixture.bridge.test_afterRetireAuthorizationBeforeFence = {
            let stopped = await fixture.bridge.stopMonitorLink(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetEndpoint: fixture.target.domainEndpoint,
                expectedReference: original
            )
            guard case .stopped = stopped else { return XCTFail("user Stop failed: \(stopped)") }
            guard case .added = await self.addLink(fixture) else { return XCTFail("user re-Add failed") }
        }
        let completed = expectation(description: "retirement rejects stale generation")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(outcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundLink))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
        let replacementReference = await linkReference(fixture)
        let replacement = try XCTUnwrap(replacementReference)
        XCTAssertNotEqual(replacement, original)
    }

    func testCommittedDeletionAfterRetireAuthorizationNeverStashes() async throws {
        AgentSessionDeletionRegistry.shared.test_reset()
        defer { AgentSessionDeletionRegistry.shared.test_reset() }
        let fixture = makeFixture()
        try installLaneIntentStore(fixture)
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        guard case .added = await addLink(fixture) else { return XCTFail("seed link failed") }
        fixture.bridge.test_afterRetireRelationshipPrecheck = {
            do {
                let deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(
                    sessionID: fixture.target.sessionID
                )
                await AgentSessionDeletionRegistry.shared.didCommitDurableDeletion(deletion)
            } catch {
                XCTFail("Deletion admission failed: \(error)")
                return
            }
        }
        let completed = expectation(description: "retirement settles after committed deletion")
        var outcome: AgentSessionLaneRetireOutcome?
        Task { @MainActor in
            outcome = await fixture.bridge.retireLane(
                observerEndpoint: fixture.observer.domainEndpoint,
                targetSessionID: fixture.target.sessionID
            )
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertNotEqual(outcome, .retired(sessionID: fixture.target.sessionID))
        XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
    }

    func testRetiringFenceRejectsRacingAddPastPreflightAndReservationForBothDirections() async throws {
        let cases: [(label: String, windowID: Int, laneIsObserver: Bool, saved: Bool)] = [
            ("inbound Add targeting retiring lane", 4, false, false),
            ("outbound Add observed by retiring lane", 45, true, false),
            ("saved inbound Add targeting retiring lane", 4, false, true),
            ("saved outbound Add observed by retiring lane", 45, true, true)
        ]

        for scenario in cases {
            let fixture = makeFixture()
            if scenario.saved { try installLaneIntentStore(fixture) }
            fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
            guard case .added = await addLink(fixture) else {
                XCTFail("seed link failed (\(scenario.label))")
                continue
            }
            let other = makeCandidate(windowID: scenario.windowID)
            fixture.host.candidates.append(other)
            let observer = scenario.laneIsObserver ? fixture.target : other
            let target = scenario.laneIsObserver ? other : fixture.target
            let reserved = expectation(description: "racing Add owns a reservation (\(scenario.label))")
            var releaseAdd: CheckedContinuation<Void, Never>?
            fixture.bridge.test_afterReservationBeforeActivation = { pair in
                guard pair.observerSessionID == observer.sessionID else { return }
                reserved.fulfill()
                await withCheckedContinuation { releaseAdd = $0 }
            }
            let addCompleted = expectation(description: "racing Add settled (\(scenario.label))")
            var addOutcome: AgentMonitorAddOutcome?
            Task { @MainActor in
                addOutcome = await fixture.bridge.addMonitorLink(
                    observerEndpoint: observer.domainEndpoint,
                    targetEndpoint: target.domainEndpoint
                )
                addCompleted.fulfill()
            }
            await fulfillment(of: [reserved], timeout: 3)
            if !scenario.saved {
                fixture.host.beforeRetireCommit = {
                    releaseAdd?.resume()
                    releaseAdd = nil
                    await self.fulfillment(of: [addCompleted], timeout: 3)
                }
            }
            let retired = expectation(description: "retire settled with racing Add fenced (\(scenario.label))")
            var retireOutcome: AgentSessionLaneRetireOutcome?
            Task { @MainActor in
                retireOutcome = await fixture.bridge.retireLane(
                    observerEndpoint: fixture.observer.domainEndpoint,
                    targetSessionID: fixture.target.sessionID
                )
                retired.fulfill()
            }
            await fulfillment(of: [retired], timeout: 3)
            if let releaseAdd {
                releaseAdd.resume()
                await fulfillment(of: [addCompleted], timeout: 3)
            }
            // A saved Add already owns a relationship even though activation is suspended.
            // A bare reservation, by contrast, must still lose to a retiring endpoint.
            if scenario.saved {
                XCTAssertEqual(retireOutcome, .notRetired(sessionID: fixture.target.sessionID, reason: .laneInUseInboundCount), scenario.label)
                XCTAssertTrue(fixture.host.candidates.contains(fixture.target))
                guard case .added? = addOutcome else { return XCTFail("Saved Add failed: \(scenario.label)") }
                let original = await linkReference(fixture)
                XCTAssertNotNil(original)
                if let store = fixture.bridge.intentStore { await awaitOutboxSettled(store) }
                continue
            }
            XCTAssertEqual(retireOutcome, .retired(sessionID: fixture.target.sessionID), scenario.label)
            XCTAssertEqual(addOutcome, .failed(.closing), scenario.label)
            if scenario.laneIsObserver {
                let outbound = await fixture.authority.links(forObserver: fixture.target.sessionID)
                XCTAssertTrue(outbound.items.isEmpty, scenario.label)
            } else {
                let inbound = await fixture.authority.links(forTarget: fixture.target.sessionID)
                XCTAssertTrue(inbound.items.isEmpty, scenario.label)
            }
        }
    }
}

// MARK: - Helpers

private extension AgentSessionLinkRuntimeBridge {
    /// Sends with no per-message workflow.
    ///
    /// Every case above this line predates the override and exercises the plain path; the workflow
    /// cases call the full API. Deliberately a forwarding overload rather than a production default:
    /// a real caller that forgets to pass a workflow must not silently drop the user's one.
    func send(
        target: AuthorizedTarget,
        message: String,
        idempotencyKey: String
    ) async -> SendOutcome {
        await send(
            target: target,
            message: message,
            idempotencyKey: idempotencyKey,
            workflowReference: nil
        )
    }
}

/// Uses the existing fake endpoint host with the production shared bridge/authority. The native
/// adapters' final synchronous consume therefore cannot be replaced by an always-true test hook.
@AgentSessionActor
final class AgentSessionLinkTransportLocalInputFixture {
    let viewModel: AgentModeViewModel
    let host = AgentSessionLinkRuntimeBridgeTests.FakeEndpointHost()
    let bridge = AgentSessionLinkRuntimeBridge.shared
    let observer: DomainAgentSessionLinkEndpointIdentity
    let target: AgentSessionLinkEndpointCandidate
    private var tick: TimeInterval = 1000
    private var lastBaseline: AgentSessionLinkPromptRenderResult?

    private init(viewModel: AgentModeViewModel, observer: DomainAgentSessionLinkEndpointIdentity) {
        self.viewModel = viewModel
        self.observer = observer
        func candidate(_ endpoint: DomainAgentSessionLinkEndpointIdentity, name: String) -> AgentSessionLinkEndpointCandidate {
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
                displayName: name,
                providerDisplayName: "Fake",
                locationLabel: nil,
                restorationReadiness: readiness
            )
        }
        target = candidate(.init(
            windowID: 702,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        ), name: "Alpha")
        host.candidates = [candidate(observer, name: "Delta"), target]
        host.promptViewModel = viewModel
        host.localInputIndexes[target.domainEndpoint] = .init()
    }

    static func install(on viewModel: AgentModeViewModel, session: AgentTabSession) async throws -> AgentSessionLinkTransportLocalInputFixture {
        // These tests exercise existing manually permitted transports, not automatic scheduling.
        // Explicit fixture state prevents a saved default from launching a competing fake run.
        session.oversight.autoWakeOnUpdates = false
        session.oversight.retirePeriodicScheduling()
        await viewModel.test_ensureRuntimeBootstrapped()
        let endpoint = try XCTUnwrap(viewModel.w25_currentRuntimeScope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let fixture = AgentSessionLinkTransportLocalInputFixture(viewModel: viewModel, observer: endpoint)
        fixture.bridge.attach(host: fixture.host)
        guard case .added = await fixture.bridge.addMonitorLink(observerSessionID: endpoint.sessionID, rawTargetSessionID: fixture.target.sessionID.uuidString) else {
            throw NSError(domain: "LocalInputTransportFixture", code: 1)
        }
        await fixture.status(.running)
        return fixture
    }

    func status(_ status: DomainAgentSessionLinkStatus) async {
        tick += 1
        host.snapshotOverrides[target.sessionID] = .init(
            sessionID: target.sessionID,
            displayName: "Alpha",
            providerDisplayName: "Fake",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "Summary complete.",
            visibleRowCount: Int(tick),
            lastActivityAt: Date(timeIntervalSince1970: tick)
        )
        host.fireObservation(for: target.sessionID)
        await bridge.test_settleProjections()
    }

    func correction(_ text: String) async {
        await status(.running)
        host.localInputIndexes[target.domainEndpoint]?.settle(.user(text, sequenceIndex: Int(tick), userInputOrigin: .localComposer), at: Int(tick))
        await status(.idle)
        if let inventory = host.publishedPromptInventories[observer.sessionID], let snapshot = host.publishedPassiveNoticesByEndpoint[observer] {
            lastBaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
            XCTAssertNotNil(bridge.localInputDecoration(observer: observer, inventory: inventory, baseline: lastBaseline!))
        } else { XCTFail("Expected an existing selected status entry") }
    }

    func assertConsumed(file: StaticString = #filePath, line: UInt = #line) throws {
        let inventory = try XCTUnwrap(host.publishedPromptInventories[observer.sessionID], file: file, line: line)
        // Acceptance may have removed the row. Probe the frozen real baseline so this cannot pass
        // vacuously simply because the status receipt was accepted.
        let baseline = try XCTUnwrap(lastBaseline, file: file, line: line)
        XCTAssertNil(bridge.localInputDecoration(observer: observer, inventory: inventory, baseline: baseline), file: file, line: line)
    }

    func cleanup() async {
        let links = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
        for link in links.items {
            await bridge.revokeLink(linkID: link.linkID, generation: link.generation)
        }
        await MainActor.run { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        await bridge.test_settleProjections()
    }
}

private extension Result {
    var failure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }

    var success: Success? {
        guard case let .success(value) = self else { return nil }
        return value
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    func testWatchOnlyPassiveSampleOmitsManagedMetadataFromAcceptedObservation() async throws {
        let fixture = makeFixture()
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .awaitingUser, board: .empty, idleForSend: false,
                pendingInteractionKind: .approval, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("watch-only activation failed") }
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        fixture.bridge.test_onPassiveSample = nil
        let sample = try XCTUnwrap(samples.last)
        XCTAssertNil(sample.managedMetadata)
        XCTAssertTrue(sample.hasPendingInteraction)
        XCTAssertNil(sample.runFacts)
    }

    func testSupplementalWaitSeedPublishesInitialProofLossWithoutPublicChange() async throws {
        for pending in [false, true] {
            for lossIsFirstReplay in [false, true] {
                let fixture = makeFixture()
                fixture.host.runFacts[fixture.target.sessionID] = .init(
                    settledThrough: 8, ordinaryThrough: 8, supplementalNeedsUser: pending
                )
                guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
                await fixture.bridge.test_settleProjections()
                let initial = await pollState(fixture)
                let sequence = try XCTUnwrap(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID))
                if !lossIsFirstReplay {
                    fixture.host.fireObservation(for: fixture.target.sessionID)
                    await fixture.bridge.test_settleTargetPublications()
                    XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
                }
                fixture.host.runFacts.removeValue(forKey: fixture.target.sessionID)
                fixture.host.fireObservation(for: fixture.target.sessionID)
                await fixture.bridge.test_settleTargetPublications()
                let envelope = await fixture.authority.observationSnapshot(forTargetEndpoint: fixture.target.domainEndpoint)
                XCTAssertNil(try XCTUnwrap(envelope).runFacts)
                XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence + 1)
                let final = await pollState(fixture)
                XCTAssertEqual(final?.changeSequence, initial?.changeSequence)
            }
        }
    }

    func testNeedsUserPublicationReachesManagedAndWatchObserversWithIndependentReceipts() async throws {
        for supplementary in [false, true] {
            let fixture = makeFixture()
            let other = makeCandidate(windowID: 3, displayName: "Watch observer")
            fixture.host.candidates.append(other)
            func observation(_ pending: Bool) -> DomainAgentSessionObservationSnapshot {
                .init(
                    sessionID: fixture.target.sessionID,
                    displayName: "Worker",
                    providerDisplayName: nil,
                    status: .awaitingUser,
                    board: .empty,
                    idleForSend: false,
                    pendingInteractionKind: pending ? .approval : nil,
                    latestVisibleAssistantPreview: nil,
                    visibleRowCount: 0,
                    lastActivityAt: .distantPast
                )
            }
            fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(false)
            if supplementary {
                fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: false)
            }
            guard case .added = await addLink(fixture),
                  case let .reserved(reservation, _) = await fixture.authority.reserveLink(observer: other.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]),
                  case .activated = await fixture.authority.activateLink(reservation: reservation, initialSnapshot: observation(false), sourcePublicationSequence: 1)
            else { return XCTFail("observer setup failed") }
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, other.sessionID])
            let initial = await pollState(fixture)
            if supplementary {
                fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: true)
            } else {
                fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(true)
            }
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            if !supplementary {
                // No change feed runs in this fixture; public changes need its scoped refresh.
                // Supplemental-only publications must refresh both observers automatically.
                await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, other.sessionID])
            }
            let managed = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
            let watch = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[other.domainEndpoint])
            XCTAssertEqual(managed.attentionRequests.map(\.reason), [.needsUser])
            XCTAssertEqual(watch.attentionRequests.map(\.reason), [.needsUser])
            XCTAssertNil(watch.attentionRequests.first?.managedMetadata)
            XCTAssertTrue(managed.entries.isEmpty)
            XCTAssertTrue(watch.entries.isEmpty)
            if supplementary {
                let final = await pollState(fixture)
                XCTAssertEqual(final?.changeSequence, initial?.changeSequence)
            }
            fixture.bridge.applyPassiveMonitorNoticeReceipt(.init(snapshot: managed), observerEndpoint: fixture.observer.domainEndpoint)
            XCTAssertTrue(try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint]).attentionRequests.isEmpty)
            XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint[other.domainEndpoint]?.attentionRequests, watch.attentionRequests)
        }
    }

    func testManagedPassiveSampleUsesAcceptedCachedObservationWithoutExtraTargetReads() async throws {
        let fixture = makeFixture()
        let observation = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil, status: .idle,
            board: .init(runOutcome: .cancelled, failureReason: .cancelled, sendBlockers: [], subagentRunning: 0, subagentFinished: 1, subagentCountsKnown: true),
            idleForSend: false, pendingInteractionKind: .approval, latestVisibleAssistantPreview: nil,
            visibleRowCount: 0, lastActivityAt: Date(timeIntervalSince1970: 1000),
            context: .init(usedTokens: 75, windowTokens: 100, confidence: .bestEffort)
        )
        fixture.host.snapshotOverrides[fixture.target.sessionID] = observation
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let reads = fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0]
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        fixture.bridge.test_onPassiveSample = nil
        let metadata = try XCTUnwrap(samples.last?.managedMetadata)
        XCTAssertEqual(metadata.contextUsedPercent, 75)
        XCTAssertEqual(metadata.contextCountConfidence, .bestEffort)
        XCTAssertEqual(metadata.runOutcome, .cancelled)
        XCTAssertTrue(metadata.hasPendingInteraction)
        XCTAssertEqual(metadata.directRunningHelperCount, 0)
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], reads)
    }

    func testPrivateCensusAvailabilityRefreshesObserverMetadataWithoutPublicChange() async throws {
        let fixture = makeFixture()
        func observation(known: Bool) -> DomainAgentSessionObservationSnapshot {
            .init(
                sessionID: fixture.target.sessionID,
                displayName: "Worker",
                providerDisplayName: nil,
                status: .idle,
                board: .init(runOutcome: .completed, failureReason: nil, sendBlockers: [], subagentRunning: 0, subagentFinished: 0, subagentCountsKnown: known),
                idleForSend: true,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil,
                visibleRowCount: 0,
                lastActivityAt: .distantPast
            )
        }
        fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(known: false)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let initial = await pollState(fixture)
        var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0) }
        defer { fixture.bridge.test_onPassiveSample = nil }
        for known in [true, false] {
            samples.removeAll()
            fixture.host.snapshotOverrides[fixture.target.sessionID] = observation(known: known)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            let metadata = try XCTUnwrap(samples.last?.managedMetadata, "unchanged-publication fanout must refresh private metadata")
            XCTAssertEqual(metadata.directRunningHelperCount, known ? 0 : nil)
            let refreshed = await pollState(fixture)
            XCTAssertEqual(refreshed?.changeSequence, initial?.changeSequence)
            let passive = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
            XCTAssertTrue(passive.entries.isEmpty, "private availability is not new passive status debt")
        }
    }

    func testChildActivityRefreshesPollWithoutPublicChangeOrPassiveDebt() async throws {
        let fixture = makeFixture()
        let child = UUID()
        func publish(activity: Date) {
            fixture.host.snapshotOverrides[fixture.target.sessionID] = .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil, status: .idle,
                board: .init(
                    runOutcome: .completed, failureReason: nil, sendBlockers: [],
                    subagentRunning: 0, subagentFinished: 1, subagentCountsKnown: true,
                    children: [.init(sessionID: child, name: "Child", running: false, lastActivityAt: activity)]
                ),
                idleForSend: true, pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            )
        }
        publish(activity: .distantPast)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        await fixture.bridge.test_settleProjections()
        let initial = await pollState(fixture)
        let activity = Date(timeIntervalSince1970: 500)
        publish(activity: activity)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let refreshed = await pollState(fixture)
        XCTAssertEqual(refreshed?.snapshot.board.children.first?.lastActivityAt, activity)
        XCTAssertEqual(refreshed?.changeSequence, initial?.changeSequence)
        let passive = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        XCTAssertTrue(passive.entries.isEmpty)
    }

    func testFactsOnlyPublicationPairsWithoutPublicSequenceOrReadinessActivityAndDeduplicates() async throws {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 8, ordinaryThrough: 8)
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let seedValue = await pollState(fixture)
        let seed = try XCTUnwrap(seedValue)
        let reads = fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0]
        let discoveries = fixture.host.candidateReadCount
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 9, ordinaryThrough: 8)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let quietValue = await pollState(fixture)
        let quiet = try XCTUnwrap(quietValue)
        XCTAssertEqual(quiet.changeSequence, seed.changeSequence, "private facts never forge public activity")
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], reads + 1)
        XCTAssertEqual(fixture.host.candidateReadCount, discoveries, "facts fanout uses existing inbound index, not discovery")
        XCTAssertTrue(try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint]).entries.isEmpty)
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 10, ordinaryThrough: 10)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint])
        let entry = try XCTUnwrap(snapshot.entries.first)
        XCTAssertEqual(entry.fromStatus, .idle)
        XCTAssertEqual(entry.toStatus, .idle)
        XCTAssertEqual(entry.runFacts, .init(settledThrough: 10, ordinaryThrough: 10))
        let sequence = fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), sequence)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint[fixture.observer.domainEndpoint], snapshot)
    }

    func testW0dAuthorityAwaitConsumesTheExactPointInTimePairInBothOrderings() async throws {
        for afterAuthorityRead in [false, true] {
            let fixture = makeFixture()
            let old = try XCTUnwrap(AgentRunQuietFacts(settledThrough: 8, ordinaryThrough: 8))
            let newer = try XCTUnwrap(AgentRunQuietFacts(settledThrough: 9, ordinaryThrough: 9))
            fixture.host.runFacts[fixture.target.sessionID] = old
            guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
            fixture.host.snapshotOverrides[fixture.target.sessionID] = quietSnapshot(fixture, status: .awaitingUser)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            var interleaved = false
            var samples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
            fixture.bridge.test_onPassiveSample = { samples.append($0) }
            let accepted = expectation(description: "newer publication accepted")
            fixture.bridge.test_afterTargetPublicationAcceptance = { _ in accepted.fulfill() }
            let interleave: @AgentSessionActor (DomainAgentSessionLinkEndpointIdentity) async -> Void = { endpoint in
                guard endpoint == fixture.target.domainEndpoint, !interleaved else { return }
                interleaved = true
                fixture.host.runFacts[fixture.target.sessionID] = newer
                fixture.host.snapshotOverrides[fixture.target.sessionID] = self.quietSnapshot(fixture, status: .idle)
                fixture.host.fireObservation(for: fixture.target.sessionID)
                await self.fulfillment(of: [accepted], timeout: 5)
            }
            if afterAuthorityRead { fixture.bridge.test_afterPassiveObservationSnapshot = interleave }
            else { fixture.bridge.test_beforePassiveObservationSnapshot = interleave }
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
            fixture.bridge.test_beforePassiveObservationSnapshot = nil
            fixture.bridge.test_afterPassiveObservationSnapshot = nil
            fixture.bridge.test_afterTargetPublicationAcceptance = nil
            XCTAssertTrue(interleaved)
            let first = try XCTUnwrap(samples.first)
            XCTAssertEqual(first.status, afterAuthorityRead ? .waiting : .idle)
            XCTAssertEqual(
                first.runFacts,
                afterAuthorityRead ? old : newer,
                "No status/facts mixing or downgrade to nil; accepted older same-owner pair is legitimate"
            )
            // Public-change completion uses the existing change feed, not a facts-only retry.
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
            XCTAssertEqual(samples.last?.status, .idle)
            XCTAssertEqual(samples.last?.runFacts, newer)
            fixture.bridge.test_onPassiveSample = nil
        }
    }

    func testW0dSupersededKnownTenThenUnchangedNilElevenActuallyFansOut() async {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.target.sessionID] = .zero
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        for value in 2 ... 9 {
            fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: UInt64(value), ordinaryThrough: 0)
            fixture.host.fireObservation(for: fixture.target.sessionID)
            await fixture.bridge.test_settleTargetPublications()
        }
        let publicBefore = await pollState(fixture)
        let completionGate = TestReleaseFence(name: "known ten accepted, completion not applied")
        let sampleGate = TestReleaseFence(name: "known ten sampled, application not started")
        defer { completionGate.release()
            sampleGate.release()
        }
        let tenAccepted = expectation(description: "ten accepted")
        let elevenAccepted = expectation(description: "eleven accepted")
        fixture.bridge.test_afterTargetPublicationAcceptance = { sequence in
            if sequence == 10 { tenAccepted.fulfill()
                await completionGate.enterAndWait()
            }
            if sequence == 11 { elevenAccepted.fulfill() }
        }
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 10, ordinaryThrough: 0)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fulfillment(of: [tenAccepted], timeout: 5)
        let sampled = expectation(description: "ten sampled")
        var heldSample = false
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !heldSample else { return }
            heldSample = true
            sampled.fulfill()
            await sampleGate.enterAndWait()
        }
        var samples: [AgentRunQuietFacts?] = []
        fixture.bridge.test_onPassiveSample = { samples.append($0.runFacts) }
        let refresh = Task { await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID]) }
        await fulfillment(of: [sampled], timeout: 5)
        fixture.host.runFacts.removeValue(forKey: fixture.target.sessionID)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), 11)
        completionGate.release() // ten's completion is obsolete; no private cache is available/needed.
        await fulfillment(of: [elevenAccepted], timeout: 5)
        sampleGate.release()
        await refresh.value
        await fixture.bridge.test_settleTargetPublications()
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_afterTargetPublicationAcceptance = nil
        fixture.bridge.test_onPassiveSample = nil
        XCTAssertEqual(samples.count, 2, "one sampled pass plus the actual queued nil fanout; no latest-batch retry")
        XCTAssertEqual(samples.first, .init(settledThrough: 10, ordinaryThrough: 0))
        guard let closingFacts = samples.last else { return XCTFail("missing closing sample container") }
        XCTAssertNil(closingFacts)
        let envelope = await fixture.authority.observationSnapshot(forTargetEndpoint: fixture.target.domainEndpoint)
        XCTAssertEqual(envelope?.sourcePublicationSequence, 11)
        XCTAssertNil(envelope?.runFacts)
        let publicAfter = await pollState(fixture)
        XCTAssertEqual(publicAfter?.changeSequence, publicBefore?.changeSequence)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        XCTAssertEqual(fixture.bridge.test_sourcePublicationSequence(for: fixture.target.sessionID), 11, "identical nil pair remains deduplicated")
    }

    func testInitialBaselineRejectsAnAbsentObservationOwnerReplacedBeforePublication() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let restoredBridge = AgentSessionLinkRuntimeBridge(authority: fixture.authority, host: fixture.host, toolAdvertisementInvalidator: { _ in })
        defer { restoredBridge.freezeForTermination() }
        var installed = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        restoredBridge.test_onPassiveSample = { applied.append($0) }
        restoredBridge.test_afterMonitorProjection = {
            guard !installed else { return }
            installed = true
            restoredBridge.test_reinstallObservation(for: fixture.target)
        }
        let publications = fixture.host.passiveNoticePublicationCount
        await restoredBridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertTrue(installed, "The initial atomic pair must be collected before installing its local chain")
        XCTAssertTrue(applied.isEmpty, "An absent owner is a witness, not permission to ignore a later installation")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        restoredBridge.test_afterMonitorProjection = nil
        await restoredBridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertEqual(applied.count, 1, "A fresh pass may baseline under the now-current exact owner")
    }

    func testW0dRejectedObserverDoesNotAbortAnotherObserverInTheSamePass() async {
        let fixture = makeFixture()
        let second = makeCandidate(windowID: 3, displayName: "Second observer")
        fixture.host.candidates.append(second)
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(observerEndpoint: second.domainEndpoint, targetEndpoint: fixture.target.domainEndpoint)
        else { return XCTFail("add failed") }
        await fixture.bridge.test_settleTargetPublications()
        var replaced = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { applied.append($0) }
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !replaced else { return }
            replaced = true
            fixture.bridge.test_reinstallObservation(for: fixture.target)
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, second.sessionID])
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_onPassiveSample = nil
        XCTAssertTrue(replaced)
        XCTAssertEqual(applied.count, 1, "Reject only the first observer's obsolete pair; the other observer must still receive this same refresh pass")
    }

    func testW0dObsoleteObservationOwnerRejectsTheWholeEnvelopeWithoutPayingDebt() async throws {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.target.sessionID] = .zero
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 1, ordinaryThrough: 1)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(before.entries.first?.ordinaryThrough, 1)
        let publications = fixture.host.passiveNoticePublicationCount
        var replaced = false
        var applied: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { applied.append($0) }
        fixture.bridge.test_afterPassiveObservationSnapshot = { _ in
            guard !replaced else { return }
            replaced = true
            fixture.host.runFacts.removeValue(forKey: fixture.target.sessionID)
            fixture.bridge.test_reinstallObservation(for: fixture.target)
        }
        await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID])
        XCTAssertTrue(replaced)
        XCTAssertTrue(applied.isEmpty, "must not apply obsolete status with nil facts")
        XCTAssertEqual(passiveSnapshot(fixture), before, "rejecting ownership does not rebaseline or clear unpaid debt")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, publications)
        fixture.bridge.test_afterPassiveObservationSnapshot = nil
        fixture.bridge.test_onPassiveSample = nil
        fixture.host.runFacts[fixture.target.sessionID] = .init(settledThrough: 2, ordinaryThrough: 2)
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleTargetPublications()
        XCTAssertEqual(passiveSnapshot(fixture)?.entries.first?.ordinaryThrough, 2)
    }

    private func quietSnapshot(_ fixture: Fixture, status: DomainAgentSessionLinkStatus) -> DomainAgentSessionObservationSnapshot {
        .init(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "unchanged",
            visibleRowCount: 2,
            lastActivityAt: Date(timeIntervalSince1970: 100)
        )
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    /// Fixed headless topology. Time values are diagnostic evidence, not hardware-dependent CI
    /// assertions. The asserted work bounds cover exact lookup/publication/queue behavior.
    func testQuietScaleThreeHundredChatsThirtyFourWindowsTenLinksSixObservers() async throws {
        let started = ContinuousClock.now
        let fixture = makeFixture()
        let replay = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let sources = (0 ..< 300).map { _ in replay.makeSession(agent: .codexExec) }
        let candidates = sources.enumerated().map { index, source in
            makeCandidate(windowID: index % 34 + 1, tabID: source.tabID, displayName: "Task \(index)")
        }
        for (source, candidate) in zip(sources, candidates) {
            source.testInstallPersistentSessionBinding(sessionID: candidate.sessionID)
            for index in 0 ..< 6 {
                source.appendItem(.user("retained request \(index)"))
                source.appendItem(.assistant("retained response \(index)"))
            }
        }
        let dormant = AgentTranscript(turns: (0 ..< 8).map { _ in AgentQuietCheckInReplay.toolHeavyTurn(date: .distantPast) })
        let dormantOldCache = AgentTranscriptProjectionBuilder.buildWithCaches(from: dormant, turnCaches: [:])
        sources[299].transcript = AgentTranscriptCompactor.compact(dormant)
        XCTAssertEqual(sources[299].transcript.allActivities.map(\.itemKind), Array(repeating: .assistant, count: 8))
        let dormantInputs = dormantOldCache.updatedTurnCaches.values.flatMap(\.workingBlocks).flatMap(\.displaySummaryInputs)
        XCTAssertEqual(dormantInputs.flatMap(\.rows).count, 392)
        XCTAssertEqual(dormantInputs.flatMap(\.rows).reduce(0) { $0 + ($1.narration?.utf8.count ?? 0) }, 984)
        fixture.host.candidates = candidates
        for candidate in candidates {
            fixture.host.runFacts[candidate.sessionID] = .zero
        }
        let links = [(0, 6), (0, 7), (1, 6), (1, 8), (2, 7), (2, 9), (3, 8), (4, 9), (5, 6), (5, 7)]
        for (observer, target) in links {
            guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: candidates[observer].domainEndpoint, targetEndpoint: candidates[target].domainEndpoint) else { return XCTFail("scale link failed") }
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleTargetPublications()
        let setup = started.duration(to: .now)
        let fullReads = fixture.host.candidateReadCount
        let visits = fixture.host.boundedCandidateVisits
        let observers = Set(candidates.prefix(6).map(\.sessionID))
        let store = AgentSessionLinkOutboundPromptClaimStore()
        // Isolate synchronous production-reducer cost using the real integrated bridge samples.
        // The whole indexed refresh awaits authority per linked target, so its wall duration is
        // retained separately and must not be mislabeled synchronous actor work.
        var capturedSamples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        fixture.bridge.test_onPassiveSample = { capturedSamples.append($0) }
        await fixture.bridge.test_refreshStatus(sessionIDs: observers)
        func exactSamples(_ inventory: AgentSessionLinkPromptInventory) throws -> [AgentSessionLinkPassiveStatusNotices.Sample] {
            try inventory.items.map { item in
                try XCTUnwrap(capturedSamples.last(where: { $0.reference == item.reference }))
            }
        }
        var timingReducers: [AgentSessionLinkPassiveStatusNotices] = []
        for observer in candidates.prefix(6) {
            let inventory = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint])
            var reducer = AgentSessionLinkPassiveStatusNotices(observerEndpoint: observer.domainEndpoint)
            try reducer.enable(samples: exactSamples(inventory), linkSetRevision: inventory.linkSetRevision, observedAt: .distantPast)
            timingReducers.append(reducer)
        }
        var claimMS: [Double] = [], receiptMS: [Double] = [], sealMS: [Double] = [], displayMS: [Double] = [], frameMS: [Double] = [], refreshWallMS: [Double] = [], reducerMS: [Double] = []
        var physicalDispatches = 0
        var warmClaimMS: [Double] = []
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        for iteration in 0 ..< 64 {
            capturedSamples.removeAll(keepingCapacity: true)
            let index = 6 + iteration % 4
            let source = sources[index]
            let candidate = candidates[index]
            source.runState = .running
            source.installRunID(UUID())
            let owner = source.beginRunAttempt(source: "quiet-scale")
            source.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
            if iteration % 8 == 0 { source.noteAcceptedTaskInput() }
            let sealStart = ContinuousClock.now
            source.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
            sealMS.append(milliseconds(sealStart.duration(to: .now)))
            // Commit the same sealed owner through the real terminal barrier. No second classification.
            _ = await AgentRunTerminalCommitBarrier().commit(.init(
                binding: replay.hooks.bindTerminalSession(source), ownership: owner, expectedRunID: source.runID,
                terminalState: .completed, source: "quiet-scale", attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: true, classifiesQuietCheckIn: true
            ))
            fixture.host.runFacts[candidate.sessionID] = source.quietLedger.facts
            let frameStart = ContinuousClock.now
            fixture.host.fireObservation(for: candidate.sessionID)
            frameMS.append(milliseconds(frameStart.duration(to: .now)))
            await fixture.bridge.test_settleTargetPublications()
            let refreshStart = ContinuousClock.now
            await fixture.bridge.test_refreshStatus(sessionIDs: observers)
            // Includes actor hops/queueing, so this is a conservative wall measurement, NOT a
            // claim that await duration is synchronous MainActor work or provider latency.
            refreshWallMS.append(milliseconds(refreshStart.duration(to: .now)))
            for (observerIndex, observer) in candidates.prefix(6).enumerated() {
                let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
                XCTAssertLessThanOrEqual(snapshot.entries.count, 16)
                let inventory = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint])
                let samples = try exactSamples(inventory)
                let reducerStart = ContinuousClock.now
                timingReducers[observerIndex].reconcile(samples: samples, linkSetRevision: inventory.linkSetRevision, deliverable: true, observedAt: .distantPast)
                let timedSnapshot = timingReducers[observerIndex].snapshot
                reducerMS.append(milliseconds(reducerStart.duration(to: .now)))
                XCTAssertLessThanOrEqual(timedSnapshot.entries.count, inventory.items.count)
                guard snapshot.entries.contains(where: \.isRoutineWakeEligible) else { continue }
                let claimStart = ContinuousClock.now
                let claim = try XCTUnwrap(store.claim(
                    dispatchID: .autoWake(wakeID: UUID()), epoch: .init(endpoint: observer.domainEndpoint, allowsSupplement: true, providerContext: .claudeCode),
                    inventory: inventory, passiveNotices: snapshot, routineQuietMode: .exactToken, render: AgentSessionLinkPrompts.rendered
                ))
                claimMS.append(milliseconds(claimStart.duration(to: .now)))
                XCTAssertLessThanOrEqual(claim.fragment.utf8.count, 24 * 1024)
                if warmClaimMS.isEmpty {
                    // Separate warm-render qualification from the small-N integrated samples:
                    // 200 UNIQUE, unaccepted claims render the SAME actually owed full envelope.
                    // This is not a same-ID cache-hit benchmark or 200 invented provider calls.
                    let epoch = AgentSessionLinkPromptEpoch(endpoint: observer.domainEndpoint, allowsSupplement: true, providerContext: .claudeCode)
                    var renderCalls = 0
                    for _ in 0 ..< 200 {
                        // A fresh store excludes the existing shared rendered-fingerprint cache,
                        // not merely the same-dispatch claim cache. Count REAL renderer calls.
                        let warmStore = AgentSessionLinkOutboundPromptClaimStore()
                        let start = ContinuousClock.now
                        let warm = warmStore.claim(dispatchID: .autoWake(wakeID: UUID()), epoch: epoch, inventory: inventory, passiveNotices: snapshot, routineQuietMode: .exactToken, render: { request in
                            renderCalls += 1
                            return AgentSessionLinkPrompts.rendered(request)
                        })
                        warmClaimMS.append(milliseconds(start.duration(to: .now)))
                        XCTAssertEqual(warm?.fragment, claim.fragment)
                        XCTAssertEqual(warm?.passive?.receipt, claim.passive?.receipt)
                    }
                    XCTAssertEqual(renderCalls, 200)
                }
                // This bounded fake transport accepts exactly the immutable chosen envelope.
                physicalDispatches += 1
                let receiptStart = ContinuousClock.now
                store.accept(claim)
                try fixture.bridge.applyPassiveMonitorNoticeReceipt(XCTUnwrap(claim.passive?.receipt), observerEndpoint: observer.domainEndpoint)
                receiptMS.append(milliseconds(receiptStart.duration(to: .now)))
            }
            let materialized = AgentTranscriptProjectionBuilder.build(from: AgentTranscriptIO.buildTranscript(from: source.items, compact: false))
            let presentation = AgentTranscriptPresentationSnapshot(revision: iteration, visibleBlocks: materialized.workingBlocks, workingBlocks: materialized.workingBlocks, visibleRows: materialized.workingRows, workingRows: materialized.workingRows, rowAnchorIndex: materialized.rowAnchorIndex, anchorBlockIndex: materialized.anchorBlockIndex)
            let displayStart = ContinuousClock.now
            _ = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation, archivedBlocks: [], hiddenSourceIDs: source.quietLedger.hiddenSourceIDs)
            displayMS.append(milliseconds(displayStart.duration(to: .now)))
        }
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "No discovery scans of 300 chats/34 windows on critical work")
        XCTAssertLessThanOrEqual(fixture.host.boundedCandidateVisits - visits, 64 * 150, "Indexed live-link fanout, not topology-sized work")
        fixture.bridge.test_onPassiveSample = nil
        let pubs = fixture.host.passiveNoticePublicationCount
        let snapshot = fixture.host.publishedPassiveNoticesByEndpoint
        let sequences = candidates[6 ..< 10].map { fixture.bridge.test_sourcePublicationSequence(for: $0.sessionID) }
        for _ in 0 ..< 32 {
            for target in candidates[6 ..< 10] {
                fixture.host.fireObservation(for: target.sessionID)
            }
            await fixture.bridge.test_settleTargetPublications()
            await fixture.bridge.test_refreshStatus(sessionIDs: observers)
        }
        XCTAssertEqual(fixture.host.candidateReadCount, fullReads, "Unchanged passes also perform zero discovery scans")
        XCTAssertEqual(fixture.host.passiveNoticePublicationCount, pubs)
        XCTAssertEqual(fixture.host.publishedPassiveNoticesByEndpoint, snapshot)
        XCTAssertEqual(candidates[6 ..< 10].map { fixture.bridge.test_sourcePublicationSequence(for: $0.sessionID) }, sequences)
        XCTAssertGreaterThan(physicalDispatches, 0)
        func percentile(_ values: [Double]) -> Double {
            values.sorted()[min(values.count - 1, Int(Double(values.count) * 0.99))]
        }
        print("QUIET_C5_SCALE chats=300 windows=34 links=10 observers=6 samples=64 setupMS=\(milliseconds(setup)) totalMS=\(milliseconds(started.duration(to: .now))) criticalDiscoveryScans=0 candidateVisits=\(fixture.host.boundedCandidateVisits - visits) physicalFakeAccepted=\(physicalDispatches) claimSamples=\(claimMS.count) warmFullRenderSamples=\(warmClaimMS.count) warmFullRenderP99MS=\(percentile(warmClaimMS)) warmFullRenderMaxMS=\(warmClaimMS.max()!) frameCaptureP99MS=\(percentile(frameMS)) synchronousReducerReplaySamples=\(reducerMS.count) synchronousReducerReplayP99MS=\(percentile(reducerMS)) indexedRefreshWallP99MS=\(percentile(refreshWallMS)) claimP99MS=\(percentile(claimMS)) receiptP99MS=\(percentile(receiptMS)) directSealP99MS=\(percentile(sealMS)) pureDisplayP99MS=\(percentile(displayMS)) displayMaxMS=\(displayMS.max()!) dormantHelperRows=400 dormantNarrationUTF8=1968 dormantRawPayloadFields=0")
        print("QUIET_C5_CLAIM_TIMING integratedMS=\(claimMS) warmFullRenderMS=\(warmClaimMS)")
        withExtendedLifetime(dormantOldCache) {}
    }
}

/// W0(d) local feasibility recorder only. It observes real authority loop visits; it is not a
/// product metric, a benchmark registry, an authority cache or an input to any decision.
private final class W0dScanRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var measurements: [DomainAgentSessionLinkAuthority.TestScanMeasurement] = []

    func append(_ value: DomainAgentSessionLinkAuthority.TestScanMeasurement) {
        lock.withLock { measurements.append(value) }
    }

    func take() -> [DomainAgentSessionLinkAuthority.TestScanMeasurement] {
        lock.withLock {
            defer { measurements.removeAll(keepingCapacity: true) }
            return measurements
        }
    }
}

extension AgentSessionLinkRuntimeBridgeTests {
    func testW0dReciprocalRealGrantsPreserveFrozenDebtAttentionAndNonpropagatingQuietPairs() async throws {
        let fixture = makeFixture()
        fixture.host.runFacts[fixture.observer.sessionID] = .zero
        fixture.host.runFacts[fixture.target.sessionID] = .zero
        guard case .added = await addLink(fixture) else { return XCTFail("first grant") }
        guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint) else { return XCTFail("reciprocal grant") }
        fixture.bridge.test_startChangeFeed()
        func snapshot(_ observer: AgentSessionLinkEndpointCandidate) throws -> AgentSessionLinkPassiveStatusNotices.Snapshot {
            try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
        }
        func publish(_ source: AgentSessionLinkEndpointCandidate, status: DomainAgentSessionLinkStatus, facts: AgentRunQuietFacts?) async {
            let expectedStatus: AgentSessionLinkPassiveStatusNotices.Status = switch status {
            case .idle: .idle
            case .running: .running
            case .awaitingUser: .waiting
            }
            let applied = expectation(description: "actual directional publication applied")
            applied.assertForOverFulfill = false
            fixture.bridge.test_onPassiveSample = { sample in
                if sample.targetEndpoint == source.domainEndpoint,
                   sample.status == expectedStatus, sample.runFacts == facts { applied.fulfill() }
            }
            fixture.host.runFacts[source.sessionID] = facts
            fixture.host.snapshotOverrides[source.sessionID] = .init(
                sessionID: source.sessionID, displayName: source.displayName, providerDisplayName: source.providerDisplayName,
                status: status, board: .empty, idleForSend: status == .idle, pendingInteractionKind: nil,
                latestVisibleAssistantPreview: "unchanged", visibleRowCount: 2, lastActivityAt: .distantPast
            )
            fixture.host.fireObservation(for: source.sessionID)
            await fixture.bridge.test_settleTargetPublications()
            await fulfillment(of: [applied], timeout: 5)
            fixture.bridge.test_onPassiveSample = nil
        }
        await publish(fixture.target, status: .idle, facts: .init(settledThrough: 1, ordinaryThrough: 1))
        let ordinary = try snapshot(fixture.observer)
        let frozen = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: ordinary)
        let failureIdentity = ordinary.wakeEligibilityFingerprint
        let attention = await fixture.bridge.requestAttention(targetEndpoint: fixture.target.domainEndpoint, observerSessionID: fixture.observer.sessionID)
        XCTAssertEqual(attention, .accepted(hasWaitingOn: false))
        for (source, observer) in [(fixture.target, fixture.observer), (fixture.observer, fixture.target)] {
            let opening: AgentRunQuietFacts = source.sessionID == fixture.target.sessionID ? .init(settledThrough: 1, ordinaryThrough: 1)! : .zero
            let closing: AgentRunQuietFacts = source.sessionID == fixture.target.sessionID ? .init(settledThrough: 2, ordinaryThrough: 1)! : .init(settledThrough: 1, ordinaryThrough: 0)!
            await publish(source, status: .running, facts: opening)
            if observer.sessionID == fixture.target.sessionID {
                XCTAssertTrue(try snapshot(observer).entries.isEmpty, "idle→running is not independently admitting")
            }
            await publish(source, status: .idle, facts: closing)
        }
        let quiet = try snapshot(fixture.observer)
        XCTAssertEqual(quiet.entries.first?.ordinaryThrough, 1)
        XCTAssertEqual(quiet.attentionRequests.count, 1)
        XCTAssertEqual(quiet.entries.first?.edgeSequence, ordinary.entries.first?.edgeSequence, "quiet does not reset failed occurrence identity")
        // Compare the status component without pretending purposeful attention is the old batch.
        XCTAssertEqual(quiet.wakeEligibilityFingerprint.edges, failureIdentity.edges)
        XCTAssertTrue(try snapshot(fixture.target).entries.isEmpty)
        await publish(fixture.target, status: .running, facts: .init(settledThrough: 2, ordinaryThrough: 1))
        fixture.bridge.applyPassiveMonitorNoticeReceipt(frozen, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(try snapshot(fixture.observer).attentionRequests.count, 1, "old status acceptance cannot pay separate attention")
        await publish(fixture.target, status: .idle, facts: .init(settledThrough: 3, ordinaryThrough: 3))
        fixture.bridge.applyPassiveMonitorNoticeReceipt(frozen, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertEqual(try snapshot(fixture.observer).entries.first?.ordinaryThrough, 3, "old cutoff cannot pay newer ordinary close")
        let correct = try AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: snapshot(fixture.observer))
        fixture.bridge.applyPassiveMonitorNoticeReceipt(correct, observerEndpoint: fixture.observer.domainEndpoint)
        XCTAssertFalse(try snapshot(fixture.observer).hasDeliverableContent)
        for _ in 0 ..< 4 {
            await fixture.bridge.test_refreshStatus(sessionIDs: [fixture.observer.sessionID, fixture.target.sessionID])
        }
        XCTAssertFalse(try snapshot(fixture.observer).hasDeliverableContent)
        XCTAssertFalse(try snapshot(fixture.target).hasDeliverableContent)
        print("W0D_RECIPROCAL directionalGrants=2 quietPairs=2 oldCutoffCannotPayNewOrdinary=true independentAttention=true finalQueues=0")
    }

    /// Local, opt-in Debug feasibility evidence, not a provider latency or production benchmark.
    /// Same affected inbound observers at both link sizes; the extra 90 links are unrelated.
    func testW0dMeasuredInheritedScansAtTenAndHundredDirectionalLinks() async throws {
        let fixture = makeFixture()
        let replay = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let sources = (0 ..< 300).map { _ in replay.makeSession(agent: .codexExec) }
        let candidates = sources.enumerated().map { index, source in
            makeCandidate(windowID: index % 3 + 1, tabID: source.tabID, displayName: "Task \(index)")
        }
        for (source, candidate) in zip(sources, candidates) {
            source.testInstallPersistentSessionBinding(sessionID: candidate.sessionID)
            source.appendItem(.user("retained request"))
            source.appendItem(.assistant("retained response"))
        }
        fixture.host.candidates = candidates
        for candidate in candidates {
            fixture.host.runFacts[candidate.sessionID] = .zero
        }
        let links = [(0, 6), (0, 7), (1, 6), (1, 8), (2, 7), (2, 9), (3, 8), (4, 9), (5, 6), (5, 7)]
        for (observer, target) in links {
            guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: candidates[observer].domainEndpoint, targetEndpoint: candidates[target].domainEndpoint) else { return XCTFail("measurement grant") }
        }
        let recorder = W0dScanRecorder()
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        func stats(_ values: [Double]) -> [String: Double] {
            let sorted = values.sorted()
            return ["median": sorted[sorted.count / 2], "p95": sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1], "max": sorted.last!]
        }
        for linkCount in [10, 100] {
            if linkCount == 100 {
                for index in 0 ..< 90 {
                    // All outside the six affected overseers and four measured targets.
                    guard case .added = await fixture.bridge.addMonitorLink(observerEndpoint: candidates[30 + index % 6].domainEndpoint, targetEndpoint: candidates[50 + index / 6].domainEndpoint) else { return XCTFail("unrelated measurement grant") }
                }
            }
            await fixture.bridge.test_settleProjections()
            await fixture.bridge.test_settleTargetPublications()
            try await settleMonitorRefreshWithinBudget(fixture.bridge)
            let inventory = await fixture.authority.snapshot()
            XCTAssertEqual(inventory.activeLinkCount, linkCount)
            let discovery = fixture.host.candidateReadCount
            let sourceReads = fixture.host.observationSnapshotCalls.values.reduce(0, +)
            var fanout: [Double] = [], scans: [Double] = [], total: [Double] = []
            var visits: [Int] = [], applied: [Int] = [], warmup = 8
            var sampleCount = 0
            fixture.bridge.test_onPassiveSample = { _ in sampleCount += 1 }
            var currentFanout: Duration?
            fixture.bridge.test_onFactsFanout = { currentFanout = $0 }
            await fixture.authority.test_observeScans { recorder.append($0) }
            for iteration in 0 ..< 72 {
                _ = recorder.take()
                sampleCount = 0
                currentFanout = nil
                let start = ContinuousClock.now
                let targetIndex = 6 + iteration % 4
                let source = sources[targetIndex]
                let target = candidates[targetIndex]
                source.runState = .running
                source.installRunID(UUID())
                let owner = source.beginRunAttempt(source: "W0(d) measured host wake")
                source.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: UUID(), routineQuietCheckIn: true, alreadyAcquired: false)
                // An ordinary control every fourth wake exercises actual claim/receipt work too.
                if iteration % 4 == 0 { source.noteAcceptedTaskInput() }
                _ = await AgentRunTerminalCommitBarrier().commit(.init(
                    binding: replay.hooks.bindTerminalSession(source), ownership: owner, expectedRunID: source.runID,
                    terminalState: .completed, source: "W0(d) measured close", attachmentDisposition: .deleteFiles,
                    finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: true, classifiesQuietCheckIn: true
                ))
                fixture.host.runFacts[target.sessionID] = source.quietLedger.facts
                fixture.host.fireObservation(for: target.sessionID)
                await fixture.bridge.test_settleTargetPublications() // actual directional fanout, no manual refresh
                for observer in candidates.prefix(6) {
                    let snapshot = try XCTUnwrap(fixture.host.publishedPassiveNoticesByEndpoint[observer.domainEndpoint])
                    guard snapshot.entries.contains(where: \.isRoutineWakeEligible) else { continue }
                    let store = AgentSessionLinkOutboundPromptClaimStore()
                    let inventory = try XCTUnwrap(fixture.host.publishedInventoriesByEndpoint[observer.domainEndpoint])
                    let claim = try XCTUnwrap(store.claim(
                        dispatchID: .autoWake(wakeID: UUID()), epoch: .init(endpoint: observer.domainEndpoint, allowsSupplement: true, providerContext: .claudeCode),
                        inventory: inventory, passiveNotices: snapshot, routineQuietMode: .exactToken, render: AgentSessionLinkPrompts.rendered
                    ))
                    store.accept(claim) // deterministic transport accepts the immutable actual batch
                    try fixture.bridge.applyPassiveMonitorNoticeReceipt(XCTUnwrap(claim.passive?.receipt), observerEndpoint: observer.domainEndpoint)
                }
                let elapsed = milliseconds(start.duration(to: .now))
                let measured = recorder.take()
                let scanMS = measured.reduce(0.0) { $0 + milliseconds($1.elapsed) }
                let recordVisits = measured.reduce(0) { $0 + $1.recordVisits }
                let measuredFanout = try XCTUnwrap(currentFanout)
                let inbound = links.filter { $0.1 == targetIndex }
                XCTAssertEqual(measured.filter { $0.kind == .inboundInventory }.map(\.recordVisits), [inbound.count])
                XCTAssertEqual(measured.filter { $0.kind == .presentationSnapshot }.map(\.recordVisits), [linkCount])
                XCTAssertEqual(recordVisits, linkCount + inbound.count)
                let affectedObservers = Set(inbound.map(\.0))
                let affectedUnits = links.count(where: { affectedObservers.contains($0.0) })
                XCTAssertEqual(sampleCount, affectedUnits, "reduction visits only affected observers' outbound units")
                if warmup > 0 { warmup -= 1
                    continue
                }
                fanout.append(milliseconds(measuredFanout))
                scans.append(scanMS)
                total.append(elapsed)
                visits.append(recordVisits)
                applied.append(sampleCount)
            }
            await fixture.authority.test_observeScans(nil)
            fixture.bridge.test_onFactsFanout = nil
            fixture.bridge.test_onPassiveSample = nil
            XCTAssertEqual(fixture.host.candidateReadCount, discovery, "no hot all-chat discovery")
            XCTAssertEqual(fixture.host.observationSnapshotCalls.values.reduce(0, +) - sourceReads, 72, "one exact producer frame per wake, independent of unrelated chats/links")
            let scanSum = scans.reduce(0, +)
            let fanoutSum = fanout.reduce(0, +)
            let wakeSum = total.reduce(0, +)
            let report: [String: Any] = [
                "links": linkCount, "chatOwners": 300, "windows": 3, "overseers": 6, "samples": fanout.count, "warmup": 8,
                "fanoutWallMS": stats(fanout), "authorityScanMS": stats(scans), "hostFakeWakeMS": stats(total),
                "authorityVisitCounts": visits, "affectedSampleCounts": applied,
                "scanShareOfHostFakeWake": scanSum / wakeSum,
                "fanoutShareOfHostFakeWake": fanoutSum / wakeSum,
                "rawFanoutWallMS": fanout, "rawAuthorityScanMS": scans, "rawHostFakeWakeMS": total
            ]
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print("W0D_SCAN_FEASIBILITY " + String(decoding: data, as: UTF8.self))
        }
    }

    // MARK: - PR 3: Link & Edit pair transactions, Cancel no-op, suppression, locked scopes, and deep links

    func testPairEditorPrepareDefaultsToMessagesAndCancelChangesNothing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pr3-pair-cancel-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentSessionOversightIntentStore(
            fileURL: dir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: dir,
            mode: .enabled
        )
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)
        _ = await store.loadForLaunch()

        let prepared = try await AgentSessionLinkPairTransaction.prepare(
            first: fixture.observer.domainEndpoint,
            second: fixture.target.domainEndpoint,
            bridge: fixture.bridge
        ).get()
        XCTAssertFalse(prepared.wasLinked)
        XCTAssertEqual(prepared.currentFirstToSecond, .messages)
        XCTAssertEqual(prepared.currentSecondToFirst, .messages)
        XCTAssertTrue(prepared.canSave)
        XCTAssertFalse(prepared.canUnlink)

        // Simulating Cancel (discarding prepared snapshot without calling commit) changes nothing.
        let state = await fixture.authority.pairState(
            between: fixture.observer.domainEndpoint,
            and: fixture.target.domainEndpoint
        )
        XCTAssertEqual(state?.grants.isEmpty, true)
        let saved = await store.allLinkIntents()
        XCTAssertTrue(saved.isEmpty)
    }

    func testPairTransactionAllNineCombinationsPublishOneCounterpartPerEndAndSurviveRelaunch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pr3-pair-9-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentSessionOversightIntentStore(
            fileURL: dir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: dir,
            mode: .enabled
        )
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)
        _ = await store.loadForLaunch()

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        for levelAB in DomainAgentSessionLinkLevel.allCases {
            for levelBA in DomainAgentSessionLinkLevel.allCases {
                let prepared = try await AgentSessionLinkPairTransaction.prepare(
                    first: first,
                    second: second,
                    bridge: fixture.bridge
                ).get()
                let outcome = await AgentSessionLinkPairTransaction.commit(
                    snapshot: prepared,
                    firstToSecond: levelAB,
                    secondToFirst: levelBA,
                    bridge: fixture.bridge
                )
                XCTAssertTrue(outcome == .applied || outcome == .unchanged, "Failed for \(levelAB)/\(levelBA): \(outcome)")
                await store.serializationBarrier()

                let propsA = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[first])
                let propsB = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[second])
                XCTAssertEqual(propsA.counterparts.count, 1, "\(levelAB)/\(levelBA)")
                XCTAssertEqual(propsB.counterparts.count, 1, "\(levelAB)/\(levelBA)")
                XCTAssertEqual(propsA.counterparts[0].yourLevel, levelAB)
                XCTAssertEqual(propsA.counterparts[0].peerLevel, levelBA)
                XCTAssertEqual(propsB.counterparts[0].yourLevel, levelBA)
                XCTAssertEqual(propsB.counterparts[0].peerLevel, levelAB)
                XCTAssertEqual(propsA.counterparts[0].showsObservationControls, levelAB != .messages)
                XCTAssertEqual(propsB.counterparts[0].showsObservationControls, levelBA != .messages)
            }
        }

        // Verify relaunch continuity: reopening a fresh store on the same directory recovers the
        // saved pair intent (last iteration was manage/manage) and AgentsMapSavedEdgeReader reads one edge.
        let reloadedStore = AgentSessionOversightIntentStore(
            fileURL: dir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: dir,
            mode: .enabled
        )
        _ = await reloadedStore.loadForLaunch()
        let reloadedIntents = await reloadedStore.allLinkIntents()
        XCTAssertEqual(reloadedIntents.count, 2)
        XCTAssertTrue(reloadedIntents.allSatisfy { $0.level == .manage })

        // Unlink removes every supporting record atomically.
        let unlinked = await AgentSessionLinkPairTransaction.unlink(
            first: first,
            second: second,
            bridge: fixture.bridge
        )
        XCTAssertEqual(unlinked, .applied)
        await store.serializationBarrier()
        let stateAfterUnlink = await fixture.authority.pairState(between: first, and: second)
        XCTAssertEqual(stateAfterUnlink?.grants.isEmpty, true)
        let intentsAfterUnlink = await store.allLinkIntents()
        XCTAssertTrue(intentsAfterUnlink.isEmpty)
    }

    func testExistingMessagesOrObservePairBlocksLegacySuppressionBypassAndRoutesToEditor() async throws {
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        // Unlinked pair has no existing non-managed link.
        let initiallyExisting = await AgentSessionLinkPairTransaction.hasExistingNonManagedOrPairLink(
            observer: first,
            target: second,
            bridge: fixture.bridge
        )
        XCTAssertFalse(initiallyExisting)

        // Create Messages-only link via pair transaction.
        let prepared = try await AgentSessionLinkPairTransaction.prepare(
            first: first,
            second: second,
            bridge: fixture.bridge
        ).get()
        let committed = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepared,
            firstToSecond: .messages,
            secondToFirst: .messages,
            bridge: fixture.bridge
        )
        XCTAssertEqual(committed, .applied)

        // Legacy Oversee shortcut must detect the existing Messages link and route to the editor
        // even when suppressOversightLinkConfirmation is enabled.
        let hasMessages = await AgentSessionLinkPairTransaction.hasExistingNonManagedOrPairLink(
            observer: first,
            target: second,
            bridge: fixture.bridge
        )
        XCTAssertTrue(hasMessages)

        // Deep link confirmation also refuses silent widening over an existing Messages link.
        let model = await oversightModel(fixture)
        let router = await oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        let messagesStatus = await MainActor.run { model.rows.first?.status }
        XCTAssertEqual(messagesStatus, "Existing Messages link. Review and edit permissions in the Link editor.")

        // Upgrade to Observe only; legacy shortcut still must route to editor for escalation to Manage.
        let prepared2 = try await AgentSessionLinkPairTransaction.prepare(
            first: first,
            second: second,
            bridge: fixture.bridge
        ).get()
        let toObserve = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepared2,
            firstToSecond: .observe,
            secondToFirst: .messages,
            bridge: fixture.bridge
        )
        XCTAssertEqual(toObserve, .applied)
        let hasObserve = await AgentSessionLinkPairTransaction.hasExistingNonManagedOrPairLink(
            observer: first,
            target: second,
            bridge: fixture.bridge
        )
        XCTAssertTrue(hasObserve)
        try await router.route(url: oversightURL(fixture, action: "link"))
        let observeStatus = await MainActor.run { model.rows.first?.status }
        XCTAssertEqual(observeStatus, "Existing non-managed link. Review and edit permissions in the Link editor.")
    }

    func testOversightDeepLinkRejectsUnknownPermissionParameters() async throws {
        let a = UUID()
        let b = UUID()
        let invalidURLs = [
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=link:\(a):\(b)&level=observe",
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=link:\(a):\(b)&permission=manage",
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=link:\(a):\(b)&reverse_level=observe",
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=link:\(a):\(b):observe",
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=link:\(a):\(b):messages",
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=message:\(a):\(b)",
            "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=observe:\(a):\(b)"
        ]
        for raw in invalidURLs {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertEqual(AppDeepLinkRoute.parse(url: url), .invalidOversightRoute, raw)
        }
        let valid = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/oversight?op=link:\(a):\(b)"))
        XCTAssertEqual(
            AppDeepLinkRoute.parse(url: valid),
            .route(.agentOversight([.init(action: .link, pair: .init(observer: a, target: b))]))
        )
    }

    func testPairEditorLocksScopeOwnedDirectionAndPreservesIndependentScopesOnUnlink() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pr3-pair-scope-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentSessionOversightIntentStore(
            fileURL: dir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: dir,
            mode: .enabled
        )
        let scopeStore = DelegationScopeStore(
            fileURL: dir.appendingPathComponent(DelegationScopeStore.filename),
            backupsDirectoryURL: dir.appendingPathComponent("Backups"),
            mode: .enabled
        )
        let now = Date()
        let scopes = DelegationScopeRuntime(
            persistenceMode: .requiresStore,
            now: { now },
            notifyCatalogChanged: { _ in }
        )
        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: 1,
                processID: 1,
                mode: .app,
                createdAt: now
            ),
            now: { now }
        )
        let host = FakeEndpointHost()
        host.allowCommunicationEligibility = true
        let observer = makeCandidate(windowID: 1, displayName: "Planning")
        let target = makeCandidate(windowID: 2, displayName: "Build API")
        host.candidates = [observer, target]
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            now: { now },
            delegationScopes: scopes
        )
        bridge.communicationToolEnabled = { true }
        let first = observer.domainEndpoint
        let second = target.domainEndpoint

        // Grant a session-targeted delegation scope and create a scope-owned Manage link first -> second.
        let seed = DelegationScopeRuntime(
            persistenceMode: .ephemeral,
            now: { now },
            notifyCatalogChanged: { _ in }
        )
        let req = try seed.requestScope(
            requesterSessionID: first.sessionID,
            requesterTabID: nil,
            kind: .session(targetSessionID: second.sessionID),
            capabilities: [.observe, .control, .restructure],
            guardrails: .init(),
            reason: "Scoped oversight",
            idempotencyKey: "pr3-scope-lock"
        ).get()
        let scope = try seed.approve(requestID: req.id).get()
        XCTAssertEqual(scopeStore.record(operationID: UUID(), grants: [scope.grant], revoked: []), .applied)
        await bridge.bootstrapContinuity(scopeStore: scopeStore, intentStore: store)
        let scopedAdd = await bridge.addDelegatedMonitorLink(
            observerEndpoint: first,
            targetEndpoint: second,
            authorization: .init(sourceScopeID: scope.id) { bridge.delegationScopes.record(id: scope.id)?.isActive == true }
        )
        XCTAssertNil(scopedAdd.failureMessage)

        let prepared = try await AgentSessionLinkPairTransaction.prepare(
            first: first,
            second: second,
            bridge: bridge
        ).get()
        XCTAssertEqual(prepared.firstToSecondScopeID, scope.id)
        XCTAssertNil(prepared.secondToFirstScopeID)
        XCTAssertEqual(prepared.currentFirstToSecond, .manage)
        XCTAssertFalse(prepared.independentScopeSummaries.isEmpty)

        // Attempting to alter the scope-owned direction is rejected.
        let rejected = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepared,
            firstToSecond: .observe,
            secondToFirst: .messages,
            bridge: bridge
        )
        XCTAssertEqual(rejected, .failed(message: AgentSessionLinkPairEditorCopy.scopeLockedExplanation))

        // Changing only the opposite user-owned direction succeeds while keeping the scope-owned grant intact.
        let allowedOpposite = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepared,
            firstToSecond: .manage,
            secondToFirst: .observe,
            bridge: bridge
        )
        XCTAssertEqual(allowedOpposite, .applied)

        // Unlinking sessions removes all pair links without revoking the independent delegation scope.
        let unlinked = await AgentSessionLinkPairTransaction.unlink(
            first: first,
            second: second,
            bridge: bridge
        )
        XCTAssertEqual(unlinked, .applied)
        XCTAssertTrue(bridge.delegationScopes.allLiveScopes().contains { $0.id == scope.id })
    }

    // MARK: - PR 3 R2: Dormant scoped guard, live-before-durable, unlink fencing & retry, reverse-only suppression, preview, stale disclosures

    func testDormantSavedScopedManageNeverMintsUnscopedLiveGrantOnOppositeDirectionEdit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pr3-dormant-scope-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AgentSessionOversightIntentStore(
            fileURL: dir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: dir,
            mode: .enabled
        )
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)
        _ = await store.loadForLaunch()

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint
        let dormantScopeID = UUID()

        // Persist a saved scoped A -> B Manage intent WITHOUT activating any live A -> B grant (dormant).
        let scopedIntent = AgentSessionOversightIntent(
            observerSessionID: first.sessionID,
            targetSessionID: second.sessionID,
            sourceScopeID: dormantScopeID,
            level: .manage
        )
        let insertReceipt = await store.insert(scopedIntent)
        XCTAssertEqual(insertReceipt.outcome, .applied)
        await store.serializationBarrier()

        let prepared = try await AgentSessionLinkPairTransaction.prepare(
            first: first,
            second: second,
            bridge: fixture.bridge
        ).get()
        XCTAssertEqual(prepared.firstToSecondScopeID, dormantScopeID)
        XCTAssertEqual(prepared.saveBlockerReason, AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning)
        XCTAssertFalse(prepared.canSave)

        // Attempting to edit only B -> A Observe must fail closed and never mint an unscoped live A -> B Manage grant.
        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepared,
            firstToSecond: .manage,
            secondToFirst: .observe,
            bridge: fixture.bridge
        )
        XCTAssertEqual(outcome, .failed(message: AgentSessionLinkPairEditorCopy.dormantScopedLinkWarning))

        let liveState = await fixture.authority.pairState(between: first, and: second)
        XCTAssertEqual(liveState?.grants.isEmpty, true, "No unscoped live grant may be minted for a dormant scoped direction")
        let savedIntents = await store.allLinkIntents()
        XCTAssertEqual(savedIntents.count, 1)
        XCTAssertEqual(savedIntents.first?.sourceScopeID, dormantScopeID)
    }

    func testActivationFailureNeverPersistsFailedEscalationOrDropsMessages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pr3-live-first-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            AgentSessionLinkPairTransaction.test_beforeLivePairActivation = nil
            try? FileManager.default.removeItem(at: dir)
        }

        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)
        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL,
            backupsDirectoryURL: dir,
            mode: .enabled
        )
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)
        _ = await store.loadForLaunch()

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        // Case A: Observe -> Manage escalation fails right before live activation.
        let initial = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        let observeApplied = await AgentSessionLinkPairTransaction.commit(
            snapshot: initial, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(observeApplied, .applied)
        await store.serializationBarrier()

        let escalateSnapshot = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        AgentSessionLinkPairTransaction.test_beforeLivePairActivation = {
            // Simulate target closing / losing readiness immediately before live commit.
            fixture.host.candidates = [fixture.observer]
        }
        let failedEscalate = await AgentSessionLinkPairTransaction.commit(
            snapshot: escalateSnapshot, firstToSecond: .manage, secondToFirst: .messages, bridge: fixture.bridge
        )
        AgentSessionLinkPairTransaction.test_beforeLivePairActivation = nil
        if case .stale = failedEscalate {} else {
            XCTFail("Expected stale rejection when target disappears before live commit, got \(failedEscalate)")
        }
        await store.serializationBarrier()

        // Reopen fresh store from disk: Observe must remain intact (Manage must NOT be saved).
        let reloadedAfterEscalate = AgentSessionOversightIntentStore(fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled)
        _ = await reloadedAfterEscalate.loadForLaunch()
        let intentsAfterEscalate = await reloadedAfterEscalate.allLinkIntents()
        XCTAssertEqual(intentsAfterEscalate.count, 1)
        XCTAssertEqual(intentsAfterEscalate.first?.level, .observe)

        // Case B: Messages -> Manage/Observe fails right before live activation; Messages must NOT be dropped on disk.
        fixture.host.candidates = [fixture.observer, fixture.target]
        let toMessagesPrep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        let toMessages = await AgentSessionLinkPairTransaction.commit(
            snapshot: toMessagesPrep, firstToSecond: .messages, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(toMessages, .applied)
        await store.serializationBarrier()

        let upgradeFromMessagesPrep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        AgentSessionLinkPairTransaction.test_beforeLivePairActivation = {
            fixture.host.candidates = [fixture.observer]
        }
        let failedUpgrade = await AgentSessionLinkPairTransaction.commit(
            snapshot: upgradeFromMessagesPrep, firstToSecond: .manage, secondToFirst: .observe, bridge: fixture.bridge
        )
        AgentSessionLinkPairTransaction.test_beforeLivePairActivation = nil
        if case .stale = failedUpgrade {} else {
            XCTFail("Expected stale rejection when target disappears before live commit, got \(failedUpgrade)")
        }
        await store.serializationBarrier()

        let reloadedAfterMessagesUpgrade = AgentSessionOversightIntentStore(fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled)
        _ = await reloadedAfterMessagesUpgrade.loadForLaunch()
        let intentsAfterMessagesUpgrade = await reloadedAfterMessagesUpgrade.allLinkIntents()
        XCTAssertEqual(intentsAfterMessagesUpgrade.count, 1)
        XCTAssertEqual(intentsAfterMessagesUpgrade.first?.level, .messages)
    }

    func testUnlinkFencesReviewedReferencesAndQueuesTombstoneBehindPendingRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pr3-unlink-fence-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)
        final class FailGate: @unchecked Sendable {
            private let lock = NSLock()
            private var failing = false
            func set(_ value: Bool) {
                lock.lock()
                failing = value
                lock.unlock()
            }

            func check() throws {
                lock.lock()
                let value = failing
                lock.unlock()
                if value {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            }
        }
        let failGate = FailGate()
        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL,
            backupsDirectoryURL: dir,
            mode: .enabled,
            beforeCommit: { try failGate.check() }
        )
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)
        _ = await store.loadForLaunch()

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        // 1. Establish Observe / Messages, capture reviewed references, then upgrade to newer references.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        let commit1 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commit1, .applied)
        await store.serializationBarrier()

        let reviewedOld = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        let staleReferences = reviewedOld.liveGrantReferences
        XCTAssertFalse(staleReferences.isEmpty)

        // Upgrade to Manage / Observe (minting new references).
        let commit2 = await AgentSessionLinkPairTransaction.commit(
            snapshot: reviewedOld, firstToSecond: .manage, secondToFirst: .observe, bridge: fixture.bridge
        )
        XCTAssertEqual(commit2, .applied)
        await store.serializationBarrier()

        // Unlink using stale reviewed references must refuse and leave the newer relationship intact.
        let staleUnlink = await AgentSessionLinkPairTransaction.unlink(
            first: first,
            second: second,
            expectedReferences: staleReferences,
            bridge: fixture.bridge
        )
        if case .stale = staleUnlink {} else {
            XCTFail("Expected stale rejection when unlinking with outdated references, got \(staleUnlink)")
        }
        let stillLive = await fixture.authority.pairState(between: first, and: second)
        XCTAssertEqual(stillLive?.grants.count, 2)

        // 2. Unlink while a prior save is pending retry must queue tombstones FIFO so nothing resurrects on relaunch.
        let prep3 = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        failGate.set(true)
        let commitPending = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep3, firstToSecond: .observe, secondToFirst: .observe, bridge: fixture.bridge
        )
        XCTAssertEqual(commitPending, .applied)
        await store.serializationBarrier()
        // Confirm store has a pending retry so pairReview(for:) is nil.
        let pendingReview = await store.pairReview(for: AgentSessionOversightIntent(observerSessionID: first.sessionID, targetSessionID: second.sessionID))
        XCTAssertNil(pendingReview)

        let liveNowOptional = await fixture.authority.pairState(between: first, and: second)
        let liveNow = try XCTUnwrap(liveNowOptional)
        let liveRefs = Set(liveNow.grants.values.map(\.reference))
        let unlinkWhilePending = await AgentSessionLinkPairTransaction.unlink(
            first: first,
            second: second,
            expectedReferences: liveRefs,
            bridge: fixture.bridge
        )
        XCTAssertEqual(unlinkWhilePending, .failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed))
        let endedOptional = await fixture.authority.pairState(between: first, and: second)
        XCTAssertEqual(endedOptional?.grants.isEmpty, true, "Access ends even though the removal is not saved")
        let repeated = await AgentSessionLinkPairTransaction.unlink(first: first, second: second, bridge: fixture.bridge)
        XCTAssertEqual(repeated, unlinkWhilePending, "Repeating must not report an unsaved removal as done")

        // Now allow SQLite commits to succeed and drain the FIFO outbox (pending save + queued unlink tombstone).
        failGate.set(false)
        await store.retrySaving()
        await store.serializationBarrier()

        let reloaded = AgentSessionOversightIntentStore(fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled)
        _ = await reloaded.loadForLaunch()
        let reloadedIntents = await reloaded.allLinkIntents()
        XCTAssertTrue(reloadedIntents.isEmpty, "Queued grant must not resurrect on relaunch after unlink during pending retry")
    }

    func testReverseOnlyObservePairRoutesLegacySuppressedOverseeToPairEditorAndObservePreviewIsAllowed() async throws {
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }

        let sessionA = fixture.observer.domainEndpoint
        let sessionB = fixture.target.domainEndpoint

        // Establish reverse-only B -> A Observe (giving A implicit Messages with B).
        let prep = try await AgentSessionLinkPairTransaction.prepare(first: sessionB, second: sessionA, bridge: fixture.bridge).get()
        let committed = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(committed, .applied)

        // Legacy suppressed Oversee A -> B must detect the reverse-only pair and route to the pair editor.
        let requiresReview = await AgentSessionLinkPairTransaction.hasExistingNonManagedOrPairLink(
            observer: sessionA, target: sessionB, bridge: fixture.bridge
        )
        XCTAssertTrue(requiresReview)

        let decision = await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
            observer: sessionA,
            target: sessionB,
            suppressConfirmation: true,
            bridge: fixture.bridge
        )
        XCTAssertEqual(decision, .routeToPairEditor)

        let state = await fixture.authority.pairState(between: sessionA, and: sessionB)
        XCTAssertNil(
            state?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)],
            "Suppressed Oversee must not silently escalate a reverse-only pair to Manage"
        )

        // From B's side (where B -> A is Observe, not Manage), resolvePreview with existingManagedOutboundTargetIDs
        // must NOT block preview with .alreadyMonitoring so submit can hand off to the Link & Edit editor.
        let propsB = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[sessionB])
        let preview = fixture.bridge.resolvePreview(
            observerSessionID: sessionB.sessionID,
            rawTargetSessionID: sessionA.sessionID.uuidString,
            existingOutboundTargetIDs: propsB.existingManagedOutboundTargetIDs
        )
        XCTAssertNotNil(preview.success, "Observe-only outbound target must remain previewable for editor handoff")
    }

    func testFullAccessOverseeShortcutRoutesExistingObserveLinkToPairEditor() async throws {
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { true }
        let observer = fixture.observer.domainEndpoint
        let target = fixture.target.domainEndpoint
        let prepared = try await AgentSessionLinkPairTransaction.prepare(first: observer, second: target, bridge: fixture.bridge).get()
        let committed = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepared, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(committed, .applied)

        let decision = await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
            observer: observer, target: target, suppressConfirmation: false, bridge: fixture.bridge
        )

        XCTAssertEqual(decision, .routeToPairEditor)
        let state = await fixture.authority.pairState(between: observer, and: target)
        XCTAssertEqual(
            state?.grants[.direction(holder: observer.sessionID, subject: target.sessionID)]?.level,
            .observe,
            "Full Access must not escalate an Observe link"
        )
    }

    func testPairEditorRejectsCommitWhenFullAccessOrIndependentScopesDriftAfterPrepare() async throws {
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }

        var fullAccess = false
        fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { fullAccess }

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        // 1. Prepare with Full Access OFF, then toggle Full Access ON before commit.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        XCTAssertFalse(prep1.fullAccessEnabled)

        fullAccess = true
        let staleFullAccess = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        guard case let .stale(refreshed1, _) = staleFullAccess else {
            return XCTFail("Expected stale rejection when Full Access toggled after prepare, got \(staleFullAccess)")
        }
        XCTAssertEqual(refreshed1?.fullAccessEnabled, true)
        let stateAfterFullAccessDrift = await fixture.authority.pairState(between: first, and: second)
        XCTAssertEqual(stateAfterFullAccessDrift?.grants.isEmpty, true)

        // 2. Re-prepare with Full Access ON, then approve a new independent delegation scope before commit.
        let prep2 = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        XCTAssertTrue(prep2.independentScopeSummaries.isEmpty)

        let req = try fixture.bridge.delegationScopes.requestScope(
            requesterSessionID: first.sessionID,
            requesterTabID: nil,
            kind: .session(targetSessionID: second.sessionID),
            capabilities: [.observe],
            guardrails: .init(),
            reason: "Independent scope drift test",
            idempotencyKey: "scope-drift"
        ).get()
        _ = try fixture.bridge.delegationScopes.approve(requestID: req.id).get()

        let staleScope = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep2, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        guard case let .stale(refreshed2, _) = staleScope else {
            return XCTFail("Expected stale rejection when independent scopes changed after prepare, got \(staleScope)")
        }
        XCTAssertFalse(refreshed2?.independentScopeSummaries.isEmpty ?? true)
        let stateAfterScopeDrift = await fixture.authority.pairState(between: first, and: second)
        XCTAssertEqual(stateAfterScopeDrift?.grants.isEmpty, true)
    }

    func testUnlinkDuringPendingRetryOfFirstMessagesOnlyAndOneWayObserveLeavesZeroResurrectedGrants() async throws {
        enum Scenario { case messagesOnly, oneWayObserve }
        final class FailGate: @unchecked Sendable {
            private let lock = NSLock()
            private var failing = true

            func set(_ value: Bool) {
                lock.lock()
                failing = value
                lock.unlock()
            }

            func check() throws {
                lock.lock()
                let value = failing
                lock.unlock()
                if value {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            }
        }
        for scenario in [Scenario.messagesOnly, .oneWayObserve] {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r3-first-pending-unlink-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let failGate = FailGate()
            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL,
                backupsDirectoryURL: dir,
                mode: .enabled,
                beforeCommit: { try failGate.check() }
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let first = fixture.observer.domainEndpoint
            let second = fixture.target.domainEndpoint

            // Starting from a completely unlinked pair (zero rows in SQLite), commit the FIRST
            // Messages-only or one-way Observe link while SQLite transiently fails.
            let initialPrep = try await AgentSessionLinkPairTransaction.prepare(
                first: first, second: second, bridge: fixture.bridge
            ).get()
            XCTAssertFalse(initialPrep.wasLinked)
            let targetLevel: DomainAgentSessionLinkLevel = scenario == .messagesOnly ? .messages : .observe
            let initialCommit = await AgentSessionLinkPairTransaction.commit(
                snapshot: initialPrep, firstToSecond: targetLevel, secondToFirst: .messages, bridge: fixture.bridge
            )
            XCTAssertEqual(initialCommit, .applied)
            await store.serializationBarrier()
            let pendingState = await store.saveState
            XCTAssertNotEqual(pendingState, "saved", "First write must still be pending retry before unlink")

            // Prepare snapshot during pending retry: pairReview is nil, pairAssertions is captured.
            let pendingPrep = try await AgentSessionLinkPairTransaction.prepare(
                first: first, second: second, bridge: fixture.bridge
            ).get()
            XCTAssertNil(pendingPrep.pairReview)
            XCTAssertNotNil(pendingPrep.pairAssertions)
            XCTAssertTrue(pendingPrep.wasLinked)

            // Unlink while the first save is still pending retry.
            let unlinked = await AgentSessionLinkPairTransaction.unlink(snapshot: pendingPrep, bridge: fixture.bridge)
            XCTAssertEqual(unlinked, .failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed))

            // Recover SQLite and drain FIFO outbox: the chained unlink must skip already-satisfied
            // terminal guards rather than permanently failing with invalidTransition.
            failGate.set(false)
            await store.retrySaving()
            await store.serializationBarrier()

            let finalState = await store.saveState
            XCTAssertEqual(finalState, "saved")

            // Simulate relaunch with a fresh store reading the same SQLite database.
            let relaunched = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await relaunched.loadForLaunch()
            let reloadedIntents = await relaunched.allLinkIntents()
            XCTAssertTrue(reloadedIntents.isEmpty, "Scenario \(scenario) must leave zero resurrected grants on relaunch")
        }
    }

    func testUnlinkRejectsCleanToNilReviewDrift() async throws {
        final class FailGate: @unchecked Sendable {
            private let lock = NSLock()
            private var failing = false

            func set(_ value: Bool) {
                lock.lock()
                failing = value
                lock.unlock()
            }

            func check() throws {
                lock.lock()
                let value = failing
                lock.unlock()
                if value {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            }
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r3-clean-to-nil-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let failGate = FailGate()
        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL,
            backupsDirectoryURL: dir,
            mode: .enabled,
            beforeCommit: { try failGate.check() }
        )
        _ = await store.loadForLaunch()

        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        let prep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        let committed = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(committed, .applied)
        await store.serializationBarrier()

        // Capture a clean unlink snapshot (`pairReview != nil`).
        let cleanSnapshot = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
        let cleanReview = try XCTUnwrap(cleanSnapshot.pairReview)

        // Inject a pending retry on the same pair so `store.pairReview(for:)` drifts from clean to nil
        // while live authority state still matches `cleanSnapshot.pairState`.
        failGate.set(true)
        let pendingWrite = await store.confirmPair(cleanReview, decision: .link(forward: .observe, reverse: .observe))
        XCTAssertEqual(pendingWrite.outcome, .applied)
        await store.serializationBarrier()
        let driftedReview = await store.pairReview(for: AgentSessionOversightIntent(
            observerSessionID: first.sessionID, targetSessionID: second.sessionID
        ))
        XCTAssertNil(driftedReview)

        // Unlink using the stale clean snapshot must reject `clean -> nil` drift instead of proceeding.
        let outcome = await AgentSessionLinkPairTransaction.unlink(snapshot: cleanSnapshot, bridge: fixture.bridge)
        guard case .stale = outcome else {
            return XCTFail("Expected .stale on clean->nil review drift, got \(outcome)")
        }
    }

    func testSuppressedFreshAddCompletesWithoutDeadlockAndSidebarRaceRoutesToEditor() async throws {
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }

        let sessionA = fixture.observer.domainEndpoint
        let sessionB = fixture.target.domainEndpoint

        // 1. Fresh unlinked Add with `suppressConfirmation: true` must complete without
        // self-deadlocking on `withPairEstablishmentLane`.
        let added = await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
            observer: sessionA,
            target: sessionB,
            suppressConfirmation: true,
            bridge: fixture.bridge
        )
        XCTAssertEqual(added, .appliedDirectly)
        let stateAfterAdd = await fixture.authority.pairState(between: sessionA, and: sessionB)
        XCTAssertEqual(
            stateAfterAdd?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]?.level,
            .manage
        )

        // Unlink so the pair is fresh again for the TOCTOU scenario.
        let linkedSnapshot = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: fixture.bridge
        ).get()
        let unlinked = await AgentSessionLinkPairTransaction.unlink(snapshot: linkedSnapshot, bridge: fixture.bridge)
        XCTAssertEqual(unlinked, .applied)

        // 2. Preflight sees unlinked pair (`.proceedWithLegacyConfirmation`), then a reverse-only
        // `B -> A Observe` grant arrives BEFORE the final confirmed Add executes.
        let preflight = await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
            observer: sessionA,
            target: sessionB,
            suppressConfirmation: false,
            bridge: fixture.bridge
        )
        XCTAssertEqual(preflight, .proceedWithLegacyConfirmation)

        let reversePrep = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionB, second: sessionA, bridge: fixture.bridge
        ).get()
        let reverseCommitted = await AgentSessionLinkPairTransaction.commit(
            snapshot: reversePrep, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(reverseCommitted, .applied)

        // Final confirmed Add re-checks atomically inside ONE lane and routes to the pair editor.
        let confirmedAdd = await AgentSessionLinkPairTransaction.evaluateLegacyOverseeShortcut(
            observer: sessionA,
            target: sessionB,
            suppressConfirmation: true,
            bridge: fixture.bridge
        )
        XCTAssertEqual(confirmedAdd, .routeToPairEditor)
        let finalState = await fixture.authority.pairState(between: sessionA, and: sessionB)
        XCTAssertNil(
            finalState?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)],
            "Reverse-only grant arriving before confirmed Add must route to pair editor instead of escalating"
        )
    }

    func testWindowCloseMidCommitAndRejectedStoreReceiptFailClosedWithoutStaleSavedRights() async throws {
        // Part A: Window close right after live `commitPairEdit` and BEFORE `store.confirmPair`,
        // AND window close right after `store.confirmPair` and BEFORE final bookkeeping.
        for closeAfterStore in [false, true] {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r3-window-close-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let first = fixture.observer.domainEndpoint
            let second = fixture.target.domainEndpoint
            let prep = try await AgentSessionLinkPairTransaction.prepare(
                first: first, second: second, bridge: fixture.bridge
            ).get()

            defer {
                AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil
                AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil
            }
            let triggerClose: @AgentSessionActor () async -> Void = {
                fixture.host.candidates.removeAll { $0.domainEndpoint == second }
                await fixture.bridge.invalidateWindow(second.windowID, reason: .windowClosed)
            }
            if closeAfterStore {
                AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = triggerClose
            } else {
                AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = triggerClose
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: prep, firstToSecond: .manage, secondToFirst: .messages, bridge: fixture.bridge
            )
            guard case .failed = outcome else {
                return XCTFail("Expected .failed when window closes mid-commit (closeAfterStore=\(closeAfterStore)), got \(outcome)")
            }

            await store.serializationBarrier()
            let liveState = await fixture.authority.pairState(between: first, and: second)
            XCTAssertTrue(liveState?.grants.isEmpty ?? true, "Mid-commit window close must leave zero live grants")

            let relaunched = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await relaunched.loadForLaunch()
            let reloadedIntents = await relaunched.allLinkIntents()
            XCTAssertTrue(reloadedIntents.isEmpty, "Mid-commit window close must leave zero saved tokens on relaunch")
        }

        // Part B: Rejected store receipt (`.tokenMismatch`) must fail closed and compensate live grant.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r3-rejected-receipt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        _ = await store.loadForLaunch()

        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint
        let prep = try await AgentSessionLinkPairTransaction.prepare(
            first: first, second: second, bridge: fixture.bridge
        ).get()

        defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
        AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
            // Mutate the store right before `confirmPair` so `store.confirmPair` rejects with `.tokenMismatch`.
            _ = await store.insert(AgentSessionOversightIntent(
                observerSessionID: second.sessionID, targetSessionID: first.sessionID, level: .manage
            ))
        }

        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .manage, secondToFirst: .messages, bridge: fixture.bridge
        )
        guard case .stale = outcome else {
            return XCTFail("Rejected store receipt (.tokenMismatch) must fail closed as .stale, got \(outcome)")
        }
        let liveState = await fixture.authority.pairState(between: first, and: second)
        XCTAssertNil(
            liveState?.grants[.direction(holder: first.sessionID, subject: second.sessionID)],
            "Rejected store receipt must compensate the unpersisted live grant"
        )
    }

    func testRestoredMessagesOnlyPairPublishesMonitorPillPropsAndIndexesEndpointsInO1() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r3-restored-messages-pill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let seedStore = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        _ = await seedStore.loadForLaunch()

        let seedFixture = makeFixture()
        seedFixture.host.allowCommunicationEligibility = true
        seedFixture.bridge.communicationToolEnabled = { true }
        seedFixture.bridge.installIntentStore(seedStore)

        let first = seedFixture.observer.domainEndpoint
        let second = seedFixture.target.domainEndpoint
        let prep = try await AgentSessionLinkPairTransaction.prepare(
            first: first, second: second, bridge: seedFixture.bridge
        ).get()
        let saved = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .messages, secondToFirst: .messages, bridge: seedFixture.bridge
        )
        XCTAssertEqual(saved, .applied)
        await seedStore.serializationBarrier()

        // Relaunch with a fresh bridge + fresh store from the same SQLite database.
        let relaunchStore = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        let relaunchHost = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        relaunchHost.candidates = seedFixture.host.candidates
        relaunchHost.descriptors = seedFixture.host.candidates.map { candidate in
            AgentSessionLinkComposeTabDescriptor(
                windowID: candidate.windowID,
                workspaceID: candidate.workspaceID,
                tabID: candidate.tabID,
                sessionID: candidate.sessionID
            )
        }
        relaunchHost.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(windowID: first.windowID, workspaceID: first.workspaceID, generation: 1),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(windowID: second.windowID, workspaceID: second.workspaceID, generation: 1),
                isComplete: true
            )
        ]
        let relaunchAuthority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: 2,
                processID: 2,
                mode: .app,
                createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let relaunchBridge = AgentSessionLinkRuntimeBridge(authority: relaunchAuthority)
        relaunchBridge.communicationToolEnabled = { true }
        relaunchBridge.attach(host: relaunchHost)
        defer { relaunchBridge.freezeForTermination() }

        await relaunchBridge.bootstrapIntentStore(relaunchStore)
        await relaunchBridge.test_settleLaunchReconciliation()
        await relaunchBridge.test_settleProjections()

        // 1. O(1) index lookup by session ID resolves only exact matching endpoints.
        XCTAssertEqual(relaunchBridge.knownMessagesEndpoints.endpoints(forSessionIDs: [first.sessionID]), [first])
        XCTAssertEqual(relaunchBridge.knownMessagesEndpoints.endpoints(forSessionIDs: [second.sessionID]), [second])
        XCTAssertTrue(relaunchBridge.knownMessagesEndpoints.endpoints(forSessionIDs: [UUID()]).isEmpty)

        // 2. Both restored Messages-only endpoints must have published monitor pill props showing their peer.
        let propsFirst = try XCTUnwrap(relaunchHost.publishedPropsByEndpoint[first])
        let propsSecond = try XCTUnwrap(relaunchHost.publishedPropsByEndpoint[second])
        XCTAssertEqual(propsFirst.messagesPeers.map(\.peerSessionID), [second.sessionID])
        XCTAssertEqual(propsSecond.messagesPeers.map(\.peerSessionID), [first.sessionID])
        XCTAssertEqual(propsFirst.counterparts.count, 1)
        XCTAssertEqual(propsSecond.counterparts.count, 1)
    }

    func testDisclosureDriftAcrossPreCommitAwaitIsRejectedBeforeLiveCommit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r4-disclosure-drift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        _ = await store.loadForLaunch()

        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)

        var fullAccess = false
        fixture.bridge.delegationScopes.isGlobalAutoApproveEnabled = { fullAccess }

        let first = fixture.observer.domainEndpoint
        let second = fixture.target.domainEndpoint

        // 1. Toggle Full Access AFTER Phase 4's `await store.pairReview(for:)` hop.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(
            first: first, second: second, bridge: fixture.bridge
        ).get()
        XCTAssertFalse(prep1.fullAccessEnabled)
        XCTAssertNotNil(prep1.pairReview)

        defer { AgentSessionLinkPairTransaction.test_afterPhase4StoreReviewBeforeDisclosureCheck = nil }
        AgentSessionLinkPairTransaction.test_afterPhase4StoreReviewBeforeDisclosureCheck = {
            fullAccess = true
        }

        let outcome1 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        guard case let .stale(refreshed1, _) = outcome1 else {
            return XCTFail("Expected .stale when Full Access drifts after Phase 4 store.pairReview, got \(outcome1)")
        }
        XCTAssertEqual(refreshed1?.fullAccessEnabled, true)
        let state1 = await fixture.authority.pairState(between: first, and: second)
        XCTAssertTrue(state1?.grants.isEmpty ?? true)
        await store.serializationBarrier()
        let savedAfter1 = await store.allLinkIntents()
        XCTAssertTrue(savedAfter1.isEmpty)

        // 2. Approve a new independent delegation scope AFTER Phase 4's `await store.pairReview(for:)` hop.
        AgentSessionLinkPairTransaction.test_afterPhase4StoreReviewBeforeDisclosureCheck = nil
        let prep2 = try await AgentSessionLinkPairTransaction.prepare(
            first: first, second: second, bridge: fixture.bridge
        ).get()
        XCTAssertTrue(prep2.independentScopeSummaries.isEmpty)

        AgentSessionLinkPairTransaction.test_afterPhase4StoreReviewBeforeDisclosureCheck = {
            if let req = try? fixture.bridge.delegationScopes.requestScope(
                requesterSessionID: first.sessionID,
                requesterTabID: nil,
                kind: .session(targetSessionID: second.sessionID),
                capabilities: [.observe],
                guardrails: .init(),
                reason: "Phase 4 post-store scope drift",
                idempotencyKey: "scope-check"
            ).get() {
                _ = try? fixture.bridge.delegationScopes.approve(requestID: req.id).get()
            }
        }

        let outcome2 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep2, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        guard case let .stale(refreshed2, _) = outcome2 else {
            return XCTFail("Expected .stale when independent scope drifts after Phase 4 store.pairReview, got \(outcome2)")
        }
        XCTAssertFalse(refreshed2?.independentScopeSummaries.isEmpty ?? true)
        let state2 = await fixture.authority.pairState(between: first, and: second)
        XCTAssertTrue(state2?.grants.isEmpty ?? true)
        await store.serializationBarrier()
        let savedAfter2 = await store.allLinkIntents()
        XCTAssertTrue(savedAfter2.isEmpty)
    }

    func testRejectedReplacementPreservesStillAuthorizedObserveAndPreStoreNonParkedCloseRetiresOldManage() async throws {
        // (a) Saved Observe + pre-store reverse Manage insert during Observe -> Manage:
        // must preserve live A->B Observe, settle detached revocation, and release prompt holds with fresh inventories.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r4-rejected-replace-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let seed = makeFixture()
            let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
            host.enforcesPromptInventoryHolds = true
            host.candidates = seed.host.candidates
            let authority = DomainAgentSessionLinkAuthority(
                identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
                )
            )
            let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
            bridge.communicationToolEnabled = { true }
            bridge.attach(host: host)
            bridge.installIntentStore(store)
            defer { bridge.freezeForTermination() }

            let first = seed.observer.domainEndpoint
            let second = seed.target.domainEndpoint

            let initialPrep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: bridge).get()
            let initialCommit = await AgentSessionLinkPairTransaction.commit(
                snapshot: initialPrep, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
            )
            XCTAssertEqual(initialCommit, .applied)
            await store.serializationBarrier()

            let upgradePrep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: bridge).get()
            let initialPublications = host.inventoryPublicationCount

            defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
            AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
                _ = await store.insert(AgentSessionOversightIntent(
                    observerSessionID: second.sessionID, targetSessionID: first.sessionID, level: .manage
                ))
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: upgradePrep, firstToSecond: .manage, secondToFirst: .messages, bridge: bridge
            )
            guard case .stale = outcome else {
                return XCTFail("Expected .stale on rejected replacement, got \(outcome)")
            }

            // Still-authorized A->B Observe must remain live; unpersisted Manage must NOT be live.
            let liveState = await authority.pairState(between: first, and: second)
            XCTAssertEqual(
                liveState?.grants[.direction(holder: first.sessionID, subject: second.sessionID)]?.level,
                .observe,
                "Still-authorized Observe grant must be restored live when Manage replacement is rejected"
            )
            // Prompt holds must be released cleanly with fresh inventory publications (not nil).
            XCTAssertTrue(host.activePromptHoldTokensByEndpoint[first]?.isEmpty ?? true)
            XCTAssertTrue(host.activePromptHoldTokensByEndpoint[second]?.isEmpty ?? true)
            XCTAssertGreaterThan(host.inventoryPublicationCount, initialPublications)

            await store.serializationBarrier()
            let reloaded = AgentSessionOversightIntentStore(fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled)
            _ = await reloaded.loadForLaunch()
            let saved = await reloaded.allLinkIntents()
            let abSaved = saved.first { $0.observerSessionID == first.sessionID && $0.targetSessionID == second.sessionID }
            XCTAssertEqual(abSaved?.level, .observe)
        }

        // (b) Saved Manage -> Observe demotion + pre-store non-parked window close:
        // detached old Manage must be durably retired rather than surviving after close.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r4-prestore-demote-close-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let first = fixture.observer.domainEndpoint
            let second = fixture.target.domainEndpoint

            let initialPrep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
            let initialCommit = await AgentSessionLinkPairTransaction.commit(
                snapshot: initialPrep, firstToSecond: .manage, secondToFirst: .messages, bridge: fixture.bridge
            )
            XCTAssertEqual(initialCommit, .applied)
            await store.serializationBarrier()

            let demotePrep = try await AgentSessionLinkPairTransaction.prepare(first: first, second: second, bridge: fixture.bridge).get()
            defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
            AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
                // Non-parked invalidation (no noteOversightWindowClosing): old Manage must retire durably.
                fixture.host.candidates.removeAll { $0.domainEndpoint == second }
                await fixture.bridge.invalidateWindow(second.windowID, reason: .windowClosed)
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: demotePrep, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
            )
            guard case .failed = outcome else {
                return XCTFail("Expected .failed on pre-store window close, got \(outcome)")
            }
            await store.serializationBarrier()
            let liveState = await fixture.authority.pairState(between: first, and: second)
            XCTAssertTrue(liveState?.grants.isEmpty ?? true)

            let reloaded = AgentSessionOversightIntentStore(fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled)
            _ = await reloaded.loadForLaunch()
            let saved = await reloaded.allLinkIntents()
            XCTAssertTrue(saved.isEmpty, "Non-parked pre-store close during Manage->Observe demotion must retire detached old Manage")
        }
    }

    func testPostStoreCloseDeletionAndFreezeCompensationAcrossExistingAndEmptyPairs() async throws {
        enum InitialKind { case observe, messages, empty }
        enum LifecycleEvent { case ordinaryClose, explicitDeletion, frozenTermination }

        let cases: [(InitialKind, LifecycleEvent, DomainAgentSessionLinkLevel?)] = [
            (.observe, .ordinaryClose, .observe),
            (.messages, .ordinaryClose, .messages),
            (.empty, .ordinaryClose, nil),
            (.observe, .explicitDeletion, nil),
            (.observe, .frozenTermination, .manage)
        ]

        for (initialKind, event, expectedRestoredLevel) in cases {
            AgentSessionDeletionRegistry.shared.test_reset()
            defer { AgentSessionDeletionRegistry.shared.test_reset() }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r4-poststore-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let first = fixture.observer.domainEndpoint
            let second = fixture.target.domainEndpoint

            if initialKind != .empty {
                let seedPrep = try await AgentSessionLinkPairTransaction.prepare(
                    first: first, second: second, bridge: fixture.bridge
                ).get()
                let seedLevel: DomainAgentSessionLinkLevel = initialKind == .observe ? .observe : .messages
                let seedCommit = await AgentSessionLinkPairTransaction.commit(
                    snapshot: seedPrep, firstToSecond: seedLevel, secondToFirst: .messages, bridge: fixture.bridge
                )
                XCTAssertEqual(seedCommit, .applied)
                await store.serializationBarrier()
            }

            let editPrep = try await AgentSessionLinkPairTransaction.prepare(
                first: first, second: second, bridge: fixture.bridge
            ).get()

            defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
            AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
                switch event {
                case .ordinaryClose:
                    fixture.bridge.noteOversightWindowClosing(windowID: second.windowID)
                    fixture.host.candidates.removeAll { $0.domainEndpoint == second }
                    await fixture.bridge.invalidateWindow(second.windowID, reason: .windowClosed)
                case .explicitDeletion:
                    if let attempt = try? AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: second.sessionID) {
                        await AgentSessionDeletionRegistry.shared.didCommitDurableDeletion(attempt)
                    }
                    fixture.host.candidates.removeAll { $0.domainEndpoint == second }
                    await fixture.bridge.invalidateWindow(second.windowID, reason: .sessionDeleted)
                case .frozenTermination:
                    fixture.bridge.freezeForTermination()
                }
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: editPrep, firstToSecond: .manage, secondToFirst: .messages, bridge: fixture.bridge
            )
            if event == .frozenTermination {
                XCTAssertEqual(outcome, .applied, "Frozen termination preserves the already-committed edit and must report .applied")
            } else {
                guard case .failed = outcome else {
                    return XCTFail("Expected .failed for (\(initialKind), \(event)), got \(outcome)")
                }
            }

            await store.serializationBarrier()
            let reloaded = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await reloaded.loadForLaunch()
            let saved = await reloaded.allLinkIntents()
            if let expectedRestoredLevel {
                XCTAssertEqual(saved.count, 1, "Expected 1 saved link for (\(initialKind), \(event)), got \(saved)")
                XCTAssertEqual(saved.first?.level, expectedRestoredLevel, "Wrong saved level for (\(initialKind), \(event))")
            } else {
                XCTAssertTrue(saved.isEmpty, "Expected 0 saved links for (\(initialKind), \(event)), got \(saved)")
            }
        }
    }

    func testFullRevalidationWithMixedEndpointCompletesWithoutDeadlockWhenMessagesPeerDeparts() async throws {
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }

        let sessionA = fixture.observer.domainEndpoint
        let sessionB = fixture.target.domainEndpoint
        let candidateC = makeCandidate(windowID: 3, sessionID: UUID(), displayName: "Target C")
        fixture.host.candidates.append(candidateC)
        let sessionC = candidateC.domainEndpoint

        // Mixed endpoint A observes C AND messages B.
        let prepAC = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionC, bridge: fixture.bridge
        ).get()
        let commitAC = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAC, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commitAC, .applied)

        let prepAB = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: fixture.bridge
        ).get()
        let commitAB = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commitAB, .applied)
        await fixture.bridge.test_settleProjections()

        XCTAssertEqual(fixture.bridge.menuCatalog?.endpoints.contains(sessionA), true)
        XCTAssertEqual(fixture.bridge.cachedMessagesPeersByEndpoint[sessionA]?.map(\.peerEndpoint), [sessionB])

        // Remove Messages peer B with no change feed running, then invoke full revalidation.
        // Must complete promptly without re-entrant refreshTask deadlock and clear B from A while keeping A->C.
        fixture.host.candidates.removeAll { $0.domainEndpoint == sessionB }
        let revalidated = expectation(description: "full revalidation completes without deadlock")
        let task = Task { @MainActor in
            await fixture.bridge.revalidateLiveEndpoints()
            await fixture.bridge.test_settleProjections()
            revalidated.fulfill()
        }
        let waitResult = await XCTWaiter.fulfillment(of: [revalidated], timeout: 5.0)
        guard waitResult == .completed else {
            task.cancel()
            return XCTFail("Full revalidation timed out (\(waitResult))")
        }
        await task.value

        XCTAssertNil(fixture.bridge.cachedMessagesPeersByEndpoint[sessionA])
        let propsA = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[sessionA])
        XCTAssertTrue(propsA.messagesPeers.isEmpty)
        XCTAssertEqual(propsA.outbound.map(\.targetSessionID), [sessionC.sessionID])
    }

    func testDelayedAdvertisementInvalidationAcrossUnlinkNeverRepublishesStalePeerPropsOrCache() async throws {
        final class SuspensionGate: @unchecked Sendable {
            private let lock = NSLock()
            private var armed = false
            private var hasEntered = false
            private var released = false
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            func arm() {
                lock.withLock {
                    armed = true
                    hasEntered = false
                    released = false
                }
            }

            func intercept() async {
                let shouldSuspend: Bool = lock.withLock {
                    guard armed else { return false }
                    armed = false
                    hasEntered = true
                    let notify = enteredContinuation
                    enteredContinuation = nil
                    notify?.resume()
                    return true
                }
                guard shouldSuspend else { return }
                await withCheckedContinuation { continuation in
                    let shouldResumeImmediately: Bool = lock.withLock {
                        if released {
                            return true
                        }
                        releaseContinuation = continuation
                        return false
                    }
                    if shouldResumeImmediately {
                        continuation.resume()
                    }
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { continuation in
                    let alreadyEntered: Bool = lock.withLock {
                        if hasEntered {
                            return true
                        }
                        enteredContinuation = continuation
                        return false
                    }
                    if alreadyEntered {
                        continuation.resume()
                    }
                }
            }

            func resume() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    released = true
                    let c = releaseContinuation
                    releaseContinuation = nil
                    return c
                }
                cont?.resume()
            }
        }

        let gate = SuspensionGate()
        let seed = makeFixture()
        let sessionA = seed.observer.domainEndpoint
        let sessionB = seed.target.domainEndpoint
        let candidateC = makeCandidate(windowID: 3, sessionID: UUID(), displayName: "Target C")
        let sessionC = candidateC.domainEndpoint

        let host = FakeEndpointHost()
        host.allowCommunicationEligibility = true
        host.candidates = seed.host.candidates + [candidateC]
        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            toolAdvertisementInvalidator: { sessionID in
                if sessionID == sessionA.sessionID {
                    await gate.intercept()
                }
            }
        )
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        // 1. Establish A-B Messages-only link.
        let prepAB = try await AgentSessionLinkPairTransaction.prepare(first: sessionA, second: sessionB, bridge: bridge).get()
        let commitAB = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAB, .applied)
        XCTAssertEqual(bridge.cachedMessagesPeersByEndpoint[sessionA]?.map(\.peerEndpoint), [sessionB])
        XCTAssertEqual(host.publishedPropsByEndpoint[sessionA]?.messagesPeers.map(\.peerEndpoint), [sessionB])

        // 2. Suspend a communication refresh for A inside `toolAdvertisementInvalidator` after fetching `[B]`.
        bridge.lastPublishedCommunicationSurfaceByEndpoint.removeValue(forKey: sessionA)
        gate.arm()
        let staleRefreshTask = Task { @MainActor in
            await bridge.refreshCommunicationProjection(for: [sessionA], invalidateCatalog: true)
        }
        await gate.waitUntilEntered()

        // 3. While suspended, Unlink A-B completely.
        let unlinkPrep = try await AgentSessionLinkPairTransaction.prepare(first: sessionA, second: sessionB, bridge: bridge).get()
        let unlinked = await AgentSessionLinkPairTransaction.unlink(snapshot: unlinkPrep, bridge: bridge)
        XCTAssertEqual(unlinked, .applied)
        XCTAssertNil(bridge.cachedMessagesPeersByEndpoint[sessionA])
        XCTAssertTrue(host.publishedPropsByEndpoint[sessionA]?.messagesPeers.isEmpty ?? true)

        // 4. Resume the delayed advertisement invalidation and verify stale `[B]` is NEVER republished.
        gate.resume()
        await staleRefreshTask.value
        await bridge.test_settleProjections()

        XCTAssertNil(bridge.cachedMessagesPeersByEndpoint[sessionA], "Delayed invalidation must not repopulate unlinked peer cache")
        XCTAssertTrue(
            host.publishedPropsByEndpoint[sessionA]?.messagesPeers.isEmpty ?? true,
            "Delayed invalidation must not republish unlinked peer props"
        )

        // 5. Also verify a mixed endpoint (A observes C + messages B) with a missing `menuCatalog`
        // does NOT emit empty `outbound: []` props during communication projection refresh.
        let prepAC = try await AgentSessionLinkPairTransaction.prepare(first: sessionA, second: sessionC, bridge: bridge).get()
        let commitAC = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAC, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAC, .applied)
        let prepAB2 = try await AgentSessionLinkPairTransaction.prepare(first: sessionA, second: sessionB, bridge: bridge).get()
        let commitAB2 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB2, firstToSecond: .messages, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAB2, .applied)
        await bridge.test_settleProjections()
        XCTAssertEqual(host.publishedPropsByEndpoint[sessionA]?.outbound.map(\.targetSessionID), [sessionC.sessionID])

        bridge.menuCatalog = nil
        bridge.cachedMessagesPeersByEndpoint.removeValue(forKey: sessionA)
        await bridge.refreshCommunicationProjection(for: [sessionA], invalidateCatalog: false)
        // Before coalesced catalog refresh settles, communication refresh must NOT have clobbered A's outbound rows.
        XCTAssertEqual(
            host.publishedPropsByEndpoint[sessionA]?.outbound.map(\.targetSessionID),
            [sessionC.sessionID],
            "Missing menuCatalog must never cause communication refresh to emit empty observation arrays"
        )
        await bridge.test_settleProjections()
        XCTAssertEqual(host.publishedPropsByEndpoint[sessionA]?.outbound.map(\.targetSessionID), [sessionC.sessionID])
    }

    func testScopedRollbackNeverSynthesizesMessagesOrUnscopedManage() async throws {
        for revokeScopeBeforeRecovery in [false, true] {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r5-scoped-rollback-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let sessionA = fixture.observer.domainEndpoint
            let sessionB = fixture.target.domainEndpoint

            // Approve a scoped delegation for A -> B Manage and establish the live + saved scoped grant.
            let request = try fixture.bridge.delegationScopes.requestScope(
                requesterSessionID: sessionA.sessionID,
                requesterTabID: nil,
                kind: .session(targetSessionID: sessionB.sessionID),
                capabilities: Set(DomainDelegationScopeCapability.allCases),
                guardrails: .init(),
                reason: "Scoped rollback test",
                idempotencyKey: "scoped-rb"
            ).get()
            let approved = try fixture.bridge.delegationScopes.approve(requestID: request.id).get()
            let scopeID = approved.id

            let scopedOutcome = await fixture.bridge.addMonitorLink(
                pair: AgentSessionOversightIntent(
                    observerSessionID: sessionA.sessionID,
                    targetSessionID: sessionB.sessionID,
                    sourceScopeID: scopeID,
                    level: .manage
                ),
                expectedEndpoints: .init(observer: sessionA, target: sessionB),
                proof: nil
            )
            guard case .added = scopedOutcome else {
                return XCTFail("Expected scoped A->B Manage to activate, got \(scopedOutcome)")
            }
            await store.serializationBarrier()

            let prep = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: fixture.bridge
            ).get()
            XCTAssertEqual(prep.firstToSecondScopeID, scopeID)

            defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
            AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
                if revokeScopeBeforeRecovery {
                    _ = fixture.bridge.delegationScopes.revoke(scopeID: scopeID)
                    _ = await fixture.authority.revokeLinks(sourceScopeIDs: [scopeID])
                }
                // Force store.confirmPair to reject with .tokenMismatch via concurrent reverse insert.
                _ = await store.insert(AgentSessionOversightIntent(
                    observerSessionID: sessionB.sessionID, targetSessionID: sessionA.sessionID, level: .manage
                ))
            }

            // Attempt to add reverse B -> A Observe while keeping scoped A -> B Manage locked.
            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: prep, firstToSecond: .manage, secondToFirst: .observe, bridge: fixture.bridge
            )
            guard case .stale = outcome else {
                return XCTFail("Expected .stale on rejected reverse edit, got \(outcome)")
            }

            let liveState = await fixture.authority.pairState(between: sessionA, and: sessionB)
            let pairKey = try XCTUnwrap(DomainAgentSessionLinkPairKey(sessionA.sessionID, sessionB.sessionID))
            XCTAssertNil(
                liveState?.grants[.messages(pairKey)],
                "Scoped rollback must NEVER synthesize an independent Messages grant"
            )
            XCTAssertNil(
                liveState?.grants[.direction(holder: sessionB.sessionID, subject: sessionA.sessionID)],
                "Rejected reverse B->A Observe must not stay live"
            )
            let abGrant = liveState?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]
            if revokeScopeBeforeRecovery {
                XCTAssertNil(abGrant, "Revoked scoped A->B must NEVER be replaced with unscoped Manage")
            } else {
                XCTAssertEqual(abGrant?.sourceScopeID, scopeID)
                XCTAssertEqual(abGrant?.level, .manage)
            }
        }
    }

    func testHostDropDuringPreStoreCommitCompletesWithoutRetirementLaneSelfDeadlock() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r5-retire-deadlock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        _ = await store.loadForLaunch()

        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }
        fixture.bridge.installIntentStore(store)

        let sessionA = fixture.observer.domainEndpoint
        let sessionB = fixture.target.domainEndpoint

        // Establish saved + live A -> B Observe.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: fixture.bridge
        ).get()
        let commit1 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commit1, .applied)
        await store.serializationBarrier()

        // Leave A -> B Observe unchanged and add reverse B -> A Observe; drop B from host
        // WITHOUT calling invalidateWindow so a sweep inside the retirement lane would self-deadlock.
        let prep2 = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: fixture.bridge
        ).get()

        defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
        AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
            fixture.host.candidates.removeAll { $0.domainEndpoint == sessionB }
        }

        let completed = expectation(description: "pre-store host drop finishes without retirement-lane self-deadlock")
        let commitTask = Task { @MainActor () -> AgentSessionLinkPairMutationOutcome in
            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: prep2, firstToSecond: .observe, secondToFirst: .observe, bridge: fixture.bridge
            )
            completed.fulfill()
            return outcome
        }
        let waitResult = await XCTWaiter.fulfillment(of: [completed], timeout: 5.0)
        guard waitResult == .completed else {
            commitTask.cancel()
            return XCTFail("Pre-store host drop timed out (\(waitResult))")
        }
        let outcome = await commitTask.value
        guard case .failed = outcome else {
            return XCTFail("Expected .failed when B dropped from host mid-commit, got \(outcome)")
        }

        // Disappeared B must be invalidated after lane release: live A -> B Observe revoked,
        // saved intent retired, prompt inventory cleared, and a new incarnation of B unblocked.
        let remainingLivePre = await fixture.authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(remainingLivePre.isEmpty, "Mid-commit host drop must revoke stale A -> B grant")
        let remainingSavedPre = await store.allLinkIntents()
        XCTAssertTrue(remainingSavedPre.isEmpty, "Uncaptured mid-commit host drop must retire stale saved intent")
        XCTAssertTrue(
            fixture.host.publishedInventoriesByEndpoint[sessionA]?.items.isEmpty ?? true,
            "Surviving observer prompt inventory must not publish a departed target"
        )

        let reincarnatedB = makeCandidate(windowID: 8, sessionID: sessionB.sessionID, displayName: "Reincarnated B")
        fixture.host.candidates.append(reincarnatedB)
        let prepReincarnated = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: reincarnatedB.domainEndpoint, bridge: fixture.bridge
        ).get()
        let commitReincarnated = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepReincarnated, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(
            commitReincarnated,
            .applied,
            "A new incarnation of B must not be blocked by an un-invalidated prior A -> B grant"
        )
        await store.serializationBarrier()

        // Also cover a post-store host drop (retaining A -> B Observe and adding B -> A Observe):
        // live + saved cleanup must settle cleanly and leave a third incarnation unblocked.
        let prepPost = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: reincarnatedB.domainEndpoint, bridge: fixture.bridge
        ).get()
        defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
        AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
            fixture.host.candidates.removeAll { $0.domainEndpoint == reincarnatedB.domainEndpoint }
        }
        let postDone = expectation(description: "post-store host drop completes cleanly")
        let postTask = Task { @MainActor () -> AgentSessionLinkPairMutationOutcome in
            let res = await AgentSessionLinkPairTransaction.commit(
                snapshot: prepPost, firstToSecond: .observe, secondToFirst: .observe, bridge: fixture.bridge
            )
            postDone.fulfill()
            return res
        }
        let postWait = await XCTWaiter.fulfillment(of: [postDone], timeout: 5.0)
        guard postWait == .completed else {
            postTask.cancel()
            return XCTFail("Post-store host drop timed out (\(postWait))")
        }
        let postOutcome = await postTask.value
        guard case .failed = postOutcome else {
            return XCTFail("Expected .failed on post-store host drop, got \(postOutcome)")
        }
        let remainingLivePost = await fixture.authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(remainingLivePost.isEmpty, "Post-store host drop must revoke unchanged live A -> B grant")
        let remainingSavedPost = await store.allLinkIntents()
        XCTAssertTrue(remainingSavedPost.isEmpty, "Uncaptured post-store host drop must retire saved intent")

        let thirdB = makeCandidate(windowID: 9, sessionID: sessionB.sessionID, displayName: "Third B")
        fixture.host.candidates.append(thirdB)
        let prepThird = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: thirdB.domainEndpoint, bridge: fixture.bridge
        ).get()
        let commitThird = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepThird, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commitThird, .applied, "New incarnation after post-store host drop must not be blocked")
    }

    func testDormantSavedManageAndPendingUncommittedDeletionSurvivePostStoreClose() async throws {
        // (a) Dormant saved A -> B Manage (saved in store, NOT live) + add reverse B -> A Observe
        // + post-store ordinary close of B must preserve dormant A -> B Manage and remove B -> A Observe.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r5-dormant-close-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let sessionA = fixture.observer.domainEndpoint
            let sessionB = fixture.target.domainEndpoint

            // Seed dormant saved A -> B Manage directly in store (NOT live in authority).
            let dormant = AgentSessionOversightIntent(
                observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID, level: .manage
            )
            _ = await store.insert(dormant)
            await store.serializationBarrier()

            let prep = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: fixture.bridge
            ).get()
            XCTAssertTrue(prep.pairState.grants.isEmpty)
            XCTAssertEqual(prep.currentFirstToSecond, .manage)

            defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
            AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
                fixture.bridge.noteOversightWindowClosing(windowID: sessionB.windowID)
                fixture.host.candidates.removeAll { $0.domainEndpoint == sessionB }
                await fixture.bridge.invalidateWindow(sessionB.windowID, reason: .windowClosed)
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: prep, firstToSecond: .manage, secondToFirst: .observe, bridge: fixture.bridge
            )
            guard case .failed = outcome else {
                return XCTFail("Expected .failed on post-store close, got \(outcome)")
            }

            await store.serializationBarrier()
            let reloaded = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await reloaded.loadForLaunch()
            let saved = await reloaded.allLinkIntents()
            XCTAssertEqual(saved.count, 1, "Unchanged dormant saved Manage must survive post-store close")
            XCTAssertEqual(saved.first?.observerSessionID, sessionA.sessionID)
            XCTAssertEqual(saved.first?.targetSessionID, sessionB.sessionID)
            XCTAssertEqual(saved.first?.level, .manage)
        }

        // (b) Pending (uncommitted) deletion on B must NOT defeat ordinary-close parking.
        do {
            AgentSessionDeletionRegistry.shared.test_reset()
            defer { AgentSessionDeletionRegistry.shared.test_reset() }

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r5-pending-del-close-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await store.loadForLaunch()

            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }
            fixture.bridge.installIntentStore(store)

            let sessionA = fixture.observer.domainEndpoint
            let sessionB = fixture.target.domainEndpoint

            let seedPrep = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: fixture.bridge
            ).get()
            let seedCommit = await AgentSessionLinkPairTransaction.commit(
                snapshot: seedPrep, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
            )
            XCTAssertEqual(seedCommit, .applied)
            await store.serializationBarrier()

            let editPrep = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: fixture.bridge
            ).get()
            var pendingAttempt: AgentSessionDeletionRegistry.AttemptToken?

            defer {
                AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil
                if let pendingAttempt {
                    AgentSessionDeletionRegistry.shared.didFailDurableDeletion(pendingAttempt)
                }
            }
            AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
                // Start an UNCOMMITTED deletion attempt while ordinary close occurs.
                pendingAttempt = try? AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: sessionB.sessionID)
                fixture.bridge.noteOversightWindowClosing(windowID: sessionB.windowID)
                fixture.host.candidates.removeAll { $0.domainEndpoint == sessionB }
                await fixture.bridge.invalidateWindow(sessionB.windowID, reason: .windowClosed)
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: editPrep, firstToSecond: .manage, secondToFirst: .messages, bridge: fixture.bridge
            )
            guard case .failed = outcome else {
                return XCTFail("Expected .failed on post-store close with pending deletion, got \(outcome)")
            }

            // Simulate the uncommitted deletion failing afterwards.
            if let attempt = pendingAttempt {
                pendingAttempt = nil
                AgentSessionDeletionRegistry.shared.didFailDurableDeletion(attempt)
            }
            await store.serializationBarrier()

            let reloaded = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await reloaded.loadForLaunch()
            let saved = await reloaded.allLinkIntents()
            XCTAssertEqual(saved.count, 1, "Uncommitted deletion must not defeat ordinary-close preservation")
            XCTAssertEqual(saved.first?.level, .observe)
        }
    }

    func testSameProcessReopenRestoresParkedLinkAndRetainsSurvivingObserverAutoWake() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r5-same-process-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint

        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB]
        host.descriptors = [candidateA, candidateB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1),
                isComplete: true
            )
        ]

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        await bridge.bootstrapIntentStore(store)
        await bridge.test_settleLaunchReconciliation()

        // Establish A -> B Observe and configure surviving observer A's target Auto-wake selection for B.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(first: sessionA, second: sessionB, bridge: bridge).get()
        let commit1 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commit1, .applied)
        await store.serializationBarrier()
        _ = host.agentSessionLinkSetAutoWakeTargetSessionIDs([sessionB.sessionID], for: sessionA)
        XCTAssertEqual(host.agentSessionLinkAutoWakeTargetSessionIDs(for: candidateA), [sessionB.sessionID])

        // Upgrade Observe -> Manage, with ordinary close of B after store.confirmPair.
        let prep2 = try await AgentSessionLinkPairTransaction.prepare(first: sessionA, second: sessionB, bridge: bridge).get()
        defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
        AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
            bridge.noteOversightWindowClosing(windowID: sessionB.windowID)
            host.candidates = [candidateA]
            host.descriptors = [
                AgentSessionLinkComposeTabDescriptor(
                    windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                    tabID: candidateA.tabID, sessionID: candidateA.sessionID
                )
            ]
            await bridge.invalidateWindow(sessionB.windowID, reason: .windowClosed)
        }

        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep2, firstToSecond: .manage, secondToFirst: .messages, bridge: bridge
        )
        guard case .failed = outcome else {
            return XCTFail("Expected .failed on post-store ordinary close, got \(outcome)")
        }

        // 1. Surviving observer A's Auto-wake target selection must survive the preserved close.
        XCTAssertEqual(
            host.agentSessionLinkAutoWakeTargetSessionIDs(for: candidateA),
            [sessionB.sessionID],
            "Preserved close must not clear surviving observer Auto-wake selection"
        )

        // 2. Reopen B's window in the SAME process (same bridge & launchCoordinator): parked
        // ownership rebound to the restored Observe token must restore A -> B Observe live!
        let reopenedB = makeCandidate(windowID: 4, sessionID: sessionB.sessionID, displayName: "Reopened B")
        host.candidates = [candidateA, reopenedB]
        host.descriptors = [candidateA, reopenedB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 2),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(windowID: reopenedB.windowID, workspaceID: reopenedB.workspaceID, generation: 1),
                isComplete: true
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let reopenedState = await authority.pairState(between: sessionA, and: reopenedB.domainEndpoint)
        XCTAssertEqual(
            reopenedState?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]?.level,
            .observe,
            "Same-process window reopen must restore the parked A->B Observe link"
        )

        // 3. Relaunch against the same SQLite database also preserves A -> B Observe.
        await store.serializationBarrier()
        let reloaded = AgentSessionOversightIntentStore(fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled)
        _ = await reloaded.loadForLaunch()
        let saved = await reloaded.allLinkIntents()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.level, .observe)
    }

    func testStaleCatalogPassNeverOverwritesRestoredMessagesPeerProps() async throws {
        // Part A: Pure Messages-only A - B catalog pass suspended while A - C Messages restoration
        // publishes [B, C] directly -> older A - B catalog pass must NOT overwrite [B, C] with [B].
        do {
            let fixture = makeFixture()
            fixture.host.allowCommunicationEligibility = true
            fixture.bridge.communicationToolEnabled = { true }

            let sessionA = fixture.observer.domainEndpoint
            let sessionB = fixture.target.domainEndpoint
            let candidateC = makeCandidate(windowID: 3, sessionID: UUID(), displayName: "Peer C")
            fixture.host.candidates.append(candidateC)
            let sessionC = candidateC.domainEndpoint

            let prepAB = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: fixture.bridge
            ).get()
            let commitAB = await AgentSessionLinkPairTransaction.commit(
                snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: fixture.bridge
            )
            XCTAssertEqual(commitAB, .applied)
            await fixture.bridge.test_settleProjections()
            XCTAssertEqual(
                Set(fixture.host.publishedPropsByEndpoint[sessionA]?.messagesPeers.map(\.peerEndpoint) ?? []),
                [sessionB]
            )

            var injected = false
            var acActivated = false
            defer { fixture.bridge.test_afterMonitorProjection = nil }
            fixture.bridge.test_afterMonitorProjection = {
                guard !injected else { return }
                injected = true
                await fixture.bridge.refreshCommunicationEligibility(for: [sessionA.sessionID, sessionC.sessionID])
                if let stateAC = await fixture.authority.pairState(between: sessionA, and: sessionC),
                   let resAC = try? await fixture.authority.reservePairEdit(expected: stateAC, edit: .restore(level: .messages)),
                   await (try? fixture.authority.commitPairEdit(resAC)) != nil
                {
                    acActivated = true
                    fixture.bridge.knownMessagesEndpoints.formUnion([sessionA, sessionC])
                    await fixture.bridge.refreshCommunicationProjection(for: [sessionA, sessionC], invalidateCatalog: false)
                }
            }

            fixture.host.publishedPropsHistoryByEndpoint[sessionA] = []
            await fixture.bridge.requestProjectionRefresh(.sessions([sessionA.sessionID]))
            XCTAssertTrue(acActivated, "A-C Messages restoration must activate during the suspended catalog pass")

            // Assert directly on publish history WITHOUT calling an extra `test_settleProjections`
            // repair pass so a stale `[B]` write cannot be masked by a later repaint.
            let pureHistory = fixture.host.publishedPropsHistoryByEndpoint[sessionA] ?? []
            XCTAssertFalse(pureHistory.isEmpty, "Direct A-C Messages publication must have published to A")
            let peerHistorySets = pureHistory.map { Set($0.messagesPeers.map(\.peerEndpoint)) }
            XCTAssertTrue(
                peerHistorySets.allSatisfy { $0 == [sessionB, sessionC] },
                "Stale pure A-B catalog pass must never publish [B] after direct [B, C]; saw \(peerHistorySets)"
            )
            let finalPurePropsA = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[sessionA])
            XCTAssertEqual(
                Set(finalPurePropsA.messagesPeers.map(\.peerEndpoint)),
                [sessionB, sessionC],
                "Stale pure A-B catalog pass must never overwrite directly-published [B, C] Messages peers"
            )
        }

        // Part B: Mixed A -> D + A - B catalog pass suspended while A - C Messages activates ->
        // older catalog pass is dropped and coalesced retry publishes [B, C] alongside A -> D.
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }

        let sessionA = fixture.observer.domainEndpoint
        let sessionB = fixture.target.domainEndpoint
        let candidateC = makeCandidate(windowID: 3, sessionID: UUID(), displayName: "Peer C")
        let candidateD = makeCandidate(windowID: 4, sessionID: UUID(), displayName: "Observed D")
        fixture.host.candidates.append(contentsOf: [candidateC, candidateD])
        let sessionC = candidateC.domainEndpoint
        let sessionD = candidateD.domainEndpoint

        // Establish A -> D Observe (so A enters the catalog projection path) and A - B Messages.
        let prepAD = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionD, bridge: fixture.bridge
        ).get()
        let commitAD = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAD, firstToSecond: .observe, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commitAD, .applied)

        let prepAB = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: fixture.bridge
        ).get()
        let commitAB = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commitAB, .applied)
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(
            Set(fixture.host.publishedPropsByEndpoint[sessionA]?.messagesPeers.map(\.peerEndpoint) ?? []),
            [sessionB]
        )

        // Interleave an older catalog pass for A (carrying only [B]) with A - C Messages activation
        // advancing the revision floor to [B, C] while the older catalog pass is suspended.
        var injected = false
        var acActivated = false
        defer { fixture.bridge.test_afterMonitorProjection = nil }
        fixture.bridge.test_afterMonitorProjection = {
            guard !injected else { return }
            injected = true
            // Activate A - C Messages directly in authority and run communication refresh for A
            // while the older catalog pass still holds stale `monitor.props` ([B]).
            await fixture.bridge.refreshCommunicationEligibility(for: [sessionA.sessionID, sessionC.sessionID])
            if let stateAC = await fixture.authority.pairState(between: sessionA, and: sessionC),
               let resAC = try? await fixture.authority.reservePairEdit(expected: stateAC, edit: .restore(level: .messages)),
               await (try? fixture.authority.commitPairEdit(resAC)) != nil
            {
                acActivated = true
                fixture.bridge.knownMessagesEndpoints.formUnion([sessionA, sessionC])
                await fixture.bridge.refreshCommunicationProjection(for: [sessionA, sessionC], invalidateCatalog: false)
            }
        }

        fixture.host.publishedPropsHistoryByEndpoint[sessionA] = []
        await fixture.bridge.requestProjectionRefresh(.sessions([sessionA.sessionID]))
        await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: fixture.bridge)
        XCTAssertTrue(acActivated, "A-C Messages activation must succeed during the suspended catalog pass")

        // Assert directly on publish history: the stale [B] catalog pass must NEVER have been
        // published to A, and the coalesced retry must publish [B, C] alongside A -> D.
        let mixedHistory = fixture.host.publishedPropsHistoryByEndpoint[sessionA] ?? []
        XCTAssertFalse(mixedHistory.isEmpty, "Coalesced mixed retry must publish to A")
        let mixedPeerHistorySets = mixedHistory.map { Set($0.messagesPeers.map(\.peerEndpoint)) }
        XCTAssertTrue(
            mixedPeerHistorySets.allSatisfy { $0 == [sessionB, sessionC] },
            "Stale mixed catalog pass must never publish [B] after A-C activated; saw \(mixedPeerHistorySets)"
        )
        let finalPropsA = try XCTUnwrap(fixture.host.publishedPropsByEndpoint[sessionA])
        XCTAssertEqual(
            Set(finalPropsA.messagesPeers.map(\.peerEndpoint)),
            [sessionB, sessionC],
            "Stale catalog pass must never overwrite newer [B, C] Messages peers with [B]"
        )
        XCTAssertEqual(finalPropsA.outbound.map(\.targetSessionID), [sessionD.sessionID])
    }

    func testDormantManageEditUncapturedPostStoreCloseNeverInventsParkingOrAutoRestoresOnReopen() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r6-dormant-no-park-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint

        // Pre-seed A -> B Manage in SQLite before launch using a separate store instance so
        // `bootstrapIntentStore` genuinely loads it as a launch entry.
        do {
            let seedStore = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await seedStore.loadForLaunch()
            let dormantManage = AgentSessionOversightIntent(
                observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID, level: .manage
            )
            _ = await seedStore.insert(dormantManage)
            await seedStore.serializationBarrier()
        }
        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )

        // Launch with ONLY A present so A -> B Manage becomes terminal (missing) and stays
        // dormant (saved in SQLite, NOT live, NOT parked).
        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA]
        host.descriptors = [
            AgentSessionLinkComposeTabDescriptor(
                windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                tabID: candidateA.tabID, sessionID: candidateA.sessionID
            )
        ]
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        await bridge.bootstrapIntentStore(store)
        await bridge.test_settleLaunchReconciliation()

        // Now B opens later: dormant terminal A -> B Manage remains saved in SQLite, NOT live.
        host.candidates = [candidateA, candidateB]
        host.descriptors = [candidateA, candidateB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 2
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let preEditLive = await authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(preEditLive.isEmpty, "Dormant Manage must not be live before interactive edit")

        // Edit dormant A -> B Manage down to Observe, with an UNCAPTURED post-store close of B
        // (host drops B without `noteOversightWindowClosing`).
        let prep = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
        AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
            host.candidates = [candidateA]
            host.descriptors = [
                AgentSessionLinkComposeTabDescriptor(
                    windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                    tabID: candidateA.tabID, sessionID: candidateA.sessionID
                )
            ]
        }
        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
        )
        guard case .failed = outcome else {
            return XCTFail("Expected .failed on uncaptured post-store close, got \(outcome)")
        }

        // Dormant Manage stays saved in SQLite, zero live grants remain, and reopening B in the
        // same process must NOT auto-restore Manage (no synthetic parking invented).
        await store.serializationBarrier()
        let savedAfterClose = await store.allLinkIntents()
        XCTAssertEqual(savedAfterClose.map(\.level), [.manage])

        let reopenedB = makeCandidate(windowID: 7, sessionID: sessionB.sessionID, displayName: "Reopened B")
        host.candidates = [candidateA, reopenedB]
        host.descriptors = [candidateA, reopenedB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 3
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: reopenedB.windowID, workspaceID: reopenedB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let reopenedLive = await authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(
            reopenedLive.isEmpty,
            "Uncaptured post-store close of dormant Manage must never invent parking or auto-restore Manage on reopen"
        )
    }

    func testRejectedReplacementOfAutoRestoredObserveTransfersRestorationProvenanceAndAuditOwnership() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r6-restore-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint

        // Pre-seed A -> B Observe in SQLite using a separate store instance so
        // `bootstrapIntentStore` genuinely loads and auto-restores it on launch.
        do {
            let seedStore = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await seedStore.loadForLaunch()
            let pairKey = AgentSessionOversightIntent(
                observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID
            )
            let rawReview = await seedStore.pairReview(for: pairKey)
            let review = try XCTUnwrap(rawReview)
            let forwardIsA = review.forward.key.observerSessionID == sessionA.sessionID
            let seedReceipt = await seedStore.confirmPair(
                review,
                decision: .link(
                    forward: forwardIsA ? .observe : .messages,
                    reverse: forwardIsA ? .messages : .observe
                )
            )
            XCTAssertEqual(seedReceipt.outcome, .applied)
            await seedStore.serializationBarrier()
        }
        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )

        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB]
        host.descriptors = [candidateA, candidateB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        await bridge.bootstrapIntentStore(store)
        await bridge.test_settleLaunchReconciliation()

        let rawInitialState = await authority.pairState(between: sessionA, and: sessionB)
        let initialState = try XCTUnwrap(rawInitialState)
        let oldGrant = try XCTUnwrap(
            initialState.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]
        )
        XCTAssertEqual(oldGrant.level, .observe)
        XCTAssertNotNil(
            bridge.bookkeepingByReference[oldGrant.reference]?.restoration,
            "Launch-restored Observe grant must carry automatic restoration provenance"
        )

        // Attempt Observe -> Manage replacement, forcing a stale store receipt via concurrent
        // reverse insert before `store.confirmPair` so rollback restores A -> B Observe.
        let prep = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
        AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
            let reverseReceipt = await store.insert(
                AgentSessionOversightIntent(
                    observerSessionID: sessionB.sessionID, targetSessionID: sessionA.sessionID, level: .manage
                )
            )
            XCTAssertEqual(reverseReceipt.outcome, .applied)
        }
        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .manage, secondToFirst: .messages, bridge: bridge
        )
        guard case .stale = outcome else {
            return XCTFail("Expected .stale on concurrent reverse store insert, got \(outcome)")
        }

        let rawRollbackState = await authority.pairState(between: sessionA, and: sessionB)
        let rollbackState = try XCTUnwrap(rawRollbackState)
        let newGrant = try XCTUnwrap(
            rollbackState.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]
        )
        XCTAssertEqual(newGrant.level, .observe)
        XCTAssertNotEqual(newGrant.reference, oldGrant.reference)
        XCTAssertNotNil(
            bridge.bookkeepingByReference[newGrant.reference]?.restoration,
            "Rollback of an auto-restored Observe grant must preserve restoration provenance"
        )

        // Introduce late duplicate coverage for B: active coordinator audit must own `newGrant.reference`
        // and revoke the rolled-back Observe grant automatically.
        let duplicateB = makeCandidate(windowID: 9, sessionID: sessionB.sessionID, displayName: "Duplicate B")
        host.candidates.append(duplicateB)
        host.descriptors.append(
            AgentSessionLinkComposeTabDescriptor(
                windowID: duplicateB.windowID, workspaceID: duplicateB.workspaceID,
                tabID: duplicateB.tabID, sessionID: duplicateB.sessionID
            )
        )
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let auditedLive = await authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(
            auditedLive.isEmpty,
            "Active launch coordinator audit must track the rollback reference and revoke on late duplicate"
        )
    }

    func testMixedPillBoundedRetryAcrossDoubleCoverageDriftAndSidebarMenuRevisionFloor() async throws {
        // Part A: Mixed endpoint A (A -> D Observe + A - B Messages) experiences TWO coverage changes
        // across catalog snapshot + requery -> dropped mixed projection keeps bounded retry active
        // until publication succeeds even though cached Messages peers already equal [B].
        do {
            let seed = makeFixture()
            let candidateA = seed.observer
            let candidateB = seed.target
            let candidateD = makeCandidate(windowID: 4, sessionID: UUID(), displayName: "Observed D")
            let sessionA = candidateA.domainEndpoint
            let sessionB = candidateB.domainEndpoint
            let sessionD = candidateD.domainEndpoint

            let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
            host.candidates = [candidateA, candidateB, candidateD]
            host.descriptors = [candidateA, candidateB, candidateD].map { c in
                AgentSessionLinkComposeTabDescriptor(
                    windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
                )
            }
            host.discovery = [
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                    ),
                    isComplete: true
                )
            ]
            host.dormantCoverageOverride = AgentSessionDormantCoverage(generation: UUID(), counts: [:])

            let authority = DomainAgentSessionLinkAuthority(
                identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
                )
            )
            let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
            bridge.communicationToolEnabled = { true }
            bridge.attach(host: host)
            defer { bridge.freezeForTermination() }

            let prepAD = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionD, bridge: bridge
            ).get()
            let commitAD = await AgentSessionLinkPairTransaction.commit(
                snapshot: prepAD, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
            )
            XCTAssertEqual(commitAD, .applied)

            let prepAB = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: bridge
            ).get()
            let commitAB = await AgentSessionLinkPairTransaction.commit(
                snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: bridge
            )
            XCTAssertEqual(commitAB, .applied)
            await bridge.test_settleProjections()
            XCTAssertEqual(
                bridge.cachedMessagesPeersByEndpoint[sessionA]?.map(\.peerEndpoint),
                [sessionB]
            )

            // Attach automatic restoration provenance to A-B so dormant-coverage changes flip the
            // blocked-restored set during both catalog evaluation and requery.
            let rawPairStateAB = await authority.pairState(between: sessionA, and: sessionB)
            let pairStateAB = try XCTUnwrap(rawPairStateAB)
            let messagesGrant = try XCTUnwrap(pairStateAB.grants.values.first(where: { $0.level == .messages }))
            bridge.bookkeepingByReference[messagesGrant.reference] =
                AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                    pair: AgentSessionOversightIntent(
                        observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID, level: .messages
                    ),
                    token: nil,
                    assertionGeneration: nil,
                    observerEndpoint: sessionA,
                    targetEndpoint: sessionB,
                    restoration: .active
                )

            var firstFlipRan = false
            var requeryFlipRan = false
            defer {
                bridge.test_afterMonitorProjection = nil
                AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = nil
            }
            bridge.test_afterMonitorProjection = {
                guard !firstFlipRan else { return }
                firstFlipRan = true
                host.dormantCoverageOverride = AgentSessionDormantCoverage(
                    generation: UUID(),
                    counts: [sessionB.sessionID: 1]
                )
            }
            AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = {
                guard !requeryFlipRan else { return }
                requeryFlipRan = true
                host.dormantCoverageOverride = AgentSessionDormantCoverage(generation: UUID(), counts: [:])
            }

            host.publishedPropsHistoryByEndpoint[sessionA] = []
            await bridge.requestProjectionRefresh(.sessions([sessionA.sessionID]))
            await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: bridge)

            XCTAssertTrue(firstFlipRan)
            XCTAssertTrue(requeryFlipRan, "First coverage change must enter requery and trigger second drift")
            let history = host.publishedPropsHistoryByEndpoint[sessionA] ?? []
            XCTAssertFalse(
                history.isEmpty,
                "Double coverage drift must keep bounded mixed retry active until publication succeeds"
            )
            let published = try XCTUnwrap(history.last)
            XCTAssertEqual(published.outbound.map(\.targetSessionID), [sessionD.sessionID])
            XCTAssertEqual(published.messagesPeers.map(\.peerEndpoint), [sessionB])
            XCTAssertFalse(
                bridge.communicationRevisionStore.pendingMixedRetryEndpoints.contains(sessionA),
                "Pending mixed retry flag must clear once verified catalog publication succeeds"
            )
        }

        // Part B: Pure A - B in `menuCatalog` followed by direct A - C Messages restoration ->
        // `sidebarOversightMenu(for: A)` applies the revision floor so stale catalog peers do not
        // shadow newer cached `[B, C]`.
        let fixture = makeFixture()
        fixture.host.allowCommunicationEligibility = true
        fixture.bridge.communicationToolEnabled = { true }

        let sessionA = fixture.observer.domainEndpoint
        let sessionB = fixture.target.domainEndpoint
        let candidateC = makeCandidate(windowID: 3, sessionID: UUID(), displayName: "Peer C")
        fixture.host.candidates.append(candidateC)
        let sessionC = candidateC.domainEndpoint

        let prepAB = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: fixture.bridge
        ).get()
        let commitAB = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: fixture.bridge
        )
        XCTAssertEqual(commitAB, .applied)
        await fixture.bridge.requestProjectionRefresh(.sessions([sessionA.sessionID]))
        XCTAssertEqual(
            fixture.bridge.menuCatalog?.inputs[sessionA]?.messagesPeers.map(\.peerEndpoint),
            [sessionB],
            "Scoped catalog pass must seed pure A with [B] in catalog.inputs before testing the revision floor"
        )

        // Activate A - C Messages directly and refresh communication projection ONLY (no catalog pass).
        await fixture.bridge.refreshCommunicationEligibility(for: [sessionA.sessionID, sessionC.sessionID])
        let rawStateAC = await fixture.authority.pairState(between: sessionA, and: sessionC)
        let stateAC = try XCTUnwrap(rawStateAC)
        let resAC = try await fixture.authority.reservePairEdit(expected: stateAC, edit: .restore(level: .messages))
        _ = try await fixture.authority.commitPairEdit(resAC)
        fixture.bridge.knownMessagesEndpoints.formUnion([sessionA, sessionC])
        await fixture.bridge.refreshCommunicationProjection(for: [sessionA, sessionC], invalidateCatalog: false)
        XCTAssertEqual(
            fixture.bridge.menuCatalog?.inputs[sessionA]?.messagesPeers.map(\.peerEndpoint),
            [sessionB],
            "Catalog entry for pure A must remain stale [B] so sidebarOversightMenu exercises the revision floor"
        )

        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: sessionA))
        XCTAssertEqual(
            Set(menu.linkedCounterparts.map(\.peerEndpoint)),
            [sessionB, sessionC],
            "Sidebar menu must apply the communication revision floor so stale catalog [B] cannot shadow direct [B, C]"
        )
    }

    func testRollbackRevokesReplacementWhenOriginalRestoredEntryWasTerminalizedAndRequeuesTransientDiscoveryFailure() async throws {
        // Part A: Original auto-restored Observe is terminalized by a second compose descriptor
        // (while only one live candidate exists for B) before rollback transfer -> transfer fails
        // and replacement MUST be revoked rather than escaping active audit.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r7-terminal-revoke-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let seed = makeFixture()
            let candidateA = seed.observer
            let candidateB = seed.target
            let sessionA = candidateA.domainEndpoint
            let sessionB = candidateB.domainEndpoint

            do {
                let seedStore = AgentSessionOversightIntentStore(
                    fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
                )
                _ = await seedStore.loadForLaunch()
                let pairKey = AgentSessionOversightIntent(
                    observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID
                )
                let rawReview = await seedStore.pairReview(for: pairKey)
                let review = try XCTUnwrap(rawReview)
                let forwardIsA = review.forward.key.observerSessionID == sessionA.sessionID
                let seedReceipt = await seedStore.confirmPair(
                    review,
                    decision: .link(
                        forward: forwardIsA ? .observe : .messages,
                        reverse: forwardIsA ? .messages : .observe
                    )
                )
                XCTAssertEqual(seedReceipt.outcome, .applied)
                await seedStore.serializationBarrier()
            }

            let store = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
            host.candidates = [candidateA, candidateB]
            host.descriptors = [candidateA, candidateB].map { c in
                AgentSessionLinkComposeTabDescriptor(
                    windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
                )
            }
            host.discovery = [
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                    ),
                    isComplete: true
                ),
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                    ),
                    isComplete: true
                )
            ]

            let authority = DomainAgentSessionLinkAuthority(
                identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
                )
            )
            let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
            bridge.communicationToolEnabled = { true }
            bridge.attach(host: host)
            defer { bridge.freezeForTermination() }

            await bridge.bootstrapIntentStore(store)
            await bridge.test_settleLaunchReconciliation()

            let rawInitial = await authority.pairState(between: sessionA, and: sessionB)
            let initialGrant = try XCTUnwrap(
                rawInitial?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]
            )
            XCTAssertEqual(initialGrant.level, .observe)

            let prep = try await AgentSessionLinkPairTransaction.prepare(
                first: sessionA, second: sessionB, bridge: bridge
            ).get()
            defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
            AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
                // Second compose descriptor for B (with only ONE live candidate for B!) causes
                // launch audit to terminalize the original active entry before rollback runs.
                host.descriptors.append(
                    AgentSessionLinkComposeTabDescriptor(
                        windowID: 99, workspaceID: UUID(), tabID: UUID(), sessionID: sessionB.sessionID
                    )
                )
                bridge.noteTopologyMayHaveChanged()
                await bridge.test_settleLaunchReconciliation()

                let reverseReceipt = await store.insert(
                    AgentSessionOversightIntent(
                        observerSessionID: sessionB.sessionID, targetSessionID: sessionA.sessionID, level: .manage
                    )
                )
                XCTAssertEqual(reverseReceipt.outcome, .applied)
            }

            let outcome = await AgentSessionLinkPairTransaction.commit(
                snapshot: prep, firstToSecond: .manage, secondToFirst: .messages, bridge: bridge
            )
            guard case .stale = outcome else {
                return XCTFail("Expected .stale on concurrent reverse store insert, got \(outcome)")
            }

            let remainingLive = await authority.links(forObserver: sessionA.sessionID)
            XCTAssertTrue(
                remainingLive.isEmpty,
                "When exact audit ownership transfer fails on a terminalized entry, rollback replacement must be revoked"
            )

            // Even after clearing the duplicate descriptor, an already-terminal entry is never revived.
            host.descriptors = [candidateA, candidateB].map { c in
                AgentSessionLinkComposeTabDescriptor(
                    windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
                )
            }
            bridge.noteTopologyMayHaveChanged()
            await bridge.test_settleLaunchReconciliation()
            let afterClearLive = await authority.links(forObserver: sessionA.sessionID)
            XCTAssertTrue(afterClearLive.isEmpty, "Terminalized entry must never be revived on later topology events")
        }

        // Part B: Transient incomplete discovery at rollback revokes replacement AND requeues the
        // exact `.active` owner so restoring complete discovery re-establishes A -> B Observe.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r7-transient-requeue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint

        do {
            let seedStore = AgentSessionOversightIntentStore(
                fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
            )
            _ = await seedStore.loadForLaunch()
            let pairKey = AgentSessionOversightIntent(
                observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID
            )
            let rawReview = await seedStore.pairReview(for: pairKey)
            let review = try XCTUnwrap(rawReview)
            let forwardIsA = review.forward.key.observerSessionID == sessionA.sessionID
            let seedReceipt = await seedStore.confirmPair(
                review,
                decision: .link(
                    forward: forwardIsA ? .observe : .messages,
                    reverse: forwardIsA ? .messages : .observe
                )
            )
            XCTAssertEqual(seedReceipt.outcome, .applied)
            await seedStore.serializationBarrier()
        }

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB]
        host.descriptors = [candidateA, candidateB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        await bridge.bootstrapIntentStore(store)
        await bridge.test_settleLaunchReconciliation()

        let prep = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
        AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
            // Transiently mark discovery incomplete WITHOUT terminalizing the active launch entry.
            host.discovery = [
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 2
                    ),
                    isComplete: false
                ),
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                    ),
                    isComplete: true
                )
            ]
            let reverseReceipt = await store.insert(
                AgentSessionOversightIntent(
                    observerSessionID: sessionB.sessionID, targetSessionID: sessionA.sessionID, level: .manage
                )
            )
            XCTAssertEqual(reverseReceipt.outcome, .applied)
        }

        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep, firstToSecond: .manage, secondToFirst: .messages, bridge: bridge
        )
        guard case .stale = outcome else {
            return XCTFail("Expected .stale on concurrent reverse store insert, got \(outcome)")
        }

        let whileIncomplete = await authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(
            whileIncomplete.isEmpty,
            "Replacement must be revoked while discovery is transiently incomplete"
        )

        // Completing discovery again must restore A -> B Observe via the requeued exact owner.
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 3
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let restoredState = await authority.pairState(between: sessionA, and: sessionB)
        XCTAssertEqual(
            restoredState?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]?.level,
            .observe,
            "Requeued exact active owner must restore A -> B Observe once transient discovery completes"
        )

        // Part C: If B is replaced by a different authoritative binding B' of the same UUID before
        // discovery completes (without a parked close), the requeued active entry retains exact
        // original identities and MUST terminalize rather than restoring B'.
        do {
            let dirC = FileManager.default.temporaryDirectory
                .appendingPathComponent("rp-r8-requeued-drift-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dirC) }
            let storeURLC = dirC.appendingPathComponent(AgentSessionOversightIntentStore.filename)

            let seedC = makeFixture()
            let candA = seedC.observer
            let candB = seedC.target
            let epA = candA.domainEndpoint
            let epB = candB.domainEndpoint

            do {
                let seedStore = AgentSessionOversightIntentStore(
                    fileURL: storeURLC, backupsDirectoryURL: dirC, mode: .enabled
                )
                _ = await seedStore.loadForLaunch()
                let pairKey = AgentSessionOversightIntent(
                    observerSessionID: epA.sessionID, targetSessionID: epB.sessionID
                )
                let rawReview = await seedStore.pairReview(for: pairKey)
                let review = try XCTUnwrap(rawReview)
                let forwardIsA = review.forward.key.observerSessionID == epA.sessionID
                let seedReceipt = await seedStore.confirmPair(
                    review,
                    decision: .link(
                        forward: forwardIsA ? .observe : .messages,
                        reverse: forwardIsA ? .messages : .observe
                    )
                )
                XCTAssertEqual(seedReceipt.outcome, .applied)
                await seedStore.serializationBarrier()
            }

            let storeC = AgentSessionOversightIntentStore(
                fileURL: storeURLC, backupsDirectoryURL: dirC, mode: .enabled
            )
            let hostC = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
            hostC.candidates = [candA, candB]
            hostC.descriptors = [candA, candB].map { c in
                AgentSessionLinkComposeTabDescriptor(
                    windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
                )
            }
            hostC.discovery = [
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: epA.windowID, workspaceID: epA.workspaceID, generation: 1
                    ),
                    isComplete: true
                ),
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: epB.windowID, workspaceID: epB.workspaceID, generation: 1
                    ),
                    isComplete: true
                )
            ]

            let authorityC = DomainAgentSessionLinkAuthority(
                identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
                )
            )
            let bridgeC = AgentSessionLinkRuntimeBridge(authority: authorityC)
            bridgeC.communicationToolEnabled = { true }
            bridgeC.attach(host: hostC)
            defer { bridgeC.freezeForTermination() }

            await bridgeC.bootstrapIntentStore(storeC)
            await bridgeC.test_settleLaunchReconciliation()

            let prepC = try await AgentSessionLinkPairTransaction.prepare(
                first: epA, second: epB, bridge: bridgeC
            ).get()
            defer { AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = nil }
            AgentSessionLinkPairTransaction.test_afterLivePairCommitBeforeStore = {
                hostC.discovery = [
                    AgentSessionLinkDiscoveryState(
                        epoch: AgentSessionLinkDiscoveryEpoch(
                            windowID: epA.windowID, workspaceID: epA.workspaceID, generation: 2
                        ),
                        isComplete: false
                    ),
                    AgentSessionLinkDiscoveryState(
                        epoch: AgentSessionLinkDiscoveryEpoch(
                            windowID: epB.windowID, workspaceID: epB.workspaceID, generation: 1
                        ),
                        isComplete: true
                    )
                ]
                let reverseReceipt = await storeC.insert(
                    AgentSessionOversightIntent(
                        observerSessionID: epB.sessionID, targetSessionID: epA.sessionID, level: .manage
                    )
                )
                XCTAssertEqual(reverseReceipt.outcome, .applied)
            }

            let outcomeC = await AgentSessionLinkPairTransaction.commit(
                snapshot: prepC, firstToSecond: .manage, secondToFirst: .messages, bridge: bridgeC
            )
            guard case .stale = outcomeC else {
                return XCTFail("Expected .stale on concurrent reverse store insert, got \(outcomeC)")
            }

            // Replace B with a DIFFERENT authoritative binding B' of the same UUID (no parked close)
            // before discovery completes, then restore complete discovery.
            let replacementB = makeCandidate(windowID: 11, sessionID: epB.sessionID, displayName: "Replaced B'")
            XCTAssertNotEqual(replacementB.domainEndpoint, epB)
            hostC.candidates = [candA, replacementB]
            hostC.descriptors = [candA, replacementB].map { c in
                AgentSessionLinkComposeTabDescriptor(
                    windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
                )
            }
            hostC.discovery = [
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: epA.windowID, workspaceID: epA.workspaceID, generation: 3
                    ),
                    isComplete: true
                ),
                AgentSessionLinkDiscoveryState(
                    epoch: AgentSessionLinkDiscoveryEpoch(
                        windowID: replacementB.windowID, workspaceID: replacementB.workspaceID, generation: 1
                    ),
                    isComplete: true
                )
            ]
            bridgeC.noteTopologyMayHaveChanged()
            await bridgeC.test_settleLaunchReconciliation()

            let driftedLive = await authorityC.links(forObserver: epA.sessionID)
            XCTAssertTrue(
                driftedLive.isEmpty,
                "Requeued active entry must enforce original exact binding and never restore a replaced binding B'"
            )
        }
    }

    func testGenuineParkedDormantSlotReopenedDuringIncompleteDiscoveryPreservesParkingAcrossPostStoreDrop() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r7-parked-dormant-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint
        let unrelatedWorkspaceID = UUID()

        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB]
        host.descriptors = [candidateA, candidateB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        await bridge.bootstrapIntentStore(store)
        await bridge.test_settleLaunchReconciliation()

        // 1. Establish live + saved A -> B Observe, then close B cleanly so Observe is parked.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        let commit1 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commit1, .applied)
        await store.serializationBarrier()

        bridge.noteOversightWindowClosing(windowID: sessionB.windowID)
        host.candidates = [candidateA]
        host.descriptors = [
            AgentSessionLinkComposeTabDescriptor(
                windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                tabID: candidateA.tabID, sessionID: candidateA.sessionID
            )
        ]
        await bridge.invalidateWindow(sessionB.windowID, reason: .windowClosed)

        // 2. Reopen B while unrelated window discovery is incomplete: Observe stays parked & dormant.
        let reopenedB1 = makeCandidate(windowID: 5, sessionID: sessionB.sessionID, displayName: "Reopened B1")
        host.candidates = [candidateA, reopenedB1]
        host.descriptors = [candidateA, reopenedB1].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 2
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: reopenedB1.windowID, workspaceID: reopenedB1.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: 99, workspaceID: unrelatedWorkspaceID, generation: 1
                ),
                isComplete: false
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let dormantLive = await authority.links(forObserver: sessionA.sessionID)
        XCTAssertTrue(dormantLive.isEmpty, "Parked Observe must remain dormant while unrelated discovery is incomplete")

        // 3. Edit reviewed dormant A -> B Observe to Manage, then drop B post-store.
        let prep2 = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: reopenedB1.domainEndpoint, bridge: bridge
        ).get()
        defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
        AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
            host.candidates = [candidateA]
            host.descriptors = [
                AgentSessionLinkComposeTabDescriptor(
                    windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                    tabID: candidateA.tabID, sessionID: candidateA.sessionID
                )
            ]
        }
        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep2, firstToSecond: .manage, secondToFirst: .messages, bridge: bridge
        )
        guard case .failed = outcome else {
            return XCTFail("Expected .failed on post-store drop of reopened B1, got \(outcome)")
        }

        // 4. Complete discovery and reopen B again: genuinely parked Observe must still restore live.
        let reopenedB2 = makeCandidate(windowID: 6, sessionID: sessionB.sessionID, displayName: "Reopened B2")
        host.candidates = [candidateA, reopenedB2]
        host.descriptors = [candidateA, reopenedB2].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 3
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: reopenedB2.windowID, workspaceID: reopenedB2.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: 99, workspaceID: unrelatedWorkspaceID, generation: 2
                ),
                isComplete: true
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        let finalState = await authority.pairState(between: sessionA, and: reopenedB2.domainEndpoint)
        XCTAssertEqual(
            finalState?.grants[.direction(holder: sessionA.sessionID, subject: sessionB.sessionID)]?.level,
            .observe,
            "Genuine parked ownership captured for reviewed dormant slot must rebind and restore on reopen"
        )
    }

    func testRepeatedDoubleCoverageDriftTerminatesWithinBoundedCrossPathRetryBudget() async throws {
        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let candidateD = makeCandidate(windowID: 4, sessionID: UUID(), displayName: "Observed D")
        let unrelatedX = makeCandidate(windowID: 5, sessionID: UUID(), displayName: "Unrelated X")
        let unrelatedY = makeCandidate(windowID: 6, sessionID: UUID(), displayName: "Unrelated Y")
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint
        let sessionD = candidateD.domainEndpoint

        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB, candidateD, unrelatedX, unrelatedY]
        host.descriptors = [candidateA, candidateB, candidateD, unrelatedX, unrelatedY].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]
        host.dormantCoverageOverride = AgentSessionDormantCoverage(generation: UUID(), counts: [:])

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        let prepAD = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionD, bridge: bridge
        ).get()
        let commitAD = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAD, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAD, .applied)

        let prepAB = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        let commitAB = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAB, .applied)
        await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: bridge)

        let rawPairStateAB = await authority.pairState(between: sessionA, and: sessionB)
        let pairStateAB = try XCTUnwrap(rawPairStateAB)
        let messagesGrant = try XCTUnwrap(pairStateAB.grants.values.first(where: { $0.level == .messages }))
        bridge.bookkeepingByReference[messagesGrant.reference] =
            AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                pair: AgentSessionOversightIntent(
                    observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID, level: .messages
                ),
                token: nil,
                assertionGeneration: nil,
                observerEndpoint: sessionA,
                targetEndpoint: sessionB,
                restoration: .active
            )

        // Repeat BOTH flips on EVERY catalog pass to exercise continuous cross-path bounce:
        // must terminate in bounded passes instead of livelocking across catalog <-> comm refresh.
        var catalogFlipCount = 0
        var requeryFlipCount = 0
        defer {
            bridge.test_afterMonitorProjection = nil
            AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = nil
        }
        bridge.test_afterMonitorProjection = {
            catalogFlipCount += 1
            host.dormantCoverageOverride = AgentSessionDormantCoverage(
                generation: UUID(),
                counts: [sessionB.sessionID: 1]
            )
        }
        AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = {
            requeryFlipCount += 1
            // Reserve and abandon an unrelated pair on every cycle to advance global authorityRevision
            // without changing A's endpoint-local communicationRevision: must NOT renew A's retry budget!
            if let unrelatedState = await authority.pairState(
                between: unrelatedX.domainEndpoint,
                and: unrelatedY.domainEndpoint
            ),
                let res = try? await authority.reservePairEdit(
                    expected: unrelatedState,
                    edit: .restore(level: .messages)
                )
            {
                await authority.abandonPairEdit(res)
            }
            host.dormantCoverageOverride = AgentSessionDormantCoverage(generation: UUID(), counts: [:])
        }

        let boundedDone = expectation(description: "continuous double drift terminates within cross-path budget")
        let task = Task { @MainActor in
            await bridge.requestProjectionRefresh(.sessions([sessionA.sessionID]))
            await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: bridge)
            boundedDone.fulfill()
        }
        let waitResult = await XCTWaiter.fulfillment(of: [boundedDone], timeout: 5.0)
        guard waitResult == .completed else {
            task.cancel()
            return XCTFail("Continuous double drift livelocked across catalog/communication refresh (\(waitResult))")
        }
        await task.value

        XCTAssertGreaterThanOrEqual(catalogFlipCount, 2, "Must retry at least once before exhausting budget")
        XCTAssertLessThanOrEqual(catalogFlipCount, 5, "Cross-path retry budget must bound catalog passes; saw \(catalogFlipCount)")
        XCTAssertLessThanOrEqual(requeryFlipCount, 5, "Cross-path retry budget must bound requery passes; saw \(requeryFlipCount)")
        XCTAssertFalse(
            bridge.communicationRevisionStore.pendingMixedRetryEndpoints.contains(sessionA),
            "Exhausted cross-path budget must clear pending mixed retry flag"
        )
        XCTAssertTrue(
            bridge.communicationRevisionStore.unpublishedDirtyEndpoints.contains(sessionA),
            "Exhausted cross-path budget must retain distinct unpublishedDirty marker until publication succeeds"
        )
        XCTAssertEqual(
            bridge.communicationRevisionStore.remainingRetryPassesByEndpoint[sessionA],
            0,
            "Exhausted cross-path budget must record zero remaining passes until a fresh event"
        )
    }

    func testMixedPillDirtyMarkerRepairsStalePillOnStableCommunicationRefreshAfterBudgetExhaustion() async throws {
        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let candidateC = makeCandidate(windowID: 3, sessionID: UUID(), displayName: "Peer C")
        let candidateD = makeCandidate(windowID: 4, sessionID: UUID(), displayName: "Observed D")
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint
        let sessionC = candidateC.domainEndpoint
        let sessionD = candidateD.domainEndpoint

        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB, candidateC, candidateD]
        host.descriptors = [candidateA, candidateB, candidateC, candidateD].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]
        host.dormantCoverageOverride = AgentSessionDormantCoverage(generation: UUID(), counts: [:])

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        let prepAD = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionD, bridge: bridge
        ).get()
        let commitAD = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAD, firstToSecond: .observe, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAD, .applied)
        let prepAB = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        let commitAB = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAB, firstToSecond: .messages, secondToFirst: .messages, bridge: bridge
        )
        XCTAssertEqual(commitAB, .applied)
        await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: bridge)
        XCTAssertEqual(host.publishedPropsByEndpoint[sessionA]?.messagesPeers.map(\.peerEndpoint), [sessionB])

        let rawPairStateAB = await authority.pairState(between: sessionA, and: sessionB)
        let pairStateAB = try XCTUnwrap(rawPairStateAB)
        let messagesGrant = try XCTUnwrap(pairStateAB.grants.values.first(where: { $0.level == .messages }))
        bridge.bookkeepingByReference[messagesGrant.reference] =
            AgentSessionLinkRuntimeBridge.ReferenceBookkeeping(
                pair: AgentSessionOversightIntent(
                    observerSessionID: sessionA.sessionID, targetSessionID: sessionB.sessionID, level: .messages
                ),
                token: nil,
                assertionGeneration: nil,
                observerEndpoint: sessionA,
                targetEndpoint: sessionB,
                restoration: .active
            )

        // Activate A - C Messages during repeated double drift so the communication worker caches
        // [B, C] while every catalog pass is dropped until the cross-path retry budget exhausts.
        var activatedC = false
        defer {
            bridge.test_afterMonitorProjection = nil
            AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = nil
        }
        bridge.test_afterMonitorProjection = {
            if !activatedC {
                activatedC = true
                await bridge.refreshCommunicationEligibility(for: [sessionA.sessionID, sessionC.sessionID])
                if let stateAC = await authority.pairState(between: sessionA, and: sessionC),
                   let resAC = try? await authority.reservePairEdit(expected: stateAC, edit: .restore(level: .messages)),
                   await (try? authority.commitPairEdit(resAC)) != nil
                {
                    bridge.knownMessagesEndpoints.formUnion([sessionA, sessionC])
                }
            }
            host.dormantCoverageOverride = AgentSessionDormantCoverage(
                generation: UUID(),
                counts: [sessionB.sessionID: 1]
            )
        }
        AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = {
            host.dormantCoverageOverride = AgentSessionDormantCoverage(generation: UUID(), counts: [:])
        }

        await bridge.requestProjectionRefresh(.sessions([sessionA.sessionID]))
        await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: bridge)

        // Budget exhausted: cache already has [B, C], published pill is still stale [B], and
        // `unpublishedDirtyEndpoints` remains set even though `pendingMixedRetryEndpoints` cleared.
        XCTAssertEqual(bridge.communicationRevisionStore.remainingRetryPassesByEndpoint[sessionA], 0)
        XCTAssertFalse(bridge.communicationRevisionStore.pendingMixedRetryEndpoints.contains(sessionA))
        XCTAssertTrue(bridge.communicationRevisionStore.unpublishedDirtyEndpoints.contains(sessionA))
        XCTAssertEqual(
            Set(bridge.cachedMessagesPeersByEndpoint[sessionA]?.map(\.peerEndpoint) ?? []),
            [sessionB, sessionC]
        )
        XCTAssertEqual(
            host.publishedPropsByEndpoint[sessionA]?.messagesPeers.map(\.peerEndpoint),
            [sessionB],
            "Published pill must still be stale [B] after every catalog pass dropped during drift"
        )

        // Remove drift hooks and issue ONLY a stable external communication refresh:
        // must notice `unpublishedDirtyEndpoints`, publish [B, C] alongside A -> D, and clear dirty.
        bridge.test_afterMonitorProjection = nil
        AgentSessionLinkPeerCommunication.test_duringProjectionCommunicationRequery = nil
        await bridge.refreshCommunicationProjection(for: [sessionA], invalidateCatalog: false)
        await AgentSessionLinkPeerCommunication.test_drainPendingProjections(bridge: bridge)

        let repaired = try XCTUnwrap(host.publishedPropsByEndpoint[sessionA])
        XCTAssertEqual(
            Set(repaired.messagesPeers.map(\.peerEndpoint)),
            [sessionB, sessionC],
            "Later stable external communication refresh must repair mixed pill via unpublishedDirty marker"
        )
        XCTAssertEqual(repaired.outbound.map(\.targetSessionID), [sessionD.sessionID])
        XCTAssertFalse(bridge.communicationRevisionStore.unpublishedDirtyEndpoints.contains(sessionA))
    }

    func testPerSlotAutoWakeCleanupPreservesParkedDirectionWhileClearingUnparkedRemovedReverse() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-r8-per-slot-autowake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent(AgentSessionOversightIntentStore.filename)

        let store = AgentSessionOversightIntentStore(
            fileURL: storeURL, backupsDirectoryURL: dir, mode: .enabled
        )
        let seed = makeFixture()
        let candidateA = seed.observer
        let candidateB = seed.target
        let sessionA = candidateA.domainEndpoint
        let sessionB = candidateB.domainEndpoint
        let unrelatedWorkspaceID = UUID()

        let host = TestAgentSessionLinkEndpointHost(topology: .completeAllEntriesConsumed)
        host.candidates = [candidateA, candidateB]
        host.descriptors = [candidateA, candidateB].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionB.windowID, workspaceID: sessionB.workspaceID, generation: 1
                ),
                isComplete: true
            )
        ]

        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority)
        bridge.communicationToolEnabled = { true }
        bridge.attach(host: host)
        defer { bridge.freezeForTermination() }

        await bridge.bootstrapIntentStore(store)
        await bridge.test_settleLaunchReconciliation()

        // 1. Establish B -> A Observe and park it cleanly via window close of B.
        let prep1 = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: sessionB, bridge: bridge
        ).get()
        let commit1 = await AgentSessionLinkPairTransaction.commit(
            snapshot: prep1, firstToSecond: .messages, secondToFirst: .observe, bridge: bridge
        )
        XCTAssertEqual(commit1, .applied)
        await store.serializationBarrier()

        bridge.noteOversightWindowClosing(windowID: sessionB.windowID)
        host.candidates = [candidateA]
        host.descriptors = [
            AgentSessionLinkComposeTabDescriptor(
                windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                tabID: candidateA.tabID, sessionID: candidateA.sessionID
            )
        ]
        await bridge.invalidateWindow(sessionB.windowID, reason: .windowClosed)

        // 2. Reopen B1 while unrelated discovery is incomplete (so B -> A stays parked dormant),
        // then add an UNPARKED live A -> B1 Observe and set A's Auto-wake selection for B.
        let reopenedB1 = makeCandidate(windowID: 5, sessionID: sessionB.sessionID, displayName: "Reopened B1")
        host.candidates = [candidateA, reopenedB1]
        host.descriptors = [candidateA, reopenedB1].map { c in
            AgentSessionLinkComposeTabDescriptor(
                windowID: c.windowID, workspaceID: c.workspaceID, tabID: c.tabID, sessionID: c.sessionID
            )
        }
        host.discovery = [
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: sessionA.windowID, workspaceID: sessionA.workspaceID, generation: 2
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: reopenedB1.windowID, workspaceID: reopenedB1.workspaceID, generation: 1
                ),
                isComplete: true
            ),
            AgentSessionLinkDiscoveryState(
                epoch: AgentSessionLinkDiscoveryEpoch(
                    windowID: 99, workspaceID: unrelatedWorkspaceID, generation: 1
                ),
                isComplete: false
            )
        ]
        bridge.noteTopologyMayHaveChanged()
        await bridge.test_settleLaunchReconciliation()

        // Add live A -> B1 Observe while leaving parked dormant B -> A Observe intact.
        let prepAddA = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: reopenedB1.domainEndpoint, bridge: bridge
        ).get()
        let commitAddA = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepAddA, firstToSecond: .observe, secondToFirst: .observe, bridge: bridge
        )
        XCTAssertEqual(commitAddA, .applied)
        await store.serializationBarrier()
        _ = host.agentSessionLinkSetAutoWakeTargetSessionIDs([sessionB.sessionID], for: sessionA)
        XCTAssertEqual(host.agentSessionLinkAutoWakeTargetSessionIDs(for: candidateA), [sessionB.sessionID])

        // Re-park ONLY B1 -> A Observe (keep A -> B1 unparked by closing & reopening ONLY B1 -> A?
        // Simpler: park B1 -> A via noteWindowClose on B1 -> A's reference while A -> B1 is NOT parked).
        let rawStateBeforeEdit = await authority.pairState(between: sessionA, and: reopenedB1.domainEndpoint)
        let grantBA = try XCTUnwrap(
            rawStateBeforeEdit?.grants[.direction(holder: sessionB.sessionID, subject: sessionA.sessionID)]
        )
        let bookkeepingBA = try XCTUnwrap(bridge.bookkeepingByReference[grantBA.reference])
        let tokenBA = try XCTUnwrap(bookkeepingBA.token)
        let assertionBA = try XCTUnwrap(bookkeepingBA.assertionGeneration)

        // 3. Edit pair: remove A -> B1 Observe (to Messages) and promote B1 -> A to Manage;
        // post-store drop of B1 parks ONLY B1 -> A (NOT A -> B1).
        let prepEdit = try await AgentSessionLinkPairTransaction.prepare(
            first: sessionA, second: reopenedB1.domainEndpoint, bridge: bridge
        ).get()
        defer { AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = nil }
        AgentSessionLinkPairTransaction.test_afterStoreConfirmBeforeBookkeeping = {
            bridge.launchCoordinator?.noteWindowClose(
                pair: bookkeepingBA.pair,
                token: tokenBA,
                assertedAt: assertionBA,
                reference: grantBA.reference
            )
            host.candidates = [candidateA]
            host.descriptors = [
                AgentSessionLinkComposeTabDescriptor(
                    windowID: candidateA.windowID, workspaceID: candidateA.workspaceID,
                    tabID: candidateA.tabID, sessionID: candidateA.sessionID
                )
            ]
        }

        let outcome = await AgentSessionLinkPairTransaction.commit(
            snapshot: prepEdit, firstToSecond: .messages, secondToFirst: .manage, bridge: bridge
        )
        guard case .failed = outcome else {
            return XCTFail("Expected .failed on post-store drop, got \(outcome)")
        }

        // Parked B -> A must NOT suppress Auto-wake cleanup for the unparked removed A -> B observer!
        XCTAssertTrue(
            host.agentSessionLinkAutoWakeTargetSessionIDs(for: candidateA).isEmpty,
            "One parked slot (B -> A) must not suppress Auto-wake cleanup for unparked removed reverse observer (A -> B)"
        )
    }

    func testRetainedComposerResetPrecedesTheNextAutomaticTurn() async throws {
        let oldLimit = await MainActor.run {
            let settings = GlobalSettingsStore.shared
            let saved = settings.automaticLinkTurnLimit()
            settings.setAutomaticLinkTurnLimit(1, commit: false)
            return saved
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(oldLimit, commit: false)
        }
        let previous = AgentSessionLinkTurnBudgetLocalResetSink.setHandler(nil)
        let fixture = makeFixture()
        let budget = fixture.bridge.turnBudget
        budget.test_installBacking(InMemoryAgentSessionLinkTurnBudgetBacking())
        defer {
            fixture.bridge.freezeForTermination()
            AgentSessionLinkTurnBudgetLocalResetSink.setHandler(previous)
        }
        let observer = fixture.observer.domainEndpoint
        let pair = try XCTUnwrap(DomainAgentSessionLinkPairKey(observer.sessionID, fixture.target.sessionID))
        let session = AgentTabSession(tabID: observer.tabID)
        session.installPersistentSessionBinding(.init(tabID: observer.tabID, sessionID: observer.sessionID, workspaceID: observer.workspaceID))
        let row = AgentChatItem.user("Continue", sequenceIndex: 0)
        session.appendItem(row)
        let token = session.registerLocalComposerCandidate(itemID: row.id, at: 0)
        guard case .debited = await budget.spendTurn(pair: pair, logicalDispatchID: "prior", cause: .directSend(idempotencyKey: "prior")) else {
            return XCTFail("Expected the prior automatic turn to use the only credit")
        }

        // Stay on this actor until the next debit is submitted. A deferred reset would
        // leave that debit behind the old hold and clear usage after the new turn.
        XCTAssertTrue(session.settleLocalComposerOrigin(token, disposition: .retained))
        let first = await budget.spendTurn(pair: pair, logicalDispatchID: "first", cause: .directSend(idempotencyKey: "first"))
        guard case .debited = first else { return XCTFail("First turn after local input was refused: \(first)") }
        let second = await budget.spendTurn(pair: pair, logicalDispatchID: "second", cause: .directSend(idempotencyKey: "second"))
        XCTAssertEqual(second, .exhausted)
    }

    func testTurnBudgetDefaultOffNeverTouchesCounterSpyAndExceedsSixteenManagedInputs() async {
        let previousLimit = await MainActor.run {
            let settings = GlobalSettingsStore.shared
            let previousLimit = settings.automaticLinkTurnLimit()
            settings.setAutomaticLinkTurnLimit(0, commit: false)
            return previousLimit
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
        }

        let fixture = makeFixture()
        let host = fixture.host
        let bridge = fixture.bridge
        host.sendOutcome = delivered()
        let spyLock = NSLock()
        nonisolated(unsafe) var spyAccesses: [String] = []
        let spy = InMemoryAgentSessionLinkTurnBudgetBacking { op in
            spyLock.withLock { spyAccesses.append(op) }
        }
        bridge.turnBudget.test_installBacking(spy)
        defer { bridge.freezeForTermination() }

        let add = await bridge.addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID
            )
        )
        guard case .added = add else { return XCTFail("Expected .added, got \(add)") }

        guard case let .success(target) = await bridge.authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ) else {
            return XCTFail("Expected authorized send target")
        }

        // Long unilateral managed task (> 16 inputs) must run with zero holds and zero counter access.
        for index in 1 ... 18 {
            let outcome = await bridge.send(
                target: target,
                message: "Step \(index)",
                idempotencyKey: "off-step-\(index)",
                workflowReference: nil
            )
            guard case .receipt = outcome else {
                return XCTFail("Expected receipt for step \(index) while limit is off, got \(outcome)")
            }
        }
        await bridge.requestProjectionRefresh()
        await bridge.turnBudget.test_drainWriter()
        let recorded = spyLock.withLock { spyAccesses }
        XCTAssertTrue(recorded.isEmpty, "Default-off mode must never touch turn-budget storage, saw: \(recorded)")
        XCTAssertFalse(spy.isTableCreated)
    }

    func testTurnBudgetEnabledDirectSendWhenSendableHoldReplaceCancelResumeAndStorageFailure() async throws {
        let previousLimit = await MainActor.run {
            let settings = GlobalSettingsStore.shared
            let previousLimit = settings.automaticLinkTurnLimit()
            settings.setAutomaticLinkTurnLimit(2, commit: false)
            return previousLimit
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        let fixture = makeFixture()
        let host = fixture.host
        let bridge = fixture.bridge
        host.sendOutcome = delivered()
        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        bridge.turnBudget.test_installBacking(backing)
        defer { bridge.freezeForTermination() }

        let add = await bridge.addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID
            )
        )
        guard case .added = add else { return XCTFail("Expected .added, got \(add)") }
        guard case let .success(target) = await bridge.authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ) else { return XCTFail("Expected authorized send target") }

        // Spend 2 of 2 credits.
        guard case .receipt = await bridge.send(target: target, message: "Turn 1", idempotencyKey: "k1", workflowReference: nil) else {
            return XCTFail("Expected turn 1 to succeed")
        }
        guard case .receipt = await bridge.send(target: target, message: "Turn 2", idempotencyKey: "k2", workflowReference: nil) else {
            return XCTFail("Expected turn 2 to succeed")
        }

        // Duplicate idempotency replay must still succeed without charging.
        guard case .receipt = await bridge.send(target: target, message: "Turn 2", idempotencyKey: "k2", workflowReference: nil) else {
            return XCTFail("Duplicate replay must remain free even when exhausted")
        }

        // Direct 3rd send fails with turn_budget_exhausted.
        let blocked = await bridge.send(target: target, message: "Turn 3", idempotencyKey: "k3", workflowReference: nil)
        XCTAssertEqual(blocked, .blocked(.turnBudgetExhausted))

        // Both ends project On hold with revision 2 and used 2.
        await bridge.requestProjectionRefresh()
        let pair = try XCTUnwrap(DomainAgentSessionLinkPairKey(fixture.observer.sessionID, fixture.target.sessionID))
        let expectedHold = AgentMonitorPillProps.TurnBudgetHold(pair: pair, used: 2, limit: 2, revision: 2)
        XCTAssertEqual(
            host.publishedProps[fixture.observer.sessionID]?.turnBudgetHoldsByPeerSessionID[fixture.target.sessionID],
            expectedHold
        )
        XCTAssertEqual(
            host.publishedProps[fixture.target.sessionID]?.turnBudgetHoldsByPeerSessionID[fixture.observer.sessionID],
            expectedHold
        )

        // `when_sendable` checks capacity BEFORE cutoff and holds the same parked entry visibly (replaceable & cancellable).
        let queued = await bridge.queueSend(
            target: target, message: "Parked A", idempotencyKey: "q1", workflowReference: nil, replacePending: false
        )
        XCTAssertEqual(queued, .queued(replaced: false, duplicate: false))
        XCTAssertEqual(bridge.pendingSendProjection(for: target.lease).pending?.parkReason, .turnBudgetHold)

        let replaced = await bridge.queueSend(
            target: target, message: "Parked B", idempotencyKey: "q2", workflowReference: nil, replacePending: true
        )
        XCTAssertEqual(replaced, .queued(replaced: true, duplicate: false))

        let cancelled = await bridge.cancelPendingSend(target: target, idempotencyKey: "q2")
        XCTAssertEqual(cancelled, .result(.cancelled))

        // Re-park one entry, then click Resume with exact CAS -> drains automatically!
        let reQueued = await bridge.queueSend(
            target: target, message: "After resume", idempotencyKey: "q3", workflowReference: nil, replacePending: false
        )
        XCTAssertEqual(reQueued, .queued(replaced: false, duplicate: false))

        let resumed = await bridge.resumeTurnBudget(pair: pair, expectedRevision: 2, expectedUsed: 2)
        XCTAssertEqual(resumed, .resumed)
        // Wait deterministically for the parked when_sendable entry to drain after Resume.
        try await AsyncTestWait.waitUntil("parked when_sendable drains after Resume") {
            bridge.pendingSendProjection(for: target.lease).pending == nil
        }
        guard case .delivered = bridge.pendingSendProjection(for: target.lease).lastResult?.outcome else {
            return XCTFail("Expected parked when_sendable entry to drain after Resume")
        }

        // Competing stale Resume with old revision must NOT reset newer usage (q3 just used 1 credit).
        let staleResume = await bridge.resumeTurnBudget(pair: pair, expectedRevision: 2, expectedUsed: 2)
        XCTAssertEqual(staleResume, .stale)

        // Post-cutoff exhaustion on `when_sendable` (budget runs out AFTER `willCommit()` crossed
        // the cancellation cutoff, right before `spendTurn` commits) must resolve as terminal
        // `.turnBudgetExhausted`, never reparking.
        var racedPostCutoff = false
        var raceError: Error?
        bridge.turnBudget.test_beforeSpend = { _ in
            guard !racedPostCutoff else { return }
            racedPostCutoff = true
            do {
                let raced = try backing.spendTurn(pair: pair, limit: 2)
                guard case .debited = raced else {
                    XCTFail("Expected competing post-cutoff spend to debit last credit, got \(raced)")
                    return
                }
            } catch {
                raceError = error
            }
        }
        defer { bridge.turnBudget.test_beforeSpend = nil }
        let postCutoffOutcome = await bridge.queueSend(
            target: target, message: "Raced past cutoff", idempotencyKey: "q4", workflowReference: nil, replacePending: false
        )
        XCTAssertNil(raceError)
        XCTAssertEqual(postCutoffOutcome, .send(.blocked(.turnBudgetExhausted)))
        XCTAssertNil(bridge.pendingSendProjection(for: target.lease).pending)
        bridge.turnBudget.test_beforeSpend = nil

        // Compact must propagate exact `.turnBudgetExhausted` and `.turnBudgetUnavailable` refusals (never `.linkRevoked`).
        guard case let .success(compactTarget) = await bridge.authorizeTarget(
            operation: .monitorCompact,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ) else { return XCTFail("Expected authorized compact target") }
        let compactExhausted = await bridge.compact(target: compactTarget, idempotencyKey: "c1")
        XCTAssertEqual(compactExhausted, .blocked(.turnBudgetExhausted))

        // Register a second unrelated pair with a pending passive notice so we can prove storage
        // recovery wakes/republishes OTHER blocked sessions (not merely repainting the resumed pair).
        let otherObserver = makeCandidate(windowID: 2, displayName: "Other Observer")
        let otherTarget = makeCandidate(windowID: 2, displayName: "Other Target")
        host.candidates.append(contentsOf: [otherObserver, otherTarget])
        _ = await bridge.addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: otherObserver.sessionID,
                targetSessionID: otherTarget.sessionID
            )
        )

        // Storage failure blocks automatic input (send & compact) with turn_budget_unavailable and surfaces local warning.
        backing.setInjectedError(OverseerTurnUsageError.incompatibleSchema)
        let unavailable = await bridge.send(target: target, message: "Blocked on storage", idempotencyKey: "k4", workflowReference: nil)
        XCTAssertEqual(unavailable, .blocked(.turnBudgetUnavailable))
        let compactUnavailable = await bridge.compact(target: compactTarget, idempotencyKey: "c2")
        XCTAssertEqual(compactUnavailable, .blocked(.turnBudgetUnavailable))
        XCTAssertNotNil(bridge.turnBudget.storageUnavailableDiagnostic)

        // Storage recovery clears global warning AND republishes passive queues for the exact other
        // blocked observer session (not merely repainting the resumed pair).
        host.publishedPassiveNoticesByEndpoint.removeAll()
        let passivePubsBeforeRecovery = host.passiveNoticePublicationCount
        backing.setInjectedError(nil)
        let recoveredResume = await bridge.resumeTurnBudget(pair: pair, expectedRevision: 5, expectedUsed: 2)
        XCTAssertEqual(recoveredResume, .resumed)
        XCTAssertNil(bridge.turnBudget.storageUnavailableDiagnostic)
        XCTAssertGreaterThan(
            host.passiveNoticePublicationCount,
            passivePubsBeforeRecovery,
            "Storage recovery must republish passive queues for blocked sessions, not only repaint UI"
        )
        XCTAssertEqual(
            host.publishedPassiveNoticesByEndpoint[otherObserver.domainEndpoint]?.observerEndpoint,
            otherObserver.domainEndpoint,
            "Storage recovery must republish the exact other blocked observer endpoint"
        )

        // Clearing a prior storage warning during a policy change MUST also republish blocked
        // passive queues even when the limit is LOWERED (e.g. 3 -> 2). Drain any coalesced
        // projection/policy work from the `3` setup FIRST so the final assertion strictly proves
        // the lowered `3 -> 2` warning-clear recovery triggered the passive publication.
        await MainActor.run {
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(3, commit: false)
        }
        await bridge.turnBudget.test_drainWriter()
        await bridge.requestProjectionRefresh()
        let otherPair = try XCTUnwrap(DomainAgentSessionLinkPairKey(otherObserver.sessionID, otherTarget.sessionID))
        bridge.turnBudget.test_resetCachedState()
        backing.setInjectedError(OverseerTurnUsageError.incompatibleSchema)
        _ = await bridge.turnBudget.checkCapacityBeforeCutoff(pair: otherPair)
        await bridge.turnBudget.test_drainWriter()
        await bridge.requestProjectionRefresh()
        XCTAssertNotNil(bridge.turnBudget.storageUnavailableDiagnostic)
        host.publishedPassiveNoticesByEndpoint.removeAll()
        let pubsBeforeLower = host.passiveNoticePublicationCount
        XCTAssertNil(host.publishedPassiveNoticesByEndpoint[otherObserver.domainEndpoint])
        backing.setInjectedError(nil)
        await MainActor.run {
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(2, commit: false)
        }
        try await AsyncTestWait.waitUntil("lowered-limit storage recovery republishes other observer") {
            bridge.turnBudget.storageUnavailableDiagnostic == nil
                && host.publishedPassiveNoticesByEndpoint[otherObserver.domainEndpoint] != nil
        }
        XCTAssertGreaterThan(host.passiveNoticePublicationCount, pubsBeforeLower)
        XCTAssertEqual(
            host.publishedPassiveNoticesByEndpoint[otherObserver.domainEndpoint]?.observerEndpoint,
            otherObserver.domainEndpoint
        )

        // Absent/uninitialized usage table under positive limit must NOT look healthy or clear warnings
        // or permit `when_sendable` past its cutoff.
        let freshUninitialized = InMemoryAgentSessionLinkTurnBudgetBacking()
        bridge.turnBudget.test_installBacking(freshUninitialized, ensureIfEnabled: false)
        let absentCapacity = await bridge.turnBudget.checkCapacityBeforeCutoff(pair: pair)
        XCTAssertEqual(absentCapacity, .unavailable, "Absent storage must fail closed as .unavailable, never healthy")
        XCTAssertNotNil(bridge.turnBudget.storageUnavailableDiagnostic)
        XCTAssertFalse(freshUninitialized.isTableCreated, "Checking capacity on absent storage must not create the table")
    }

    func testTurnBudgetRespondChargesContinuationsNotCancelAndDisableDuringDebitPublishesNoHold() async throws {
        let previousLimit = await MainActor.run {
            let settings = GlobalSettingsStore.shared
            let previousLimit = settings.automaticLinkTurnLimit()
            settings.setAutomaticLinkTurnLimit(1, commit: false)
            return previousLimit
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        let fixture = makeFixture()
        let host = fixture.host
        let bridge = fixture.bridge
        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        bridge.turnBudget.test_installBacking(backing)
        defer { bridge.freezeForTermination() }
        host.respondOutcomeOverride = { request in
            if case let .scalar(decision) = request.payload.responseArgument {
                return .submitted(kind: .approval, decision: decision)
            }
            return .submitted(kind: .approval, decision: "accept")
        }

        _ = await bridge.addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID
            )
        )
        guard case let .success(target) = await bridge.authorizeTarget(
            operation: .monitorRespond,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ) else { return XCTFail("Expected authorized respond target") }

        let interaction1 = UUID()
        host.pendingInteractionOverrides[fixture.target.sessionID] = AgentSessionLinkPendingInteractionInspection(
            interaction: AgentRunMCPSnapshot.Interaction(
                id: interaction1, kind: .approval, responseType: .decision,
                title: "Approve", prompt: "Run command", context: nil,
                allowsMultiple: false, options: [], fields: [], details: []
            ),
            manualOnlyReason: nil
        )
        let acceptReq1 = AgentSessionLinkInteractionResponseRequest(
            interactionID: interaction1,
            payload: .init(text: nil, skip: false, responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:])
        )
        let res1 = await bridge.respondToInteraction(target: target, request: acceptReq1)
        guard case .responded(.submitted) = res1 else {
            return XCTFail("Expected first accept respond to succeed, got \(res1)")
        }

        // Second accept hits turn_budget_exhausted and leaves the prompt untouched.
        let interaction2 = UUID()
        host.pendingInteractionOverrides[fixture.target.sessionID] = AgentSessionLinkPendingInteractionInspection(
            interaction: AgentRunMCPSnapshot.Interaction(
                id: interaction2, kind: .approval, responseType: .decision,
                title: "Approve 2", prompt: "Run command 2", context: nil,
                allowsMultiple: false, options: [], fields: [], details: []
            ),
            manualOnlyReason: nil
        )
        let acceptReq2 = AgentSessionLinkInteractionResponseRequest(
            interactionID: interaction2,
            payload: .init(text: nil, skip: false, responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:])
        )
        let res2 = await bridge.respondToInteraction(target: target, request: acceptReq2)
        XCTAssertEqual(res2, .responded(.turnBudgetExhausted))

        // Approval `cancel` does NOT continue provider work -> allowed even when exhausted!
        let cancelReq = AgentSessionLinkInteractionResponseRequest(
            interactionID: interaction2,
            payload: .init(text: nil, skip: false, responseArgument: .scalar("cancel"), amendment: nil, answersByQuestionID: [:])
        )
        let resCancel = await bridge.respondToInteraction(target: target, request: cancelReq)
        guard case .responded(.submitted) = resCancel else {
            return XCTFail("Approval cancel must not require turn budget, got \(resCancel)")
        }

        // If a human already answered the interaction before authorize runs, do NOT debit or answer a successor.
        await MainActor.run {
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(2, commit: false)
        }
        let humanAnsweredID = UUID()
        host.pendingInteractionOverrides[fixture.target.sessionID] = .none
        let staleHumanReq = AgentSessionLinkInteractionResponseRequest(
            interactionID: humanAnsweredID,
            payload: .init(text: nil, skip: false, responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:])
        )
        let humanRes = await bridge.respondToInteraction(target: target, request: staleHumanReq)
        XCTAssertEqual(humanRes, .responded(.unavailable))
        // Usage stays at 1 (from interaction1), NOT 2.
        let pairCheck = try XCTUnwrap(DomainAgentSessionLinkPairKey(fixture.observer.sessionID, fixture.target.sessionID))
        let rowsAfterHuman = try backing.readUsage(pairs: [pairCheck])
        XCTAssertEqual(rowsAfterHuman.first?.used, 1)
        await MainActor.run {
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false)
        }

        // Disabling the limit while a spend is in flight must never reinstate a hold.
        let pair = try XCTUnwrap(DomainAgentSessionLinkPairKey(fixture.observer.sessionID, fixture.target.sessionID))
        bridge.turnBudget.test_afterSpendBeforeReturn = { _ in
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(0, commit: false)
            }
        }
        defer { bridge.turnBudget.test_afterSpendBeforeReturn = nil }
        let disabledMidDebit = await bridge.turnBudget.spendTurn(
            pair: pair,
            logicalDispatchID: "mid-disable",
            cause: .directSend(idempotencyKey: "mid-disable")
        )
        XCTAssertEqual(disabledMidDebit, .unlimited)
        XCTAssertFalse(bridge.turnBudget.isKnownHeld(pair: pair))

        // Re-enabling compares against retained usage (1 >= 1) and derives the hold immediately.
        await MainActor.run {
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false)
        }
        XCTAssertTrue(bridge.turnBudget.isKnownHeld(pair: pair))

        // Raising the limit while a spend is in flight must NOT return a stale cached exhaustion:
        // it retries immediately under the raised limit and debits credit 2/3.
        var raisedLimitOnce = false
        bridge.turnBudget.test_afterSpendBeforeReturn = { _ in
            guard !raisedLimitOnce else { return }
            raisedLimitOnce = true
            await MainActor.run {
                _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(3, commit: false)
            }
        }
        let raisedOutcome = await bridge.turnBudget.spendTurn(
            pair: pair,
            logicalDispatchID: "raised-mid-spend",
            cause: .directSend(idempotencyKey: "raised-mid-spend")
        )
        bridge.turnBudget.test_afterSpendBeforeReturn = nil
        guard case let .debited(raisedDebit) = raisedOutcome else {
            return XCTFail("Expected spend to succeed immediately after raising limit from 1 to 3, got \(raisedOutcome)")
        }
        XCTAssertEqual(raisedDebit.usedAfterDebit, 2)
        XCTAssertFalse(bridge.turnBudget.isKnownHeld(pair: pair))
    }

    func testTurnBudgetConcurrentRespondDebitsOnceAndDeletedSessionResumeNeverSetsGlobalStorageWarning() async throws {
        let previousLimit = await MainActor.run {
            let settings = GlobalSettingsStore.shared
            let previousLimit = settings.automaticLinkTurnLimit()
            settings.setAutomaticLinkTurnLimit(5, commit: false)
            return previousLimit
        }
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(previousLimit, commit: false)
            await AgentSessionActor.run {
                AgentSessionLinkRuntimeBridge.shared.turnBudget.test_resetCachedState()
            }
        }

        let fixture = makeFixture()
        let host = fixture.host
        let bridge = fixture.bridge
        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        bridge.turnBudget.test_installBacking(backing)
        defer { bridge.freezeForTermination() }

        var submissions = 0
        host.respondOutcomeOverride = { _ in
            submissions += 1
            return .submitted(kind: .approval, decision: "accept")
        }

        _ = await bridge.addMonitorLink(
            pair: AgentSessionOversightIntent(
                observerSessionID: fixture.observer.sessionID,
                targetSessionID: fixture.target.sessionID
            )
        )
        guard case let .success(target) = await bridge.authorizeTarget(
            operation: .monitorRespond,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ) else { return XCTFail("Expected authorized respond target") }

        let interactionID = UUID()
        host.pendingInteractionOverrides[fixture.target.sessionID] = AgentSessionLinkPendingInteractionInspection(
            interaction: AgentRunMCPSnapshot.Interaction(
                id: interactionID, kind: .approval, responseType: .decision,
                title: "Approve", prompt: "Run command", context: nil,
                allowsMultiple: false, options: [], fields: [], details: []
            ),
            manualOnlyReason: nil
        )
        let req = AgentSessionLinkInteractionResponseRequest(
            interactionID: interactionID,
            payload: .init(text: nil, skip: false, responseArgument: .scalar("accept"), amendment: nil, answersByQuestionID: [:])
        )

        // Hold the first respond inside `test_beforeSpend` while a second concurrent respond races
        // for the exact same `interaction_id`: only ONE may debit and submit!
        var releaseFirstSpend: CheckedContinuation<Void, Never>?
        var firstEnteredSpend = false
        bridge.turnBudget.test_beforeSpend = { _ in
            guard !firstEnteredSpend else { return }
            firstEnteredSpend = true
            await withCheckedContinuation { cont in
                releaseFirstSpend = cont
            }
        }
        defer { bridge.turnBudget.test_beforeSpend = nil }

        let firstTask = Task { @AgentSessionActor in
            await bridge.respondToInteraction(target: target, request: req)
        }
        try await AsyncTestWait.waitUntil("first respond enters spendTurn") {
            firstEnteredSpend
        }
        // Second concurrent respond arrives while first holds the single-winner reservation.
        let secondOutcome = await bridge.respondToInteraction(target: target, request: req)
        XCTAssertEqual(secondOutcome, .responded(.unavailable))

        releaseFirstSpend?.resume()
        let firstOutcome = await firstTask.value
        guard case .responded(.submitted) = firstOutcome else {
            return XCTFail("Expected first concurrent respond to submit, got \(firstOutcome)")
        }
        XCTAssertEqual(submissions, 1, "Only one concurrent respond may submit")
        let pair = try XCTUnwrap(DomainAgentSessionLinkPairKey(fixture.observer.sessionID, fixture.target.sessionID))
        let usage = try backing.readUsage(pairs: [pair])
        XCTAssertEqual(usage.first?.used, 1, "Concurrent respond on one interaction must debit exactly once")

        // Deleted-session Resume must clear cached state for the deleted pair and return `.stale`
        // WITHOUT recording global `storageUnavailableDiagnostic` (which would block unrelated pairs).
        await MainActor.run {
            _ = GlobalSettingsStore.shared.setAutomaticLinkTurnLimit(1, commit: false)
        }
        XCTAssertTrue(bridge.turnBudget.isKnownHeld(pair: pair))
        backing.markSessionDeleted(fixture.target.sessionID)
        let deletedResume = await bridge.resumeTurnBudget(pair: pair, expectedRevision: 1, expectedUsed: 1)
        XCTAssertEqual(deletedResume, .stale)
        XCTAssertFalse(bridge.turnBudget.isStorageUnavailable, "Deleted-session Resume must never set global storageUnavailable")
        XCTAssertNil(bridge.turnBudget.storageUnavailableDiagnostic)
        XCTAssertFalse(bridge.turnBudget.isKnownHeld(pair: pair))
    }

    func testTerminationFreezeLatchIsReadableAndLatchableOffMainWithBarrier() async throws {
        let fixture = makeFixture()
        let bridge = fixture.bridge
        XCTAssertFalse(bridge.isFrozenForTermination)
        XCTAssertFalse(bridge.isFrozenForShutdown)

        let offMainObserved = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, Bool, Bool, Bool), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let beforeTermination = bridge.isFrozenForTermination
                let beforeShutdown = bridge.isFrozenForShutdown
                bridge.freezeSendsForTermination()
                let secondLatch = bridge.latchFreezeForTermination()
                let afterShutdown = bridge.isFrozenForShutdown
                continuation.resume(returning: (beforeTermination, beforeShutdown, secondLatch, afterShutdown))
            }
        }
        XCTAssertFalse(offMainObserved.0)
        XCTAssertFalse(offMainObserved.1)
        XCTAssertFalse(offMainObserved.2, "Second latch transition must be idempotent")
        XCTAssertTrue(offMainObserved.3)
        XCTAssertTrue(bridge.isFrozenForTermination)
        XCTAssertTrue(bridge.isFrozenForShutdown)

        let presentation = bridge.presentation
        try await AsyncTestWait.waitUntil("actor-side freeze teardown settles") {
            let presentationFrozen = await MainActor.run { presentation.linkSnapshot.isFrozenForTermination }
            return bridge.delegationScopes.availability == .terminating && presentationFrozen
        }

        let addOutcome = await addLink(fixture)
        if case .added = addOutcome {
            XCTFail("Frozen bridge must not admit a new link")
        }
    }

    func testStoredCallbacksPreserveActorIsolationAndCleanUpNotificationObservers() async throws {
        var clock = Date(timeIntervalSince1970: 3_000_000)
        var generatedIDs = 0
        var catalogNotified: [UUID] = []
        var scopeDecisions: [(UUID, String)] = []
        let scopes = DelegationScopeRuntime(
            persistenceMode: .ephemeral,
            now: { clock },
            makeUUID: {
                generatedIDs += 1
                return UUID()
            },
            notifyCatalogChanged: { catalogNotified.append($0) }
        )
        scopes.test_scopeDecision = { scopeDecisions.append(($0, $1)) }

        var confirmationChanges = 0
        let confirmations = BatchConfirmationCoordinator(
            now: { clock },
            makeUUID: {
                generatedIDs += 1
                return UUID()
            }
        )
        confirmations.onDidChange = { confirmationChanges += 1 }

        var cancelCount = 0
        let token = AgentSessionLinkObservationToken { cancelCount += 1 }
        token.invalidate()
        token.invalidate()
        XCTAssertEqual(cancelCount, 1)

        struct StaticProvenance: DelegationProvenanceSource {
            let rows: [UUID: DelegationSessionProvenance]
            func provenance(for sessionID: UUID) -> DelegationSessionProvenance? {
                rows[sessionID]
            }

            func allKnownSessions() -> [DelegationSessionProvenance] {
                Array(rows.values)
            }
        }
        let rootID = UUID()
        let childID = UUID()
        var ancestryLookups = 0
        let projector = SpawnProvenanceDelegationMembershipProjector(
            source: StaticProvenance(rows: [
                rootID: .init(sessionID: rootID, workspaceID: nil, parentSessionID: nil, createdByOverseerSessionID: nil, isLive: true),
                childID: .init(sessionID: childID, workspaceID: nil, parentSessionID: rootID, createdByOverseerSessionID: nil, isLive: true)
            ]),
            onAncestryLookup: { _ in ancestryLookups += 1 }
        )

        let req = try scopes.requestScope(
            requesterSessionID: rootID,
            requesterTabID: nil,
            kind: .tree(rootSessionID: rootID),
            capabilities: [.observe, .organize],
            guardrails: .init(),
            reason: "Callback isolation check",
            idempotencyKey: nil
        ).get()
        clock = clock.addingTimeInterval(5)
        let granted = try scopes.approve(requestID: req.id).get()
        XCTAssertGreaterThan(generatedIDs, 0)
        XCTAssertEqual(catalogNotified, [rootID])
        XCTAssertEqual(scopeDecisions.count, 1)
        XCTAssertNotNil(projector.membershipProof(for: childID, in: granted.grant))
        XCTAssertEqual(Set(projector.members(of: granted.grant)), [rootID, childID])
        XCTAssertGreaterThan(ancestryLookups, 0)

        _ = confirmations.request(
            scope: granted,
            operation: .monitorRetireLane,
            idempotencyKey: "cb-1",
            granteeTabID: nil,
            reason: .destructive,
            items: [BatchConfirmationItem(sessionID: childID, title: "Child", effect: "Retire")],
            argumentsDigest: "d"
        )
        XCTAssertEqual(confirmationChanges, 1)

        weak var releasedBridge: AgentSessionLinkRuntimeBridge?
        var localBridge: AgentSessionLinkRuntimeBridge? = AgentSessionLinkRuntimeBridge(
            authority: makeAuthority(),
            toolAdvertisementInvalidator: { _ in },
            delegationScopes: scopes
        )
        var timeoutQueries = 0
        localBridge?.test_overseeWatchTimeout = { attempt in
            timeoutQueries += 1
            return TimeInterval(attempt + 1)
        }
        var listPeersCalled = false
        localBridge?.test_afterListPeersAuthorityRead = {
            listPeersCalled = true
        }
        XCTAssertEqual(localBridge?.test_overseeWatchTimeout?(0), 1)
        await localBridge?.test_afterListPeersAuthorityRead?()
        XCTAssertEqual(timeoutQueries, 1)
        XCTAssertTrue(listPeersCalled)
        releasedBridge = localBridge
        localBridge = nil
        XCTAssertNil(releasedBridge, "Bridge must deallocate cleanly without leaking notification observers")
        NotificationCenter.default.post(name: .agentOverseerContinuityDidChange, object: nil)
    }

    /// The quit freeze and a presentation read finish while main is blocked.
    func testOffMainLinkFreezeAndPresentationWhileMainThreadIsBlocked() async throws {
        try XCTSkipUnless(AgentSessionActor.isRunningOffMain, "This launch runs sessions on the main thread")

        let fixture = makeFixture()
        let bridge = fixture.bridge
        let authority = fixture.authority
        let observer = fixture.observer.domainEndpoint
        let target = fixture.target.domainEndpoint

        let outcome = await Task.detached(priority: .userInitiated) {
            let releaseMain = DispatchSemaphore(value: 0)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                    XCTAssertEqual(releaseMain.wait(timeout: .now() + 10), .success, "The work needed the main thread")
                }
            }
            defer { releaseMain.signal() }

            let snapshot = await authority.presentationSnapshot(additionalEndpoints: [observer, target])
            let beforeFreeze = bridge.isFrozenForTermination
            bridge.freezeSendsForTermination()
            let afterFreeze = bridge.isFrozenForTermination
            return (snapshot.endpoints.isEmpty, beforeFreeze, afterFreeze)
        }.value

        XCTAssertTrue(outcome.0)
        XCTAssertFalse(outcome.1)
        XCTAssertTrue(outcome.2)
    }
}
