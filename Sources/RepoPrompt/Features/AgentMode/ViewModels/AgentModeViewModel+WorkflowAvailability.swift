import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func effectiveWorkflowAvailability(for workflow: AgentWorkflowDefinition, session: TabSession? = nil) -> AgentWorkflowAvailability {
        .current(workflow, routeToolSupport: runtimeHost.effectiveWorkflowRouteToolSupport, sessionPolicy: (session ?? activeSession)?.workflowSessionPolicy ?? .init())
    }
}
