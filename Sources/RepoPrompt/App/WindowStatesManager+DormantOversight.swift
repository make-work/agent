import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Strict reader for composed tabs in saved workspaces that have no live discovery epoch.
enum DormantOversightObservation {
    struct Placement {
        let windowID: Int
        let workspaceID: UUID
        let tabID: UUID
    }

    /// The compatibility decoder tolerates malformed carriers. Absence needs a strict read.
    static func readPlacements(_ snapshots: [UUID: DomainWorkspaceSnapshot], owners: [Int: UUID]) async -> [UUID: [Placement]]? {
        struct Carrier: Decodable {
            let id: UUID
            let composeTabs: [ComposeTabState]
            let stashedTabs: [StashedTab]?
        }
        var result: [UUID: [Placement]] = [:]
        for (workspaceID, instances) in Dictionary(grouping: owners, by: { $0.value }) {
            guard !Task.isCancelled, let row = snapshots[workspaceID], row.health == .writable,
                  row.document.workspaceID == workspaceID,
                  let carrier = try? JSONDecoder().decode(Carrier.self, from: row.document.documentBytes),
                  carrier.id == workspaceID, carrier.composeTabs.count == row.contexts.count else { return nil }
            if let stash = carrier.stashedTabs, !stash.isEmpty {
                let composed = Set(carrier.composeTabs.map(\.id))
                guard !stash.contains(where: { composed.contains($0.tab.id) }) else { return nil }
            }
            for (tab, context) in zip(carrier.composeTabs, row.contexts) {
                guard tab.id == context.metadata.identity.contextID, tab.activeAgentSessionID == context.metadata.activeAgentSessionID else { return nil }
                guard let sessionID = tab.activeAgentSessionID else { continue }
                for (id, _) in instances {
                    result[sessionID, default: []].append(.init(windowID: id, workspaceID: workspaceID, tabID: tab.id))
                }
            }
        }
        return result
    }
}

extension WindowStatesManager {
    func agentSessionLinkDormantCoverage() -> AgentSessionDormantCoverage? {
        guard !isTerminating else { return nil }
        if case .settledWithDormantShells = agentSessionOversightRestoreTopologyState { return nil }
        return .empty
    }
}
