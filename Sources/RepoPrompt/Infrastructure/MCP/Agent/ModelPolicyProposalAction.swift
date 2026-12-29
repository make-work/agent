import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

enum ModelPolicyProposalAction {
    @AgentSessionActor
    static func execute(
        _ args: [String: Value],
        host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command,
        invocation: ToolInvocationContext
    ) async throws -> Value {
        let session = command.writer.session
        let route = host.route
        let operation = MCPIndependentHostCapabilities.HostAgentManageOperation.suggestPolicy.rawValue
        guard route.discoveryRun(invocation.metadata) == nil,
              route.catalogRouteToolSupport?.projectionKey(for: MCPWindowToolName.agentManage)?.operations?.contains(operation) == true,
              let activation = host.workspaceActivation, activation.isPresenterCurrent, activation.owns(scope: host.scope, route: route),
              activation.key.owner.workspaceID == command.identity.workspaceID, activation.workspaceLease?.rootsAreCurrent == true,
              !host.scope.isRetiring, !route.isClosing, session.runState.isActive, session.activeRunAttemptID != nil,
              !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
        else { throw MCPFileToolAuthorityFailure.superseded }
        try command.requireCurrent()
        let activations = activation.activations
        let owner = activation.key.owner
        return try await submit(
            args, workspaceID: command.identity.workspaceID,
            author: command.identity.sessionID, settings: host.modelRouterSettingsStore
        ) { activations.latestSessionIndexOwnerSnapshot == owner }
    }

    enum Request: Sendable {
        case invalidParameters
        case choices
        case proposal(ModelPolicySuggestion.Evidence, ModelPolicySuggestion.Edit)
    }

    @AgentSessionActor
    private static func parse(_ args: [String: Value]) -> Request {
        guard args["op"] == .string("suggest_policy"), Set(args.keys).isSubset(of: ["op", "evidence", "edit"]) else {
            return .invalidParameters
        }
        guard case let .string(outcome)? = args["evidence"], outcome.utf8.count <= 32,
              let evidence = ModelPolicySuggestion.Evidence(rawValue: outcome),
              case let .string(role)? = args["edit"], role.utf8.count <= 8,
              let edit = ModelPolicySuggestion.Edit(rawValue: role)
        else { return .choices }
        return .proposal(evidence, edit)
    }

    @AgentSessionActor
    static func submit(
        _ args: [String: Value],
        workspaceID: UUID,
        author: UUID,
        settings: GlobalSettingsStore,
        isCurrent: @Sendable () -> Bool
    ) async throws -> Value {
        let request = parse(args)
        try await W25AppHostMainActorBridge.submitModelPolicyProposal(
            request, workspaceID: workspaceID, author: author, store: settings, isCurrent: isCurrent
        )
        switch request {
        case .invalidParameters:
            throw MCPError.invalidParams("Use suggest_policy with evidence and edit only.")
        case .choices:
            return .object([
                "evidence": .array(ModelPolicySuggestion.Evidence.allCases.map { .string($0.rawValue) }),
                "edit": .array(ModelPolicySuggestion.Edit.allCases.map { .string($0.rawValue) }),
                "usage": .string("Report one observed outcome and the role default that produced it. Proposes preferring that model for similar tasks; requires human Save.")
            ])
        case .proposal:
            return .object(["result": .string("queued for review")])
        }
    }
}
