import MCP

/// Captured before host name canonicalization, argument filtering or policy refusal.
/// A possible declaration still requires an admitted body and successful host result.
package enum AgentHostRawToolRequestKind: Equatable {
    case provisionalEmptySelfNoop, other

    package init(_ request: CallTool.Parameters) {
        self = request.name == MCPWindowToolName.selfNoop && request.arguments?.isEmpty != false
            ? .provisionalEmptySelfNoop : .other
    }
}

/// Call acknowledgement only. The app's exact live attempt owns declaration qualification.
package enum AgentSelfNoopTool {
    package static let definition = MCPDomainToolDefinition(
        name: MCPWindowToolName.selfNoop,
        description: "Quietly close a routine wake that needs nothing.",
        inputSchema: .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([:])
        ])
    )

    package static let acknowledgement: Value = .object(["result": .string("done")])
}
