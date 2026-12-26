import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func agentSessionLinkLocalInputSnapshotAsync(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeRecords: Bool
    ) async -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        await runtimeHost.w25LocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
    }
}
