import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpOracleExport = rpOracleExport(variant: .mcp)

	static func rpOracleExport(variant: WorkflowPromptVariant) -> String {
		workflow(
			.oracleExport, title: "ChatGPT Export", variant: variant,
			"""
			Prepare one local prompt file another model can act on. The request inside it is for the recipient. Don’t solve it, call an Oracle or upload anything unless separately asked. Strip phrases like “export a prompt about” from the task you give the builder and the recipient. Keep the actual question, constraints and desired output.

			## Choose the preset

			- Question (`standard`) for a specific, bounded question.
			- Plan (`plan`) for design, diagnosis, evaluation or an open-ended request. Use this by default.
			- Review (`codeReview`) for a concrete diff. Include the matching changes and available validation evidence.
			""",
			"For Review only — \(reviewScope)",
			"""
			## Prepare and export

			Honor the requested or configured token budget. For broad tasks and reviews use `context_builder` with `response_type: "clarify"`. Give it the underlying task directly. For Review include the literal phrase “code review”, the exact comparison and focus so it gathers the right diff. Use the resulting prompt and selection as supplied unless something is missing, unsafe or off task.

			For a small file-local Question or Plan you can select the relevant files with `manage_selection` and write the task with `prompt op=set` where available. For Review do this only for tiny uncommitted changes when the diff and all changed files clearly fit in full. Check manual selections and prompt text before export. For a manual Review include the actual diff, using `git op=diff, artifacts: true` in Git. Verify it covers the intended comparison.

			Include the context needed to answer independently. Exclude secrets, unrelated files and private discussion. Use `prompt op=export` with the chosen `copy_preset` and a unique `path`. Follow the user’s destination or project conventions, otherwise use a repo-relative path like `prompt-exports/<date>-<time>-<intent>-<topic>.md`. Preserve older exports.

			Check the returned export details against the task and scope. Inspect only what’s needed to resolve a mismatch. Report the returned path, intent, how you gathered context, token count if known and any omissions.
			"""
		)
	}
}
