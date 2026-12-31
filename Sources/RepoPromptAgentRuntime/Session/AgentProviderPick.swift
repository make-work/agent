import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// The provider and model a chat should change to.
package struct AgentProviderPick {
    /// Cursor offers effort inside its model menu, so one pick can change both.
    package enum CursorParameter {
        case select(ACPModelParameterSelection)
        case clear(ACPModelParameterIdentity)
    }

    package let agent: AgentProviderKind
    package let modelRaw: String
    package let reasoningEffortRaw: String?
    package let cursorParameter: CursorParameter?

    package init(
        agent: AgentProviderKind, modelRaw: String, reasoningEffortRaw: String? = nil, cursorParameter: CursorParameter? = nil
    ) {
        self.agent = agent
        self.modelRaw = modelRaw
        self.reasoningEffortRaw = reasoningEffortRaw
        self.cursorParameter = cursorParameter
    }
}
