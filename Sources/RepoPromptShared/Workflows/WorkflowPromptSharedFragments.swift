import Foundation

extension RepoPromptWorkflowPrompts {
	/// Only invocations with an argument get a substitution point. Keep routing outside the task.
	static func workflow(_ id: RepoPromptWorkflowID, title: String, variant: WorkflowPromptVariant, _ sections: String...) -> String {
		let descriptor = WorkflowPromptCatalog.descriptor(for: id)
		let description = descriptor.description + (variant == .cli ? " Uses rpce-cli." : "")
		let header = frontmatter(id: id, description: description, variant: variant)
		let request = descriptor.arguments.isEmpty ? "" : "<request>\n$ARGUMENTS\n</request>"
		return ([header, "# \(title)", request, variant.routing] + sections)
			.filter { !$0.isEmpty }
			.joined(separator: "\n\n")
	}

	static let reviewScope = """
	Honor an explicit PR, branch, revision, range, path or focus. Verify the repository, worktree and comparison with the project’s version control. For an unspecified diff, use all uncommitted changes. Check staged, unstaged and relevant untracked files. State the comparison. Ask only if remaining ambiguity would materially change the review. If the intended diff is missing or empty, say so, suggest a likely comparison if you can and stop.
	"""

	static let assignmentGuidance = """
	Keep related work with one agent. Start fresh for independent work, a different specialty or a crowded context. Parallelize only independent changes with disjoint ownership. Name sibling responsibilities and ask agents to flag conflicts before editing.

	Give each agent the outcome, limits, relevant findings, dependencies and proof of completion. Translate user feedback into requirements. Keep private commentary out of briefs. Share plans read-only. Include the path and relevant section in `message`, using the exact `oracle_export_path` for a generated plan. Children can `read_file` but cannot continue your chat. Track progress separately from the user’s plan.
	"""

	static func exportCleanup(_ housekeeping: Housekeeping) -> String {
		guard housekeeping.includesFileCleanup else { return "" }
		return "When authorized, remove only this run’s temporary exports after everyone has finished with them. Use `file_actions` with `action: \"delete\"` and verified absolute paths. Keep deliverables and anything uncertain."
	}

	/// Recovery and supervision apply even when optional cleanup reminders are off.
	static func childGuidance(_ housekeeping: Housekeeping) -> String {
		let recovery = housekeeping.includesSessionCleanup
			? "If control expires, check `agent_manage op=list_sessions` once where available. Resume the existing session if possible. `agent_manage op=cleanup_sessions` deletes saved sessions. Leave it to an authorized administrator after verification and follow-ups. If interrupted, check once. An absent session needs no action. Cleanup never blocks delivery."
			: "If control expires, check the existing session by ID with `agent_run op=poll` where available. Never restart while its state is uncertain."
		return """
		Before a paid call, verify the checkout and any selection or files it needs. Pass the role or requested model as `model_id`. Tell children to leave Oracle calls to the lead unless explicitly assigned. Use `detach: true` for parallel starts.

		`agent_run op=wait` can return when one child finishes, needs input or the wait times out. Handle authorized prompts, escalate the rest and keep waiting for outstanding work. Collect every result. A preview may be truncated.

		After interruption, check the operation, session and worktree. Never replay a committed or uncertain mutation. Retry once only after fixing a confirmed failure. If it recurs, stop and report it. \(recovery)
		"""
	}
}
