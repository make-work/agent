import RepoPromptAIContracts
import RepoPromptShared

/// A part of the app that can be switched off completely, not only hidden.
/// Raw values are persisted as setting names; do not rename them.
package enum OptionalFeature: String, CaseIterable {
    case mobileRemote
    case contextBuilder
    case spotlight
    case operatorPresence
    case agentsMapLiveState
    case history
    case branchSwitcher
    case openCode
    case cursor
    case devin
    case grokBuild
    case codex
    case claudeCode
    case antigravity
    case glmZAI
    case kimiCode
    case customClaudeCompatible
    case openRouter
    case customEndpoint
    case azure
    case otherHTTP

    package static let compatibleConnectors: [Self] = [.glmZAI, .kimiCode, .customClaudeCompatible]

    package var name: String {
        switch self {
        case .mobileRemote: "Mobile Remote"
        case .contextBuilder: "Context Builder"
        case .spotlight: "Spotlight search"
        case .operatorPresence: "Operator Presence"
        case .agentsMapLiveState: "\(AgentsMapDirectSend.displayName) live updates"
        case .history: "Session history"
        case .branchSwitcher: "Sidebar branch switcher"
        case .openCode: "OpenCode"
        case .cursor: "Cursor"
        case .devin: "Devin"
        case .grokBuild: "Grok Build"
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        case .antigravity: "Antigravity"
        case .glmZAI: "Z.ai"
        case .kimiCode: "Kimi Code"
        case .customClaudeCompatible: "Custom"
        case .openRouter: "OpenRouter"
        case .customEndpoint: "Custom API"
        case .azure: "Azure OpenAI"
        case .otherHTTP: "Other API provider support"
        }
    }

    package var isAgentConnector: Bool {
        switch self {
        case .codex, .claudeCode, .antigravity, .openCode, .cursor, .devin, .grokBuild, .glmZAI, .kimiCode, .customClaudeCompatible: true
        default: false
        }
    }

    package var isProvider: Bool {
        switch self {
        case .mobileRemote, .contextBuilder, .spotlight, .operatorPresence, .agentsMapLiveState, .history, .branchSwitcher: false
        case .openCode, .cursor, .devin, .grokBuild, .codex, .claudeCode, .antigravity, .glmZAI, .kimiCode, .customClaudeCompatible, .openRouter, .customEndpoint, .azure, .otherHTTP: true
        }
    }

    fileprivate var settingsPage: String {
        switch self {
        case .openCode, .cursor, .devin, .grokBuild: "Providers → Agent CLIs"
        case .codex, .claudeCode, .antigravity, .glmZAI, .kimiCode, .customClaudeCompatible: "Providers → Agent CLIs"
        case .openRouter: "Providers → OpenRouter"
        case .customEndpoint: "Providers → Custom API"
        case .azure: "Providers → API keys"
        case .otherHTTP: "Providers → API keys → Other API providers"
        case .mobileRemote: "Remote Access"
        case .contextBuilder: "Context Builder"
        case .spotlight, .history: "Chats"
        case .operatorPresence: "My Presence"
        case .agentsMapLiveState: AgentsMapDirectSend.displayName
        case .branchSwitcher: "Appearance"
        }
    }

    /// Used when no choice is saved. An existing profile keeps every provider this way; a new
    /// profile opts out of non-bundled providers.
    package var isOnByDefault: Bool {
        switch self {
        case .mobileRemote, .history, .branchSwitcher: false
        case .contextBuilder, .spotlight, .operatorPresence, .agentsMapLiveState, .openCode, .cursor, .devin, .grokBuild,
             .codex, .claudeCode, .antigravity, .glmZAI, .kimiCode, .customClaudeCompatible, .openRouter, .customEndpoint, .azure, .otherHTTP: true
        }
    }

    /// Tools that are withdrawn while this feature is off.
    package var toolNames: Set<String> {
        switch self {
        case .contextBuilder: [MCPWindowToolName.contextBuilder]
        case .history: [MCPWindowToolName.history]
        case .mobileRemote, .spotlight, .operatorPresence, .agentsMapLiveState, .branchSwitcher, .openCode, .cursor, .devin, .grokBuild,
             .codex, .claudeCode, .antigravity, .glmZAI, .kimiCode, .customClaudeCompatible, .openRouter, .customEndpoint, .azure, .otherHTTP: []
        }
    }
}

// Both maps omit `default` so that a new provider must be classified before it compiles.

package extension AIProviderType {
    /// The switch that covers this provider, or `nil` if it is always available.
    var optionalFeature: OptionalFeature? {
        switch self {
        case .anthropic, .openAI, .gemini: nil
        case .codex: .codex
        case .claudeCode: .claudeCode
        case .antigravity: .antigravity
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
        case .codexExec: .codex
        case .claudeCode: .claudeCode
        case .antigravity: .antigravity
        case .openCode: .openCode
        case .cursor: .cursor
        case .devin: .devin
        case .grokBuild: .grokBuild
        case .claudeCodeGLM: .glmZAI
        case .kimiCode: .kimiCode
        case .customClaudeCompatible: .customClaudeCompatible
        }
    }
}

/// Which optional features are on. The revision changes only when an answer changes.
// swiftformat:disable:next redundantSendable
package struct OptionalFeatureSnapshot: Equatable, Sendable {
    package let revision: UInt64
    /// Remember a Map off/on cycle even when no control request observed the disabled state.
    package let mapGeneration: UInt64
    private let enabled: Set<OptionalFeature>

    package init(stored: [OptionalFeature: Bool] = [:]) {
        self.init(revision: 1, mapGeneration: 0, enabled: Self.resolve(stored))
    }

    private init(revision: UInt64, mapGeneration: UInt64, enabled: Set<OptionalFeature>) {
        self.revision = revision
        self.mapGeneration = mapGeneration
        self.enabled = enabled
    }

    package func updated(stored: [OptionalFeature: Bool]) -> Self {
        let resolved = Self.resolve(stored)
        guard resolved != enabled else { return self }
        let mapChanged = resolved.contains(.agentsMapLiveState) != isOn(.agentsMapLiveState)
        return Self(revision: revision &+ 1, mapGeneration: mapChanged ? mapGeneration &+ 1 : mapGeneration, enabled: resolved)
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
        if !feature.isProvider {
            return "\(feature.name) is turned off. Turn it on in Settings → \(feature.settingsPage)."
        }
        return "\(feature.name) is turned off. Enable it in Settings → \(feature.settingsPage) or choose another model."
    }

    private static func resolve(_ stored: [OptionalFeature: Bool]) -> Set<OptionalFeature> {
        Set(OptionalFeature.allCases.filter { stored[$0] ?? $0.isOnByDefault })
    }
}
