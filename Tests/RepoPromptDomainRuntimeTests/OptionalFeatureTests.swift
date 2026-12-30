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
        let snapshot = OptionalFeatureSnapshot(stored: [.history: false])
        XCTAssertNil(snapshot.refusal(for: .cursor))
        XCTAssertEqual(
            snapshot.refusal(for: .history),
            "Session history is turned off. Turn it on in Settings → Chats."
        )

        let destinations: [OptionalFeature: String] = [
            .openCode: "Providers → Agent CLIs", .cursor: "Providers → Agent CLIs", .devin: "Providers → Agent CLIs", .grokBuild: "Providers → Agent CLIs",
            .codex: "Providers → Agent CLIs",
            .claudeCode: "Providers → Agent CLIs",
            .antigravity: "Providers → Agent CLIs",
            .glmZAI: "Providers → Agent CLIs",
            .kimiCode: "Providers → Agent CLIs",
            .customClaudeCompatible: "Providers → Agent CLIs",
            .openRouter: "Providers → OpenRouter", .customEndpoint: "Providers → Custom API", .azure: "Providers → API keys",
            .otherHTTP: "Providers → API keys → Other API providers"
        ]
        XCTAssertEqual(Set(destinations.keys), Set(OptionalFeature.allCases.filter(\.isProvider)))
        for (feature, page) in destinations {
            let disabled = OptionalFeatureSnapshot(stored: [feature: false])
            let refusal = try XCTUnwrap(disabled.refusal(for: feature))
            XCTAssertEqual(refusal, "\(feature.name) is turned off. Enable it in Settings → \(page) or choose another model.")
            XCTAssertEqual(AIProviderError.providerDisabled(detail: refusal).localizedDescription, refusal)
        }
    }

    func testAgentsAndModelProvidersShareOneSwitchPerProvider() {
        let pairs: [(AgentProviderKind, AIProviderType)] = [
            (.openCode, .openCode), (.cursor, .cursor), (.devin, .devin), (.grokBuild, .grokBuild),
            (.claudeCode, .claudeCode), (.codexExec, .codex), (.antigravity, .antigravity)
        ]
        for (agent, provider) in pairs {
            XCTAssertEqual(agent.optionalFeature, provider.optionalFeature, agent.rawValue)
        }
        for provider in [AIProviderType.ollama, .deepseek, .fireworks, .grok, .groq, .zAI] {
            XCTAssertEqual(provider.optionalFeature, .otherHTTP)
        }
        // The Grok HTTP API and the Grok Build agent are separate switches.
        XCTAssertNotEqual(AIProviderType.grok.optionalFeature, AIProviderType.grokBuild.optionalFeature)
        let switches = AgentProviderKind.allCases.compactMap(\.optionalFeature)
        XCTAssertEqual(Set(switches).count, AgentProviderKind.allCases.count)
    }
}
