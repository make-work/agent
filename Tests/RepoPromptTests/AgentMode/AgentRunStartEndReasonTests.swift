import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptWorkspaceContext
import XCTest

@AgentSessionActor
final class AgentRunStartEndReasonTests: XCTestCase {
    private func makeBoundSession() async throws -> (AgentSessionLinkRunnerHarness, AgentTabSession) {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        return try await (harness, harness.makeBoundSession(agent: .claudeCode))
    }

    func testEachRefusalReportsItsOwnReason() async throws {
        let expected: [(change: String, reason: AgentRunStartEndReason?)] = [
            ("task", .taskCancelled), ("owner", .chatOwnerChanged), ("startup", .sendWithdrawn), ("fence", .sendWithdrawn),
            ("resources", .hostResourcesChanged), ("workspace", .workspaceChanged), ("input", .inputChanged),
            ("provider", .providerSetupChanged), ("stop", nil),
            ("stop during the workspace check", nil), ("stop during the input check", nil)
        ]
        for (change, reason) in expected {
            let (harness, session) = try await makeBoundSession()
            let source = AgentSessionProviderInputRuntime.WorkspaceSource(
                store: WorkspaceFileContextStore(), lookupSource: nil,
                validation: .captured(isCurrent: { true }, validate: {
                    guard change == "stop during the input check" else { return change != "input" }
                    session.stopState.invalidateScheduledStarts()
                    return false
                })
            )
            let launch = try AgentProviderLaunchInput(
                origin: harness.startCommand(for: session), workspace: harness.workspace, bindings: [],
                resourcesAreCurrent: { change != "resources" }, validateResources: {
                    guard change == "stop during the workspace check" else { return change != "workspace" }
                    session.stopState.invalidateScheduledStarts()
                    return false
                },
                inputSources: [source]
            ).retainingDispatchAuthority(AgentDispatchFence { change != "fence" }, observation: nil)
            if change == "owner" { harness.host.test_runtimeScope.replaceSessions([:]) }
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
        let (harness, session) = try await makeBoundSession()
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

    /// A wake waiting on the same chat must not hide why the user's own send was refused.
    func testOnlyTheAutoWakesOwnStartEndsQuietly() async throws {
        let (harness, session) = try await makeBoundSession()
        let command = try harness.startCommand(for: session)
        session.oversight.pendingAutoWake = .init(
            wakeID: UUID(),
            observerEndpoint: .init(
                windowID: 1, workspaceID: command.identity.workspaceID, tabID: session.tabID,
                sessionID: command.identity.sessionID, persistentBindingGeneration: nil, bindingTransitionGeneration: 0
            ),
            queueEpoch: nil, queueRevision: 0, wakeFingerprint: nil, admissionBasis: .manual,
            attemptedFingerprint: nil, physicalOutcome: .notAttempted, phase: .preparingDispatch, task: nil
        )
        let launch = try AgentProviderLaunchInput(
            origin: command, workspace: harness.workspace, bindings: [],
            resourcesAreCurrent: { true }, validateResources: { false }
        )
        let userSend = await launch.recordEndedStart(for: session, runID: nil)
        XCTAssertEqual(userSend, AgentRunStartEndReason.workspaceChanged.message)
        let wake = await launch.retainingDispatchAuthority(nil, observation: nil, isAutoWake: true)
            .recordEndedStart(for: session, runID: nil)
        XCTAssertNil(wake)
    }

    nonisolated func testEveryReasonCanBeReadBackFromItsMessage() {
        for reason in AgentRunStartEndReason.allCases {
            XCTAssertEqual(AgentRunStartEndReason(message: reason.message), reason)
        }
        XCTAssertNil(AgentRunStartEndReason(message: "Some other error"))
    }

    nonisolated func testLogLineCarriesTheReasonAndOnlyHashedIDs() {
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
