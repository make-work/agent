import Foundation

/// Tool names and routing for each workflow surface.
public enum WorkflowPromptVariant: Sendable {
    case mcp
    case cli
    case agent

    var oracleTool: String {
        self == .agent ? "ask_oracle" : "oracle_send"
    }

    var routing: String {
        switch self {
        case .agent:
            ""
        case .mcp:
            """
            Verify the target workspace and worktree. If `bind_context` is available, keep a correct binding (`op=status`) or bind with `op=bind` and `working_dirs` as an array of absolute project paths. If no window matches, use `manage_workspaces` where offered to find the project and, when authorized, open it in a new window and bind again. Confirm the target with `get_file_tree type=roots`. Keep selection, Oracle and export calls in the context returned by discovery.
            """
        case .cli:
            """
            Run `rpce-cli -e 'windows'`. Verify the target with `rpce-cli -w <window_id> -e 'tree --type roots'`. Each call is a new connection. `-w` selects the active tab. Pin the intended tab with `--context-id <uuid>` or `-t <tab_id>`. After discovery use its returned context for selection, Oracle and export calls. Use `-e 'describe <tool>'` for the schema and `-e 'call <tool> <json>'` to invoke it. Allow at least 2700 seconds for long planning calls.
            """
        }
    }

    var frontmatterVariantName: String {
        switch self {
        case .cli: "cli"
        case .agent: "agent"
        case .mcp: "mcp"
        }
    }
}
