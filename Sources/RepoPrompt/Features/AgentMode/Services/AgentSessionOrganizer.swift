import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

// Shared organizing primitives behind `session_admin` organize/release ops and the sidebar bulk
// dispatcher (design §3.4). One mutation path per action means human and agent semantics cannot
// drift: pin/unpin/stash still route through `PromptViewModel`, rename through
// `AgentModeViewModel.renameSession`, so every existing invariant (workspace dirtiness, saves, Codex
// thread-name sync, projection removal callbacks) is preserved.
//
// SEARCH-HELPER: session organizer, sidebar groups, pin order, archive/unarchive without switching.

/// Organizing-relevant state of one loaded session (its workspace is a window's active workspace).
struct AgentSessionOrganizeState: Equatable {
    let sessionID: UUID
    let workspaceID: UUID
    let tabID: UUID
    var name: String
    var isArchived: Bool
    var isPinned: Bool
    var pinnedOrder: Int?
    var sidebarGroup: String?
    var sidebarGroupOrder: Int?
    /// `idle` when there is no live run; `unknown` when it cannot be established.
    var runState: DomainDelegationScopeTargetState
}

/// Causal cancellation result: dispatch and accepted cancellation publication are distinct effects.
struct AgentSessionRunStopOutcome {
    let initiatedCancellation: Bool
    let stopped: Bool
}

/// Archive and unarchive distinguish local projection from acknowledged owner persistence.
struct AgentSessionStashFailure {
    let reason: String
    var localChanges = false
    var persistenceConfirmed = false
}

struct AgentSessionArchiveOutcome {
    var archived: Set<UUID> = []
    var failures: [UUID: AgentSessionStashFailure] = [:]
    /// Targets refused at commit time because they were not idle and the scope lacked `control`.
    var requiresControl: Set<UUID> = []

    mutating func recordOwnedStash(_ id: UUID, saveAccepted: Bool, matchesReadback: Bool, runtimeSettled: Bool) {
        let confirmed = saveAccepted && matchesReadback
        if confirmed, runtimeSettled {
            archived.insert(id)
        } else {
            failures[id] = .init(
                reason: confirmed ? "runtime_cleanup_unconfirmed" : "persistence_unconfirmed",
                localChanges: true, persistenceConfirmed: confirmed
            )
        }
    }
}

struct AgentSessionUnarchiveOutcome {
    var restored: Set<UUID> = []
    var failures: [UUID: AgentSessionStashFailure] = [:]
}

/// Exact group mirrors read for a reorder, including carriers whose rank will stay unchanged.
struct AgentSessionGroupOrderEntry: Hashable {
    let sessionID: UUID
    let group: String
    let order: Int?
}

struct AgentSessionGroupOrderWriteOutcome {
    var changed: Set<UUID> = []
    var failure: String?
    var localChanges = false
    var persistenceConfirmed = false
}

/// Records which targets a commit-time check last refused on run state. A stash evaluates its check
/// more than once (before and after its preflight suspension); the last evaluation decides.
@AgentSessionActor
final class AgentSessionRunStateRefusals {
    private(set) var refused: Set<UUID> = []

    /// Records the run-state verdict for `sessionID` and returns it.
    func admit(_ sessionID: UUID, _ allowed: Bool) -> Bool {
        if allowed { refused.remove(sessionID) } else { refused.insert(sessionID) }
        return allowed
    }

    /// The target was refused for another reason (lease), not run state.
    func clear(_ sessionID: UUID) {
        refused.remove(sessionID)
    }
}

/// The organizing mutations a handler may perform, all on loaded sessions only.
@AgentSessionActor
protocol AgentSessionOrganizingBackend: AnyObject {
    /// `nil` when the session is not in any open window's active workspace.
    func state(of sessionID: UUID) -> AgentSessionOrganizeState?
    /// Fresh values for one synchronous read region, never an authority cache.
    func states(of sessionIDs: [UUID]) -> [UUID: AgentSessionOrganizeState]
    /// Every loaded session, active and archived.
    func loadedSessionIDs() -> [UUID]
    /// Displayed pinned order (sidebar order) for one loaded workspace.
    func pinnedSessionOrder(workspaceID: UUID) -> [UUID]?
    /// Group mirrors for every active tab in one loaded workspace.
    func groupEntries(workspaceID: UUID) -> [(sessionID: UUID, group: String, order: Int?)]?

    func rename(_ sessionID: UUID, to name: String) async -> Bool
    func rename(_ sessionIDs: [UUID], to name: String) async -> Set<UUID>
    func rename(_ names: [UUID: String]) async -> Set<UUID>
    /// Returns the sessions whose pin state changed.
    func setPinned(_ pinned: Bool, sessionIDs: [UUID]) async -> Set<UUID>
    /// Writes explicit pin ranks, only to sessions that are still pinned and active. Writes nothing
    /// else. Returns the sessions whose rank changed.
    func setPinnedRanks(_ ranks: [UUID: Int?]) async -> Set<UUID>
    /// Returns the sessions whose group changed.
    func setGroup(_ group: String?, order: Int?, sessionIDs: [UUID]) async -> Set<UUID>
    func setGroups(_ groups: [UUID: (name: String?, order: Int?)]) async -> Set<UUID>
    /// Writes group order values, only to sessions that are still grouped and active. Writes nothing
    /// else. Returns the sessions whose value changed.
    func setGroupOrderValues(_ values: [UUID: Int?]) async -> Set<UUID>
    /// Group order is a workspace presentation edit, not a session payload write. The backend
    /// compares the captured mirrors and authority at commit, and acknowledges its one writer.
    func commitGroupOrderValues(
        _ values: [UUID: Int?], workspaceID: UUID,
        expected: Set<AgentSessionGroupOrderEntry>, affectedSessionIDs: Set<UUID>,
        isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool
    ) async -> AgentSessionGroupOrderWriteOutcome
    /// Run state aggregated across every open window: `running` if any window runs the session,
    /// otherwise `unknown` if any lookup fails, otherwise `idle` (also for sessions with no live run).
    func runState(of sessionID: UUID) -> DomainDelegationScopeTargetState
    func runStates(of sessionIDs: [UUID]) -> [UUID: DomainDelegationScopeTargetState]
    /// Archives (stashes) active sessions, one stash per session. `isAuthorized(sessionID)` is folded
    /// into that session's stash mutation-context check, which the stash re-evaluates after its own
    /// suspensions and immediately before it commits. Durable success requires an exact stash readback.
    func archive(_ sessionIDs: [UUID], isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool) async -> AgentSessionArchiveOutcome
    /// Restores without switching tabs. Completion waits for owner persistence and exact carrier
    /// readback; authority is checked before mutation and again after each owning save.
    func unarchive(
        _ sessionIDs: [UUID], isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool
    ) async -> AgentSessionUnarchiveOutcome
    /// Cancels one proven live runtime owner, checking authority immediately before the claim.
    /// `stopped` requires an accepted cancelled terminal publication for that exact run and binding.
    func stopRun(
        _ sessionID: UUID, isStillAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async -> AgentSessionRunStopOutcome
}

extension AgentSessionOrganizingBackend {
    func commitGroupOrderValues(
        _ values: [UUID: Int?], workspaceID: UUID,
        expected: Set<AgentSessionGroupOrderEntry>, affectedSessionIDs: Set<UUID>,
        isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool
    ) async -> AgentSessionGroupOrderWriteOutcome {
        guard let entries = groupEntries(workspaceID: workspaceID),
              Set(entries.map { AgentSessionGroupOrderEntry(sessionID: $0.sessionID, group: $0.group, order: $0.order) }) == expected
        else { return .init(failure: "group_state_changed") }
        guard !Task.isCancelled, affectedSessionIDs.allSatisfy(isAuthorized) else {
            return .init(failure: "scope_no_longer_current")
        }
        let changed = await setGroupOrderValues(values)
        return changed == Set(values.keys) ? .init(changed: changed)
            : .init(changed: changed, failure: "workspace_writer_unavailable", localChanges: !changed.isEmpty)
    }

    func rename(_ names: [UUID: String]) async -> Set<UUID> {
        var result: Set<UUID> = []
        for (id, name) in names {
            if await rename(id, to: name) { result.insert(id) }
        }
        return result
    }

    func setGroups(_ groups: [UUID: (name: String?, order: Int?)]) async -> Set<UUID> {
        var changed: Set<UUID> = []
        for (id, group) in groups {
            changed.formUnion(await setGroup(group.name, order: group.order, sessionIDs: [id]))
        }
        return changed
    }

    func runStates(of sessionIDs: [UUID]) -> [UUID: DomainDelegationScopeTargetState] {
        Dictionary(Set(sessionIDs).map { ($0, runState(of: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    func states(of sessionIDs: [UUID]) -> [UUID: AgentSessionOrganizeState] {
        var result: [UUID: AgentSessionOrganizeState] = [:]
        for id in sessionIDs {
            result[id] = state(of: id)
        }
        return result
    }

    func rename(_ sessionIDs: [UUID], to name: String) async -> Set<UUID> {
        var result: Set<UUID> = []
        for id in sessionIDs {
            if await rename(id, to: name) { result.insert(id) }
        }
        return result
    }
}

// MARK: - Production backend

/// Organizing over every open window's active workspace.
@AgentSessionActor
final class OpenWindowsAgentSessionOrganizer: AgentSessionOrganizingBackend {
    private struct Location {
        let window: WindowState
        let workspaceID: UUID
        let tabID: UUID
        /// Present when the session is archived.
        let stashedTabID: UUID?
        let tab: ComposeTabState
    }

    private let runtimeStore: AgentSessionRuntimeStore
    private let windowsProvider: (@AgentSessionActor () -> [WindowState])?

    init(
        runtimeStore: AgentSessionRuntimeStore = .shared,
        windows: (@AgentSessionActor () -> [WindowState])? = nil
    ) {
        self.runtimeStore = runtimeStore
        windowsProvider = windows
    }

    // MARK: Shared window primitives (also used by the sidebar bulk dispatcher)

    /// An unavailable carrier may be detached only when no other window holds its tab or associated work.
    @MainActor
    static func hasOtherWindowClaim(
        carrier: ComposeTabState,
        workspace: WorkspaceModel,
        excludingWindowID: Int,
        windows: [WindowState]? = nil
    ) -> Bool {
        (windows ?? WindowStatesManager.shared.allWindows).contains { window in
            guard window.windowID != excludingWindowID else { return false }
            if window.promptManager.hasActiveContextBuilderWorkForTab?(carrier.id) == true
                || !window.oracleViewModel.confirmsNoResidentChat(for: carrier, workspaceID: workspace.id)
            {
                return true
            }
            guard let other = window.workspaceManager.activeWorkspace,
                  AgentSavedSessionTargetLoader.sameStorage(other, workspace)
            else { return false }
            return window.workspaceManager.modelRoutingTab(workspaceID: workspace.id, tabID: carrier.id) != nil
        }
    }

    /// Pin or unpin tabs in one window. The single pin mutation path for UI and agents.
    @MainActor
    static func setTabsPinned(
        _ pinned: Bool,
        tabIDs: Set<UUID>,
        promptManager: PromptViewModel,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil
    ) -> PromptViewModel.ComposeTabPinMutationReport {
        guard isMutationContextCurrent?() ?? true else {
            return PromptViewModel.ComposeTabPinMutationReport(updatedTabIDs: [], contextRejected: true)
        }
        return promptManager.setComposeTabsPinned(pinned, for: tabIDs, isMutationContextCurrent: nil)
    }

    /// Archive (stash) tabs in one window. The single archive mutation path for UI and agents.
    static func stashTabs(
        _ tabIDs: Set<UUID>,
        promptManager: PromptViewModel,
        expandCascade: Bool = true,
        isMutationContextCurrent: (@MainActor () -> Bool)? = nil,
        onProjectionRemovalCommitted: PromptViewModel.ComposeTabsProjectionRemovalCallback? = nil
    ) async -> PromptViewModel.ComposeTabMutationReport {
        let contextCurrent = if let isMutationContextCurrent {
            await isMutationContextCurrent()
        } else {
            true
        }
        guard contextCurrent else {
            return PromptViewModel.ComposeTabMutationReport(rejections: [
                .init(
                    kind: .stash,
                    reason: .mutationContextChanged,
                    tabID: nil,
                    message: "The workspace or selection changed before removal."
                )
            ])
        }
        return await promptManager.stashComposeTabs(
            withIDs: tabIDs,
            isMutationContextCurrent: nil,
            expandCascade: expandCascade,
            onProjectionRemovalCommitted: onProjectionRemovalCommitted
        )
    }

    // MARK: AgentSessionOrganizingBackend

    func state(of sessionID: UUID) -> AgentSessionOrganizeState? {
        states(of: [sessionID])[sessionID]
    }

    func states(of sessionIDs: [UUID]) -> [UUID: AgentSessionOrganizeState] {
        let windows = liveWindows()
        let ids = Set(sessionIDs)
        let locations = locations(for: ids, windows: windows)
        let statesByWindow = windows.map { AgentSessionCarrierResolver.authoritativeLiveSessionStatesOffMain(for: ids, in: $0) }
        return locations.mapValues { location in
            let id = location.sessionID
            return state(sessionID: id, location: location.location, runState: Self.runState(statesByWindow.compactMap { $0[id] }))
        }
    }

    func loadedSessionIDs() -> [UUID] {
        let windows = liveWindows()
        var seen: Set<UUID> = []
        var result: [UUID] = []
        for window in windows {
            guard let workspace = window.workspaceManager.w25_carrierSnapshot().activeWorkspace else { continue }
            let indexEntries = window.agentModeViewModel.sessionIndexStore.w25_snapshot().ownerValidatedSessionIndex
            for tab in workspace.composeTabs {
                let id = tab.activeAgentSessionID
                    ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, sessionIndex: indexEntries)?.id
                if let id, seen.insert(id).inserted { result.append(id) }
            }
            var idsByTab: [UUID: UUID] = [:]
            for entry in indexEntries.values where idsByTab[entry.tabID] == nil {
                idsByTab[entry.tabID] = entry.id
            }
            for stashed in workspace.stashedTabs {
                if let id = stashed.tab.activeAgentSessionID ?? idsByTab[stashed.tab.id], seen.insert(id).inserted { result.append(id) }
            }
        }
        return result
    }

    func pinnedSessionOrder(workspaceID: UUID) -> [UUID]? {
        guard let (window, workspace) = loadedWorkspace(workspaceID) else { return nil }
        let indexEntries = window.agentModeViewModel.sessionIndexStore.w25_snapshot().ownerValidatedSessionIndex
        let pinned = workspace.composeTabs.enumerated().compactMap { offset, tab -> (id: UUID, rank: Int?, date: Date, offset: Int)? in
            guard tab.isPinned else { return nil }
            let entry = tab.activeAgentSessionID.flatMap { indexEntries[$0] }
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, sessionIndex: indexEntries)
            guard let sessionID = tab.activeAgentSessionID ?? entry?.id else { return nil }
            let date = entry?.lastUserMessageAt ?? entry?.savedAt ?? tab.lastModified
            return (sessionID, tab.pinnedOrder, date, offset)
        }
        return pinned.sorted { lhs, rhs in
            switch (lhs.rank, rhs.rank) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.offset < rhs.offset
            }
        }.map(\.id)
    }

    func groupEntries(workspaceID: UUID) -> [(sessionID: UUID, group: String, order: Int?)]? {
        guard let (window, workspace) = loadedWorkspace(workspaceID) else { return nil }
        return groupEntries(window: window, workspace: workspace)
    }

    func rename(_ sessionID: UUID, to name: String) async -> Bool {
        await rename([sessionID: name]).contains(sessionID)
    }

    func rename(_ sessionIDs: [UUID], to name: String) async -> Set<UUID> {
        await rename(Dictionary(sessionIDs.map { ($0, name) }, uniquingKeysWith: { first, _ in first }))
    }

    func rename(_ names: [UUID: String]) async -> Set<UUID> {
        var attempted: [UUID: (original: Location, name: String)] = [:]
        for (window, entries) in await activeLocationsByWindowAsync(Array(names.keys)) {
            let runtimeScope = window.agentModeViewModel.w25_currentRuntimeScope
            for entry in entries {
                let location = entry.location
                guard let raw = names[entry.sessionID],
                      runtimeScope.sessions[location.tabID]?.activeAgentSessionID.map({ $0 == entry.sessionID }) ?? true
                else { continue }
                let name = AgentSession.validatedName(raw)
                let didRename: Bool = await MainActor.run {
                    let manager = window.workspaceManager
                    guard manager.activeWorkspaceID == location.workspaceID,
                          let before = manager.modelRoutingTab(workspaceID: location.workspaceID, tabID: location.tabID),
                          before.activeAgentSessionID == location.tab.activeAgentSessionID,
                          before.name != name
                    else { return false }
                    window.agentModeViewModel.renameSession(tabID: location.tabID, to: name)
                    return true
                }
                if didRename {
                    attempted[entry.sessionID] = (location, name)
                }
            }
        }
        // Read back one batch with the same carrier rules, including sessions
        // indexed by tab. A detached subscription can silently refuse a write.
        let after = await locationsAsync(for: Set(attempted.keys), windows: await liveWindowsAsync(), writableOnly: true)
        return Set(attempted.compactMap { id, change -> UUID? in
            guard let current = after[id]?.location, current.stashedTabID == nil,
                  current.window === change.original.window, current.workspaceID == change.original.workspaceID,
                  current.tabID == change.original.tabID, current.tab.name == change.name else { return nil }
            return id
        })
    }

    func setPinned(_ pinned: Bool, sessionIDs: [UUID]) async -> Set<UUID> {
        var changed: Set<UUID> = []
        for (window, entries) in await activeLocationsByWindowAsync(sessionIDs) {
            let workspaceID = entries[0].location.workspaceID
            let tabIDs = Set(entries.map(\.location.tabID))
            let report = await MainActor.run {
                window.promptManager.setComposeTabsPinned(
                    pinned,
                    for: tabIDs,
                    isMutationContextCurrent: { window.workspaceManager.activeWorkspaceID == workspaceID }
                )
            }
            for entry in entries where report.updatedTabIDs.contains(entry.location.tabID) {
                changed.insert(entry.sessionID)
            }
        }
        return changed
    }

    func setPinnedRanks(_ ranks: [UUID: Int?]) async -> Set<UUID> {
        await writeActiveTabField(Array(ranks.keys)) { tab, sessionID in
            guard tab.isPinned, let rank = ranks[sessionID], tab.pinnedOrder != rank else { return false }
            tab.pinnedOrder = rank
            return true
        }
    }

    func setGroup(_ group: String?, order: Int?, sessionIDs: [UUID]) async -> Set<UUID> {
        var changed: Set<UUID> = []
        for (window, entries) in await activeLocationsByWindowAsync(sessionIDs) {
            let tabIDs = Set(entries.map(\.location.tabID))
            let updated = await mutateActiveTabs(window: window, workspaceID: entries[0].location.workspaceID, tabIDs: tabIDs) { tab in
                guard tabIDs.contains(tab.id) else { return false }
                let nextOrder = group == nil ? nil : order
                guard tab.sidebarGroup != group || tab.sidebarGroupOrder != nextOrder else { return false }
                tab.sidebarGroup = group
                tab.sidebarGroupOrder = nextOrder
                return true
            }
            for entry in entries where updated.contains(entry.location.tabID) {
                changed.insert(entry.sessionID)
            }
        }
        return changed
    }

    func setGroups(_ groups: [UUID: (name: String?, order: Int?)]) async -> Set<UUID> {
        await writeActiveTabField(Array(groups.keys)) { tab, id in
            guard let group = groups[id] else { return false }
            let order = group.name == nil ? nil : group.order
            guard tab.sidebarGroup != group.name || tab.sidebarGroupOrder != order else { return false }
            tab.sidebarGroup = group.name
            tab.sidebarGroupOrder = order
            return true
        }
    }

    func setGroupOrderValues(_ values: [UUID: Int?]) async -> Set<UUID> {
        await writeActiveTabField(Array(values.keys)) { tab, sessionID in
            guard tab.sidebarGroup != nil, let value = values[sessionID], tab.sidebarGroupOrder != value else {
                return false
            }
            tab.sidebarGroupOrder = value
            return true
        }
    }

    private struct GroupOrderRowSnapshot: @unchecked Sendable {
        let row: AgentSessionCarrierResolver.Observation
        let identity: AgentSessionLifecycleAuthority.Identity?
    }

    private struct GroupOrderCommitPrep: @unchecked Sendable {
        let workspaceBefore: WorkspaceModel
        let identities: [GroupOrderRowSnapshot]
        let fileURL: URL?
        let tabOrders: [ObjectIdentifier: [UUID]]
    }

    private struct ArchivePreflightSnapshot: @unchecked Sendable {
        let capturedIdentity: AgentSessionLifecycleAuthority.Identity?
        let runtimeScope: AgentSessionRuntimeStore.Scope
    }

    private struct UnarchiveWorkspaceSnapshot: @unchecked Sendable {
        let ephemeral: Bool
        let stashes: [StashedTab]
        let tabs: [ComposeTabState]
    }

    private struct EphemeralStashVerification: @unchecked Sendable {
        let workspace: WorkspaceModel?
    }

    func commitGroupOrderValues(
        _ values: [UUID: Int?], workspaceID: UUID,
        expected: Set<AgentSessionGroupOrderEntry>, affectedSessionIDs: Set<UUID>,
        isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool
    ) async -> AgentSessionGroupOrderWriteOutcome {
        guard !values.isEmpty else { return .init() }
        let initialWindows = await liveWindowsAsync()
        let selectedWriter: WindowState? = await MainActor.run {
            let matching = initialWindows.filter { $0.workspaceManager.activeWorkspaceID == workspaceID }
            return matching.sorted(by: { $0.windowID < $1.windowID }).first(where: {
                $0.workspaceManager.canCommitComposeTabPresentation(workspaceID: workspaceID)
            })
        }
        guard let writer = selectedWriter else { return .init(failure: "workspace_writer_unavailable") }
        let manager = writer.workspaceManager
        let flushed = await MainActor.run {
            writer.promptManager.flushActiveComposeTabBeforeWorkspaceMutation(workspaceID: workspaceID)
        }
        guard flushed else {
            return .init(failure: "compose_flush_rejected")
        }
        let postFlushWindows = await liveWindowsAsync()
        // Flushing can invoke synchronous subscribers. Re-read every replica and all authority
        // after it, immediately before accepting the one workspace presentation mutation.
        let verifiedWorkspaceWindows: [WindowState]? = await MainActor.run {
            let workspaceWindows = postFlushWindows.filter {
                $0.workspaceManager.activeWorkspaceID == workspaceID
            }
            guard let writerWorkspace = manager.activeWorkspace,
                  manager.canCommitComposeTabPresentation(workspaceID: workspaceID),
                  workspaceWindows.allSatisfy({ window in
                      guard !window.isClosing, window.workspaceManager.activeWorkspaceID == workspaceID,
                            let workspace = window.workspaceManager.activeWorkspace,
                            workspace.isEphemeral == writerWorkspace.isEphemeral,
                            window.workspaceManager.workspaceFileURL(for: workspace) == manager.workspaceFileURL(for: writerWorkspace)
                      else { return false }
                      let entries = Self.groupEntriesOnMain(window: window, workspace: workspace)
                      return Set(entries.map { AgentSessionGroupOrderEntry(sessionID: $0.sessionID, group: $0.group, order: $0.order) }) == expected
                  })
            else { return nil }
            return workspaceWindows
        }
        guard let workspaceWindows = verifiedWorkspaceWindows else {
            return .init(failure: "group_state_changed")
        }
        let proof = await AgentSessionCarrierResolver.captureAsync(
            windows: await liveWindowsAsync(), sessionIDs: affectedSessionIDs
        )
        guard await proof.isCurrentAsync(), proof.ambiguousSessionIDs.isDisjoint(with: affectedSessionIDs),
              affectedSessionIDs.allSatisfy({ id in
                  guard let row = proof.uniqueLocations[id] else { return false }
                  return row.workspaceID == workspaceID && row.stashedTabID == nil
              }),
              Set(values.keys).isSubset(of: affectedSessionIDs)
        else { return .init(failure: "workspace_writer_unavailable") }
        let rows = proof.rows.filter { affectedSessionIDs.contains($0.sessionID) }
        let writerRows = rows.filter { $0.window === writer }
        guard Set(writerRows.map(\.sessionID)) == affectedSessionIDs,
              !Task.isCancelled, affectedSessionIDs.allSatisfy(isAuthorized)
        else { return .init(failure: "scope_no_longer_current") }
        let rowBox = rows.map { GroupOrderRowSnapshot(row: $0, identity: nil) }
        let commitPrep: GroupOrderCommitPrep? = await MainActor.run {
            guard let workspaceBefore = manager.activeWorkspace else { return nil }
            let identities = rowBox.map { item in
                GroupOrderRowSnapshot(
                    row: item.row,
                    identity: item.row.window.agentModeViewModel.agentSessionLifecycleIdentity(
                        tabID: item.row.tab.id, expectedSessionID: item.row.sessionID
                    )
                )
            }
            let fileURL = manager.workspaceFileURL(for: workspaceBefore)
            let tabOrders = Dictionary(uniqueKeysWithValues: workspaceWindows.map {
                (ObjectIdentifier($0), $0.workspaceManager.activeWorkspace?.composeTabs.map(\.id) ?? [])
            })
            return GroupOrderCommitPrep(
                workspaceBefore: workspaceBefore,
                identities: identities,
                fileURL: fileURL,
                tabOrders: tabOrders
            )
        }
        guard let commitPrep else { return .init(failure: "scope_no_longer_current") }
        let workspaceBefore = commitPrep.workspaceBefore
        let identities = commitPrep.identities
        let fileURL = commitPrep.fileURL
        let tabOrders = commitPrep.tabOrders
        let sessionByTab = Dictionary(uniqueKeysWithValues: writerRows.map { ($0.tab.id, $0.sessionID) })
        let writeTabIDs = Set(writerRows.filter { values.keys.contains($0.sessionID) }.map(\.tab.id))
        let writeOutcome: (changedTabs: Set<UUID>, published: Bool) = await MainActor.run {
            let changedTabs = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: writeTabIDs) { tabID, tab in
                guard let sessionID = sessionByTab[tabID], let value = values[sessionID] else { return }
                tab.sidebarGroupOrder = value
            }
            guard changedTabs == writeTabIDs else {
                return (changedTabs, false)
            }
            guard !writer.isClosing, manager.activeWorkspaceID == workspaceID, let published = manager.activeWorkspace else {
                return (changedTabs, false)
            }
            writer.promptManager.refreshComposeTabsFromWorkspace(published)
            manager.markWorkspaceDirty()
            return (changedTabs, true)
        }
        guard writeOutcome.changedTabs == writeTabIDs else {
            return .init(failure: "group_state_changed", localChanges: !writeOutcome.changedTabs.isEmpty)
        }
        guard writeOutcome.published else {
            return .init(failure: "group_projection_changed", localChanges: true)
        }
        let persistence = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
        let workingCommitted: Bool = if case let .rejected(rejection) = persistence { rejection.workingCommitted } else { false }
        guard (persistence.acceptedForLifecycleAdmission && persistence.workspaceID == workspaceID) || workingCommitted else {
            return .init(failure: "group_persistence_rejected", localChanges: true)
        }
        let durable = workspaceBefore.isEphemeral ? nil : await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID)
        if !workspaceBefore.isEphemeral {
            let durableTabs = Dictionary(grouping: durable?.composeTabs ?? [], by: \.id)
            guard durable?.id == workspaceID, durable?.composeTabs.map(\.id) == workspaceBefore.composeTabs.map(\.id),
                  writerRows.allSatisfy({ row in
                      guard let tabs = durableTabs[row.tab.id], tabs.count == 1 else { return false }
                      var expectedTab = row.tab
                      if let value = values[row.sessionID] { expectedTab.sidebarGroupOrder = value }
                      return tabs[0] == expectedTab
                  }) else { return .init(failure: "group_persistence_unconfirmed", localChanges: true, persistenceConfirmed: workingCommitted) }
        }
        // A committed write is never rolled back because a later route or projection changed.
        // Only the precise acknowledged rank difference is allowed in this new identity proof.
        let transitions = Dictionary(uniqueKeysWithValues: writerRows.compactMap { row -> (UUID, AgentSessionCarrierResolver.AcknowledgedGroupOrder)? in
            guard let after = values[row.sessionID], let group = row.tab.sidebarGroup else { return nil }
            return (row.sessionID, .init(workspaceID: workspaceID, tabID: row.tab.id, group: group, before: row.tab.sidebarGroupOrder, after: after))
        })
        let persisted = !workspaceBefore.isEphemeral
        let expectedRowCount = rows.count
        let workspaceBeforeIsEphemeral = workspaceBefore.isEphemeral
        func currentProjection() async -> AgentSessionCarrierResolver.Snapshot? {
            let current = await AgentSessionCarrierResolver.captureAsync(
                windows: await liveWindowsAsync(), sessionIDs: affectedSessionIDs, acknowledgedGroupOrders: transitions
            )
            guard await current.isCurrentAsync(), current.ambiguousSessionIDs.isDisjoint(with: affectedSessionIDs),
                  current.rows.count == expectedRowCount
            else { return nil }
            let freshRows = current.rows.map { GroupOrderRowSnapshot(row: $0, identity: nil) }
            let verified = await MainActor.run {
                identities.allSatisfy { item in
                    let row = item.row
                    guard !row.window.isClosing, row.window.workspaceManager.activeWorkspaceID == workspaceID,
                          let workspace = row.window.workspaceManager.activeWorkspace,
                          workspace.isEphemeral == workspaceBeforeIsEphemeral,
                          row.window.workspaceManager.workspaceFileURL(for: workspace) == fileURL,
                          workspace.composeTabs.map(\.id) == tabOrders[ObjectIdentifier(row.window)],
                          row.window.agentModeViewModel.agentSessionLifecycleIdentity(tabID: row.tab.id, expectedSessionID: row.sessionID) == item.identity,
                          let fresh = freshRows.first(where: { $0.row.window === row.window && $0.row.sessionID == row.sessionID })?.row
                    else { return false }
                    var expectedTab = row.tab
                    if values.keys.contains(row.sessionID) { expectedTab.sidebarGroupOrder = fresh.tab.sidebarGroupOrder }
                    return fresh.workspaceID == workspaceID && fresh.tab.id == row.tab.id && fresh.stashedTabID == nil
                        && fresh.workspaceName == row.workspaceName && fresh.tab == expectedTab
                        && fresh.entry == row.entry && fresh.hasCurrentMetadataOwner == row.hasCurrentMetadataOwner
                }
            }
            return verified ? current : nil
        }
        // Project fields only, after writer acknowledgement. Peers do not issue another save or
        // replace whole workspace documents, and a new/changed carrier is never silently retargeted.
        for peer in workspaceWindows where peer !== writer {
            guard let current = await currentProjection() else {
                return .init(changed: Set(values.keys), failure: "group_projection_changed", localChanges: true, persistenceConfirmed: persisted)
            }
            let peerRows = current.rows.filter { $0.window === peer && values.keys.contains($0.sessionID) }
            let peerSessionByTab = Dictionary(uniqueKeysWithValues: peerRows.map { ($0.tab.id, $0.sessionID) })
            await MainActor.run {
                _ = peer.workspaceManager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: Set(peerSessionByTab.keys)) { tabID, tab in
                    guard let sessionID = peerSessionByTab[tabID], let value = values[sessionID] else { return }
                    tab.sidebarGroupOrder = value
                }
                if let workspace = peer.workspaceManager.activeWorkspace {
                    peer.promptManager.refreshComposeTabsFromWorkspace(workspace)
                }
            }
        }
        guard let settled = await currentProjection(), settled.rows.allSatisfy({ row in
            guard let value = values[row.sessionID] else { return true }
            return row.tab.sidebarGroupOrder == value
        }) else { return .init(changed: Set(values.keys), failure: "group_projection_changed", localChanges: true, persistenceConfirmed: persisted) }
        guard !Task.isCancelled, affectedSessionIDs.allSatisfy(isAuthorized) else {
            return .init(changed: Set(values.keys), failure: "scope_no_longer_current", localChanges: true, persistenceConfirmed: persisted)
        }
        return .init(
            changed: Set(values.keys), failure: workingCommitted ? "group_save_incomplete" : nil,
            localChanges: true, persistenceConfirmed: persisted
        )
    }

    @MainActor
    private static func groupEntriesOnMain(window: WindowState, workspace: WorkspaceModel) -> [(sessionID: UUID, group: String, order: Int?)] {
        let indexEntries = window.agentModeViewModel.ownerValidatedSessionIndex
        return workspace.composeTabs.compactMap { tab in
            guard let group = tab.sidebarGroup else { return nil }
            let sessionID = tab.activeAgentSessionID
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, sessionIndex: indexEntries)?.id
            guard let sessionID else { return nil }
            return (sessionID, group, tab.sidebarGroupOrder)
        }
    }

    private func groupEntries(window: WindowState, workspace: WorkspaceModel) -> [(sessionID: UUID, group: String, order: Int?)] {
        let indexEntries = window.agentModeViewModel.sessionIndexStore.w25_snapshot().ownerValidatedSessionIndex
        return workspace.composeTabs.compactMap { tab in
            guard let group = tab.sidebarGroup else { return nil }
            let sessionID = tab.activeAgentSessionID
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, sessionIndex: indexEntries)?.id
            guard let sessionID else { return nil }
            return (sessionID, group, tab.sidebarGroupOrder)
        }
    }

    func archive(_ sessionIDs: [UUID], isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool) async -> AgentSessionArchiveOutcome {
        var outcome = AgentSessionArchiveOutcome()
        for (window, entries) in await activeLocationsByWindowAsync(sessionIDs) {
            let workspaceID = entries[0].location.workspaceID
            let manager = window.workspaceManager
            var pending: [(entry: LocatedSession, stashID: UUID)] = []
            // One stash per session, each guarded by that session's own check. Only the
            // authorized tabs: an agent never archives children it was not authorized for.
            for entry in entries {
                let sessionID = entry.sessionID
                let tabID = entry.location.tabID
                let capturedBinding = entry.location.tab.activeAgentSessionID
                let viewModel = window.agentModeViewModel
                guard let writableBefore = await locateAsync(sessionID),
                      writableBefore.window === window,
                      writableBefore.workspaceID == workspaceID,
                      writableBefore.tabID == tabID,
                      writableBefore.stashedTabID == nil
                else { continue }
                let preflight = await MainActor.run {
                    ArchivePreflightSnapshot(
                        capturedIdentity: viewModel.agentSessionLifecycleIdentity(tabID: tabID, expectedSessionID: sessionID),
                        runtimeScope: viewModel.runtimeSessionStore
                    )
                }
                guard preflight.runtimeScope.sessions[tabID]?.activeAgentSessionID.map({ $0 == sessionID }) ?? true,
                      isAuthorized(sessionID)
                else { continue }
                let candidateWindows = await liveWindowsAsync()
                let capturedIdentity = preflight.capturedIdentity
                let report = await window.promptManager.stashComposeTabs(
                    withIDs: [tabID],
                    isMutationContextCurrent: {
                        guard AgentSessionCarrierResolver.hasUniqueWritableMainActorCarrier(
                            windows: candidateWindows,
                            sessionID: sessionID,
                            expectedWindow: window,
                            workspaceID: workspaceID,
                            tabID: tabID
                        ),
                            manager.activeWorkspaceID == workspaceID,
                            let currentTab = manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
                            currentTab.activeAgentSessionID == capturedBinding,
                            viewModel.agentSessionLifecycleIdentity(tabID: tabID, expectedSessionID: sessionID) == capturedIdentity
                        else { return false }
                        // An unloaded legacy carrier may have only an owner-validated index binding.
                        return capturedBinding == sessionID
                            || (capturedBinding == nil && viewModel.ownerValidatedSessionIndex[sessionID]?.tabID == tabID)
                    },
                    expandCascade: false
                )
                guard report.removedComposeTabIDs.contains(tabID) else { continue }
                let carrierSnapshot = await MainActor.run {
                    EphemeralStashVerification(workspace: manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace)
                }
                guard let stashID = report.stashIDsByComposeTabID[tabID],
                      let current = carrierSnapshot.workspace
                else {
                    outcome.failures[sessionID] = .init(reason: "target_changed", localChanges: true)
                    continue
                }
                if current.isEphemeral {
                    if let stash = current.stashedTabs.first(where: { $0.id == stashID && $0.tab.id == tabID }),
                       stash.tab.activeAgentSessionID == sessionID || (stash.tab.activeAgentSessionID == nil && capturedBinding == nil),
                       !current.composeTabs.contains(where: { $0.id == tabID })
                    {
                        outcome.archived.insert(sessionID)
                    } else {
                        outcome.failures[sessionID] = .init(reason: "target_changed", localChanges: true)
                    }
                } else {
                    pending.append((entry, stashID))
                }
            }
            guard !pending.isEmpty else { continue }
            let persistence = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
            let accepted = persistence.acceptedForLifecycleAdmission && persistence.workspaceID == workspaceID
            // The stash schedules its ordinary save independent of this call, even if the
            // caller cancels during cleanup. Verify its exact durable wrapper before success.
            let durable = await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID)
            let stashedTabs = durable?.stashedTabs ?? []
            let stashesByTabID = Dictionary(grouping: stashedTabs, by: \.tab.id)
            let stashesBySessionID = Dictionary(
                grouping: stashedTabs.compactMap(\.tab.activeAgentSessionID),
                by: { $0 }
            )
            let activeTabIDs = Set((durable?.composeTabs ?? []).map(\.id))
            let activeSessionIDs = Set((durable?.composeTabs ?? []).compactMap(\.activeAgentSessionID))
            for (entry, stashID) in pending {
                let id = entry.sessionID
                let tabID = entry.location.tabID
                let stashes = stashesByTabID[tabID] ?? []
                let writtenBinding = stashes.first?.tab.activeAgentSessionID
                let bindingMatches = writtenBinding == id
                    || (writtenBinding == nil && entry.location.tab.activeAgentSessionID == nil)
                let persisted = stashes.count == 1 && stashes[0].id == stashID && bindingMatches
                    && (stashesBySessionID[id]?.count ?? 0) == (writtenBinding == nil ? 0 : 1)
                    && !activeTabIDs.contains(tabID) && !activeSessionIDs.contains(id)
                if accepted, persisted {
                    outcome.archived.insert(id)
                } else {
                    outcome.failures[id] = .init(
                        reason: accepted ? "persistence_unconfirmed" : "persistence_rejected",
                        localChanges: true, persistenceConfirmed: persisted
                    )
                }
            }
        }
        return outcome
    }

    /// Archive one already-admitted group as a single guarded stash. Unlike ordinary archive,
    /// an owned subagent must have an exact durable binding rather than inferred placement.
    func archiveOwnedSubagents(
        _ sessionIDs: Set<UUID>, in window: WindowState, workspaceID: UUID,
        validateBeforeRequiredSave: @escaping @AgentSessionActor () async -> Bool,
        isAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async -> AgentSessionArchiveOutcome {
        var outcome = AgentSessionArchiveOutcome()
        guard !sessionIDs.isEmpty, isAuthorized() else { return outcome }
        let manager = window.workspaceManager
        let initialWindows = await liveWindowsAsync()
        let expected = await locationsAsync(for: sessionIDs, windows: initialWindows, writableOnly: true)
        guard expected.count == sessionIDs.count, expected.values.allSatisfy({ row in
            row.location.window === window && row.location.workspaceID == workspaceID
                && row.location.stashedTabID == nil && row.location.tab.activeAgentSessionID == row.sessionID
        }) else { return outcome }
        let tabIDs = Set(expected.values.map(\.location.tabID))
        guard tabIDs.count == sessionIDs.count else { return outcome }
        let expectedTabsBySession = Dictionary(uniqueKeysWithValues: expected.map { ($0.key, $0.value.location.tabID) })
        let validateOwnedBeforeSave: @AgentSessionActor () async -> Bool = { [weak self] in
            guard let self, isAuthorized() else { return false }
            let currentWindows = await self.liveWindowsAsync()
            let current = await self.locationsAsync(for: sessionIDs, windows: currentWindows, writableOnly: true)
            guard expected.allSatisfy({ id, prior in
                guard let found = current[id]?.location else { return false }
                return found.window === window && found.workspaceID == workspaceID
                    && found.tabID == prior.location.tabID && found.stashedTabID == nil
                    && found.tab.activeAgentSessionID == id
            }) else { return false }
            return await validateBeforeRequiredSave()
        }
        let report = await window.promptManager.stashComposeTabs(
            withIDs: tabIDs,
            isMutationContextCurrent: {
                guard manager.activeWorkspaceID == workspaceID else { return false }
                return expectedTabsBySession.allSatisfy { id, expectedTabID in
                    AgentSessionCarrierResolver.hasUniqueWritableMainActorCarrier(
                        windows: initialWindows,
                        sessionID: id,
                        expectedWindow: window,
                        workspaceID: workspaceID,
                        tabID: expectedTabID
                    )
                }
            },
            postPreflightAsyncValidation: { await isAuthorized() },
            validateBeforeRequiredSave: { await validateOwnedBeforeSave() },
            expandCascade: false
        )
        guard !report.removedComposeTabIDs.isEmpty else { return outcome }
        let saved: WorkspaceModel?
        let accepted: Bool
        let currentCarrier = await MainActor.run {
            EphemeralStashVerification(workspace: manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace)
        }
        if let current = currentCarrier.workspace, current.isEphemeral {
            saved = current
            accepted = true
        } else {
            let persistence = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
            accepted = persistence.acceptedForLifecycleAdmission && persistence.workspaceID == workspaceID
            saved = await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID)
        }
        let stashesByTab = Dictionary(grouping: saved?.stashedTabs ?? [], by: \.tab.id)
        let stashesBySession = Dictionary(grouping: (saved?.stashedTabs ?? []).compactMap(\.tab.activeAgentSessionID), by: { $0 })
        let activeTabs = Set((saved?.composeTabs ?? []).map(\.id))
        let activeSessions = Set((saved?.composeTabs ?? []).compactMap(\.activeAgentSessionID))
        let unsettledTabs = Set(report.cleanupIssues.map(\.tabID))
        for (id, prior) in expected {
            let tabID = prior.location.tabID
            guard report.removedComposeTabIDs.contains(tabID) else { continue }
            let stashes = stashesByTab[tabID] ?? []
            let confirmed = stashes.count == 1 && stashes[0].id == report.stashIDsByComposeTabID[tabID]
                && stashes[0].tab.activeAgentSessionID == id && stashesBySession[id]?.count == 1
                && !activeTabs.contains(tabID) && !activeSessions.contains(id)
            outcome.recordOwnedStash(id, saveAccepted: accepted, matchesReadback: confirmed, runtimeSettled: !unsettledTabs.contains(tabID))
        }
        return outcome
    }

    func runState(of sessionID: UUID) -> DomainDelegationScopeTargetState {
        runStates(of: [sessionID])[sessionID] ?? .idle
    }

    func runStates(of sessionIDs: [UUID]) -> [UUID: DomainDelegationScopeTargetState] {
        let ids = Set(sessionIDs)
        let windows = liveWindows()
        let windowStates = windows.map { AgentSessionCarrierResolver.authoritativeLiveSessionStatesOffMain(for: ids, in: $0) }
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            let storeState = Self.runtimeStoreRunState(for: id, in: runtimeStore)
            let perWindow = Self.runState(windowStates.compactMap { $0[id] })
            let combined: DomainDelegationScopeTargetState = switch (storeState, perWindow) {
            case (.running, _), (_, .running): .running
            case (.unknown, _), (_, .unknown): .unknown
            default: .idle
            }
            return (id, combined)
        })
    }

    private static func runtimeStoreRunState(
        for sessionID: UUID, in store: AgentSessionRuntimeStore
    ) -> DomainDelegationScopeTargetState {
        switch store.resolveWriter(sessionID: sessionID) {
        case let .unique(writer):
            writer.session.runState.isActive ? .running : .idle
        case .conflicting, .unavailable(.bindingTransition), .unavailable(.unscopedBinding):
            .unknown
        case .unavailable(.absent):
            .idle
        }
    }

    private static func runState(_ states: [AgentModeViewModel.AuthoritativeLiveSessionState]) -> DomainDelegationScopeTargetState {
        if states.contains(.running) { return .running }
        if states.contains(.ambiguous) { return .unknown }
        return .idle
    }

    func unarchive(
        _ sessionIDs: [UUID], isAuthorized: @escaping @AgentSessionActor (UUID) -> Bool
    ) async -> AgentSessionUnarchiveOutcome {
        var outcome = AgentSessionUnarchiveOutcome()
        var byWindow: [Int: (WindowState, [(UUID, Location)])] = [:]
        let initial = await locationsAsync(for: Set(sessionIDs), windows: await liveWindowsAsync(), writableOnly: true)
        var seen: Set<UUID> = []
        for sessionID in sessionIDs where seen.insert(sessionID).inserted {
            guard let location = initial[sessionID]?.location else {
                let evidence = await AgentSessionCarrierResolver.captureAsync(
                    windows: await liveWindowsAsync(), sessionIDs: [sessionID]
                )
                let reason = evidence.replicatedSessionIDs.contains(sessionID) ? "replicated_binding"
                    : evidence.ambiguousSessionIDs.contains(sessionID) ? "ambiguous_binding" : "archived_carrier_unavailable"
                outcome.failures[sessionID] = .init(reason: reason)
                continue
            }
            guard location.stashedTabID != nil else {
                outcome.failures[sessionID] = .init(reason: "not_archived")
                continue
            }
            byWindow[location.window.windowID, default: (location.window, [])].1.append((sessionID, location))
        }
        for windowID in byWindow.keys.sorted() {
            guard let (window, entries) = byWindow[windowID] else { continue }
            let manager = window.workspaceManager
            let workspaceID = entries[0].1.workspaceID
            let flushed = await MainActor.run {
                window.promptManager.flushActiveComposeTabBeforeWorkspaceMutation(workspaceID: workspaceID)
            }
            guard flushed else {
                for (id, _) in entries {
                    outcome.failures[id] = .init(reason: "compose_flush_rejected")
                }
                continue
            }
            // Flush callbacks and the preceding window's save can change a same-workspace carrier.
            // Reuse the indexed resolver for this region, never the pre-await locations as authority.
            let current = await locationsAsync(for: Set(entries.map(\.0)), windows: await liveWindowsAsync(), writableOnly: true)
            let snapshot: UnarchiveWorkspaceSnapshot? = await MainActor.run {
                guard manager.activeWorkspaceID == workspaceID,
                      let index = manager.workspaces.firstIndex(where: { $0.id == workspaceID })
                else { return nil }
                return UnarchiveWorkspaceSnapshot(
                    ephemeral: manager.workspaces[index].isEphemeral,
                    stashes: manager.workspaces[index].stashedTabs,
                    tabs: manager.workspaces[index].composeTabs
                )
            }
            guard let snapshot else {
                for (id, _) in entries {
                    outcome.failures[id] = .init(reason: "workspace_changed")
                }
                continue
            }
            let ephemeral = snapshot.ephemeral
            let stashes = snapshot.stashes
            var stashIndexByID: [UUID: Int] = [:]
            for stashIndex in stashes.indices where stashIndexByID[stashes[stashIndex].id] == nil {
                stashIndexByID[stashes[stashIndex].id] = stashIndex
            }
            var tabs = snapshot.tabs
            var activeTabIDs = Set(tabs.map(\.id))
            var removedIndexes: Set<Int> = []
            var changed: [(UUID, Location)] = []
            for (sessionID, original) in entries {
                guard !Task.isCancelled, isAuthorized(sessionID) else {
                    outcome.failures[sessionID] = .init(reason: "scope_no_longer_current")
                    continue
                }
                guard let location = current[sessionID]?.location,
                      location.window === window, location.workspaceID == workspaceID,
                      location.tabID == original.tabID, location.stashedTabID == original.stashedTabID,
                      let stashID = location.stashedTabID, let stashIndex = stashIndexByID[stashID],
                      !removedIndexes.contains(stashIndex)
                else {
                    outcome.failures[sessionID] = .init(reason: "target_changed")
                    continue
                }
                var tab = stashes[stashIndex].tab
                guard activeTabIDs.insert(tab.id).inserted else {
                    outcome.failures[sessionID] = .init(reason: "tab_id_conflict")
                    continue
                }
                tab.lastModified = Date()
                removedIndexes.insert(stashIndex)
                tabs.append(tab)
                changed.append((sessionID, location))
            }
            guard !changed.isEmpty else { continue }
            let updatedTabs = tabs
            let remainingStashes = stashes.indices.filter { !removedIndexes.contains($0) }.map { stashes[$0] }
            let replacementResult: (replaced: Bool, published: Bool) = await MainActor.run {
                guard manager.replaceComposeTabCarriers(
                    workspaceID: workspaceID,
                    composeTabs: updatedTabs,
                    stashedTabs: remainingStashes,
                    dateModified: Date()
                ) else {
                    return (false, false)
                }
                // Synchronous publication subscribers may replace or reorder the catalog. An
                // admitted publication is still a local effect, even if its owner has changed.
                guard manager.activeWorkspaceID == workspaceID,
                      let published = manager.composeTabCarrierWorkspace(workspaceID: workspaceID)
                else {
                    return (true, false)
                }
                window.promptManager.refreshComposeTabsFromWorkspace(published.workspace)
                manager.markWorkspaceDirty()
                return (true, true)
            }
            guard replacementResult.replaced else {
                for (id, _) in changed {
                    outcome.failures[id] = .init(reason: "target_changed")
                }
                continue
            }
            guard replacementResult.published else {
                for (id, _) in changed {
                    outcome.failures[id] = .init(reason: "target_changed", localChanges: true)
                }
                continue
            }
            let persistence = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
            guard persistence.acceptedForLifecycleAdmission, persistence.workspaceID == workspaceID else {
                for (id, _) in changed {
                    outcome.failures[id] = .init(reason: "persistence_rejected", localChanges: true)
                }
                continue
            }
            // A queued save can win first and make this save unnecessary. Check the existing
            // persistence owner's exact workspace, rather than equating .notRequired with durability.
            let durable = ephemeral ? nil : await manager.durableWorkspaceForMutationReadback(workspaceID: workspaceID)
            let readback = await locationsAsync(for: Set(changed.map(\.0)), windows: await liveWindowsAsync(), writableOnly: true)
            // Decode/read one workspace once; do not rescan its tab arrays for every requested ID.
            let durableTabs = Dictionary(grouping: durable?.composeTabs ?? [], by: \.id)
            let durableBindings = Dictionary(grouping: (durable?.composeTabs ?? []).filter { $0.activeAgentSessionID != nil }, by: \.activeAgentSessionID)
            let durableStashedTabs = Set((durable?.stashedTabs ?? []).map(\.tab.id))
            let durableStashedSessions = Set((durable?.stashedTabs ?? []).compactMap(\.tab.activeAgentSessionID))
            for (id, original) in changed {
                let carriers = durableTabs[original.tabID] ?? []
                let persisted = durable?.id == workspaceID && carriers.count == 1
                    && (
                        carriers[0].activeAgentSessionID == id
                            || (carriers[0].activeAgentSessionID == nil && original.tab.activeAgentSessionID == nil)
                    )
                    && !durableStashedTabs.contains(original.tabID) && !durableStashedSessions.contains(id)
                    && !(durableBindings[id] ?? []).contains { $0.id != original.tabID }
                guard ephemeral || persisted else {
                    outcome.failures[id] = .init(reason: "persistence_unconfirmed", localChanges: true)
                    continue
                }
                guard let location = readback[id]?.location,
                      location.window === window, location.workspaceID == workspaceID,
                      location.tabID == original.tabID, location.stashedTabID == nil
                else {
                    outcome.failures[id] = .init(reason: "target_changed", localChanges: true, persistenceConfirmed: persisted)
                    continue
                }
                guard !Task.isCancelled, isAuthorized(id) else {
                    outcome.failures[id] = .init(reason: "scope_no_longer_current", localChanges: true, persistenceConfirmed: persisted)
                    continue
                }
                outcome.restored.insert(id)
            }
        }
        return outcome
    }

    func stopRun(
        _ sessionID: UUID, isStillAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async -> AgentSessionRunStopOutcome {
        guard !Task.isCancelled, let target = await captureRunStopTargetAsync(sessionID) else {
            return .init(initiatedCancellation: false, stopped: false)
        }
        var stopped = false
        let recorder = AgentRunCancellationOutcomeRecorder(
            expectedOwnership: target.ownership, expectedRunID: target.runID, expectedBinding: target.binding,
            onAcceptedPrimaryPublication: { _ in stopped = true }
        )
        let admission = AgentRunCancellationAdmission(
            scope: .activeRun, session: target.session, binding: target.binding,
            expectedOwnership: target.ownership, expectedRunID: target.runID,
            cancellationGeneration: target.cancellationGeneration, pendingStartFence: nil,
            validateAndClaim: { [weak self] in
                guard let self, !Task.isCancelled, isStillAuthorized(),
                      let current = captureRunStopTarget(sessionID)
                else { return false }
                return current.writer.identity == target.writer.identity && current.writer.isCurrent
                    && current.session === target.session
                    && current.workspaceID == target.workspaceID && current.tabID == target.tabID
                    && current.binding == target.binding && current.ownership == target.ownership
                    && current.runID == target.runID && current.cancellationGeneration == target.cancellationGeneration
            }
        )
        _ = await target.linkExecution.cancelAgentRunForSessionLink(
            session: target.session, admission: admission, outcomeRecorder: recorder,
            completion: .terminalPublished
        )
        return .init(initiatedCancellation: recorder.initiatedCancellation, stopped: stopped)
    }

    private struct RunStopTarget {
        let writer: AgentSessionRuntimeStore.Writer
        let workspaceID: UUID
        let tabID: UUID
        let session: AgentModeViewModel.TabSession
        let linkExecution: AgentSessionLinkExecutionRuntime
        let binding: AgentPersistentSessionBindingIdentity
        let ownership: AgentRunOwnership
        let runID: UUID
        let cancellationGeneration: UUID
    }

    private func baseRunStopTarget(_ sessionID: UUID) -> RunStopTarget? {
        guard case let .unique(writer) = runtimeStore.resolveWriter(sessionID: sessionID),
              writer.isCurrent,
              let linkExecution = writer.scope.linkExecution
        else { return nil }
        let session = writer.session
        guard session.runState.isActive,
              !session.terminalCommitInProgress,
              let binding = session.persistentSessionBindingIdentity,
              let ownership = session.activeRunOwnership,
              let runID = session.runID
        else { return nil }
        return RunStopTarget(
            writer: writer, workspaceID: writer.identity.workspaceID,
            tabID: session.tabID, session: session, linkExecution: linkExecution,
            binding: binding, ownership: ownership, runID: runID,
            cancellationGeneration: session.stopState.cancellationGeneration
        )
    }

    private func captureRunStopTargetAsync(_ sessionID: UUID) async -> RunStopTarget? {
        guard let target = baseRunStopTarget(sessionID) else { return nil }
        let windows = await liveWindowsAsync()
        if !windows.isEmpty {
            let capture = await AgentSessionCarrierResolver.captureAsync(windows: windows, sessionIDs: [sessionID])
            guard !capture.ambiguousSessionIDs.contains(sessionID),
                  capture.affectedWorkspaceIDs(for: sessionID).allSatisfy({ $0 == target.workspaceID })
            else { return nil }
            if let location = capture.uniqueLocations[sessionID] {
                guard location.stashedTabID == nil,
                      location.workspaceID == target.workspaceID,
                      location.tab.id == target.tabID else { return nil }
            }
            let session = target.session
            let windowsAgree = await MainActor.run {
                windows.allSatisfy { window in
                    guard let result = window.agentModeViewModel.authoritativeLiveSessions(for: [sessionID])[sessionID] else { return false }
                    switch result {
                    case .failure:
                        return false
                    case .success(nil):
                        return true
                    case let .success(windowSession?):
                        return windowSession === session
                    }
                }
            }
            guard windowsAgree else { return nil }
        }
        return target
    }

    /// Resolves the live runtime owner through `AgentSessionRuntimeStore`, then verifies open
    /// windows hold no conflicting carrier, stashed tab, or competing live object.
    private func captureRunStopTarget(_ sessionID: UUID) -> RunStopTarget? {
        guard let target = baseRunStopTarget(sessionID) else { return nil }
        let windows = liveWindows()
        if !windows.isEmpty {
            let capture = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: [sessionID])
            guard !capture.ambiguousSessionIDs.contains(sessionID),
                  capture.affectedWorkspaceIDs(for: sessionID).allSatisfy({ $0 == target.workspaceID })
            else { return nil }
            if let location = capture.uniqueLocations[sessionID] {
                guard location.stashedTabID == nil,
                      location.workspaceID == target.workspaceID,
                      location.tab.id == target.tabID else { return nil }
            }
            let session = target.session
            let windowsAgree = windows.allSatisfy { window in
                let scope = window.agentModeViewModel.w25_currentRuntimeScope
                let matching = scope.sessions.values.filter { $0.activeAgentSessionID == sessionID }
                guard matching.count <= 1 else { return false }
                if let windowSession = matching.first {
                    return windowSession === session
                }
                return true
            }
            guard windowsAgree else { return nil }
        }
        return target
    }

    // MARK: Private

    private func liveWindows() -> [WindowState] {
        if let windowsProvider {
            return windowsProvider()
        }
        return WindowStatesManager.liveWindowsSnapshot()
    }

    private func liveWindowsAsync() async -> [WindowState] {
        if let windowsProvider {
            let candidateWindows = windowsProvider()
            return await MainActor.run { candidateWindows.filter { !$0.isClosing } }
        }
        return await MainActor.run { WindowStatesManager.shared.allWindows.filter { !$0.isClosing } }
    }

    private func loadedWorkspace(_ workspaceID: UUID) -> (WindowState, WorkspaceModel)? {
        for window in liveWindows() {
            if let workspace = window.workspaceManager.w25_carrierSnapshot().activeWorkspace, workspace.id == workspaceID {
                return (window, workspace)
            }
        }
        return nil
    }

    private func locate(_ sessionID: UUID) -> Location? {
        locations(for: [sessionID], windows: liveWindows(), writableOnly: true)[sessionID]?.location
    }

    private func locateAsync(_ sessionID: UUID) async -> Location? {
        await locationsAsync(for: [sessionID], windows: await liveWindowsAsync(), writableOnly: true)[sessionID]?.location
    }

    /// Equal replicas may supply a read value. Writes additionally require one presentation
    /// owner until canonical commit and revision-pinned peer projection are available.
    private func locations(
        for requested: Set<UUID>, windows: [WindowState], writableOnly: Bool = false
    ) -> [UUID: LocatedSession] {
        let snapshot = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: requested)
        let locations = snapshot.uniqueLocations.filter { !writableOnly || !snapshot.replicatedSessionIDs.contains($0.key) }
        return locations.mapValues { row in
            (row.sessionID, Location(
                window: row.window, workspaceID: row.workspaceID, tabID: row.tab.id,
                stashedTabID: row.stashedTabID, tab: row.tab
            ))
        }
    }

    private func locationsAsync(
        for requested: Set<UUID>, windows: [WindowState], writableOnly: Bool = false
    ) async -> [UUID: LocatedSession] {
        let snapshot = await AgentSessionCarrierResolver.captureAsync(windows: windows, sessionIDs: requested)
        let locations = snapshot.uniqueLocations.filter { !writableOnly || !snapshot.replicatedSessionIDs.contains($0.key) }
        return locations.mapValues { row in
            (row.sessionID, Location(
                window: row.window, workspaceID: row.workspaceID, tabID: row.tab.id,
                stashedTabID: row.stashedTabID, tab: row.tab
            ))
        }
    }

    private func state(sessionID: UUID, location: Location, runState: DomainDelegationScopeTargetState) -> AgentSessionOrganizeState {
        AgentSessionOrganizeState(
            sessionID: sessionID,
            workspaceID: location.workspaceID,
            tabID: location.tabID,
            name: location.tab.name,
            isArchived: location.stashedTabID != nil,
            isPinned: location.tab.isPinned,
            pinnedOrder: location.tab.pinnedOrder,
            sidebarGroup: location.tab.sidebarGroup,
            sidebarGroupOrder: location.tab.sidebarGroupOrder,
            runState: runState
        )
    }

    private typealias LocatedSession = (sessionID: UUID, location: Location)

    /// Active (non-archived) locations grouped by window, in first-seen order.
    private func activeLocationsByWindow(_ sessionIDs: [UUID]) -> [(WindowState, [LocatedSession])] {
        var order: [Int] = []
        var groups: [Int: (WindowState, [LocatedSession])] = [:]
        let locations = locations(for: Set(sessionIDs), windows: liveWindows(), writableOnly: true)
        for sessionID in sessionIDs {
            guard let location = locations[sessionID]?.location, location.stashedTabID == nil else { continue }
            let key = location.window.windowID
            if groups[key] == nil {
                order.append(key)
                groups[key] = (location.window, [])
            }
            groups[key]?.1.append((sessionID, location))
        }
        return order.compactMap { groups[$0] }
    }

    private func activeLocationsByWindowAsync(_ sessionIDs: [UUID]) async -> [(WindowState, [LocatedSession])] {
        var order: [Int] = []
        var groups: [Int: (WindowState, [LocatedSession])] = [:]
        let locations = await locationsAsync(for: Set(sessionIDs), windows: await liveWindowsAsync(), writableOnly: true)
        for sessionID in sessionIDs {
            guard let location = locations[sessionID]?.location, location.stashedTabID == nil else { continue }
            let key = location.window.windowID
            if groups[key] == nil {
                order.append(key)
                groups[key] = (location.window, [])
            }
            groups[key]?.1.append((sessionID, location))
        }
        return order.compactMap { groups[$0] }
    }

    /// Writes one field on the active tabs carrying `sessionIDs`, one workspace write per window.
    private func writeActiveTabField(
        _ sessionIDs: [UUID],
        _ write: @escaping @Sendable (inout WorkspaceManagerViewModel.ComposeTabPresentation, UUID) -> Bool
    ) async -> Set<UUID> {
        var changed: Set<UUID> = []
        for (window, entries) in await activeLocationsByWindowAsync(sessionIDs) {
            let sessionByTabID = Dictionary(
                entries.map { ($0.location.tabID, $0.sessionID) },
                uniquingKeysWith: { first, _ in first }
            )
            let updated = await mutateActiveTabs(window: window, workspaceID: entries[0].location.workspaceID, tabIDs: Set(sessionByTabID.keys)) { tab in
                guard let sessionID = sessionByTabID[tab.id] else { return false }
                return write(&tab, sessionID)
            }
            for entry in entries where updated.contains(entry.location.tabID) {
                changed.insert(entry.sessionID)
            }
        }
        return changed
    }

    /// Mutates active compose tabs of one loaded workspace in a single workspace write. Returns the
    /// IDs of tabs whose `mutate` reported a change.
    private func mutateActiveTabs(
        window: WindowState,
        workspaceID: UUID,
        tabIDs: Set<UUID>,
        _ mutate: @escaping @Sendable (inout WorkspaceManagerViewModel.ComposeTabPresentation) -> Bool
    ) async -> Set<UUID> {
        await MainActor.run {
            let manager = window.workspaceManager
            guard window.promptManager.flushActiveComposeTabBeforeWorkspaceMutation(workspaceID: workspaceID),
                  manager.activeWorkspaceID == workspaceID else { return [] }
            let changed = manager.updateComposeTabPresentation(workspaceID: workspaceID, tabIDs: tabIDs) { _, tab in
                _ = mutate(&tab)
            }
            guard !changed.isEmpty, let workspace = manager.activeWorkspace else { return [] }
            window.promptManager.refreshComposeTabsFromWorkspace(workspace)
            manager.markWorkspaceDirty()
            manager.pollAndSaveState()
            return changed
        }
    }
}
