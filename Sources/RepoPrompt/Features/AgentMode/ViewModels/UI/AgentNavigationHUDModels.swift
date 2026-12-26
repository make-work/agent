import Foundation
import RepoPromptDomainRuntime

struct AgentNavigationHUDItem: Equatable {
    let windowID: Int
    let workspaceID: UUID
    let tabID: UUID
    let sessionID: UUID?
    let workspaceTitle: String
    let windowTitle: String
    let depth: Int
    let subagentCount: Int
    let overseenSessionCount: Int
    let isOverseen: Bool
    let runState: AgentSessionRunState?
    let attentionState: AgentSessionRunState?
    let worktreeLabel: String?
    let mergeLabel: String?
    let isMCPControlled: Bool
    let searchFieldSource: AgentSessionSearchFieldSource

    var searchFields: AgentSessionSearchFields {
        let base = AgentModeSidebarSessionBuilder.searchFields(source: searchFieldSource)
        return AgentSessionSearchFields(
            fields: base.fields + AgentSessionSearchFields(
                title: nil,
                primary: [workspaceTitle, windowTitle],
                status: [attentionState?.searchLabel, runState?.searchLabel, mergeLabel == nil ? nil : "merge"],
                worktree: [mergeLabel],
                secondary: [
                    depth > 0 ? "sub-agent" : nil, subagentCount > 0 ? "subagents" : nil,
                    overseenSessionCount > 0 ? "overseer" : nil,
                    overseenSessionCount > 0 ? "overseeing" : nil,
                    isOverseen ? "overseen" : nil
                ],
                identifier: [workspaceID.uuidString]
            ).fields
        ).withFacets(isPinned: base.isPinned, group: base.normalizedGroup)
    }

    private var statusLabel: String? {
        if let attentionState {
            return Self.label(for: attentionState)
        }
        guard let runState, runState != .idle else { return nil }
        return Self.label(for: runState)
    }

    var accessibilityStatusText: String {
        var parts: [String] = []
        if let statusLabel { parts.append(statusLabel) }
        if overseenSessionCount > 0 { parts.append("Overseeing \(overseenSessionCount)") }
        if isOverseen { parts.append("Overseen by another session") }
        if isMCPControlled { parts.append("MCP controlled") }
        if let worktreeLabel { parts.append("worktree \(worktreeLabel)") }
        if let mergeLabel { parts.append("merge ready to \(mergeLabel)") }
        return parts.joined(separator: ", ")
    }

    private static func label(for state: AgentSessionRunState) -> String {
        switch state {
        case .idle: "Idle"
        case .running: "Running"
        case .waitingForUser: "Needs input"
        case .waitingForQuestion: "Question"
        case .waitingForApproval: "Approval"
        case .completed: "Done"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        }
    }
}

enum AgentNavigationHUDSnapshotBuilder {
    static func currentWindowItems(
        rows: [AgentModeViewModel.SidebarSession],
        windowID: Int,
        workspaceID: UUID,
        workspaceTitle: String,
        windowTitle: String,
        runStateByTabID: [UUID: AgentSessionRunState] = [:],
        attentionRunStateByTabID: [UUID: AgentSessionRunState] = [:],
        oversightRoleByTabID: [UUID: (overseeingCount: Int, isOverseen: Bool)] = [:]
    ) -> [AgentNavigationHUDItem] {
        let descendantCounts = descendantCountsByRootTabID(rows: rows)
        return rows.map { row in
            let role = oversightRoleByTabID[row.tabID] ?? (overseeingCount: 0, isOverseen: false)
            return AgentNavigationHUDItem(
                windowID: windowID,
                workspaceID: workspaceID,
                tabID: row.tabID,
                sessionID: row.sessionID,
                workspaceTitle: workspaceTitle,
                windowTitle: windowTitle,
                depth: row.depth,
                subagentCount: row.depth == 0 ? descendantCounts[row.tabID] ?? 0 : 0,
                overseenSessionCount: role.overseeingCount,
                isOverseen: role.isOverseen,
                runState: runStateByTabID[row.tabID],
                attentionState: attentionRunStateByTabID[row.tabID],
                worktreeLabel: row.worktree?.label,
                mergeLabel: row.worktreeMergeAttention?.targetLabel,
                isMCPControlled: row.isMCPControlled,
                searchFieldSource: row.searchFieldSource
            )
        }
    }

    private static func descendantCountsByRootTabID(rows: [AgentModeViewModel.SidebarSession]) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        var currentRootTabID: UUID?
        for row in rows {
            if row.depth == 0 {
                currentRootTabID = row.tabID
            } else if let currentRootTabID {
                counts[currentRootTabID, default: 0] += 1
            }
        }
        return counts
    }

    @MainActor
    static func currentWindowItems(windowState: WindowState) -> [AgentNavigationHUDItem] {
        guard let workspace = windowState.workspaceManager.activeWorkspace else {
            return []
        }
        let agentModeVM = windowState.agentModeViewModel
        let rows = agentModeVM.sidebarSessions(for: windowState.promptManager.currentComposeTabs)
        return currentWindowItems(
            rows: rows,
            windowID: windowState.windowID,
            workspaceID: workspace.id,
            workspaceTitle: workspace.name,
            windowTitle: windowState.displayedWindowTitle,
            runStateByTabID: agentModeVM.agentNavigationHUDRunStateByTabID(for: rows.map(\.tabID)),
            attentionRunStateByTabID: agentModeVM.ui.sessionSidebar.snapshot.attentionRunStateByTabID,
            oversightRoleByTabID: agentModeVM.agentSessionLinkOversightRoles(for: rows)
        )
    }
}

@MainActor
extension AgentModeViewModel {
    func agentNavigationHUDRunStateByTabID(for tabIDs: [UUID]) -> [UUID: AgentSessionRunState] {
        _ = sessionDirectory.flushPendingBatch()
        let directoryEntries = w25DirectoryEntriesByTabIDForCurrentScope()
        return Dictionary(uniqueKeysWithValues: tabIDs.compactMap { tabID in
            if let entry = directoryEntries[tabID] {
                return (tabID, entry.runState)
            }
            if let snapshot = ui.statusPills.cachedSessionSnapshot(for: tabID) {
                return (tabID, snapshot.runState)
            }
            return nil
        })
    }
}
