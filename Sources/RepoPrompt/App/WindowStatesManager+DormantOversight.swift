import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// A bounded view of composed tabs that have no live discovery epoch yet.
@MainActor
final class DormantOversightObservation {
    struct Placement {
        let windowID: Int
        let workspaceID: UUID
        let tabID: UUID
    }

    private var owners: [Int: UUID] = [:]
    private var task: Task<Void, Never>?
    private var batch: DomainDormantWorkspaceBatch?
    private var placements: [UUID: [Placement]] = [:]
    private var generation = UUID()
    private var counts: [UUID: Int] = [:]

    deinit { task?.cancel() }

    func stop() {
        task?.cancel()
        task = nil
        owners.removeAll()
        clear()
    }

    private func clear() {
        generation = UUID()
        batch = nil
        counts.removeAll()
        placements.removeAll()
    }

    func update(manager: WindowStatesManager, topology: AgentSessionOversightRestoreTopologyState) {
        guard case let .settledWithDormantShells(expected, _) = topology else {
            if task != nil { stop() }
            return
        }
        var next: [Int: UUID] = [:]
        for host in manager.dormantHosts {
            next[host.windowID] = host.savedEntry?.workspaceID
        }
        guard next.count == expected else { stop()
            return
        }
        guard next != owners else { return }
        stop()
        owners = next
        let ids = Set(next.values)
        task = Task { [weak self, weak manager] in
            let runtime = AppDomainRuntimeComposition.shared.runtime
            do {
                try await runtime.start()
                while !Task.isCancelled {
                    let batch = try await runtime.workspaceStore.observeDormantWorkspaces(ids)
                    let rows = await Self.readPlacements(batch.snapshots, owners: next)
                    guard !Task.isCancelled, let self, let manager, !manager.isTerminating else { return }
                    if let rows {
                        placements = rows
                        counts = rows.mapValues(\.count)
                        self.batch = batch
                    }
                    manager.notifyAgentSessionLinkTopologyChanged()
                    for await _ in batch.invalidations {
                        break
                    }
                    guard !Task.isCancelled else { return }
                    clear()
                    manager.notifyAgentSessionLinkTopologyChanged()
                }
            } catch {
                // Bootstrap failure leaves membership unknown. No shell can authorize restoration.
                if !Task.isCancelled {
                    self?.stop()
                    manager?.notifyAgentSessionLinkTopologyChanged()
                }
            }
        }
    }

    /// The compatibility decoder tolerates malformed carriers. Absence needs a strict read.
    nonisolated static func readPlacements(_ snapshots: [UUID: DomainWorkspaceSnapshot], owners: [Int: UUID]) async -> [UUID: [Placement]]? {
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

    func coverage(manager: WindowStatesManager, expected: Int) -> AgentSessionDormantCoverage? {
        guard owners.count == expected, let batch, batch.fence.publishIfCurrent({ true }) else { return nil }
        var remaining = counts
        // A prepared writer describes the same tab. Never subtract an additional window instance.
        for id in manager.preparedOversightRunObservations.keys {
            guard let rows = placements[id], case let .unique(writer) = manager.agentRuntimeStore.resolveWriter(sessionID: id),
                  writer.isCurrent, writer.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == id,
                  rows.contains(where: { $0.workspaceID == writer.identity.workspaceID && $0.tabID == writer.session.tabID }) else { continue }
            if rows.count == 1 { remaining[id] = nil } else { remaining[id] = rows.count - 1 }
        }
        return .init(generation: generation, counts: remaining)
    }

    func observer(_ id: UUID, generation: UUID) -> (Placement, DomainWorkspaceDocument)? {
        guard generation == self.generation, let rows = placements[id], rows.count == 1, let placement = rows.first,
              let batch, batch.fence.publishIfCurrent({ true }), let document = batch.snapshots[placement.workspaceID]?.document else { return nil }
        return (placement, document)
    }
}

extension WindowStatesManager {
    func agentSessionLinkDormantCoverage() -> AgentSessionDormantCoverage? {
        guard !isTerminating else { return nil }
        guard case let .settledWithDormantShells(expected, _) = agentSessionOversightRestoreTopologyState else { return .empty }
        return dormantOversight.coverage(manager: self, expected: expected)
    }

    func wakeDormantObserver(_ sessionID: UUID, generation: UUID, isStillAuthorized: @escaping @MainActor () -> Bool) async -> Bool {
        guard !isTerminating, isStillAuthorized(), !Task.isCancelled,
              let (placement, document) = dormantOversight.observer(sessionID, generation: generation),
              let host = dormantHost(windowID: placement.windowID),
              let workspace = try? WorkspaceModel.sessionWorkspace(from: document),
              !workspace.composeTabsDecodeWasLossy, !workspace.discardedOverlappingStashDuringDecode,
              workspace.composeTabs.contains(where: { $0.id == placement.tabID && $0.activeAgentSessionID == sessionID }),
              let stub = try? await AgentSessionDataService.shared.metadataRecordForSessionID(sessionID, for: workspace),
              stub.id == sessionID, stub.workspaceID == placement.workspaceID, stub.composeTabID == placement.tabID else { return false }
        let result = await host.wake(reveal: false, interactive: false) { [weak self, weak host] in
            guard let self, let host, !self.isTerminating,
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID) else { return false }
            if let ready = host.readyState { return ready.workspaceManager.activeWorkspaceID == placement.workspaceID }
            return isStillAuthorized() && dormantOversight.observer(sessionID, generation: generation) != nil
        }
        return result != nil
    }
}
