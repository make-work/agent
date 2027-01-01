import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpBuild = rpBuild(variant: .mcp)

	/// Also embedded in the app’s Builder copy preset, which supplies its own introduction.
	public static let rpBuildCore = [WorkflowPromptVariant.mcp.routing, rpBuildCore(variant: .mcp)]
		.joined(separator: "\n\n")

	static func rpBuildCore(variant: WorkflowPromptVariant) -> String {
		"""
		Implement the requested change yourself and verify the result. Follow project instructions and settled decisions. Ask before crossing an approval boundary or making a consequential choice the user hasn’t delegated.

		## Plan from the code

		Check the target checkout and existing changes. Identify the code that owns the behavior, its callers and the checks that would prove the change. Proceed from a sound current plan or, for a clear local change, a brief outline.

		Otherwise use `context_builder` with `response_type: "plan"`. Give it the goal, constraints, relevant evidence and open questions. If no planning model is available, omit `response_type` and plan from the returned context. Check the plan against the source. Resolve factual gaps with targeted searches and reads.

		When a design question remains, use `\(variant.oracleTool)` with the returned `chat_id` if available. Include new evidence and check that the selection covers the question. Use `manage_selection` to add missing context without discarding useful files.

		## Deliver

		Make focused edits with `apply_edits`. For a new file, use `rewrite` with `on_missing: "create"` after checking the path is unused. Preserve unrelated changes. Update affected callers, tests and documentation as needed.

		Inspect the resulting diff, exercise the changed behavior and complete required checks and review. Report what changed, how you verified it and any remaining risk or blocked check.
		"""
	}

	static func rpBuild(variant: WorkflowPromptVariant) -> String {
		workflow(.build, title: "Plan & Build", variant: variant, rpBuildCore(variant: variant))
	}
}
