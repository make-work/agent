import Foundation
import RepoPromptSettingsCore

/// Picks the token budget for a run: the analysis budget when a response follows discovery,
/// otherwise the context budget.
enum ContextBuilderBudgetResolver {
    static func resolveMCPBudget(
        wantsResponse: Bool,
        behaviorSettings: ContextBuilderBehaviorSettings
    ) -> Int {
        wantsResponse
            ? behaviorSettings.analysisTokenBudget
            : behaviorSettings.contextTokenBudget
    }
}
