import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func effectiveWorkflowAvailability(for workflow: AgentWorkflowDefinition, session: TabSession? = nil) -> AgentWorkflowAvailability {
        let tabID = session.flatMap { w25_tabID(for: $0) } ?? currentTabID
        return runtimeHost.w25_cachedWorkflowAvailability(workflow, tabID: tabID)
    }
}
