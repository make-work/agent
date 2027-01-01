import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpInvestigate = rpInvestigate(variant: .mcp)

	static func rpInvestigate(variant: WorkflowPromptVariant, housekeeping: Housekeeping = .init()) -> String {
		workflow(
			.investigate, title: "Investigate", variant: variant,
			"""
			Explain what happened or how the system works. You own the conclusion and its evidence. Follow project rules. Stay read-only apart from the report and any explicitly authorized experiment. A diagnosis alone gives no permission to fix the issue.

			## Test the explanation

			Use supplied symptoms, logs, traces or prior work to define the question. Trace the behavior through the code that owns it. Compare plausible explanations and look for evidence that would distinguish them. Use targeted reads, version history, a safe reproduction or a discriminating test. Record the conditions, result and source location. Distinguish observations from inferences.

			Answer narrow questions directly. For a complex line of inquiry, delegate it to a `pair` investigator via `agent_run`. Use `explore` for focused read-only checks. A delegate may use `agent_explore` only if its route offers it. Otherwise it performs those checks itself. Give each a distinct question, the same read-only limits and any explicit experiment permissions. Ask for evidence and contrary findings. Verify claims that would change your conclusion.

			## Use outside judgment where it helps

			For broad discovery, use `context_builder` with `response_type: "question"` to surface competing explanations and gaps. For discovery alone, omit `response_type`. Treat proposed causes as hypotheses. Check facts directly.

			Delegate reads don’t populate your selection. Before asking `\(variant.oracleTool)` to interpret new evidence, check the selection. Use `manage_selection` to add relevant files or slices and remove unrelated context without clearing useful work. Supply test results, history and observations outside the selection. Continue with the returned `chat_id` when useful. Ask again only if new evidence could change the answer.

			## Report

			Stop when the evidence supports the answer or the next decisive check is blocked. State the conclusion, supporting references, alternatives ruled out and remaining uncertainty. If the cause is unproven, say what would settle it. Recommend a remedy and prevention where justified.

			For substantial investigations, save a self-contained report at the requested or project location, defaulting to `docs/investigations/` where appropriate. Include the evidence trail and link the report. Answer inline for a bounded question or when writes are restricted.

			## Calls and recovery
			""",
			childGuidance(housekeeping)
		)
	}
}
