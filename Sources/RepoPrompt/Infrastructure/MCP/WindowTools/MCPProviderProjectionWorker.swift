import MCP
import RepoPromptDomainRuntime

/// Builds a tool reply. These functions never run on the main actor, whoever calls them.
enum MCPProviderProjectionWorker {
    static func run<Output: Sendable>(
        toolName: String,
        phase: String,
        operation: @Sendable () throws -> Output
    ) async throws -> Output {
        try Task.checkCancellation()
        let output = try EditFlowPerf.measure(
            EditFlowPerf.Stage.MCPProviderProjection.workerBody,
            EditFlowPerf.Dimensions(toolName: toolName, outcome: phase),
            operation: operation
        )
        try Task.checkCancellation()
        return output
    }

    static func encode(
        _ dto: some Codable & Sendable,
        toolName: String,
        phase: String = "value_encoding"
    ) async throws -> Value {
        try await run(toolName: toolName, phase: phase) {
            try Value(dto)
        }
    }
}
