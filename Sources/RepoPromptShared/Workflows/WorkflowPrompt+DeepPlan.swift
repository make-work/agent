import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpDeepPlan = rpDeepPlan(variant: .mcp)

	static func rpDeepPlan(variant: WorkflowPromptVariant, housekeeping: Housekeeping = .init()) -> String {
		workflow(
			.deepPlan, title: "Deep Plan", variant: variant,
			"""
			Write one plan someone can implement without this conversation. Use the user’s requested location or the project’s conventions. If there’s no better place, use `docs/plans/` in the repo. Stop before implementation.

			## Autonomy

			Check applicable project instructions and settled decisions. Honor involvement preferences and checkpoints in the user’s request or assignment brief. Otherwise ask “How much autonomy should I have?” Use any suitable interface, including chat. Explain that Skip or a ten-minute timeout selects the middle option. Without a timer, wait for a reply.

			- Work with me — discuss meaningful choices as they arise.
			- Use your judgment (default) — handle routine decisions and ask when a tradeoff depends on the user’s priorities.
			- Draft independently — recommend a direction on reversible choices and flag assumptions for later review.

			In every mode, use your judgment within the user’s limits and project rules. Investigate before asking. Obtain required design approvals even when the evidence favors one answer. Pause for unresolved architectural, consequential or hard-to-reverse choices. Give the evidence, recommendation and tradeoff. If a required decision or promised checkpoint goes unanswered, stop and resume there when the user replies. A skip delegates routine choices only. Record approvals needed only at execution time in the plan.

			## Evidence and design

			Verify current behavior against the code. Follow project citation conventions, using `file:line` where useful. Cite relevant prior work. Research and link external facts only when the design depends on them. Check directly or delegate focused questions to `explore` agents.

			Use `context_builder` for discovery only. Omit `response_type` and `export_response`. Say that the selection must support an implementation plan. Check its coverage.

			Default to one planning round with all configured Oracles. Only the lead calls Oracles. Tell delegates, including the reviewer, to work without them. Send the task, project rules, constraints, settled decisions and relevant findings outside the selection to `\(variant.oracleTool)` with `mode: "plan", new_chat: true, export_response: true`. You may skip a redundant call if the user supplied a current, complete plan and hasn’t requested Oracle input.

			Tell each Oracle, “Write the implementation plan from the supplied evidence. If missing context could change a decision, leave it open. Under `additional_context_required`, name the file, symbol or fact you need and the decision it affects. Otherwise omit that section.”

			“Just one Oracle” selects the primary with `additional_oracles: []` on the new request. An explicit limit of one round rules out follow-ups. If a limit cannot be honored, stop and explain.

			Read each answer in full, continuing past truncation. For exports use `read_file` on the exact `oracle_export_path`. Flag missing, partial or unusable answers. If no planning model is available and none was explicitly requested, draft from the gathered context.

			Check material gaps even if only one Oracle raised them. Resolve them directly where possible. Reserve follow-ups for new evidence that could materially change the plan and needs the Oracles’ judgment. Use the existing `chat_id` without `new_chat` or `additional_oracles`. A group follow-up calls every member again. Verify the proposals against the code and user decisions, then reconcile them into one document.

			## What the plan must settle

			Follow the project’s planning conventions. Explain current behavior, the design and why it fits better than the closest alternative. Specify the affected files and symbols, interfaces, state changes, failure and recovery paths, edge cases and risks that matter.

			Make the goal, dependencies, order and completion criteria clear for each piece of work. Verify references and commands. Distinguish checks performed from tests and manual checks the implementer must run. Record material assumptions, unresolved risks, missing checks and required approvals in the plan itself.

			## Review and handoff

			By default, ask one `design` agent via `agent_run` for an independent critique. Include the task, settled decisions and exact paths to the draft and any exports in `message`. Ask for omissions, contradictions and gaps across the draft, code and Oracle plans. Verify findings before revising.

			Compare the finished plan with the source evidence and any generated answers. Restore supported details lost in editing, including rationale, dependencies, failure cases and checks. Justify omissions or replacements from evidence, scope or a simpler design with equivalent coverage.

			Report the path, recommendation, which Oracles answered, whether review ran and any open risks. If a required planning check is blocked, mark the document and handoff as a draft and say what would unblock it.

			## Calls and recovery
			""",
			childGuidance(housekeeping),
			housekeeping.fileDeletionAvailable ? "Only after the final comparison passes, delete this run’s temporary export if authorized. Use `file_actions` with `action: \"delete\"` and the verified absolute path. Keep it if uncertain." : ""
		)
	}
}
