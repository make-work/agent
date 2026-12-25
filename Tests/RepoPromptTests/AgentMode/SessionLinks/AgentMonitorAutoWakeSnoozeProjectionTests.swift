import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Outbound monitor projection of observer-local Auto-wake policy, and the architecture that keeps
/// it a projection.
///
/// The rows the dashboard renders come from the link authority, but snooze and effective selection
/// live on the exact observer session. This suite pins where the two are joined, that the join reads
/// without mutating, and that the row-action ownership the monitor already had was reused rather
/// than duplicated into a second dispatcher on the way.
@MainActor
final class AgentMonitorAutoWakeSnoozeProjectionTests: XCTestCase {
    private var retained: [AgentModeViewModel] = []
    private var retainedWorkspaces: [WorkspaceManagerViewModel] = []

    override func tearDown() {
        retained.removeAll()
        retainedWorkspaces.removeAll()
        super.tearDown()
    }

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let tabID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let targetSessionID: UUID
        let reference: DomainAgentSessionLinkReference
        let clock: AgentSessionLinkAutoWakeSnoozeTestClock
    }

    private func makeFixture() async throws -> Fixture {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 1,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retained.append(viewModel)
        let manager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(
            on: viewModel,
            tabID: tabID,
            name: "Oversee snooze projection"
        )
        retainedWorkspaces.append(manager)
        let session = await viewModel.session(for: tabID)
        let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
        let snoozeClock = clock.clock
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.hasLoadedPersistedState = true
            // This suite exercises the projection transition from master-off to granular/master-on;
            // keep that baseline explicit now that fresh live sessions default Auto-wake on.
            session.oversight.autoWakeOnUpdates = false
            session.oversight.snoozeClock = snoozeClock
        }
        let boundSessionID = await viewModel.test_ensureSessionBoundToTab(session)
        _ = try XCTUnwrap(
            boundSessionID,
            "expected a durable persistent binding"
        )
        let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        return Fixture(
            viewModel: viewModel,
            session: session,
            tabID: tabID,
            endpoint: endpoint,
            targetSessionID: UUID(),
            reference: DomainAgentSessionLinkReference(linkID: UUID(), generation: 4),
            clock: clock
        )
    }

    private func props(_ fixture: Fixture) -> AgentMonitorPillProps {
        AgentMonitorPillProps(
            sessionID: fixture.endpoint.sessionID,
            outbound: [AgentMonitorPillProps.Outbound(
                linkID: fixture.reference.linkID,
                generation: fixture.reference.generation,
                targetSessionID: fixture.targetSessionID,
                targetEndpoint: AgentSessionLinkIdentityTestSupport.endpoint(
                    sessionID: fixture.targetSessionID
                ),
                displayName: "Build API",
                providerDisplayName: "Codex CLI",
                locationLabel: "worktree/feature",
                status: .idle
            )],
            inbound: [],
            recentNotices: [],
            canAddReason: nil
        )
    }

    /// Installs one record the way the coordinator would, without going through a mutation: this
    /// suite is about the read, not about the policy.
    private func installSnooze(
        _ fixture: Fixture,
        seconds: Int,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin = .user
    ) async {
        let key = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: fixture.endpoint,
            reference: fixture.reference
        )
        let deadline = fixture.clock.instant.advanced(by: .seconds(seconds))
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeSnoozes[key] = AgentSessionLinkAutoWakeSnoozeRecord(
                key: key,
                deadline: deadline,
                origin: origin
            )
        }
    }

    private func publishedRow(_ fixture: Fixture) async throws -> AgentMonitorPillProps.Outbound {
        let rawProps = props(fixture)
        let published = await AgentSessionActor.run {
            _ = fixture.viewModel.test_runtimeHost.w25StoreMonitorProjectionSync(rawProps, for: fixture.endpoint)
            return fixture.viewModel.test_runtimeHost.w25MonitorPropsSync(for: fixture.endpoint)
        }
        let unwrapped = try XCTUnwrap(
            published,
            "the exact incarnation must receive its own projection"
        )
        return try XCTUnwrap(unwrapped.outbound.first)
    }

    // MARK: - Projection

    func testPublishedRowsCarryTheObserversSnoozeAndItsSetter() async throws {
        let fixture = try await makeFixture()
        await installSnooze(fixture, seconds: 540, origin: .agent)

        let row = try await publishedRow(fixture)
        let snooze = try XCTUnwrap(row.autoWakeSnooze)
        XCTAssertEqual(snooze.origin, .agent)
        XCTAssertEqual(snooze.remainingMinutes(now: fixture.clock.wallNow), 9)
        // Derived from wall time plus the monotonic remainder, and quantized, so republishing the
        // same policy produces an equal value rather than repainting the dashboard every pass.
        let republished = try await publishedRow(fixture).autoWakeSnooze
        XCTAssertEqual(row.autoWakeSnooze, republished)
    }

    /// Effective selection is the master setting or this lane's own granular selection, read live.
    func testEffectiveSelectionFollowsTheMasterSettingAndTheGranularSelection() async throws {
        let fixture = try await makeFixture()
        let initialSelected = try await publishedRow(fixture).isAutoWakeEffectivelySelected
        XCTAssertFalse(
            initialSelected,
            "master Auto-wake off plus no granular lane selection leaves the lane unable to admit"
        )

        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeTargetSessionIDs = [fixture.targetSessionID]
        }
        let granularSelected = try await publishedRow(fixture).isAutoWakeEffectivelySelected
        XCTAssertTrue(granularSelected)

        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeTargetSessionIDs = []
            fixture.session.oversight.autoWakeOnUpdates = true
        }
        let masterSelected = try await publishedRow(fixture).isAutoWakeEffectivelySelected
        XCTAssertTrue(
            masterSelected,
            "the master setting covers every lane"
        )
    }

    /// A deselected lane keeps its snooze in the projection, because Clear must stay reachable.
    func testDeselectionHidesNothingAboutAnActiveSnooze() async throws {
        let fixture = try await makeFixture()
        await installSnooze(fixture, seconds: 600)
        let row = try await publishedRow(fixture)
        XCTAssertNotNil(row.autoWakeSnooze)
        XCTAssertFalse(row.isAutoWakeEffectivelySelected)
    }

    /// An elapsed record is inactive for the projection too, and reading it changes nothing.
    func testElapsedRecordProjectsNothingAndTheReadRemovesNothing() async throws {
        let fixture = try await makeFixture()
        await installSnooze(fixture, seconds: 600)
        let activeSnooze = try await publishedRow(fixture).autoWakeSnooze
        XCTAssertNotNil(activeSnooze)

        // Elapsed, but nothing has cleaned it up yet: the delayed-timer state.
        fixture.clock.advanceWithoutFiring(seconds: 601)
        let expiredSnooze = try await publishedRow(fixture).autoWakeSnooze
        XCTAssertNil(
            expiredSnooze,
            "expiry is decided by the deadline, not by whether bookkeeping caught up"
        )
        let state = await AgentSessionActor.run {
            (
                snoozeCount: fixture.session.oversight.autoWakeSnoozes.count,
                snoozeTaskToken: fixture.session.oversight.snoozeTaskToken,
                pendingAutoWake: fixture.session.oversight.pendingAutoWake
            )
        }
        XCTAssertEqual(
            state.snoozeCount,
            1,
            "a projection read must not remove records"
        )
        XCTAssertEqual(
            fixture.clock.registeredSleepCount,
            0,
            "a projection read must not arm a deadline task"
        )
        XCTAssertNil(state.snoozeTaskToken)
        XCTAssertNil(state.pendingAutoWake, "a read must not re-drive the pipeline")
    }

    /// A record filed under another incarnation is never inherited by the one that replaced it.
    func testASupersededIncarnationsRecordIsNotProjected() async throws {
        let fixture = try await makeFixture()
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: fixture.endpoint.windowID,
            workspaceID: fixture.endpoint.workspaceID,
            tabID: fixture.endpoint.tabID,
            sessionID: fixture.endpoint.sessionID,
            persistentBindingGeneration: fixture.endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.endpoint.bindingTransitionGeneration &+ 1
        )
        let key = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: superseded,
            reference: fixture.reference
        )
        let deadline = fixture.clock.instant.advanced(by: .seconds(600))
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeSnoozes[key] = AgentSessionLinkAutoWakeSnoozeRecord(
                key: key,
                deadline: deadline,
                origin: .user
            )
        }
        let snooze = try await publishedRow(fixture).autoWakeSnooze
        XCTAssertNil(snooze)
    }

    /// A superseded link generation is a different lane, so its record never renders on the current
    /// row.
    func testAStaleLinkGenerationIsNotProjectedOntoTheCurrentRow() async throws {
        let fixture = try await makeFixture()
        let stale = DomainAgentSessionLinkReference(
            linkID: fixture.reference.linkID,
            generation: fixture.reference.generation &- 1
        )
        let key = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: fixture.endpoint,
            reference: stale
        )
        let deadline = fixture.clock.instant.advanced(by: .seconds(600))
        await AgentSessionActor.run {
            fixture.session.oversight.autoWakeSnoozes[key] = AgentSessionLinkAutoWakeSnoozeRecord(
                key: key,
                deadline: deadline,
                origin: .user
            )
        }
        let snooze = try await publishedRow(fixture).autoWakeSnooze
        XCTAssertNil(snooze)
    }

    // MARK: - Action ownership
}
