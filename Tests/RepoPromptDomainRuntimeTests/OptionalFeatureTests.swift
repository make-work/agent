import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class OptionalFeatureTests: XCTestCase {
    func testUntouchedProfileStartsOnlyTheAgreedFeatures() {
        let snapshot = OptionalFeatureSnapshot()
        let on = Set(OptionalFeature.allCases.filter { snapshot.isOn($0) })
        XCTAssertEqual(on, [.contextBuilder, .spotlight, .operatorPresence, .history])
    }

    func testStoredChoiceBeatsEvidenceAndEvidenceBeatsDefault() {
        let snapshot = OptionalFeatureSnapshot(
            stored: [.openCode: false, .cursor: true],
            evidence: [.openCode: true, .cursor: false, .devin: true]
        )
        XCTAssertFalse(snapshot.isOn(.openCode))
        XCTAssertTrue(snapshot.isOn(.cursor))
        XCTAssertTrue(snapshot.isOn(.devin))
        XCTAssertFalse(snapshot.isOn(.grokBuild))
    }

    func testEvidenceNeverChangesCoreFeatures() {
        let snapshot = OptionalFeatureSnapshot(evidence: [.mobileRemote: true, .spotlight: false])
        XCTAssertFalse(snapshot.isOn(.mobileRemote))
        XCTAssertTrue(snapshot.isOn(.spotlight))
    }

    func testRevisionChangesOnlyWhenAnAnswerChanges() {
        let initial = OptionalFeatureSnapshot()
        let confirmedDefaults = initial.updated(stored: [.spotlight: true, .azure: false], evidence: [:])
        XCTAssertEqual(confirmedDefaults, initial)

        let changed = initial.updated(stored: [.spotlight: false], evidence: [.azure: true])
        XCTAssertEqual(changed.revision, initial.revision + 1)
        XCTAssertFalse(changed.isOn(.spotlight))
        XCTAssertTrue(changed.isOn(.azure))
    }

    func testOnlyToolsOfSwitchedOffFeaturesAreSuppressed() {
        XCTAssertEqual(OptionalFeatureSnapshot().suppressedToolNames, [])
        XCTAssertEqual(OptionalFeatureSnapshot(stored: [.history: false]).suppressedToolNames, ["history"])
        XCTAssertEqual(
            OptionalFeatureSnapshot(stored: [.history: false, .contextBuilder: false]).suppressedToolNames,
            ["history", "context_builder"]
        )
    }

    func testRefusalNamesTheFeatureAndWhereToTurnItOn() throws {
        let snapshot = OptionalFeatureSnapshot(stored: [.history: false, .cursor: true])
        XCTAssertNil(snapshot.refusal(for: .cursor))
        XCTAssertEqual(
            snapshot.refusal(for: .history),
            "Session history is turned off. Turn it on in Settings → Experimental."
        )

        let refusal = try XCTUnwrap(snapshot.refusal(for: .openRouter))
        XCTAssertEqual(
            refusal,
            "OpenRouter is turned off. Turn it on in Settings → OpenRouter, or choose another model."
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
