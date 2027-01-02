import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpRefactor = rpRefactor(variant: .mcp)

	static func rpRefactor(variant: WorkflowPromptVariant, housekeeping: Housekeeping = .init()) -> String {
		workflow(
			.refactor, title: "Refactor", variant: variant,
			"""
			Simplify the requested code while preserving its observable behavior. Follow project rules. If the user wants analysis only, stop at a recommendation. Ask when the target remains unclear or a proposed change would alter a contract. Report unrelated defects separately.

			## Decide what earns a change

			Trace the behavior from callers through the implementation and tests. Identify the owner of each responsibility and what must stay stable, including failure paths, ordering and persistent data. Look for duplicate decisions, accidental coupling or needless indirection. Check whether similar code actually changes for the same reason.

			Choose the smallest coherent change that removes the problem. Explain the benefit, tradeoff and how to prove equivalence. If no change earns its cost, say why and stop.

			Use focused `explore` checks for unfamiliar areas. For a design spanning multiple owners, use `context_builder` with `response_type: "plan", export_response: true`. Include constraints, relevant evidence and required checks. If no planning model is available, omit both options and plan from the returned context. Reuse a sound existing plan.

			## Implement and verify

			Delegate implementation through `agent_run`. Use `engineer` for clear edits or `pair` for difficult changes unless the user specifies otherwise. If an important contract lacks coverage, have the first implementer add a test and confirm it passes on the current code before changing it. Order dependent changes so each can be checked and reversed safely.
			""",
			assignmentGuidance,
			childGuidance(housekeeping),
			"""
			Inspect the diff, affected callers and actual test output. Steer corrections in the same session. Resolve behavior drift before building on a change. Verify the combined result and complete required reviews. Summarize what got simpler, what remained stable, how you checked and what remains uncertain.
			"""
		)
	}
}
