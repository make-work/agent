import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Routing contract for the eager live-session teardown hook.
///
/// The hook fires from `sessions.didSet`, which covers tab close, stash, delete, and MCP control
/// teardown. What it may *say* is the security-relevant part: a session UUID can be live in more than
/// one window at once, so a removed tab may only ever invalidate its own `(window, tab)` incarnation.
@MainActor
final class AgentSessionLinkLifecycleInvalidationTests: XCTestCase {
    private var retained: [AgentModeViewModel] = []
    private var retainedManagers: [WorkspaceManagerViewModel] = []
    private var previousSink: ((Int, UUID, DomainAgentSessionLinkRevocationReason) -> Void)?

    override func setUp() async throws {
        try await super.setUp()
        previousSink = await AgentSessionActor.run {
            AgentSessionLinkInvalidationSink.invalidateBinding
        }
    }

    override func tearDown() async throws {
        // The sink is process-wide; leaving a test recorder installed would leak into every later
        // suite that tears a compose tab down.
        let sinkToRestore = previousSink
        await AgentSessionActor.run {
            AgentSessionLinkInvalidationSink.invalidateBinding = sinkToRestore
        }
        retained.removeAll()
        retainedManagers.removeAll()
        try await super.tearDown()
    }

    private struct Recorded: Equatable, Sendable {
        let windowID: Int
        let tabID: UUID
        let reason: DomainAgentSessionLinkRevocationReason
    }

    @AgentSessionActor
    private final class RecordedLog {
        var events: [Recorded] = []
    }

    private func makeViewModel(tabID: UUID) async throws -> (AgentModeViewModel, UUID) {
        let viewModel = AgentModeViewModel(
            testWindowID: 41,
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
            name: "Oversee lifecycle"
        )
        retainedManagers.append(manager)
        let session = await viewModel.session(for: tabID)
        await AgentSessionActor.run {
            session.hasLoadedPersistedState = true
        }
        let boundSessionID = await viewModel.test_ensureSessionBoundToTab(session)
        let sessionID = try XCTUnwrap(
            boundSessionID,
            "expected a durable persistent binding"
        )
        return (viewModel, sessionID)
    }

    /// Regression: a closed tab invalidates exactly its own incarnation, addressed by window and tab.
    ///
    /// This used to call a session-UUID-scoped `sessionEnded`, which the bridge forwarded to
    /// `invalidateSession` — revoking every process-wide incarnation of that UUID, including grants a
    /// different window still legitimately held.
    func testTabRemovalInvalidatesOnlyItsOwnWindowAndTabIncarnation() async throws {
        let log = await AgentSessionActor.run { () -> RecordedLog in
            let log = RecordedLog()
            AgentSessionLinkInvalidationSink.invalidateBinding = { windowID, tabID, reason in
                log.events.append(Recorded(windowID: windowID, tabID: tabID, reason: reason))
            }
            return log
        }

        let tabID = UUID()
        let (viewModel, _) = try await makeViewModel(tabID: tabID)
        await AgentSessionActor.run {
            log.events.removeAll()
        }

        viewModel.test_removeSession(tabID: tabID)
        try await AsyncTestWait.waitUntil("tab removal invalidation") {
            await AgentSessionActor.run {
                viewModel.test_session(for: tabID) == nil && !log.events.isEmpty
            }
        }

        let recorded = await AgentSessionActor.run { log.events }
        XCTAssertEqual(
            recorded,
            [Recorded(windowID: viewModel.windowID, tabID: tabID, reason: .tabClosed)],
            "teardown must name the exact (window, tab) incarnation, never a session UUID"
        )
    }

    /// A tab that never held a durable binding has no incarnation to invalidate.
    func testRemovingAnUnboundTabInvalidatesNothing() async throws {
        let log = await AgentSessionActor.run { () -> RecordedLog in
            let log = RecordedLog()
            AgentSessionLinkInvalidationSink.invalidateBinding = { windowID, tabID, reason in
                log.events.append(Recorded(windowID: windowID, tabID: tabID, reason: reason))
            }
            return log
        }

        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 42,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        retained.append(viewModel)
        await viewModel.test_ensureRuntimeBootstrapped()
        _ = await viewModel.session(for: tabID)
        await AgentSessionActor.run {
            log.events.removeAll()
        }

        viewModel.test_removeSession(tabID: tabID)
        try await AsyncTestWait.waitUntil("unbound tab removal drained") {
            await AgentSessionActor.run {
                viewModel.test_session(for: tabID) == nil
            }
        }

        let recorded = await AgentSessionActor.run { log.events }
        XCTAssertTrue(recorded.isEmpty, "an unbound tab was never an oversight endpoint")
    }
}
