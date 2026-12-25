import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    func agentSessionLinkLocalInputSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeRecords: Bool
    ) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        runtimeHost.w25LocalInputSnapshotSync(for: endpoint, includeRecords: includeRecords)
    }

    func agentSessionLinkLocalInputSnapshotAsync(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeRecords: Bool
    ) async -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        await runtimeHost.w25LocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
    }
}
