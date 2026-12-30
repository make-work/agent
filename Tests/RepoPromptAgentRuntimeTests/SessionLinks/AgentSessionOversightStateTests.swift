import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionOversightStateTests: XCTestCase {
    func testClaudeContextAutoWakeHoldBlocksMatchingProviderAndConversation() {
        let hold = ClaudeContextAutoWakeHold(
            provider: .claudeCode,
            failure: ClaudeTurnSizeFailure(
                kind: .inputContextRejected,
                source: .apiError,
                conversationID: "conv-1"
            ),
            conversationID: "conv-1"
        )
        XCTAssertTrue(hold.blocks(provider: .claudeCode, conversationID: "conv-1"))
        XCTAssertTrue(hold.blocks(provider: .claudeCode, conversationID: nil))
        XCTAssertFalse(hold.blocks(provider: .claudeCode, conversationID: "conv-2"))
        XCTAssertFalse(hold.blocks(provider: .codexExec, conversationID: "conv-1"))
    }

    func testOversightStateRetireSnoozeClearsRecordsAndLastDispatch() {
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        let now = ContinuousClock.now
        var state = AgentSessionOversightState()
        state.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: endpoint,
            instant: now
        )
        XCTAssertNotNil(state.routineWakeIntervalDeadline(observerEndpoint: endpoint))
        state.retireSnoozeState()
        XCTAssertNil(state.lastOversightWakeDispatch)
        XCTAssertNil(state.routineWakeIntervalDeadline(observerEndpoint: endpoint))
    }

    func testUnloadedSessionBootstrapRefusalIsTransient() {
        XCTAssertFalse(AgentSessionOverseerBootstrapRefusal.classify(candidate: nil).isPermanent)
    }

    func testWorkerSessionBootstrapRefusalsArePermanentWithTheLaneStamp() {
        for worker in ["none", "child", "mcp-controlled", "mcp-originated", "explore"] {
            let candidate = AgentSessionLinkEndpointCandidate(
                windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1,
                isTopLevel: worker != "child", hasLoadedPersistedState: true,
                bindingTransitionInProgress: false, isClosing: false,
                isMCPControlled: worker == "mcp-controlled", isMCPOriginated: worker == "mcp-originated",
                roleAllowsOutboundMonitoring: worker != "explore",
                displayName: nil, providerDisplayName: nil, locationLabel: nil,
                createdByOverseerSessionID: UUID()
            )
            XCTAssertEqual(
                AgentSessionOverseerBootstrapRefusal.classify(candidate: candidate).isPermanent,
                worker != "none", worker
            )
        }
    }
}
