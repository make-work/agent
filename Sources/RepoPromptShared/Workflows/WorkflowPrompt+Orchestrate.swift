import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpOrchestrate = rpOrchestrate(variant: .mcp)

	static func rpOrchestrate(variant: WorkflowPromptVariant, housekeeping: Housekeeping = .init()) -> String {
		workflow(
			.orchestrate, title: "Orchestrate", variant: variant,
			"""
			Delegate the requested work, even if it fits one agent. You own scope, coordination and the combined result. Follow project rules and the user’s instructions. Ask about unresolved choices that change the goal, behavior or permissions. Keep independent work moving.

			## Assign work

			Use the user’s plan when supplied. Check assumptions against the code. If the approach is clear, dispatch directly. For open design questions, ask `context_builder` for a plan with `response_type: "plan", export_response: true`. If no planning model is available, omit both options and plan from the returned context. Resolve conflicting proposals against the evidence and user decisions before dispatch. Honor required reviews. Reserve extra Oracle calls for decisions the evidence cannot settle.

			Use the requested model or choose a role. `engineer` handles well-defined changes, `pair` difficult implementation, `design` design or critique and `explore` read-only questions. Check `agent_manage op=list_agents` if needed.
			""",
			assignmentGuidance,
			"""
			### Choose the control path before acting

			Use only advertised operations. An assignment grants no extra permissions. Never bypass a denial, infer transitive grants or fall back to an implicit primary checkout.

			- For a bounded task, start a child with `agent_run op=start`. For authorized isolation add `worktree`/`worktree_id` or, where supported, `worktree_create=true` with the intended repository, base and branch. Verify the returned binding. Use `steer` with the session ID for follow-ups. Binding arguments apply only at start.
			- For ongoing ownership, require user direction and a current direct `manage` grant for that exact target. Use `agent_session_link op=steer` for initial assignments and resumes, even while idle. An eligible overseer may bootstrap `create_lane` without an existing link. A new lane starts without inherited grants. Its optional `message` assigns the lane job. That message and idle `send` require Manage at delivery to assign work. Without it they only coordinate. If setup is needed, create without a message, bind and verify before assigning.

			External rebinding of a managed target requires an idle provider, no queued work or pending interaction. Inspect pending prompts first. Stop only if needed and authorized for that target, with a fresh key. Never use Stop to bypass a prompt. Confirm readiness, then use `manage_worktree` with the exact `session_id`. Verify the durable binding, physical path, HEAD, full porcelain, and source routing before resuming. A self-targeted request may schedule relocation after successful turn completion. Stop cancels that pending relocation.

			If creation fails or is interrupted, inspect exact session/worktree/operation state before retrying. Check whether the provider started, whether an allocated child needs cleanup and which bindings survived. Account for every child and reuse the intended worktree. After a binding failure, continue only separately authorized reads of immutable source or GitHub data at verified paths and revisions. Never bypass a denied mutation.

			## Supervise and verify
			""",
			childGuidance(housekeeping),
			"""
			Inspect the actual current `pending_interaction` via managed `poll`/`wait` or the child’s `interaction` in its `agent_run` snapshot. Use `respond` through the same tool only for the exact current `interaction_id` and an authorized, offered answer. Refresh if the ID changes. Escalate manual-only, destructive, ambiguous or out-of-scope decisions to the user. Never replay an approval or bypass a prompt by message, Stop or delegation.

			Verify actual changes and logs before dependent work starts. A test pass requires a completed, successful run on the intended revision with matching tests executed. Record the revision, exit code and test count. With pipelines, capture the producer's exit. For validation-only preflights, compare HEAD before and after. HEAD must be unchanged. Honor conflict gates. If approval requires resolution, do not post approval while conflict remains. Use only advertised controls, including for pinning.

			Steer corrections and verify the integrated result. Finish when every assignment is complete, safely stopped or explicitly handed off as authorized. Report what changed, what passed, what failed or remains unverified and any conflicts or deferred work.
			""",
			exportCleanup(housekeeping)
		)
	}
}
