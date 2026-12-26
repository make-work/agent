import RepoPromptShared

package enum AgentWorkflowAvailability: Equatable {
    case available
    case unavailable(Reason)

    package enum Reason: Error, Equatable {
        case mcpDisabled
        /// Carries the refusal, which names the feature and where to turn it on.
        case featureOff(String)
        case disabledTools([String])
        case missingRouteCapabilities([String])

        package var message: String {
            switch self {
            case .mcpDisabled:
                "MCP is disabled."
            case let .featureOff(refusal):
                refusal
            case let .disabledTools(names):
                "Disabled in MCP Tool Settings: " + names.joined(separator: ", ") + "."
            case let .missingRouteCapabilities(names):
                "This Agent session lacks the required capabilities for " + names.joined(separator: ", ") + "."
            }
        }
    }

    // swiftformat:disable:next redundantSendable
    package struct SessionPolicy: Equatable, Sendable {
        package var role: MCPClientTaskRole
        package var isParented: Bool
        package var allowsAgentExternalControlTools: Bool

        package init(role: MCPClientTaskRole = .direct, isParented: Bool = false, allowsAgentExternalControlTools: Bool = false) {
            self.role = role
            self.isParented = isParented
            self.allowsAgentExternalControlTools = allowsAgentExternalControlTools
        }

        func allows(_ requirement: RepoPromptBuiltInAgentWorkflow.Requirement) -> Bool {
            if isParented, case let .agentRun(operations) = requirement, operations.contains("start") { return false }
            return MCPClientToolPolicyCatalog.shouldAdvertise(
                toolName: requirement.toolName, role: role, allowsAgentExternalControlTools: allowsAgentExternalControlTools
            )
        }
    }

    package static func housekeeping(
        routeToolSupport: MCPRouteToolSupport,
        sessionPolicy: SessionPolicy = .init(),
        disabledToolNames: Set<String>,
        enabled: Bool
    ) -> RepoPromptWorkflowPrompts.Housekeeping {
        func isAvailable(_ requirement: RepoPromptBuiltInAgentWorkflow.Requirement) -> Bool {
            routeToolSupport.supports(requirement)
                && sessionPolicy.allows(requirement)
                && !disabledToolNames.contains(requirement.toolName)
        }
        return .init(
            enabled: enabled,
            sessionCleanupAvailable: isAvailable(.agentManage(["cleanup_sessions", "list_sessions"])),
            fileDeletionAvailable: isAvailable(.fileActions(["delete"]))
        )
    }

    package static func evaluate(
        _ builtIn: RepoPromptBuiltInAgentWorkflow?,
        routeToolSupport: MCPRouteToolSupport,
        sessionPolicy: SessionPolicy = .init(),
        disabledToolNames: Set<String>,
        features: OptionalFeatureSnapshot = .init(),
        isMCPEnabled: Bool
    ) -> Self {
        guard let builtIn else { return .available }
        guard isMCPEnabled else { return .unavailable(.mcpDisabled) }
        let requirements = builtIn.requirements
        let missing = requirements.filter { !routeToolSupport.supports($0) || !sessionPolicy.allows($0) }.map(\.toolName)
        if !missing.isEmpty { return .unavailable(.missingRouteCapabilities(missing)) }
        let toolNames = requirements.map(\.toolName)
        if let refusal = toolNames.lazy.compactMap({ features.refusal(forTool: $0) }).first {
            return .unavailable(.featureOff(refusal))
        }
        let disabled = toolNames.filter(disabledToolNames.contains)
        return disabled.isEmpty ? .available : .unavailable(.disabledTools(disabled))
    }
}

package extension OptionalFeatureSnapshot {
    /// Why a call to this tool is refused, or `nil` if no switched-off feature owns it.
    func refusal(forTool toolName: String) -> String? {
        OptionalFeature.allCases.first { !isOn($0) && $0.toolNames.contains(toolName) }.flatMap { refusal(for: $0) }
    }
}
