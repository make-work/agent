import Foundation

extension RepoPromptWorkflowPrompts {
	static let rpOptimize = rpOptimize(variant: .mcp)

	static func rpOptimize(variant: WorkflowPromptVariant, housekeeping: Housekeeping = .init()) -> String {
		workflow(
			.optimize, title: "Optimize", variant: variant,
			"""
			Improve a measured bottleneck without sacrificing correctness, safety or user work. Follow project rules and the user’s budget. You own the evidence, scope and decision to stop. Delegate implementation and measurement through `agent_run`, normally to a `pair` agent.

			## Establish a baseline

			Define the metric, representative workload, target, constraints and stopping condition. Use existing benchmarks and traces. Check the actual hot path, including callers, input preparation and adjacent costs. Use `explore` agents for independent questions where useful. Show the evidence and ask the user before expanding scope or accepting a tradeoff outside the agreed constraints.

			For a new measurement strategy or uncertain design, ask `context_builder` for a plan with `response_type: "plan", export_response: true`. Include observed costs, prior attempts and constraints. If no planning model is available, omit both options and plan from the returned context. Give the agent the exact assignment, limits, checks and any returned `oracle_export_path` in `message`.

			Prefer existing instrumentation. Keep new probes in debug-only test or support code unless the user authorizes production overhead. Measure before changing the implementation. Capture enough comparable samples to estimate variance. Check for warm-up effects, contention and measurement overhead.

			Keep an append-only run log in the project’s usual location, defaulting to `prompt-exports/optimize-<slug>-runs.md`. Record revision, build configuration, environment, workload, command, samples, variation and checks. Include failed and reverted attempts. Share its path with each worker.

			## Keep only demonstrated improvements

			Authorize one candidate at a time. Set out the suspected cost and expected effect. Have the agent implement it, check correctness, repeat the same measurement and append the result. Verify the diff, actual test and measurement output and run log. Compare with the baseline and the last retained change. Account for costs shifted elsewhere.

			Gains within noise are inconclusive. Pause on a noisy result or regression. Have the same agent resample or correct the problem once. If the improvement still doesn’t hold, undo only that experiment and record the outcome. Recheck correctness and measurement quality before continuing.

			For consequential tradeoffs or required review, select the run log, relevant source and changes with `manage_selection`. Give `\(variant.oracleTool)` the target, constraints and any evidence outside the selection. Weigh its advice against measurements and the cost of another attempt.

			Stop when the target is met, the budget runs out, gains no longer justify complexity, regressions persist or no credible next experiment remains. Count each distinct candidate, including those tried through steering or later reverted. Before a sixth optimization attempt, show the results and obtain explicit user approval for a new limit. Leave unrelated work intact.

			Report baseline versus final measurements with uncertainty, retained and rejected changes, correctness checks, instrumentation left in place, the log path and why you stopped.

			## Calls and recovery
			""",
			childGuidance(housekeeping),
			exportCleanup(housekeeping)
		)
	}
}
