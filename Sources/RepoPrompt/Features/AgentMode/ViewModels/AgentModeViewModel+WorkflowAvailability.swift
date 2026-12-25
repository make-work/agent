import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func effectiveWorkflowAvailability(for workflow: AgentWorkflowDefinition, session: TabSession? = nil) -> AgentWorkflowAvailability {
        runtimeHost.w25EffectiveWorkflowAvailability(workflow, session: session ?? activeSession)
    }
}
