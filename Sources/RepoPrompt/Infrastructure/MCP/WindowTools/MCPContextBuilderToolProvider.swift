import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

@MainActor
final class MCPContextBuilderToolProvider: MCPAppToolProviding {
    let group: MCPAppToolGroup = .contextBuilder

    private let runtime: MCPAppToolBinder
    typealias Execute = @MainActor @Sendable (MCPContextBuilderRequest, [String: Value], ToolInvocationContext) async throws -> Value
    let execute: Execute

    init(runtime: MCPAppToolBinder, execute: @escaping Execute) {
        self.runtime = runtime
        self.execute = execute
    }

    func buildTools() -> [Tool] {
        [
            runtime.canonicalTool(name: MCPWindowToolName.contextBuilder, freshnessPolicy: .providerManaged) { [execute] invocation, args in
                try await execute(MCPContextBuilderRequest(args), args, invocation.context)
            }
        ]
    }
}
