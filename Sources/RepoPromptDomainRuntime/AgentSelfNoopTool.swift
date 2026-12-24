import MCP

/// Definition for the server's returned-offer proof. The tool is not registered or granted.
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
}
