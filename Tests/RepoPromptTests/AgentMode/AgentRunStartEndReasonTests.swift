import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentRunStartEndReasonTests: XCTestCase {
    private func makeBoundSession() throws -> (AgentSessionLinkRunnerHarness, AgentTabSession) {
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        return try (harness, harness.makeBoundSession(agent: .claudeCode))
    }

    func testEachRefusalReportsItsOwnReason() async throws {
        let expected: [(change: String, reason: AgentRunStartEndReason?)] = [
            ("task", .taskCancelled), ("owner", .chatOwnerChanged), ("startup", .sendWithdrawn), ("fence", .sendWithdrawn),
            ("resources", .hostResourcesChanged), ("workspace", .workspaceChanged), ("input", .inputChanged),
            ("provider", .providerSetupChanged), ("stop", nil)
        ]
        for (change, reason) in expected {
            let (harness, session) = try makeBoundSession()
            let source = AgentSessionProviderInputRuntime.WorkspaceSource(
                store: WorkspaceFileContextStore(codemapGraphIndexBuildLaunchPolicyForTesting: .disabled), lookupSource: nil,
                validation: .captured(isCurrent: { true }, validate: { change != "input" })
            )
            let launch = try AgentProviderLaunchInput(
                origin: harness.startCommand(for: session), workspace: harness.workspace, bindings: [],
                resourcesAreCurrent: { change != "resources" }, validateResources: { change != "workspace" },
                inputSources: [source]
            ).retainingDispatchAuthority(AgentDispatchFence { change != "fence" }, observation: nil)
            if change == "owner" { harness.host.runtimeSessionStore.replaceSessions([:]) }
            if change == "stop" { session.stopState.invalidateScheduledStarts() }

            let check = Task {
                if change == "task" { withUnsafeCurrentTask { $0?.cancel() } }
                return await launch.endReason(for: session, allowsStartup: change != "startup")
            }
            let actual = await check.value
            XCTAssertEqual(actual, reason, change)
        }
    }

    func testPresenceAnnouncementEndsQuietly() async throws {
        let (harness, session) = try makeBoundSession()
        let launch = try AgentProviderLaunchInput(
            origin: harness.startCommand(for: session), workspace: harness.workspace, bindings: [],
            resourcesAreCurrent: { true }, validateResources: { false }
        )
        let shown = await launch.recordEndedStart(for: session, runID: nil)
        XCTAssertEqual(shown, AgentRunStartEndReason.workspaceChanged.message)
        let quiet = await launch
            .retainingDispatchAuthority(AgentDispatchFence(isOperatorAnnouncement: true) { true }, observation: nil)
            .recordEndedStart(for: session, runID: nil)
        XCTAssertNil(quiet)
    }

    func testEveryReasonCanBeReadBackFromItsMessage() {
        for reason in AgentRunStartEndReason.allCases {
            XCTAssertEqual(AgentRunStartEndReason(message: reason.message), reason)
        }
        XCTAssertNil(AgentRunStartEndReason(message: "Some other error"))
    }

    func testLogLineCarriesTheReasonAndOnlyHashedIDs() {
        let sessionID = UUID()
        let runID = UUID()
        let line = AgentSessionLinkCatalogDiagnostics.runStartEnded(
            .workspaceChanged, sessionID: sessionID, runID: runID, elapsed: .milliseconds(1500)
        )
        XCTAssertTrue(line.hasPrefix("event=run-start-ended reason=workspace-changed session="), line)
        XCTAssertTrue(line.hasSuffix(" elapsedMs=1500"), line)
        XCTAssertFalse(line.contains(sessionID.uuidString) || line.contains(runID.uuidString), line)
    }
}
