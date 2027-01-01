import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpReminder = rpReminder(variant: .mcp)

	static func rpReminder(variant: WorkflowPromptVariant) -> String {
		workflow(
			.reminder, title: "RepoPrompt Reminder", variant: variant,
			"""
			Use the tools available in this session and follow project instructions. Check the active worktree before acting. A tool’s availability grants no extra permission. After interruption, verify what happened. Never replay a committed or uncertain mutation.

			- In loaded roots prefer `get_file_tree`, `file_search` and targeted `read_file` ranges over shell equivalents. Use `apply_edits` for focused changes and absolute paths with `file_actions`. Use other tools for gaps.
			- Follow the repository’s version-control conventions. `git` provides read-only history, status and diffs. For Oracle review mode, publish the matching diff with `artifacts: true` and include it in the selection.
			- Use `context_builder` for broad discovery. Omit `response_type` for context alone. Before consulting `\(variant.oracleTool)`, check `manage_selection` and supply relevant intent and evidence outside the selected files. Continue a useful conversation with its `chat_id`. Recover past answers with `oracle_chat_log` where available. Avoid paying again to retrieve them.
			- For authorized delegation, use `agent_run` with a suitable role or requested model. Include goals, limits and any exported plan path in `message`. Wait for every child, handle prompts within your authority and verify the result.
			"""
		)
	}
}
