import Foundation

extension RepoPromptWorkflowPrompts {
    // MARK: - CLI Variants (convenience accessors)

    /// CLI variant of rp-investigate - uses rpce-cli commands instead of MCP tools.
    static var rpInvestigateCLI: String {
        rpInvestigate(variant: .cli)
    }

    /// CLI variant of rp-deep-plan - uses rpce-cli commands instead of MCP tools.
    static var rpDeepPlanCLI: String {
        rpDeepPlan(variant: .cli)
    }

    /// CLI variant of rp-build - uses rpce-cli commands instead of MCP tools.
    static var rpBuildCLI: String {
        rpBuild(variant: .cli)
    }

    /// CLI variant of rp-orchestrate - uses rpce-cli commands instead of MCP tools.
    static var rpOrchestrateCLI: String {
        rpOrchestrate(variant: .cli)
    }

    /// CLI variant of rp-optimize - uses rpce-cli commands instead of MCP tools.
    static var rpOptimizeCLI: String {
        rpOptimize(variant: .cli)
    }

    static var rpReviewCLI: String {
        rpReview(variant: .cli)
    }

    static var rpRefactorCLI: String {
        rpRefactor(variant: .cli)
    }

    static var rpOracleExportCLI: String {
        rpOracleExport(variant: .cli)
    }

    static var rpReminderCLI: String {
        rpReminder(variant: .cli)
    }

    // MARK: - Agent Variants (convenience accessors)

    static var rpBuildAgent: String {
        rpBuild(variant: .agent)
    }

    static var rpReviewAgent: String {
        rpReview(variant: .agent)
    }

    static var rpRefactorAgent: String {
        rpRefactorAgent(includeSessionCleanupGuidance: true)
    }

    static func rpRefactorAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpRefactor(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    static var rpInvestigateAgent: String {
        rpInvestigateAgent(includeSessionCleanupGuidance: true)
    }

    static func rpInvestigateAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpInvestigate(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    static var rpDeepPlanAgent: String {
        rpDeepPlanAgent(includeSessionCleanupGuidance: true)
    }

    static func rpDeepPlanAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpDeepPlan(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    static var rpOracleExportAgent: String {
        rpOracleExport(variant: .agent)
    }

    static var rpOrchestrateAgent: String {
        rpOrchestrateAgent(includeSessionCleanupGuidance: true)
    }

    static func rpOrchestrateAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpOrchestrate(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }

    static var rpOptimizeAgent: String {
        rpOptimizeAgent(includeSessionCleanupGuidance: true)
    }

    static func rpOptimizeAgent(includeSessionCleanupGuidance: Bool) -> String {
        rpOptimize(variant: .agent, housekeeping: .init(enabled: includeSessionCleanupGuidance))
    }
}
