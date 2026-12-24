import RepoPromptAIContracts

/// A part of the app that can be switched off completely, not only hidden.
/// Raw values are persisted as setting names; do not rename them.
package enum OptionalFeature: String, CaseIterable {
    case mobileRemote
    case contextBuilder
    case spotlight
    case operatorPresence
    case history
    case branchSwitcher
    case openCode
    case cursor
    case devin
    case grokBuild
    case compatibleBackends
    case openRouter
    case customEndpoint
    case azure
    case otherHTTP

    package var name: String {
        switch self {
        case .mobileRemote: "Mobile Remote"
        case .contextBuilder: "Context Builder"
        case .spotlight: "Spotlight search"
        case .operatorPresence: "Operator Presence"
        case .history: "Session history"
        case .branchSwitcher: "Sidebar branch switcher"
        case .openCode: "OpenCode"
        case .cursor: "Cursor"
        case .devin: "Devin"
        case .grokBuild: "Grok Build"
        case .compatibleBackends: "Compatible backend support"
        case .openRouter: "OpenRouter"
        case .customEndpoint: "Custom API"
        case .azure: "Azure OpenAI"
        case .otherHTTP: "Other API provider support"
        }
    }

    /// The Settings tab that holds this feature's switch.
    package var settingsLocation: String {
        switch self {
        case .mobileRemote: "Remote"
        case .contextBuilder, .spotlight, .history, .branchSwitcher: "Experimental"
        case .operatorPresence: "Operator Presence"
        case .openCode, .cursor, .devin, .grokBuild, .compatibleBackends: "CLI Providers"
        case .openRouter: "OpenRouter"
        case .customEndpoint: "Custom API"
        case .azure, .otherHTTP: "API Providers"
        }
    }

    package var isProvider: Bool {
        switch self {
        case .mobileRemote, .contextBuilder, .spotlight, .operatorPresence, .history, .branchSwitcher: false
        case .openCode, .cursor, .devin, .grokBuild, .compatibleBackends,
             .openRouter, .customEndpoint, .azure, .otherHTTP: true
        }
    }

    /// Used when the user has made no choice and, for a provider, nothing shows it is in use.
    package var isOnByDefault: Bool {
        switch self {
        case .contextBuilder, .spotlight, .operatorPresence, .history: true
        case .mobileRemote, .branchSwitcher, .openCode, .cursor, .devin, .grokBuild, .compatibleBackends,
             .openRouter, .customEndpoint, .azure, .otherHTTP: false
        }
    }

    /// Tools that are withdrawn while this feature is off.
    package var toolNames: Set<String> {
        switch self {
        case .contextBuilder: [MCPWindowToolName.contextBuilder]
        case .history: [MCPWindowToolName.history]
        case .mobileRemote, .spotlight, .operatorPresence, .branchSwitcher, .openCode, .cursor, .devin, .grokBuild,
             .compatibleBackends, .openRouter, .customEndpoint, .azure, .otherHTTP: []
        }
    }
}

// Both maps omit `default` so that a new provider must be classified before it compiles.

package extension AIProviderType {
    /// The switch that covers this provider, or `nil` if it is always available.
    var optionalFeature: OptionalFeature? {
        switch self {
        case .anthropic, .openAI, .gemini, .claudeCode, .codex, .antigravity: nil
        case .openCode: .openCode
        case .cursor: .cursor
        case .devin: .devin
        case .grokBuild: .grokBuild
        case .openRouter: .openRouter
        case .customProvider: .customEndpoint
        case .azure: .azure
        case .ollama, .deepseek, .fireworks, .grok, .groq, .zAI: .otherHTTP
        }
    }
}

package extension AgentProviderKind {
    /// The switch that covers this agent, or `nil` if it is always available.
    var optionalFeature: OptionalFeature? {
        switch self {
        case .claudeCode, .codexExec, .antigravity: nil
        case .openCode: .openCode
        case .cursor: .cursor
        case .devin: .devin
        case .grokBuild: .grokBuild
        case .claudeCodeGLM, .kimiCode, .customClaudeCompatible: .compatibleBackends
        }
    }
}

/// Which optional features are on. The revision changes only when an answer changes.
// swiftformat:disable:next redundantSendable
package struct OptionalFeatureSnapshot: Equatable, Sendable {
    package let revision: UInt64
    private let enabled: Set<OptionalFeature>

    package init(stored: [OptionalFeature: Bool] = [:], evidence: [OptionalFeature: Bool] = [:]) {
        self.init(revision: 1, enabled: Self.resolve(stored: stored, evidence: evidence))
    }

    private init(revision: UInt64, enabled: Set<OptionalFeature>) {
        self.revision = revision
        self.enabled = enabled
    }

    package func updated(stored: [OptionalFeature: Bool], evidence: [OptionalFeature: Bool]) -> Self {
        let resolved = Self.resolve(stored: stored, evidence: evidence)
        return resolved == enabled ? self : Self(revision: revision &+ 1, enabled: resolved)
    }

    package func isOn(_ feature: OptionalFeature) -> Bool {
        enabled.contains(feature)
    }

    package var suppressedToolNames: Set<String> {
        OptionalFeature.allCases.filter { !isOn($0) }.reduce(into: []) { $0.formUnion($1.toolNames) }
    }

    /// Why a request for this feature is refused, or `nil` while it is on.
    package func refusal(for feature: OptionalFeature) -> String? {
        guard !isOn(feature) else { return nil }
        let remedy = "\(feature.name) is turned off. Turn it on in Settings → \(feature.settingsLocation)"
        return feature.isProvider ? "\(remedy), or choose another model." : "\(remedy)."
    }

    /// The user's choice wins, then evidence that a provider is in use, then the default.
    private static func resolve(
        stored: [OptionalFeature: Bool],
        evidence: [OptionalFeature: Bool]
    ) -> Set<OptionalFeature> {
        Set(OptionalFeature.allCases.filter { feature in
            stored[feature] ?? (feature.isProvider ? evidence[feature] : nil) ?? feature.isOnByDefault
        })
    }
}
