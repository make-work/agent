import Foundation

public enum RepoPromptWorkflowID: String, CaseIterable, Sendable {
    case build
    case investigate
    case deepPlan
    case reminder
    case oracleExport
    case review
    case refactor
    case orchestrate
    case optimize

    public var commandName: String {
        MCPFilesystemIdentity.current.workflowCommandPrefix + commandStem
    }

    private var commandStem: String {
        switch self {
        case .build: "build"
        case .investigate: "investigate"
        case .deepPlan: "deep-plan"
        case .reminder: "reminder"
        case .oracleExport: "oracle-export"
        case .review: "review"
        case .refactor: "refactor"
        case .orchestrate: "orchestrate"
        case .optimize: "optimize"
        }
    }

    public static let mcpPromptOrder: [RepoPromptWorkflowID] = [
        .build,
        .investigate,
        .deepPlan,
        .reminder,
        .oracleExport,
        .review,
        .refactor,
        .orchestrate,
        .optimize
    ]

    public static let installOrder: [RepoPromptWorkflowID] = [
        .investigate,
        .build,
        .reminder,
        .oracleExport,
        .review,
        .refactor,
        .orchestrate,
        .optimize,
        .deepPlan
    ]
}
