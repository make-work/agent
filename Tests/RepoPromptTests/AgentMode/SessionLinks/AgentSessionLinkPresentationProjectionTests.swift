import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Exact projection storage is the presentation truth for overseer role surfaces.
///
/// These tests stay at the live view-model boundary because the ordering contract spans the map
/// mutation, status-pill publication, and raw notification observed by sidebar and window-title UI.
@MainActor
final class AgentSessionLinkPresentationProjectionTests: XCTestCase {
    private var retainedViewModels: [AgentModeViewModel] = []
    private var retainedWorkspaces: [WorkspaceManagerViewModel] = []

    override func tearDown() {
        retainedViewModels.removeAll()
        retainedWorkspaces.removeAll()
        super.tearDown()
    }

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let tabID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
    }

    private func makeFixture(windowID: Int = 81) async throws -> Fixture {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: windowID,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retainedViewModels.append(viewModel)
        await retainedWorkspaces.append(AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
            on: viewModel,
            tabID: tabID,
            name: "Overseer projection publication"
        ))
        let session = await viewModel.session(for: tabID)
        // Bootstrap presentation requires an existing restored binding.
        let installedBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installedBinding)
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(session.permitsBoundOperationAndSave)
        }
        return try await Fixture(
            viewModel: viewModel,
            session: session,
            tabID: tabID,
            endpoint: AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        )
    }

    private func props(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        outboundCount: Int = 1,
        inboundCount: Int = 0
    ) -> AgentMonitorPillProps {
        AgentMonitorPillProps(
            sessionID: endpoint.sessionID,
            outbound: (0 ..< outboundCount).map { index in
                let targetSessionID = UUID()
                return AgentMonitorPillProps.Outbound(
                    linkID: UUID(),
                    generation: UInt64(index + 1),
                    targetSessionID: targetSessionID,
                    targetEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(
                        sessionID: targetSessionID
                    ),
                    displayName: "Target \(index)",
                    providerDisplayName: "Codex CLI",
                    locationLabel: "worktree/\(index)",
                    status: .idle
                )
            },
            inbound: (0 ..< inboundCount).map { index in
                let observerSessionID = UUID()
                return AgentMonitorPillProps.Inbound(
                    linkID: UUID(),
                    generation: UInt64(index + 1),
                    observerSessionID: observerSessionID,
                    observerEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(
                        sessionID: observerSessionID
                    ),
                    displayName: "Observer \(index)",
                    providerDisplayName: "Claude Code"
                )
            },
            recentNotices: [],
            canAddReason: nil
        )
    }

    func testCandidateIdentityWorkIsLinearAndSidebarReadsValidateOneTab() async throws {
        let fixture = try await makeFixture()
        let manager = try XCTUnwrap(retainedWorkspaces.last)
        // Exercise the real candidate producer, not a mock host's outer read count. Fixture setup
        // is outside the measured reads; no candidate/row read may hydrate or change model bindings.
        for count in [32, 200] {
            var workspace = try XCTUnwrap(manager.activeWorkspace)
            workspace.composeTabs = (0 ..< count).map { index in
                var tab = ComposeTabState(id: UUID(), name: "Chat \(index)")
                tab.activeAgentSessionID = UUID()
                return tab
            }
            manager.workspaces = [workspace]
            await fixture.viewModel.test_syncWorkspaceInputsToRuntime()
            for tab in workspace.composeTabs {
                let session = await fixture.viewModel.session(for: tab.id)
                let installed = await fixture.viewModel.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session)
                _ = try XCTUnwrap(installed)
                await AgentSessionActor.run {
                    session.selectedAgent = .claudeCode
                    session.hasLoadedPersistedState = true
                    session.recordRestorationAuthoritative(.persistedPayloadApplied)
                }
            }
            let modelBefore = manager.workspaces
            manager.test_lifecycleBindingTabValidationCount = 0
            let candidates = fixture.viewModel.agentSessionLinkCandidates(isWindowClosing: false)
            XCTAssertEqual(candidates.count, count)
            XCTAssertEqual(
                manager.test_lifecycleBindingTabValidationCount,
                count,
                "One current-model tab validation per candidate, independent of its array position"
            )
            let last = try XCTUnwrap(candidates.last)
            manager.test_lifecycleBindingTabValidationCount = 0
            XCTAssertEqual(fixture.viewModel.agentSidebarOversightTargetEndpoint(
                tabID: last.tabID, expectedSessionID: last.sessionID
            ), last.domainEndpoint)
            XCTAssertFalse(fixture.viewModel.agentSessionLinkIsOverseer(
                tabID: last.tabID, expectedSessionID: last.sessionID
            ))
            XCTAssertNil(fixture.viewModel.agentSidebarOversightMenuProps(
                tabID: last.tabID, expectedSessionID: last.sessionID
            ))
            XCTAssertEqual(manager.test_lifecycleBindingTabValidationCount, 0, "Runtime identity reads must not rescan UI metadata")
            XCTAssertNotNil(last.domainEndpoint)
            XCTAssertEqual(manager.workspaces, modelBefore, "Reads must neither rebuild nor mutate bindings")
        }
    }

    func testLifecycleIndexPreservesFirstExactMatchWithoutElectingTheRuntimeWriter() async throws {
        let fixture = try await makeFixture()
        let manager = try XCTUnwrap(retainedWorkspaces.last)
        let original = try XCTUnwrap(manager.activeWorkspace)
        let sessionID = fixture.endpoint.sessionID
        var mismatched = original.composeTabs[0]
        mismatched.activeAgentSessionID = UUID()
        var first = WorkspaceModel(name: "First", repoPaths: [], ephemeralFlag: true)
        first.composeTabs = [mismatched, original.composeTabs[0], original.composeTabs[0]]
        // Repeated workspace IDs must not inherit model-routing's ambiguous/last-wins semantics.
        var wrongIncarnation = first
        wrongIncarnation.composeTabs = [mismatched]
        manager.workspaces = [wrongIncarnation, first, original]

        func assertMatchesScan(file: StaticString = #filePath, line: UInt = #line) {
            let expected = manager.workspaces.first { workspace in
                workspace.composeTabs.contains { $0.id == fixture.tabID && $0.activeAgentSessionID == sessionID }
            }?.id
            XCTAssertEqual(fixture.viewModel.agentSessionLifecycleIdentity(
                tabID: fixture.tabID, expectedSessionID: sessionID
            )?.workspaceID, expected, file: file, line: line)
        }
        assertMatchesScan()
        let initialWorkspaceID = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)?.workspaceID
        }
        XCTAssertEqual(initialWorkspaceID, original.id, "Presentation order cannot elect a different writer workspace")
        manager.workspaces.swapAt(1, 2)
        assertMatchesScan()
        let swappedWorkspaceID = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)?.workspaceID
        }
        XCTAssertEqual(swappedWorkspaceID, original.id)
        manager.workspaces[1].composeTabs.removeAll()
        assertMatchesScan()
        manager.workspaces[2].composeTabs.remove(at: 1)
        assertMatchesScan()
        manager.workspaces[2].composeTabs[1].activeAgentSessionID = UUID()
        assertMatchesScan()
        let retainedEndpoint = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertEqual(retainedEndpoint, fixture.endpoint, "Removing presentation witnesses does not release the runtime claim")
        manager.workspaces = [original]
        assertMatchesScan()
        let restoredEndpoint = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertEqual(restoredEndpoint, fixture.endpoint)
    }

    func testIndexedIdentityReadsLiveGenerationsAndDoesNotHydrateRemovedBindings() async throws {
        let fixture = try await makeFixture()
        let manager = try XCTUnwrap(retainedWorkspaces.last)
        let original = manager.workspaces
        await AgentSessionActor.run {
            fixture.session.hasLoadedPersistedState = false
        }
        let cold = try XCTUnwrap(fixture.viewModel.agentSessionLinkCandidates(isWindowClosing: false).first)
        XCTAssertFalse(cold.hasLoadedPersistedState)
        XCTAssertEqual(cold.domainEndpoint, fixture.endpoint)
        await AgentSessionActor.run {
            XCTAssertFalse(fixture.session.hasLoadedPersistedState)
            XCTAssertNil(fixture.session.persistedLoadTask)
        }

        // A synchronous model index must never cache session generations across an authority hop.
        let beforeHop = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        await Task.yield()
        let generation = await AgentSessionActor.run {
            let generation = fixture.session.beginPersistentBindingTransition()
            XCTAssertNil(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID), "In-flight binding preparation is unavailable")
            return generation
        }
        await AgentSessionActor.run {
            fixture.session.finishPersistentBindingTransition(generation: generation)
        }
        let transitioned = try await AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        XCTAssertNotEqual(transitioned, beforeHop)
        let sessionTransitionGen = await AgentSessionActor.run { fixture.session.bindingTransitionGeneration }
        XCTAssertEqual(transitioned.bindingTransitionGeneration, sessionTransitionGen)
        _ = await fixture.viewModel.test_installPersistentSessionBinding(
            sessionID: nil, on: fixture.session, updateWorkspaceMetadata: false
        )
        let unboundEndpoint = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertNil(unboundEndpoint)
        _ = await fixture.viewModel.test_installPersistentSessionBinding(
            sessionID: fixture.endpoint.sessionID, on: fixture.session, updateWorkspaceMetadata: false
        )
        let rebound = try await AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let reboundBindingGeneration = await AgentSessionActor.run { fixture.session.persistentSessionBindingIdentity?.generation }
        XCTAssertEqual(rebound.persistentBindingGeneration, reboundBindingGeneration)
        XCTAssertNotEqual(rebound.persistentBindingGeneration, fixture.endpoint.persistentBindingGeneration)
        manager.workspaces[0].composeTabs[0].activeAgentSessionID = UUID()
        let mismatchedMetadataEndpoint = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertEqual(mismatchedMetadataEndpoint, rebound, "Metadata mismatch is not a runtime rebind")
        manager.workspaces = original
        let restoredMetadataEndpoint = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertEqual(restoredMetadataEndpoint, rebound)
        fixture.viewModel.test_removeSession(tabID: fixture.tabID)
        XCTAssertTrue(fixture.viewModel.agentSessionLinkCandidates(isWindowClosing: false).isEmpty)
        let removedEndpoint = await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID)
        }
        XCTAssertNil(removedEndpoint)
    }

    func testActivationRetirementSettersPublishOnceWithoutLinkOrWakeEvents() async throws {
        let previousSink = await AgentSessionActor.run { AgentSessionLinkInvalidationSink.overseerActivationRetired }
        addTeardownBlock {
            await AgentSessionActor.run {
                AgentSessionLinkInvalidationSink.overseerActivationRetired = previousSink
            }
        }
        for mutation in ["mcp-origin", "parent", "creator", "mcp-control", "transition", "binding"] {
            let fixture = try await makeFixture()
            let expected = AgentSessionOverseerBootstrapState(
                sessionIdentity: ObjectIdentifier(fixture.session), provider: .claudeCode, activation: nil
            )
            let activated = await fixture.viewModel.agentSessionLinkActivateOverseer(for: fixture.endpoint, expected: expected)
            XCTAssertTrue(activated)
            let retiredSessionIDs = OSAllocatedUnfairLock<[UUID]>(initialState: [])
            let retired = expectation(description: "One retirement for \(mutation)")
            let unrelated = expectation(description: "Unrelated oversight does not retire activation")
            unrelated.isInverted = true
            await AgentSessionActor.run {
                AgentSessionLinkInvalidationSink.overseerActivationRetired = { sessionID in
                    retiredSessionIDs.withLock { $0.append(sessionID) }
                    unrelated.fulfill()
                }
            }
            var projectionNotifications = 0
            let subscription = NotificationCenter.default.publisher(
                for: .agentSessionLinkOverseerProjectionDidChange, object: fixture.viewModel
            ).sink { _ in projectionNotifications += 1 }
            await AgentSessionActor.run {
                fixture.session.oversight.autoWakeOnUpdates.toggle()
            }
            await fulfillment(of: [unrelated], timeout: 0.1)
            XCTAssertTrue(retiredSessionIDs.withLock { $0 }.isEmpty, "unrelated oversight writes must not emit retirement")
            await AgentSessionActor.run {
                AgentSessionLinkInvalidationSink.overseerActivationRetired = { sessionID in
                    retiredSessionIDs.withLock { $0.append(sessionID) }
                    retired.fulfill()
                }
            }
            switch mutation {
            case "mcp-origin":
                await AgentSessionActor.run { fixture.session.isMCPOriginated = true }
            case "parent":
                await AgentSessionActor.run { fixture.session.parentSessionID = UUID() }
            case "creator":
                await AgentSessionActor.run { fixture.session.createdByOverseerSessionID = UUID() }
            case "mcp-control":
                let registration = await AgentRunSessionStore.register(sessionID: fixture.endpoint.sessionID)
                try await AgentSessionActor.run {
                    fixture.session.mcpControlContext = try AgentModeViewModel.AgentMCPControlContext(
                        sessionID: fixture.endpoint.sessionID, activationID: UUID(), writerIdentity: controlWriterIdentity(for: fixture.session), registration: registration,
                        currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                        originatingConnectionID: nil,
                        interactionTransport: .mcp(sessionID: fixture.endpoint.sessionID, originatingConnectionID: nil),
                        suppressUserNotifications: true, forceAutoEditEnabled: false,
                        autoEditEnabledBeforeOverride: fixture.session.autoEditEnabled, taskLabelKind: .explore, autoEditOverride: nil
                    )
                }
            case "transition":
                await AgentSessionActor.run {
                    let generation = fixture.session.beginPersistentBindingTransition()
                    fixture.session.finishPersistentBindingTransition(generation: generation)
                }
            default:
                await AgentSessionActor.run {
                    fixture.session.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(
                        tabID: fixture.tabID, sessionID: fixture.endpoint.sessionID
                    ))
                }
            }
            await fulfillment(of: [retired], timeout: 1)
            XCTAssertEqual(retiredSessionIDs.withLock { $0 }, [fixture.endpoint.sessionID], mutation)
            let activationAfter = await AgentSessionActor.run { fixture.session.oversight.overseerActivation }
            XCTAssertNil(activationAfter)
            // Discovery is notified synchronously; the pill repaint is deferred past the setter.
            try await AsyncTestWait.waitUntil("retired pill repaint for \(mutation)", timeout: 10) {
                fixture.viewModel.ui.statusPills.snapshot.monitor.overseerBootstrapState?.activation == nil
            }
            let replay = expectation(description: "Nil clears and unrelated writes do not replay")
            replay.isInverted = true
            await AgentSessionActor.run {
                AgentSessionLinkInvalidationSink.overseerActivationRetired = { sessionID in
                    retiredSessionIDs.withLock { $0.append(sessionID) }
                    replay.fulfill()
                }
                fixture.session.oversight.overseerActivation = nil
                fixture.session.oversight.overseerActivation = nil
                fixture.session.oversight.autoWakeOnUpdates.toggle()
            }
            await fulfillment(of: [replay], timeout: 0.1)
            XCTAssertEqual(retiredSessionIDs.withLock { $0 }, [fixture.endpoint.sessionID], "nil clears and unrelated writes do not replay")
            let pendingAutoWake = await AgentSessionActor.run { fixture.session.oversight.pendingAutoWake }
            XCTAssertNil(pendingAutoWake)
            XCTAssertEqual(projectionNotifications, 0, "activation loss is not a link/prompt inventory publication")
            let hasMCPControl = await AgentSessionActor.run { fixture.session.mcpControlContext != nil }
            if hasMCPControl {
                await fixture.viewModel.mcpDeactivateControlContext(sessionID: fixture.endpoint.sessionID, cleanupSessionStore: true)
            }
            withExtendedLifetime(subscription) {}
        }
    }

    func testRetiredSessionCallbackRetiresDiscoveryWithoutRepaintingReplacementOwner() async throws {
        let fixture = try await makeFixture()
        let expected = AgentSessionOverseerBootstrapState(
            sessionIdentity: ObjectIdentifier(fixture.session), provider: .claudeCode, activation: nil
        )
        let activated = await fixture.viewModel.agentSessionLinkActivateOverseer(for: fixture.endpoint, expected: expected)
        XCTAssertTrue(activated)
        let successor = await AgentSessionActor.run {
            let successor = AgentTabSession(tabID: fixture.tabID)
            successor.selectedAgent = .claudeCode
            successor.hasLoadedPersistedState = true
            successor.installPersistentSessionBinding(fixture.session.persistentSessionBindingIdentity)
            successor.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(successor.permitsBoundOperationAndSave)
            return successor
        }
        await fixture.viewModel.test_installLiveSession(successor)
        fixture.viewModel.ui.statusPills.update(fixture.viewModel.makeStatusPillsSnapshot())
        let snapshot = fixture.viewModel.ui.statusPills.snapshot
        let revision = fixture.viewModel.ui.statusPills.revision
        let previousSink = await AgentSessionActor.run { AgentSessionLinkInvalidationSink.overseerActivationRetired }
        addTeardownBlock {
            await AgentSessionActor.run {
                AgentSessionLinkInvalidationSink.overseerActivationRetired = previousSink
            }
        }
        let retiredAdvertisement = expectation(description: "Discovery retires the outgoing endpoint despite replacement")
        let retiredSessionIDs = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        await AgentSessionActor.run {
            AgentSessionLinkInvalidationSink.overseerActivationRetired = { sessionID in
                retiredSessionIDs.withLock { $0.append(sessionID) }
                retiredAdvertisement.fulfill()
            }
            fixture.session.parentSessionID = UUID()
        }
        await fulfillment(of: [retiredAdvertisement], timeout: 1)
        // The deferred repaint hop was enqueued on the main actor before this one; MainActor jobs run
        // FIFO, so awaiting it proves the hop ran and was fenced off the replacement owner.
        await Task { @MainActor in }.value
        XCTAssertEqual(retiredSessionIDs.withLock { $0 }, [fixture.endpoint.sessionID])
        XCTAssertEqual(fixture.viewModel.ui.statusPills.snapshot, snapshot)
        XCTAssertEqual(fixture.viewModel.ui.statusPills.revision, revision)
        XCTAssertEqual(snapshot.monitor.overseerBootstrapState?.sessionIdentity, ObjectIdentifier(successor))
        XCTAssertNil(snapshot.monitor.overseerBootstrapState?.activation)
    }

    func testProjectionOverlayPreservesLinkedSummary() async throws {
        let fixture = try await makeFixture()
        let published = props(endpoint: fixture.endpoint)
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = true
        }
        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
        let stored = try XCTUnwrap(fixture.viewModel.monitorPillPropsByEndpoint[fixture.endpoint])
        XCTAssertTrue(try XCTUnwrap(stored.outbound.first).isAutoWakeEffectivelySelected)
        XCTAssertEqual(stored.outbound.map(\.targetEndpoint), published.outbound.map(\.targetEndpoint))
        XCTAssertEqual(stored.outbound.map(\.displayName), published.outbound.map(\.displayName))
    }

    func testProjectionPublicationStoresAndSynchronizesBeforeOneOwnerScopedNotification() async throws {
        let fixture = try await makeFixture()
        let published = props(endpoint: fixture.endpoint)
        var notifications: [Notification] = []
        let cancellable = NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange,
            object: fixture.viewModel
        ).sink { notification in
            notifications.append(notification)
            let stored = fixture.viewModel.monitorPillPropsByEndpoint[fixture.endpoint]
            XCTAssertEqual(stored?.endpoint, fixture.endpoint)
            XCTAssertNil(stored?.overseerBootstrapState, "UI-only consent state must not enter bridge storage")
            // Queue and bootstrap presentation are derived live, not stored in the bridge projection.
            var expectedDisplay = stored
            expectedDisplay?.pendingUpdates = .empty
            expectedDisplay?.overseerBootstrapState = AgentSessionOverseerBootstrapState(
                sessionIdentity: ObjectIdentifier(fixture.session), provider: .claudeCode, activation: nil
            )
            XCTAssertEqual(fixture.viewModel.ui.statusPills.snapshot.monitor, expectedDisplay)
        }

        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        XCTAssertEqual(
            Notification.Name.agentSessionLinkOverseerProjectionDidChange.rawValue,
            "RepoPrompt.agentSessionLinkOverseerProjectionDidChange"
        )
        XCTAssertEqual(notifications.count, 1)
        XCTAssertTrue((notifications.first?.object as? AgentModeViewModel) === fixture.viewModel)
        XCTAssertNil(notifications.first?.userInfo)
        withExtendedLifetime(cancellable) {}
    }

    func testRoutineIntervalWritesSynchronizeStatusPillsWithoutProjectionRefresh() async throws {
        let fixture = try await makeFixture()
        // Match the cached and live master values; this test changes only the interval.
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 0),
            to: fixture.endpoint
        )
        XCTAssertEqual(fixture.viewModel.currentTabID, fixture.tabID)
        XCTAssertTrue(fixture.viewModel.ui.statusPills.snapshot.monitor.routineWakeIntervalEnabled)
        XCTAssertEqual(fixture.viewModel.ui.statusPills.snapshot.monitor.routineWakeIntervalSeconds, 300)
        for (enabled, seconds) in [(false, 3600), (true, 10800)] {
            let updated = await fixture.viewModel.agentSessionLinkSetRoutineWakeInterval(
                enabled: enabled,
                seconds: seconds,
                for: fixture.endpoint
            )
            XCTAssertTrue(updated)
            let displayed = fixture.viewModel.ui.statusPills.snapshot.monitor
            XCTAssertEqual(displayed.routineWakeIntervalEnabled, enabled)
            XCTAssertEqual(displayed.routineWakeIntervalSeconds, seconds)
            XCTAssertFalse(displayed.autoWakeOnUpdatesEnabled)
        }
    }

    func testKeepAliveSnapshotIsWindowSpecificAndStaleEndpointCannotChangeSuccessor() async throws {
        let first = try await makeFixture()
        let second = try await makeFixture(windowID: 82)
        first.viewModel.agentSessionLinkPeriodicObserverIsLive = { $0 == first.endpoint }
        second.viewModel.agentSessionLinkPeriodicObserverIsLive = { $0 == second.endpoint }
        addTeardownBlock {
            await MainActor.run {
                first.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in false }
                second.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in false }
            }
            await AgentSessionActor.run {
                first.session.oversight.retirePeriodicScheduling()
            }
        }
        let (host, bridge) = await AgentSessionActor.run {
            let host = LiveWindowEndpointHost()
            host.register(first.viewModel, windowID: first.endpoint.windowID)
            host.register(second.viewModel, windowID: second.endpoint.windowID)
            let bridge = AgentSessionLinkRuntimeBridge(authority: DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
            )), host: host)
            return (host, bridge)
        }
        defer { withExtendedLifetime(host) {} }
        let displayed = try XCTUnwrap(first.viewModel.makeStatusPillsSnapshot(subject: .tab(first.tabID)).keepAlive)
        XCTAssertEqual(displayed.endpoint, first.endpoint)
        let (intervalSet, enabledSet) = await AgentSessionActor.run {
            (
                bridge.setPeriodicIdleWake(.intervalSeconds(7200), observerEndpoint: displayed.endpoint),
                bridge.setPeriodicIdleWake(.enabled(true), observerEndpoint: displayed.endpoint)
            )
        }
        XCTAssertTrue(intervalSet)
        XCTAssertTrue(enabledSet)
        // The writer accepts the change before the window publishes its status pills.
        try await AsyncTestWait.waitUntil("original endpoint publishes enabled two-hour keep-alive") {
            let value = first.viewModel.ui.statusPills.snapshot.keepAlive
            return value?.endpoint == first.endpoint && value?.intervalSeconds == 7200 && value?.enabled == true
        }
        let published = try XCTUnwrap(first.viewModel.ui.statusPills.snapshot.keepAlive)
        XCTAssertEqual(published.endpoint, first.endpoint)
        XCTAssertEqual(published.intervalSeconds, 7200)
        XCTAssertTrue(published.enabled)
        await AgentSessionActor.run {
            XCTAssertEqual(first.session.oversight.periodicIdleWakeIntervalSeconds, 7200)
            XCTAssertTrue(first.session.oversight.periodicIdleWakeEnabled)
        }
        XCTAssertEqual(second.viewModel.makeStatusPillsSnapshot().keepAlive?.enabled, false)
        let rebound = await first.viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: first.session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(rebound)
        await AgentSessionActor.run {
            first.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        }
        let successor = try XCTUnwrap(first.viewModel.makeStatusPillsSnapshot().keepAlive)
        XCTAssertNotEqual(successor.endpoint, displayed.endpoint)
        let staleSet = await AgentSessionActor.run {
            bridge.setPeriodicIdleWake(.intervalSeconds(600), observerEndpoint: displayed.endpoint)
        }
        XCTAssertFalse(staleSet)
        XCTAssertEqual(first.viewModel.makeStatusPillsSnapshot().keepAlive, successor)
    }

    func testPeriodicIdleWritesSynchronizeStatusPillsWithoutProjectionRefresh() async throws {
        let fixture = try await makeFixture()
        let published = props(endpoint: fixture.endpoint)
        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
        for (enabled, seconds) in [(true, 7200), (false, 21600)] {
            let intervalUpdated = await fixture.viewModel.agentSessionLinkSetPeriodicIdleWake(.intervalSeconds(seconds), for: fixture.endpoint)
            let enabledUpdated = await fixture.viewModel.agentSessionLinkSetPeriodicIdleWake(.enabled(enabled), for: fixture.endpoint)
            XCTAssertTrue(intervalUpdated)
            XCTAssertTrue(enabledUpdated)
            fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
            let displayed = fixture.viewModel.ui.statusPills.snapshot.monitor
            XCTAssertEqual(displayed.periodicIdleWakeEnabled, enabled)
            XCTAssertEqual(displayed.periodicIdleWakeIntervalSeconds, seconds)
            XCTAssertTrue(displayed.routineWakeIntervalEnabled)
            XCTAssertEqual(displayed.routineWakeIntervalSeconds, 300)
        }
    }

    func testMasterWritesSynchronizeLivePolicyWithoutProjectionRefresh() async throws {
        let fixture = try await makeFixture()
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }
        let published = props(endpoint: fixture.endpoint)
        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
        XCTAssertFalse(fixture.viewModel.ui.statusPills.snapshot.monitor.autoWakeOnUpdatesEnabled)

        for enabled in [true, false] {
            let updated = await fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(
                enabled,
                for: fixture.endpoint
            )
            XCTAssertTrue(updated)
            let displayed = fixture.viewModel.ui.statusPills.snapshot.monitor
            XCTAssertEqual(displayed.autoWakeOnUpdatesEnabled, enabled)
            XCTAssertEqual(try XCTUnwrap(displayed.outbound.first).isAutoWakeEffectivelySelected, enabled)
            // A late projection cannot overwrite a newer saved preference.
            fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
            XCTAssertEqual(fixture.viewModel.ui.statusPills.snapshot.monitor.autoWakeOnUpdatesEnabled, enabled)
        }
    }

    func testGranularWritesSynchronizeLivePolicyWithoutProjectionRefresh() async throws {
        let fixture = try await makeFixture()
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }
        let published = props(endpoint: fixture.endpoint)
        let targetSessionID = try XCTUnwrap(published.outbound.first).targetSessionID
        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        for selection: Set<UUID> in [[targetSessionID], []] {
            let updated = await fixture.viewModel.agentSessionLinkSetAutoWakeTargetSessionIDs(
                selection,
                for: fixture.endpoint
            )
            XCTAssertTrue(updated)
            let displayed = fixture.viewModel.ui.statusPills.snapshot.monitor
            XCTAssertEqual(displayed.autoWakeTargetSessionIDs, selection)
            XCTAssertFalse(displayed.autoWakeOnUpdatesEnabled)
            XCTAssertEqual(
                try XCTUnwrap(displayed.outbound.first).isAutoWakeEffectivelySelected,
                selection.contains(targetSessionID)
            )
        }
    }

    func testEqualProjectionReplacementPublishesNothing() async throws {
        let fixture = try await makeFixture()
        let published = props(endpoint: fixture.endpoint)
        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        var notificationCount = 0
        let cancellable = NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange,
            object: fixture.viewModel
        ).sink { _ in notificationCount += 1 }

        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        XCTAssertEqual(notificationCount, 0)
        withExtendedLifetime(cancellable) {}
    }

    func testReplacementBatchRemovesSupersededIncarnationBeforeItsSingleNotification() async throws {
        let fixture = try await makeFixture()
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint),
            to: fixture.endpoint
        )
        await AgentSessionActor.run {
            let generation = fixture.session.beginPersistentBindingTransition()
            XCTAssertNil(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            fixture.session.finishPersistentBindingTransition(generation: generation)
        }
        let replacement = try await AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        XCTAssertNotEqual(replacement, fixture.endpoint)

        var notificationCount = 0
        let cancellable = NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange,
            object: fixture.viewModel
        ).sink { _ in
            notificationCount += 1
            XCTAssertEqual(Set(fixture.viewModel.monitorPillPropsByEndpoint.keys), [replacement])
        }

        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: replacement),
            to: replacement
        )

        XCTAssertEqual(notificationCount, 1)
        withExtendedLifetime(cancellable) {}
    }

    func testPruneRemovesEveryStaleProjectionBeforeOneNotification() async throws {
        let fixture = try await makeFixture()
        let first = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.endpoint.windowID,
            workspaceID: fixture.endpoint.workspaceID,
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 0
        )
        let second = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.endpoint.windowID,
            workspaceID: fixture.endpoint.workspaceID,
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 0
        )
        fixture.viewModel.monitorPillPropsByEndpoint = [
            first: props(endpoint: first),
            second: props(endpoint: second)
        ]

        var notificationCount = 0
        let cancellable = NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange,
            object: fixture.viewModel
        ).sink { notification in
            notificationCount += 1
            XCTAssertTrue(fixture.viewModel.monitorPillPropsByEndpoint.isEmpty)
            XCTAssertNil(notification.userInfo)
        }

        fixture.viewModel.agentSessionLinkPruneProjections()

        XCTAssertEqual(notificationCount, 1)
        withExtendedLifetime(cancellable) {}
    }

    func testChildAndMCPOriginEligibilityChangesNotifyAfterStorageWithoutStatusChurn() async throws {
        let fixture = try await makeFixture()
        await AgentSessionActor.run {
            let previous = AgentSessionLinkCandidateReadinessSignal.onChange
            defer { AgentSessionLinkCandidateReadinessSignal.onChange = previous }
            var observed: [String] = []
            AgentSessionLinkCandidateReadinessSignal.onChange = { sessionID in
                XCTAssertEqual(sessionID, fixture.endpoint.sessionID)
                observed.append("\(fixture.session.parentSessionID != nil):\(fixture.session.isMCPOriginated)")
            }
            fixture.session.parentSessionID = UUID()
            fixture.session.parentSessionID = UUID() // Still a child: eligibility did not change.
            fixture.session.parentSessionID = nil
            fixture.session.isMCPOriginated = true
            fixture.session.isMCPOriginated = true
            fixture.session.isMCPOriginated = false
            fixture.session.runState = .running
            XCTAssertEqual(observed, ["true:false", "false:false", "false:true", "false:false"])
        }
    }

    func testSidebarMenuIdentityRejectsWrongSessionAndRebindBeforeCatalogAvailability() async throws {
        let fixture = try await makeFixture()
        XCTAssertEqual(fixture.viewModel.agentSidebarOversightTargetEndpoint(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID), fixture.endpoint)
        XCTAssertNil(fixture.viewModel.agentSidebarOversightTargetEndpoint(tabID: fixture.tabID, expectedSessionID: UUID()))
        XCTAssertNil(fixture.viewModel.agentSidebarOversightMenuProps(tabID: fixture.tabID, expectedSessionID: UUID()))
        // Stored projections cannot fabricate choices before a coherent bridge catalog exists.
        fixture.viewModel.agentSessionLinkPublishProjection(props(endpoint: fixture.endpoint), to: fixture.endpoint)
        XCTAssertNil(fixture.viewModel.agentSidebarOversightMenuProps(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID))
        await AgentSessionActor.run {
            _ = fixture.session.beginPersistentBindingTransition()
        }
        XCTAssertNotEqual(fixture.viewModel.agentSidebarOversightTargetEndpoint(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID), fixture.endpoint)
        XCTAssertNil(fixture.viewModel.agentSidebarOversightMenuProps(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID))
    }

    func testHiddenSidebarDefersOnlyDisplayChangesForAnExactEndpoint() async throws {
        let fixture = try await makeFixture()
        let actions = AgentSidebarActiveRowActions()
        let manager = try XCTUnwrap(fixture.viewModel.workspaceManager)
        actions.bind(agentModeVM: fixture.viewModel, promptManager: manager.promptViewModel)
        let row = AgentModeViewModel.SidebarSession(
            id: fixture.tabID, tabID: fixture.tabID, title: "Test", lastUserMessageAt: nil, activityDate: Date(),
            isPinned: true, sessionID: fixture.endpoint.sessionID, parentSessionID: nil, depth: 0, isMCPControlled: false,
            hasThreadChildren: false
        )
        fixture.viewModel.agentSessionLinkPublishProjection(props(endpoint: fixture.endpoint), to: fixture.endpoint)
        let facts = actions.oversightFacts(for: row)
        XCTAssertEqual(facts.targetEndpoint, fixture.endpoint)
        XCTAssertTrue(facts.role.hasMark)
        actions.recordRender(sessions: [row], renderedSelectionOrder: [], oversightFacts: [fixture.tabID: facts])

        fixture.viewModel.agentSessionLinkPublishProjection(props(endpoint: fixture.endpoint, outboundCount: 2), to: fixture.endpoint)
        XCTAssertFalse(actions.renderedOversightFactsChanged(isWindowVisible: false))
        XCTAssertTrue(actions.renderedOversightFactsChanged(isWindowVisible: true))
        XCTAssertEqual(actions.oversightFacts(for: row).role.overseeingNames.count, 2)

        let generation = await AgentSessionActor.run { fixture.session.beginPersistentBindingTransition() }
        XCTAssertTrue(actions.renderedOversightFactsChanged(isWindowVisible: false))
        let preparing = actions.oversightFacts(for: row)
        XCTAssertNotNil(preparing.preparationKey)
        actions.recordRender(sessions: [row], renderedSelectionOrder: [], oversightFacts: [fixture.tabID: preparing])
        await AgentSessionActor.run { fixture.session.finishPersistentBindingTransition(generation: generation) }
        XCTAssertTrue(actions.renderedOversightFactsChanged(isWindowVisible: false))
        XCTAssertNil(actions.oversightFacts(for: row).preparationKey)
    }

    func testOversightRolesCountExactProjectionAndFailClosedAfterRebind() async throws {
        let fixture = try await makeFixture()
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 3, inboundCount: 1),
            to: fixture.endpoint
        )
        let role = fixture.viewModel.agentSessionLinkOversightRole(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID)
        XCTAssertEqual(role.overseeingCount, 3)
        XCTAssertTrue(role.isOverseen)
        let row = AgentModeViewModel.SidebarSession(
            id: fixture.tabID, tabID: fixture.tabID, title: "Controller", lastUserMessageAt: nil,
            activityDate: Date(timeIntervalSince1970: 100), isPinned: false, sessionID: fixture.endpoint.sessionID,
            parentSessionID: nil, depth: 4, isMCPControlled: false
        )
        let items = AgentNavigationHUDSnapshotBuilder.currentWindowItems(
            rows: [row], windowID: fixture.endpoint.windowID,
            workspaceID: fixture.endpoint.workspaceID, workspaceTitle: "Workspace", windowTitle: "Window",
            oversightRoleByTabID: fixture.viewModel.agentSessionLinkOversightRoles(for: [row])
        )
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.overseenSessionCount, 3)
        XCTAssertTrue(item.isOverseen)
        XCTAssertEqual(item.overseenSessionCount, role.overseeingCount)
        XCTAssertEqual(item.isOverseen, role.isOverseen)
        XCTAssertTrue(item.accessibilityStatusText.contains("Overseeing 3"))
        XCTAssertTrue(item.accessibilityStatusText.contains("Overseen by another session"))
        for token in ["overseer", "overseeing", "overseen"] {
            XCTAssertTrue(AgentSessionSearchMatcher.matches(query: .parse(token), fields: item.searchFields))
        }
        let wrongSession = fixture.viewModel.agentSessionLinkOversightRole(tabID: fixture.tabID, expectedSessionID: UUID())
        XCTAssertEqual(wrongSession.overseeingCount, 0)
        XCTAssertFalse(wrongSession.isOverseen)
        fixture.viewModel.monitorPillPropsByEndpoint[fixture.endpoint] = props(endpoint: fixture.endpoint, outboundCount: 3, inboundCount: 1)
        let unstamped = fixture.viewModel.agentSessionLinkOversightRole(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID)
        XCTAssertEqual(unstamped.overseeingCount, 0)
        XCTAssertFalse(unstamped.isOverseen)
        let unstampedBulk = fixture.viewModel.agentSessionLinkOversightRoles(for: [row])[fixture.tabID]
        XCTAssertEqual(unstampedBulk?.overseeingCount, 0)
        XCTAssertEqual(unstampedBulk?.isOverseen, false)
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 3, inboundCount: 1), to: fixture.endpoint
        )
        await AgentSessionActor.run {
            _ = fixture.session.beginPersistentBindingTransition()
        }
        let stale = fixture.viewModel.agentSessionLinkOversightRole(tabID: fixture.tabID, expectedSessionID: fixture.endpoint.sessionID)
        XCTAssertEqual(stale.overseeingCount, 0)
        XCTAssertFalse(stale.isOverseen)
        let staleBulk = fixture.viewModel.agentSessionLinkOversightRoles(for: [row])[fixture.tabID]
        XCTAssertEqual(staleBulk?.overseeingCount, 0)
        XCTAssertEqual(staleBulk?.isOverseen, false)
    }

    func testOversightRoleProjectionParityAcrossWorkspacesAndDuplicateRows() async throws {
        let fixture = try await makeFixture()
        let manager = try XCTUnwrap(fixture.viewModel.workspaceManager)
        let otherTabID = UUID()
        // A recovered tab ID with a different session must not shadow its exact owner.
        manager.workspaces.insert(WorkspaceModel(
            name: "Other workspace", repoPaths: [], ephemeralFlag: true,
            composeTabs: [
                ComposeTabState(id: fixture.tabID, name: "Stale duplicate", activeAgentSessionID: UUID()),
                ComposeTabState(id: otherTabID, name: "Other tab")
            ], activeComposeTabID: otherTabID
        ), at: 0)
        let originalWorkspace = manager.activeWorkspace
        manager.activeWorkspace = manager.workspaces[0]
        await fixture.viewModel.test_syncWorkspaceInputsToRuntime()
        let otherSession = await fixture.viewModel.session(for: otherTabID)
        await AgentSessionActor.run {
            otherSession.selectedAgent = .claudeCode
            otherSession.hasLoadedPersistedState = true
        }
        let otherBinding = await fixture.viewModel.test_ensureSessionBoundToTab(otherSession)
        _ = try XCTUnwrap(otherBinding)
        manager.activeWorkspace = originalWorkspace
        await fixture.viewModel.test_syncWorkspaceInputsToRuntime()
        let otherEndpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: otherTabID)
        XCTAssertNotEqual(otherEndpoint.workspaceID, fixture.endpoint.workspaceID)
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 2), to: fixture.endpoint
        )
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: otherEndpoint, outboundCount: 0, inboundCount: 1), to: otherEndpoint
        )
        let rows = [fixture.endpoint, otherEndpoint, fixture.endpoint].map { endpoint in
            AgentModeViewModel.SidebarSession(
                id: endpoint.tabID, tabID: endpoint.tabID, title: "Session", lastUserMessageAt: nil,
                activityDate: Date(timeIntervalSince1970: 100), isPinned: false, sessionID: endpoint.sessionID,
                parentSessionID: nil, depth: 0, isMCPControlled: false
            )
        }
        let roles = fixture.viewModel.agentSessionLinkOversightRoles(for: rows)
        for endpoint in [fixture.endpoint, otherEndpoint] {
            let scalar = fixture.viewModel.agentSessionLinkOversightRole(tabID: endpoint.tabID, expectedSessionID: endpoint.sessionID)
            let bulk = try XCTUnwrap(roles[endpoint.tabID])
            XCTAssertEqual(bulk.overseeingCount, scalar.overseeingCount)
            XCTAssertEqual(bulk.isOverseen, scalar.isOverseen)
        }
        XCTAssertEqual(roles[fixture.tabID]?.overseeingCount, 2)
        XCTAssertEqual(roles[otherTabID]?.isOverseen, true)
    }

    func testEveryProjectionPublicationNotifiesButOnlyRoleChangesAlterRoles() async throws {
        let fixture = try await makeFixture()
        let row = AgentModeViewModel.SidebarSession(
            id: fixture.tabID, tabID: fixture.tabID, title: "Controller", lastUserMessageAt: nil,
            activityDate: Date(timeIntervalSince1970: 100), isPinned: false, sessionID: fixture.endpoint.sessionID,
            parentSessionID: nil, depth: 0, isMCPControlled: false
        )
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 2), to: fixture.endpoint
        )
        var notifications = 0
        let cancellable = NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange, object: fixture.viewModel
        ).sink { _ in notifications += 1 }
        for _ in 0 ..< 5 {
            // New props/link payloads trigger the broad notification, but leave roles unchanged.
            fixture.viewModel.agentSessionLinkPublishProjection(
                props(endpoint: fixture.endpoint, outboundCount: 2), to: fixture.endpoint
            )
        }
        XCTAssertEqual(notifications, 5)
        let unchanged = try XCTUnwrap(fixture.viewModel.agentSessionLinkOversightRoles(for: [row])[fixture.tabID])
        XCTAssertEqual(unchanged.overseeingCount, 2)
        XCTAssertFalse(unchanged.isOverseen)
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 3, inboundCount: 1), to: fixture.endpoint
        )
        let changed = try XCTUnwrap(fixture.viewModel.agentSessionLinkOversightRoles(for: [row])[fixture.tabID])
        XCTAssertEqual(changed.overseeingCount, 3)
        XCTAssertTrue(changed.isOverseen)
        withExtendedLifetime(cancellable) {}
    }

    func testExactRoleAccessorsFailClosedForInboundWrongSessionAndStaleIncarnation() async throws {
        let fixture = try await makeFixture()
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint),
            to: fixture.endpoint
        )
        XCTAssertTrue(fixture.viewModel.agentSessionLinkIsOverseer(
            tabID: fixture.tabID,
            expectedSessionID: fixture.endpoint.sessionID
        ))
        XCTAssertTrue(fixture.viewModel.agentSessionLinkIsOverseer(tabID: fixture.tabID))

        // The exact map key alone is not enough: the stored value must prove it was addressed to
        // the same incarnation. This deliberately bypasses the production publisher, which stamps
        // the key onto the value, to pin the accessor's fail-closed guard.
        fixture.viewModel.monitorPillPropsByEndpoint[fixture.endpoint] = props(endpoint: fixture.endpoint)
        XCTAssertFalse(fixture.viewModel.agentSessionLinkIsOverseer(tabID: fixture.tabID))
        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint),
            to: fixture.endpoint
        )

        XCTAssertFalse(fixture.viewModel.agentSessionLinkIsOverseer(
            tabID: fixture.tabID,
            expectedSessionID: UUID()
        ))

        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 0, inboundCount: 1),
            to: fixture.endpoint
        )
        XCTAssertFalse(fixture.viewModel.agentSessionLinkIsOverseer(tabID: fixture.tabID))

        fixture.viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint),
            to: fixture.endpoint
        )
        await AgentSessionActor.run {
            _ = fixture.session.beginPersistentBindingTransition()
        }
        XCTAssertFalse(
            fixture.viewModel.agentSessionLinkIsOverseer(tabID: fixture.tabID),
            "a rebound incarnation must not inherit the retired endpoint's role"
        )
    }
}

/// Projection storage rebuilds the status-pill snapshot only when the published monitor is stale
/// for the current tab; every changed transaction still posts its single owner-scoped notification.
@MainActor
final class AgentSessionLinkStatusPillSyncScopeTests: XCTestCase {
    private var retainedViewModels: [AgentModeViewModel] = []
    private var retainedWorkspaces: [WorkspaceManagerViewModel] = []

    override func tearDown() {
        retainedViewModels.removeAll()
        retainedWorkspaces.removeAll()
        super.tearDown()
    }

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let tabID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
    }

    private func makeFixture() async throws -> Fixture {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 83,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retainedViewModels.append(viewModel)
        await retainedWorkspaces.append(AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
            on: viewModel,
            tabID: tabID,
            name: "Status pill sync scope"
        ))
        let session = await viewModel.session(for: tabID)
        // Bootstrap presentation requires an existing restored binding.
        let installedBinding = await viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(installedBinding)
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(session.permitsBoundOperationAndSave)
        }
        let fixture = try await Fixture(
            viewModel: viewModel,
            session: session,
            tabID: tabID,
            endpoint: AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        )
        XCTAssertEqual(viewModel.currentTabID, tabID)
        return fixture
    }

    /// An exact endpoint in the same window that is not the current tab.
    private func nonCurrentEndpoint(_ fixture: Fixture) -> DomainAgentSessionLinkEndpointIdentity {
        DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.endpoint.windowID,
            workspaceID: fixture.endpoint.workspaceID,
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 0
        )
    }

    private func props(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        outboundCount: Int = 1
    ) -> AgentMonitorPillProps {
        AgentMonitorPillProps(
            sessionID: endpoint.sessionID,
            outbound: (0 ..< outboundCount).map { index in
                let targetSessionID = UUID()
                return AgentMonitorPillProps.Outbound(
                    linkID: UUID(),
                    generation: UInt64(index + 1),
                    targetSessionID: targetSessionID,
                    targetEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(
                        sessionID: targetSessionID
                    ),
                    displayName: "Target \(index)",
                    providerDisplayName: "Codex CLI",
                    locationLabel: "worktree/\(index)",
                    status: .idle
                )
            },
            inbound: [],
            recentNotices: [],
            canAddReason: nil
        )
    }

    private func observeNotifications(
        _ viewModel: AgentModeViewModel,
        onPost: @escaping () -> Void = {}
    ) -> (AnyCancellable, () -> Int) {
        var count = 0
        let cancellable = NotificationCenter.default.publisher(
            for: .agentSessionLinkOverseerProjectionDidChange,
            object: viewModel
        ).sink { _ in
            count += 1
            onPost()
        }
        return (cancellable, { count })
    }

    func testNonCurrentEndpointChangesSkipStatusPillRebuildButKeepOneNotificationEach() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        viewModel.agentSessionLinkPublishProjection(props(endpoint: fixture.endpoint), to: fixture.endpoint)
        let snapshotBefore = viewModel.ui.statusPills.snapshot
        let revisionBefore = viewModel.ui.statusPills.revision
        let (cancellable, notificationCount) = observeNotifications(viewModel)
        viewModel.test_statusPillsSnapshotBuildCount = 0

        let others = (0 ..< 3).map { _ in nonCurrentEndpoint(fixture) }
        for (index, endpoint) in others.enumerated() {
            viewModel.agentSessionLinkPublishProjection(props(endpoint: endpoint), to: endpoint)
            XCTAssertEqual(notificationCount(), index + 1)
        }
        // A second, different projection for an already stored non-current endpoint is also a
        // changed transaction that must notify without rebuilding.
        viewModel.agentSessionLinkPublishProjection(props(endpoint: others[0], outboundCount: 2), to: others[0])

        XCTAssertEqual(viewModel.test_statusPillsSnapshotBuildCount, 0)
        XCTAssertEqual(notificationCount(), others.count + 1)
        XCTAssertEqual(Set(viewModel.monitorPillPropsByEndpoint.keys), Set(others + [fixture.endpoint]))
        XCTAssertEqual(viewModel.ui.statusPills.snapshot, snapshotBefore)
        XCTAssertEqual(viewModel.ui.statusPills.revision, revisionBefore)
        withExtendedLifetime(cancellable) {}
    }

    func testKeepAliveReadsAddNoWriterResolutionToStatusPillsOrUnrelatedUpdates() async throws {
        let extraScopes = await AgentSessionActor.run {
            (0 ..< 34).map { _ in AgentSessionRuntimeStore.shared.makeScope() }
        }
        defer { withExtendedLifetime(extraScopes) {} }
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let resolutions = OSAllocatedUnfairLock(initialState: 0)
        let scopeVisits = OSAllocatedUnfairLock(initialState: 0)
        await AgentSessionActor.run {
            let store = AgentSessionRuntimeStore.shared
            store.test_onWriterResolution = { resolutions.withLock { $0 += 1 } }
            store.test_onWriterScopeVisit = { scopeVisits.withLock { $0 += 1 } }
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                let store = AgentSessionRuntimeStore.shared
                store.test_onWriterResolution = nil
                store.test_onWriterScopeVisit = nil
            }
        }

        // Existing oversight work: off-main mirror reads require no extra writer resolutions on MainActor.
        XCTAssertEqual(viewModel.currentMonitorPillProps().endpoint, fixture.endpoint)
        let baselineResolutions = resolutions.withLock { $0 }
        XCTAssertLessThanOrEqual(baselineResolutions, 3)
        XCTAssertEqual(scopeVisits.withLock { $0 }, baselineResolutions, "Only the claiming scope should be visited for each resolution")

        resolutions.withLock { $0 = 0 }
        scopeVisits.withLock { $0 = 0 }
        let snapshot = viewModel.makeStatusPillsSnapshot()
        XCTAssertEqual(snapshot.keepAlive?.endpoint, fixture.endpoint)
        XCTAssertEqual(resolutions.withLock { $0 }, baselineResolutions, "The snapshot must share oversight's existing endpoint lookup")
        XCTAssertEqual(scopeVisits.withLock { $0 }, baselineResolutions)
        viewModel.ui.statusPills.update(snapshot)
        viewModel.test_statusPillsSnapshotBuildCount = 0

        resolutions.withLock { $0 = 0 }
        scopeVisits.withLock { $0 = 0 }
        let other = nonCurrentEndpoint(fixture)
        viewModel.agentSessionLinkPublishProjection(props(endpoint: other), to: other)
        XCTAssertEqual(viewModel.test_statusPillsSnapshotBuildCount, 0)
        XCTAssertEqual(viewModel.ui.statusPills.snapshot, snapshot)
        // Unrelated updates must not resolve the Keep-alive writer.
        let unrelatedResolutions = resolutions.withLock { $0 }
        XCTAssertLessThanOrEqual(unrelatedResolutions, 5, "An unrelated update must not resolve the Keep-alive writer")
        XCTAssertEqual(scopeVisits.withLock { $0 }, unrelatedResolutions)
    }

    func testCurrentEndpointChangeRebuildsOnceBeforeItsNotification() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let published = props(endpoint: fixture.endpoint, outboundCount: 2)
        var monitorAtNotification: AgentMonitorPillProps?
        let (cancellable, notificationCount) = observeNotifications(viewModel) {
            monitorAtNotification = viewModel.ui.statusPills.snapshot.monitor
        }
        viewModel.test_statusPillsSnapshotBuildCount = 0

        viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        XCTAssertEqual(viewModel.test_statusPillsSnapshotBuildCount, 1)
        XCTAssertEqual(notificationCount(), 1)
        let stored = viewModel.monitorPillPropsByEndpoint[fixture.endpoint]
        XCTAssertNil(stored?.overseerBootstrapState, "UI-only consent state must not enter bridge storage")
        var expected = stored
        expected?.pendingUpdates = .empty
        expected?.overseerBootstrapState = AgentSessionOverseerBootstrapState(
            sessionIdentity: ObjectIdentifier(fixture.session), provider: .claudeCode, activation: nil
        )
        XCTAssertNotNil(expected)
        XCTAssertEqual(monitorAtNotification, expected)
        XCTAssertEqual(monitorAtNotification?.outbound.count, 2)
        withExtendedLifetime(cancellable) {}
    }

    /// One queued status edge for the observer's first outbound row, as the passive reducer would
    /// publish it after a target transition.
    private func passiveSnapshot(
        observer: DomainAgentSessionLinkEndpointIdentity,
        row: AgentMonitorPillProps.Outbound
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot {
        let reference = DomainAgentSessionLinkReference(linkID: row.linkID, generation: row.generation)
        return AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: observer,
            queueEpoch: UUID(),
            queueRevision: 1,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [
                AgentSessionLinkPassiveStatusNotices.PendingEntry(
                    reference: reference,
                    targetEndpoint: row.targetEndpoint,
                    targetSessionID: row.targetSessionID,
                    displayName: row.displayName,
                    fromStatus: .running,
                    toStatus: .idle,
                    observedAt: Date(timeIntervalSince1970: 0),
                    idleForSend: true,
                    latestVisibleAssistantPreview: "Done.",
                    changeSequence: 1,
                    edgeSequence: 1
                )
            ],
            attentionRequests: [],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: [
                AgentSessionLinkPassiveStatusNotices.AutoWakeLane(
                    reference: reference,
                    targetEndpoint: row.targetEndpoint,
                    targetSessionID: row.targetSessionID,
                    isEffectivelySelected: false
                )
            ]
        )
    }

    /// The pending-updates section is derived from the passive queue, which changes without any link
    /// projection change. Its own publication must refresh the on-screen observer's pill.
    func testPassiveNoticePublishForCurrentObserverRefreshesStatusPills() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }
        let published = props(endpoint: fixture.endpoint)
        let row = try XCTUnwrap(published.outbound.first)
        viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
        viewModel.test_flushPendingUIRefresh()
        let pendingBefore = viewModel.ui.statusPills.snapshot.monitor.pendingUpdates

        let passive = passiveSnapshot(observer: fixture.endpoint, row: row)
        await AgentSessionActor.run {
            viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(
                passive,
                to: fixture.endpoint
            )
        }
        await Task { @MainActor in }.value
        viewModel.test_flushPendingUIRefresh()

        let fresh = viewModel.makeStatusPillsSnapshot()
        XCTAssertEqual(fresh.monitor.pendingUpdates?.updateCount, 1)
        XCTAssertNotEqual(fresh.monitor.pendingUpdates, pendingBefore)
        XCTAssertEqual(viewModel.ui.statusPills.snapshot, fresh)
    }

    /// Before projection-scoped syncing, an unrelated endpoint's projection change incidentally
    /// repaired a stale pending-updates section. The on-screen pill must not depend on that.
    func testPassiveNoticeFreshnessDoesNotDependOnUnrelatedProjectionChanges() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }
        let published = props(endpoint: fixture.endpoint)
        let row = try XCTUnwrap(published.outbound.first)
        viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        let passive = passiveSnapshot(observer: fixture.endpoint, row: row)
        await AgentSessionActor.run {
            viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(
                passive,
                to: fixture.endpoint
            )
        }
        await Task { @MainActor in }.value
        let other = nonCurrentEndpoint(fixture)
        viewModel.agentSessionLinkPublishProjection(props(endpoint: other), to: other)
        viewModel.test_flushPendingUIRefresh()

        XCTAssertEqual(viewModel.ui.statusPills.snapshot.monitor.pendingUpdates?.updateCount, 1)
        XCTAssertEqual(viewModel.ui.statusPills.snapshot, viewModel.makeStatusPillsSnapshot())
    }

    /// The notification contract: whenever projection storage changes, the published monitor is
    /// already current for anyone reading it from the notification — even when an independent
    /// current-tab presentation change (here a queued passive update) is still waiting on its own
    /// coalesced UI refresh.
    func testUnrelatedProjectionNotificationSeesQueuedCurrentObserverUpdate() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }
        let published = props(endpoint: fixture.endpoint)
        let row = try XCTUnwrap(published.outbound.first)
        viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)
        viewModel.test_flushPendingUIRefresh()
        let passive = passiveSnapshot(observer: fixture.endpoint, row: row)
        await AgentSessionActor.run {
            viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(
                passive,
                to: fixture.endpoint
            )
        }
        await Task { @MainActor in }.value
        var observed: (published: AgentMonitorPillProps, live: AgentMonitorPillProps)?
        let (cancellable, notificationCount) = observeNotifications(viewModel) {
            observed = (viewModel.ui.statusPills.snapshot.monitor, viewModel.currentMonitorPillProps())
        }

        let other = nonCurrentEndpoint(fixture)
        viewModel.agentSessionLinkPublishProjection(props(endpoint: other), to: other)

        XCTAssertEqual(notificationCount(), 1)
        let atNotification = try XCTUnwrap(observed)
        XCTAssertEqual(atNotification.live.pendingUpdates?.updateCount, 1)
        XCTAssertEqual(atNotification.published, atNotification.live)
        withExtendedLifetime(cancellable) {}
    }

    /// A rebind makes the tab's current incarnation one with no stored projection yet. A notification
    /// for an unrelated endpoint must not let the pill keep presenting the retired incarnation's rows.
    func testUnrelatedProjectionNotificationAfterRebindDoesNotExposeRetiredIncarnation() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        viewModel.agentSessionLinkPublishProjection(props(endpoint: fixture.endpoint), to: fixture.endpoint)
        viewModel.test_flushPendingUIRefresh()
        await AgentSessionActor.run {
            let generation = fixture.session.beginPersistentBindingTransition()
            XCTAssertNil(fixture.viewModel.test_linkExecution.agentSessionLinkObserverEndpoint(tabID: fixture.tabID))
            fixture.session.finishPersistentBindingTransition(generation: generation)
        }
        let replacement = try await AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: fixture.tabID)
        XCTAssertNotEqual(replacement, fixture.endpoint)
        var observed: (published: AgentMonitorPillProps, live: AgentMonitorPillProps)?
        let (cancellable, _) = observeNotifications(viewModel) {
            observed = (viewModel.ui.statusPills.snapshot.monitor, viewModel.currentMonitorPillProps())
        }

        let other = nonCurrentEndpoint(fixture)
        viewModel.agentSessionLinkPublishProjection(props(endpoint: other), to: other)

        let atNotification = try XCTUnwrap(observed)
        XCTAssertTrue(atNotification.live.outbound.isEmpty)
        XCTAssertEqual(atNotification.published, atNotification.live)
        withExtendedLifetime(cancellable) {}
    }

    func testStatusPillSnapshotStaysCurrentAcrossProjectionAndPolicyMutations() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let other = nonCurrentEndpoint(fixture)
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeOnUpdates = false
        }

        func assertCurrent(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(
                viewModel.ui.statusPills.snapshot,
                viewModel.makeStatusPillsSnapshot(),
                "status pills stale after \(step)",
                file: file,
                line: line
            )
        }

        viewModel.agentSessionLinkPublishProjection(props(endpoint: fixture.endpoint), to: fixture.endpoint)
        assertCurrent("current endpoint publish")
        viewModel.agentSessionLinkPublishProjection(props(endpoint: other), to: other)
        assertCurrent("non-current endpoint publish")
        viewModel.agentSessionLinkPublishProjection(props(endpoint: other, outboundCount: 3), to: other)
        assertCurrent("non-current endpoint republish")
        let masterUpdated = await viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(true, for: fixture.endpoint)
        XCTAssertTrue(masterUpdated)
        assertCurrent("Auto-wake master write")
        let routineUpdated = await viewModel.agentSessionLinkSetRoutineWakeInterval(
            enabled: true,
            seconds: 3600,
            for: fixture.endpoint
        )
        XCTAssertTrue(routineUpdated)
        assertCurrent("routine interval write")
        viewModel.agentSessionLinkApplyPersistencePresentation(
            AgentSessionOversightPersistencePresentation(availability: .ready)
        )
        assertCurrent("persistence presentation")
        viewModel.agentSessionLinkPublishProjection(
            props(endpoint: fixture.endpoint, outboundCount: 2),
            to: fixture.endpoint
        )
        assertCurrent("current endpoint republish")
        viewModel.agentSessionLinkPruneProjections()
        XCTAssertNil(viewModel.monitorPillPropsByEndpoint[other])
        XCTAssertNotNil(viewModel.monitorPillPropsByEndpoint[fixture.endpoint])
        assertCurrent("prune of non-current stale endpoint")
    }

    func testDelegationScopeRuntimePushesPlainValueSnapshotsAndDeduplicates() async throws {
        let clock = Date(timeIntervalSince1970: 2_000_000)
        let catalogChanges = OSAllocatedUnfairLock<[UUID]>(initialState: [])
        let (runtime, presentation) = await AgentSessionActor.run {
            let runtime = DelegationScopeRuntime(
                persistenceMode: .ephemeral,
                now: { clock },
                notifyCatalogChanged: { id in catalogChanges.withLock { $0.append(id) } }
            )
            return (runtime, runtime.presentation)
        }
        await Task { @MainActor in }.value
        var emissions = 0
        let cancellable = presentation.$scopeSnapshot.dropFirst().sink { _ in
            emissions += 1
        }
        defer { cancellable.cancel() }

        XCTAssertEqual(presentation.scopeSnapshot.availability, .ephemeral)
        XCTAssertTrue(presentation.activeLiveScopes(at: clock).isEmpty)

        let requester = UUID()
        let tabID = UUID()
        let target = UUID()
        let request = try await AgentSessionActor.run {
            try runtime.requestScope(
                requesterSessionID: requester,
                requesterTabID: tabID,
                kind: .session(targetSessionID: target),
                capabilities: [.observe, .control],
                guardrails: .init(),
                reason: "Check presentation push",
                idempotencyKey: "pres-1"
            ).get()
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.pendingRequests(forTab: tabID, sessionID: requester).map(\.id), [request.id])
        XCTAssertEqual(presentation.scopeSnapshot.requests[request.id]?.state, .pending)

        let record = try await AgentSessionActor.run {
            try runtime.approve(requestID: request.id, grantAllForSession: true).get()
        }
        await Task { @MainActor in }.value
        XCTAssertTrue(presentation.pendingRequests(forTab: tabID, sessionID: requester).isEmpty)
        XCTAssertEqual(presentation.activeLiveScopes(at: clock).map(\.id), [record.id])
        XCTAssertEqual(presentation.scopeSnapshot.sessionWideApprovals, [requester])
        XCTAssertEqual(catalogChanges.withLock { $0 }, [requester])

        let emissionsBeforeNoop = emissions
        await AgentSessionActor.run {
            runtime.publishScopePresentation()
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(emissions, emissionsBeforeNoop, "Identical scope snapshots must deduplicate")

        await AgentSessionActor.run {
            runtime.revoke(scopeID: record.id)
        }
        await Task { @MainActor in }.value
        XCTAssertTrue(presentation.activeLiveScopes(at: clock).isEmpty)
        XCTAssertTrue(presentation.scopeSnapshot.sessionWideApprovals.isEmpty)
        XCTAssertEqual(presentation.scopeSnapshot.recentScopeEndings.first?.id, record.id)
        XCTAssertEqual(presentation.scopeSnapshot.recentScopeEndings.first?.ending.reason, .userRevoked)
        XCTAssertEqual(presentation.endingGrantee(for: record.id), requester)

        await AgentSessionActor.run {
            runtime.freezeForTermination()
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.scopeSnapshot.availability, .terminating)
        XCTAssertNotNil(presentation.scopeSnapshot.authorityUnavailableReason)
    }

    func testBatchConfirmationCoordinatorPushesConfirmationSnapshotsToPresentation() async throws {
        let clock = Date(timeIntervalSince1970: 2_000_000)
        let (runtime, presentation) = await AgentSessionActor.run {
            let runtime = DelegationScopeRuntime(
                persistenceMode: .ephemeral,
                now: { clock },
                notifyCatalogChanged: { _ in }
            )
            return (runtime, runtime.presentation)
        }
        let grantee = UUID()
        let tabID = UUID()
        let itemA = UUID()
        let itemB = UUID()
        let items = [
            BatchConfirmationItem(sessionID: itemA, title: "Alpha", effect: "Retire"),
            BatchConfirmationItem(sessionID: itemB, title: "Beta", effect: "Retire")
        ]
        let (scope, result) = try await AgentSessionActor.run {
            let request = try runtime.requestScope(
                requesterSessionID: grantee,
                requesterTabID: tabID,
                kind: .allSessions,
                capabilities: [.observe, .organize, .restructure],
                guardrails: .init(),
                reason: "Batch test",
                idempotencyKey: nil
            ).get()
            let scope = try runtime.approve(requestID: request.id).get()
            let result = runtime.confirmations.request(
                scope: scope,
                operation: .monitorRetireLane,
                idempotencyKey: "batch-1",
                granteeTabID: tabID,
                reason: .destructive,
                items: items,
                argumentsDigest: "d1"
            )
            return (scope, result)
        }
        guard case let .created(card) = result else {
            return XCTFail("Expected .created, got \(result)")
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.pendingConfirmations(forTab: tabID, sessionID: grantee).map(\.id), [card.id])

        await AgentSessionActor.run {
            runtime.confirmations.setItem(itemB, ticked: false, confirmationID: card.id)
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.confirmationSnapshot.confirmations[card.id]?.approvedSessionIDs, [itemA])

        await AgentSessionActor.run {
            _ = runtime.confirmations.approve(confirmationID: card.id)
        }
        await Task { @MainActor in }.value
        XCTAssertTrue(presentation.pendingConfirmations(forTab: tabID, sessionID: grantee).isEmpty)
        XCTAssertEqual(presentation.confirmationSnapshot.confirmations[card.id]?.state, .approved)

        let beganApplying = await AgentSessionActor.run {
            runtime.confirmations.beginApplying(confirmationID: card.id)
        }
        XCTAssertTrue(beganApplying)
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.confirmationSnapshot.confirmations[card.id]?.state, .applying)
        await AgentSessionActor.run {
            runtime.confirmations.finishApplying(confirmationID: card.id, succeeded: true)
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.confirmationSnapshot.confirmations[card.id]?.state, .consumed)

        let secondResult = await AgentSessionActor.run {
            runtime.confirmations.request(
                scope: scope,
                operation: .monitorRetireLane,
                idempotencyKey: "batch-2",
                granteeTabID: tabID,
                reason: .destructive,
                items: items,
                argumentsDigest: "d2"
            )
        }
        guard case let .created(secondCard) = secondResult else {
            return XCTFail("Expected .created for second card, got \(secondResult)")
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.pendingConfirmations(forTab: tabID, sessionID: grantee).map(\.id), [secondCard.id])
        await AgentSessionActor.run {
            runtime.confirmations.invalidate(scopeID: scope.id)
        }
        await Task { @MainActor in }.value
        XCTAssertTrue(presentation.pendingConfirmations(forTab: tabID, sessionID: grantee).isEmpty)
        XCTAssertEqual(presentation.confirmationSnapshot.confirmations[secondCard.id]?.state, .invalidated)
    }

    func testBridgePushesLinkPresentationSnapshotsForWarningsCreatorNamesAndFreeze() async {
        let authority = DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: 1,
                processID: 1,
                mode: .app,
                createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        let (bridge, presentation) = await AgentSessionActor.run {
            let scopes = DelegationScopeRuntime(persistenceMode: .ephemeral, notifyCatalogChanged: { _ in })
            let bridge = AgentSessionLinkRuntimeBridge(
                authority: authority,
                toolAdvertisementInvalidator: { _ in },
                delegationScopes: scopes
            )
            XCTAssertTrue(bridge.presentation === scopes.presentation)
            return (bridge, bridge.presentation)
        }
        await Task { @MainActor in }.value
        XCTAssertFalse(presentation.linkSnapshot.isFrozenForTermination)

        await AgentSessionActor.run {
            bridge.reportPersistenceWarning(id: "pres.warn", message: "Unsettled continuity")
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.linkSnapshot.persistencePresentation.warnings.map(\.id), ["pres.warn"])

        await AgentSessionActor.run {
            bridge.dismissPersistenceWarnings(ids: ["pres.warn"])
        }
        await Task { @MainActor in }.value
        XCTAssertTrue(presentation.linkSnapshot.persistencePresentation.warnings.isEmpty)

        let workspaceID = UUID()
        let tabID = UUID()
        let creatorID = UUID()
        await AgentSessionActor.run {
            bridge.settleCreatorNames([
                AgentSessionLinkEndpointCandidate(
                    windowID: 1,
                    workspaceID: workspaceID,
                    tabID: tabID,
                    sessionID: creatorID,
                    persistentBindingGeneration: UUID(),
                    bindingTransitionGeneration: 1,
                    isTopLevel: true,
                    hasLoadedPersistedState: true,
                    bindingTransitionInProgress: false,
                    isClosing: false,
                    isMCPControlled: false,
                    isMCPOriginated: false,
                    roleAllowsOutboundMonitoring: true,
                    displayName: "Initial Lead",
                    providerDisplayName: "Claude Code",
                    locationLabel: nil
                )
            ])
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.linkSnapshot.creatorNames[creatorID], "Initial Lead")
        await AgentSessionActor.run {
            bridge.noteCreatorNameSourceChanged(
                windowID: 1,
                sources: [tabID: AgentSessionCreatorNames.Source(workspaceID: workspaceID, sessionID: creatorID, name: "Lead")]
            )
        }
        await Task { @MainActor in }.value
        XCTAssertEqual(presentation.linkSnapshot.creatorNames[creatorID], "Lead")

        await AgentSessionActor.run {
            bridge.freezeForTermination()
        }
        await Task { @MainActor in }.value
        XCTAssertTrue(presentation.linkSnapshot.isFrozenForTermination)
    }

    func testMCPResidentOverseerValueReadsPublishedPassiveAttentionWithoutBridge() async throws {
        let fixture = try await makeFixture()
        let queueEpoch = UUID()
        let targetEndpoint = AgentSessionLinkIdentityTestSupport.endpoint(sessionID: UUID())
        let reference = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        let attention = AgentSessionLinkPassiveStatusNotices.PendingAttentionRequest(
            occurrence: .init(queueEpoch: queueEpoch, reference: reference, attentionSequence: 1),
            targetEndpoint: targetEndpoint,
            targetSessionID: targetEndpoint.sessionID,
            requestedAt: Date(timeIntervalSince1970: 100),
            displayName: "Worker",
            status: .running
        )
        let snapshot = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: fixture.endpoint,
            queueEpoch: queueEpoch,
            queueRevision: 1,
            linkSetRevision: 1,
            isEnabled: true,
            isDeliverable: true,
            entries: [],
            attentionRequests: [attention],
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: []
        )
        let counts = (idle: 1, running: 0, awaitingUser: 1, unavailable: 0)
        // A mismatched endpoint incarnation must fail closed to 0 rather than borrowing the published queue.
        let staleEndpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.endpoint.windowID,
            workspaceID: fixture.endpoint.workspaceID,
            tabID: fixture.endpoint.tabID,
            sessionID: fixture.endpoint.sessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: fixture.endpoint.bindingTransitionGeneration
        )
        await AgentSessionActor.run {
            fixture.viewModel.test_linkExecution.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: fixture.endpoint)

            let value = AgentModeViewModel.mcpResidentOverseerValue(
                session: fixture.session,
                endpoint: fixture.endpoint,
                counts: counts
            )
            XCTAssertEqual(value.objectValue?["pending_attention"]?.intValue, 1)
            XCTAssertEqual(value.objectValue?["lane_count"]?.intValue, 2)

            let staleValue = AgentModeViewModel.mcpResidentOverseerValue(
                session: fixture.session,
                endpoint: staleEndpoint,
                counts: counts
            )
            XCTAssertEqual(staleValue.objectValue?["pending_attention"]?.intValue, 0)
        }
    }

    func testResolveSidebarTargetCandidateAwaitsBridgeAndMapsAlreadyLinked() async throws {
        WindowStatesManager.shared.attachAgentSessionLinkBridge()
        let fixture = try await makeFixture()
        let published = props(endpoint: fixture.endpoint, outboundCount: 1)
        let existingTargetID = try XCTUnwrap(published.outbound.first?.targetSessionID)
        fixture.viewModel.agentSessionLinkPublishProjection(published, to: fixture.endpoint)

        let alreadyLinked = await fixture.viewModel.resolveSidebarTargetCandidate(
            rawSessionID: existingTargetID.uuidString,
            observerEndpoint: fixture.endpoint
        )
        XCTAssertEqual(alreadyLinked, .success(.alreadyLinked))

        let malformed = await fixture.viewModel.resolveSidebarTargetCandidate(
            rawSessionID: "not-a-uuid",
            observerEndpoint: fixture.endpoint
        )
        guard case .failure = malformed else {
            return XCTFail("Expected malformed target ID to fail, got \(malformed)")
        }
    }
}
