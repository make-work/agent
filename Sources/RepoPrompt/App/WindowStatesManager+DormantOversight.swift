import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Strict reader for Agent session tabs in saved workspaces, with or without an open window.
enum DormantOversightObservation {
    struct Placement {
        let windowID: Int
        let workspaceID: UUID
        let tabID: UUID
    }

    struct SessionTab: Equatable {
        let tabID: UUID
        let sessionID: UUID
        /// False for a stashed tab, which keeps its session but is not open anywhere.
        let isOpen: Bool
    }

    /// The compatibility decoder tolerates malformed carriers. Absence needs a strict read.
    static func readSessionTabs(_ row: DomainWorkspaceSnapshot) async -> [SessionTab]? {
        struct Carrier: Decodable {
            let id: UUID
            let composeTabs: [ComposeTabState]
            let stashedTabs: [StashedTab]?
        }
        let decoder = JSONDecoder()
        decoder.userInfo[ComposeTabState.omitsSelection] = true
        guard !Task.isCancelled, row.health == .writable,
              let carrier = try? decoder.decode(Carrier.self, from: row.document.documentBytes),
              carrier.id == row.document.workspaceID, carrier.composeTabs.count == row.contexts.count else { return nil }
        let stash = carrier.stashedTabs ?? []
        if !stash.isEmpty {
            let composed = Set(carrier.composeTabs.map(\.id))
            guard !stash.contains(where: { composed.contains($0.tab.id) }) else { return nil }
        }
        guard zip(carrier.composeTabs, row.contexts).allSatisfy({ tab, context in
            tab.id == context.metadata.identity.contextID && tab.activeAgentSessionID == context.metadata.activeAgentSessionID
        }) else { return nil }
        func sessionTab(_ tab: ComposeTabState, isOpen: Bool) -> SessionTab? {
            tab.activeAgentSessionID.map { .init(tabID: tab.id, sessionID: $0, isOpen: isOpen) }
        }
        return carrier.composeTabs.compactMap { sessionTab($0, isOpen: true) }
            + stash.compactMap { sessionTab($0.tab, isOpen: false) }
    }

    static func readPlacements(_ snapshots: [UUID: DomainWorkspaceSnapshot], owners: [Int: UUID]) async -> [UUID: [Placement]]? {
        var result: [UUID: [Placement]] = [:]
        for (workspaceID, instances) in Dictionary(grouping: owners, by: { $0.value }) {
            guard let row = snapshots[workspaceID], row.document.workspaceID == workspaceID,
                  let tabs = await readSessionTabs(row) else { return nil }
            for tab in tabs where tab.isOpen {
                for (id, _) in instances {
                    result[tab.sessionID, default: []].append(.init(windowID: id, workspaceID: workspaceID, tabID: tab.tabID))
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

    /// Checks the placement index against open windows. Diagnostics only: link and routing
    /// decisions must keep using the windows themselves.
    func shadowCompareSessionLinkPlacements() {
        guard !AppLaunchConfiguration.isUnitTestProcess else { return }
        switch agentSessionOversightRestoreTopologyState {
        // Restoring windows need the main thread more than this comparison does.
        case .pending, .suppressed: return
        default: break
        }
        let composition = AppDomainRuntimeComposition.shared
        let index = composition.sessionLinkPlacementIndex
        index.start(store: composition.runtime.workspaceStore) { [weak self] snapshot in
            self?.sessionLinkWindowReports(against: snapshot)
        }
        index.scheduleComparison()
    }

    func sessionLinkWindowReports(
        against snapshot: SessionLinkPlacementIndex.Snapshot
    ) -> [SessionLinkPlacementIndex.WindowReport]? {
        guard !isTerminating else { return nil }
        return allWindows.compactMap { window in
            let manager = window.workspaceManager
            // A temporary workspace never reaches the store, so the index cannot contain it.
            guard !window.isClosing, let workspaceID = manager.activeWorkspaceID,
                  !manager.ownsLocalPersistence(forActiveWorkspace: workspaceID) else { return nil }
            // Only a window holding the indexed document, with no unsaved edit, can contradict it.
            // With no indexed document there is nothing to hold; the comparison decides whether
            // the absence itself can be trusted.
            let holdsAnotherDocument = snapshot.entries[workspaceID]?.contentDigest.map {
                !manager.hasAdoptedFullDocumentBaseline(workspaceID: workspaceID, contentDigest: $0)
            } ?? false
            let hasUnsavedEdit = manager.stateVersionByWorkspaceID[workspaceID, default: 0]
                != manager.lastSavedVersionByWorkspaceID[workspaceID, default: 0]
                || manager.hasUnsavedWorkingPublication(workspaceID: workspaceID)
            return .init(
                windowID: window.windowID,
                workspaceID: workspaceID,
                placements: window.agentModeViewModel.agentSessionLinkComposeTabDescriptors().map {
                    .init(workspaceID: $0.workspaceID, tabID: $0.tabID, sessionID: $0.sessionID, isOpen: true)
                },
                isSettled: !holdsAnotherDocument && !hasUnsavedEdit
                    && !manager.isSwitchingWorkspace && manager.activeWorkspaceSwitch == nil
                    && manager.canCommitComposeTabPresentation(workspaceID: workspaceID)
            )
        }
    }
}
