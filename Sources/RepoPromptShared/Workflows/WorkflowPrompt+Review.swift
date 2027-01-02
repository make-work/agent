import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpReview = rpReview(variant: .mcp)

	static func rpReview(variant: WorkflowPromptVariant) -> String {
		workflow(
			.review, title: "Review", variant: variant,
			"""
			Find material problems in the requested change. Follow the project’s review rules. Stay read-only unless the user also authorized fixes. For a proposal, assess the stated design against the existing code and label the review as proposal-only.
			""",
			reviewScope,
			"""
			Inspect the change and its intent. In Git, use `git` status, log and diff as needed. Trace affected contracts, callers and tests. Check for concrete failures in correctness, security, permissions, privacy, compatibility and recovery. Distinguish regressions from existing issues.

			For a diff, normally use `context_builder` with `response_type: "review"`. Supply the exact comparison, relevant paths, intended behavior and validation evidence. For a direct Oracle review, first publish the matching diff with `git op=diff, artifacts: true` and include the artifacts and relevant source in the selection. Check what the reviewer actually saw.

			Verify findings against the source. Resolve gaps directly or ask a focused follow-up via `\(variant.oracleTool)` with the returned `chat_id`. A new builder run needs the prior scope and findings again. If a reviewer fails or misses part of the change, disclose the gap and follow project fallback rules. An empty response grants no approval.

			Reconcile disagreements using evidence, including issues raised by a single reviewer. Present confirmed findings in order of severity. Give a source location, trigger, consequence and suggested fix for each. Separate blockers from optional improvements. If you found no material issues, say so. Include scope, checks performed and remaining uncertainty.
			"""
		)
	}
}
