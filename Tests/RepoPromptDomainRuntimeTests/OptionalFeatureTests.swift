import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class OptionalFeatureTests: XCTestCase {
    func testWithoutSavedChoicesOnlyNewFeaturesAreOff() {
        let snapshot = OptionalFeatureSnapshot()
        XCTAssertEqual(OptionalFeature.allCases.filter { !snapshot.isOn($0) }, [.mobileRemote, .history, .branchSwitcher])
    }

    func testRevisionChangesOnlyWhenAnAnswerChanges() {
        let initial = OptionalFeatureSnapshot()
        let confirmedDefaults = initial.updated(stored: [.spotlight: true, .azure: true])
        XCTAssertEqual(confirmedDefaults, initial)

        let changed = initial.updated(stored: [.spotlight: false, .mobileRemote: true])
        XCTAssertEqual(changed.revision, initial.revision + 1)
        XCTAssertFalse(changed.isOn(.spotlight))
        XCTAssertTrue(changed.isOn(.mobileRemote))
    }

    func testOnlyToolsOfSwitchedOffFeaturesAreSuppressed() {
        XCTAssertEqual(OptionalFeatureSnapshot().suppressedToolNames, ["history"])
        XCTAssertEqual(OptionalFeatureSnapshot(stored: [.history: true]).suppressedToolNames, [])
        XCTAssertEqual(
            OptionalFeatureSnapshot(stored: [.history: false, .contextBuilder: false]).suppressedToolNames,
            ["history", "context_builder"]
        )
    }

    func testRefusalNamesTheFeatureAndWhereToTurnItOn() throws {
        let snapshot = OptionalFeatureSnapshot(stored: [.history: false, .openRouter: false])
        XCTAssertNil(snapshot.refusal(for: .cursor))
        XCTAssertEqual(
            snapshot.refusal(for: .history),
            "Session history is turned off. Turn it on in Settings → Experimental."
        )

        let refusal = try XCTUnwrap(snapshot.refusal(for: .openRouter))
        XCTAssertEqual(
            refusal,
            "OpenRouter is turned off. Turn it on in Settings → Experimental, or choose another model."
        )
        XCTAssertEqual(AIProviderError.providerDisabled(detail: refusal).localizedDescription, refusal)
    }

    func testAgentsAndModelProvidersShareOneSwitchPerProvider() {
        let pairs: [(AgentProviderKind, AIProviderType)] = [
            (.openCode, .openCode), (.cursor, .cursor), (.devin, .devin), (.grokBuild, .grokBuild),
            (.claudeCode, .claudeCode), (.codexExec, .codex), (.antigravity, .antigravity)
        ]
        for (agent, provider) in pairs {
            XCTAssertEqual(agent.optionalFeature, provider.optionalFeature, agent.rawValue)
        }
        // The Grok HTTP API and the Grok Build agent are separate switches.
        XCTAssertNotEqual(AIProviderType.grok.optionalFeature, AIProviderType.grokBuild.optionalFeature)
        XCTAssertEqual(
            AgentProviderKind.allCases.filter { $0.optionalFeature == .compatibleBackends },
            [.claudeCodeGLM, .kimiCode, .customClaudeCompatible]
        )
        XCTAssertEqual(
            AgentProviderKind.allCases.filter { $0.optionalFeature == nil },
            [.claudeCode, .codexExec, .antigravity]
        )
    }
}
