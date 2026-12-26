import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

@MainActor
extension AgentModeViewModel {
    func w25EnsureScopeIDCached() -> UUID? {
        let host = runtimeHost
        let hostID = ObjectIdentifier(host)
        if let cached = ui.statusPills.cachedScopeID(forHost: hostID) {
            return cached
        }
        let scopeID = host.scope.id
        ui.statusPills.cacheScopeID(scopeID, forHost: hostID)
        if ui.statusPills.cachedWorkspaceActivation(forHost: hostID) == nil {
            Task { [weak self] in
                let activation = await host.w25WorkspaceActivationInfo()
                guard let self else { return }
                ui.statusPills.cacheWorkspaceActivation(
                    hasActivation: activation.hasActivation,
                    workspaceID: activation.workspaceID,
                    forHost: hostID
                )
            }
        }
        return scopeID
    }

    func w25DirectoryEntry(
        forTabID tabID: UUID,
        flush: Bool = false
    ) -> AgentSessionDirectory.Entry? {
        if flush { _ = sessionDirectory.flushPendingBatch() }
        let scopeID = w25EnsureScopeIDCached() ?? runtimeHost.scope.id
        return sessionDirectory.entry(scopeID: scopeID, tabID: tabID)
    }

    func w25DirectoryEntriesByTabIDForCurrentScope() -> [UUID: AgentSessionDirectory.Entry] {
        _ = sessionDirectory.flushPendingBatch()
        if let scopeID = w25EnsureScopeIDCached() {
            return sessionDirectory.entriesByTabID(inScope: scopeID)
        }
        let localTabIDs = Set(sessions.keys)
        guard !localTabIDs.isEmpty else { return [:] }
        let preferredWorkspaceID = activeWorkspaceIDForSessionIndexOwnership
            ?? sidebarRuntimeWorkspaceID
            ?? workspaceManager?.activeWorkspaceID
        var entriesByTabID: [UUID: AgentSessionDirectory.Entry] = [:]
        for entry in sessionDirectory.snapshot.entriesByKey.values where localTabIDs.contains(entry.tabID) {
            if let preferredWorkspaceID,
               let entryWorkspaceID = entry.workspaceID,
               entryWorkspaceID != preferredWorkspaceID
            {
                continue
            }
            if let existing = entriesByTabID[entry.tabID] {
                if !existing.isUniqueLiveWriter, entry.isUniqueLiveWriter {
                    entriesByTabID[entry.tabID] = entry
                }
            } else {
                entriesByTabID[entry.tabID] = entry
            }
        }
        return entriesByTabID
    }

    private func sidebarLiveSessionSnapshot(
        for tabID: UUID,
        entry: AgentSessionDirectory.Entry?,
        session: TabSession
    ) -> AgentSidebarLiveSessionSnapshot? {
        guard let mirror = session.liveProjectionMirror() else {
            return entry.map(AgentSidebarLiveSessionSnapshot.init(directoryEntry:))
        }
        if let entry {
            let base = AgentSidebarLiveSessionSnapshot(directoryEntry: entry)
            return AgentSidebarLiveSessionSnapshot(
                tabID: base.tabID,
                activeAgentSessionID: mirror.activeAgentSessionID,
                hasLoadedPersistedState: mirror.hasLoadedPersistedState,
                parentSessionID: mirror.parentSessionID,
                createdByOverseerSessionID: mirror.createdByOverseerSessionID,
                hasItems: base.hasItems,
                hasTranscriptTurns: base.hasTranscriptTurns,
                runState: mirror.runState,
                lastActivityAt: base.lastActivityAt,
                lastUserMessageAt: base.lastUserMessageAt,
                lastUserInteractionDate: base.lastUserInteractionDate,
                worktreeBindingSummaries: base.worktreeBindingSummaries,
                hasWorktreeMergeOperations: base.hasWorktreeMergeOperations,
                worktreeMergeAttention: base.worktreeMergeAttention,
                isUnsentForegroundDraft: base.isUnsentForegroundDraft
            )
        }
        return AgentSidebarLiveSessionSnapshot(
            tabID: tabID,
            activeAgentSessionID: mirror.activeAgentSessionID,
            hasLoadedPersistedState: mirror.hasLoadedPersistedState,
            parentSessionID: mirror.parentSessionID,
            createdByOverseerSessionID: mirror.createdByOverseerSessionID,
            runState: mirror.runState
        )
    }

    /// Single read-only value adapter for sidebar session state backed by `AgentSessionDirectory`.
    func sidebarLiveSessionSnapshot(for tabID: UUID) -> AgentSidebarLiveSessionSnapshot? {
        guard let session = sessions[tabID] ?? runtimeHost.w25_liveSession(for: tabID) else { return nil }
        return sidebarLiveSessionSnapshot(
            for: tabID,
            entry: w25DirectoryEntry(forTabID: tabID),
            session: session
        )
    }

    /// Single read-only value adapter for all live sidebar session states backed by `AgentSessionDirectory`.
    func sidebarLiveSessionSnapshots() -> [UUID: AgentSidebarLiveSessionSnapshot] {
        let localTabIDs = Set(sessions.keys)
        guard !localTabIDs.isEmpty else { return [:] }
        let entriesByTabID = w25DirectoryEntriesByTabIDForCurrentScope()
        var snapshots: [UUID: AgentSidebarLiveSessionSnapshot] = [:]
        snapshots.reserveCapacity(localTabIDs.count)
        for tabID in localTabIDs {
            if let session = sessions[tabID] ?? runtimeHost.w25_liveSession(for: tabID),
               let snapshot = sidebarLiveSessionSnapshot(for: tabID, entry: entriesByTabID[tabID], session: session)
            {
                snapshots[tabID] = snapshot
            }
        }
        return snapshots
    }

    /// Side-effect-free sort date used by the session sidebar.
    /// Uses only the timestamp of the last sent agent-mode message.
    func sessionListSortDate(for tabID: UUID) -> Date? {
        if let snapshot = sidebarLiveSessionSnapshot(for: tabID) {
            if let lastUserMessageAt = snapshot.lastUserMessageAt {
                return lastUserMessageAt
            }
            if let computed = snapshot.lastUserInteractionDate {
                return computed
            }
        }
        return ownerValidatedSessionListSortDates[tabID]
    }

    struct SidebarSessionDateInfo: Equatable {
        let lastEngagementAt: Date?
        let activityDate: Date?
    }

    struct ArchivedSidebarSessionTabsSnapshot {
        let filteredTabs: [StashedTab]
        let sortedTabs: [StashedTab]
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
    }

    private struct ArchivedSidebarSessionMetadata {
        let dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo]
        let sessionIDByStashedTabID: [UUID: UUID]
    }

    private struct ArchivedSidebarSessionLookup {
        let entriesByExplicitSessionID: [UUID: AgentSessionIndexEntry]
        let entriesByTabID: [UUID: [AgentSessionIndexEntry]]

        init(sessionIndex: [UUID: AgentSessionIndexEntry]) {
            entriesByExplicitSessionID = sessionIndex
            entriesByTabID = Dictionary(grouping: sessionIndex.values, by: \.tabID)
        }

        func explicitEntry(for sessionID: UUID?) -> AgentSessionIndexEntry? {
            guard let sessionID else { return nil }
            return entriesByExplicitSessionID[sessionID]
        }

        func entries(for tabID: UUID) -> [AgentSessionIndexEntry] {
            entriesByTabID[tabID] ?? []
        }

        func hasEntries(for tabID: UUID) -> Bool {
            entriesByTabID[tabID]?.isEmpty == false
        }
    }

    private func archivedSidebarSessionLookup() -> ArchivedSidebarSessionLookup {
        ArchivedSidebarSessionLookup(sessionIndex: ownerValidatedSessionIndex)
    }

    private func archivedSidebarEntry(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> AgentSessionIndexEntry? {
        lookup.explicitEntry(for: stashedTab.tab.activeAgentSessionID)
            ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: lookup.entries(for: stashedTab.tab.id))
    }

    private func archivedSidebarSearchFields(
        for stashedTab: StashedTab,
        entry: AgentSessionIndexEntry?
    ) -> AgentSessionSearchFields {
        AgentModeSidebarSessionBuilder.searchFields(
            title: AgentSessionRestoreSupport.normalizedSessionTitle(entry?.name ?? stashedTab.tab.name),
            entry: entry,
            runState: stashedTab.tab.activeAgentSessionID.flatMap { sidebarForeignWriter(tabID: stashedTab.tab.id, sessionID: $0)?.state }
                ?? entry.flatMap { AgentSessionRunState(rawValue: $0.lastRunStateRaw ?? "") },
            isMCPControlled: entry?.isMCPOriginated == true,
            worktree: nil,
            mergeAttention: nil,
            sessionID: stashedTab.tab.activeAgentSessionID ?? entry?.id,
            tabID: stashedTab.tab.id
        )
        // Archived tabs keep their pin and group, so `is:pinned` / `group:` match them too.
        .withFacets(isPinned: stashedTab.tab.isPinned, group: stashedTab.tab.sidebarGroup)
    }

    /// Matches active-sidebar fallback identity without visiting unrelated tabs or metadata.
    /// A candidate already presented by another active tab is unavailable here. Re-read live
    /// bindings after the indexed lookup: a live override can supersede a persisted claim.
    func preferredActiveSidebarEntry(
        for tabID: UUID,
        tabName: String? = nil,
        workspaceID: UUID
    ) -> AgentSessionIndexEntry? {
        guard let workspaceManager, workspaceManager.activeWorkspaceID == workspaceID else { return nil }
        let entries = sessionIndexStore.ownerValidatedEntries(forTabID: tabID)
        let candidateIDs = Set(entries.map(\.id))
        _ = sessionDirectory.flushPendingBatch()
        let localScopeID = w25EnsureScopeIDCached()
        var liveTabIDs: Set<UUID> = []
        for id in candidateIDs {
            for entry in sessionDirectory.entries(forSessionID: id) {
                if let localScopeID {
                    guard entry.scopeID == localScopeID else { continue }
                } else {
                    guard sessions[entry.tabID] != nil else { continue }
                }
                liveTabIDs.insert(entry.tabID)
            }
        }
        var presentedElsewhere: Set<UUID> = []
        for carrier in workspaceManager.sessionCarriers(sessionIDs: candidateIDs, tabIDs: liveTabIDs) {
            guard carrier.workspaceID == workspaceID,
                  carrier.stashedTabID == nil,
                  carrier.tab.id != tabID,
                  let sessionID = authoritativeSessionID(for: carrier.tab),
                  candidateIDs.contains(sessionID)
            else { continue }
            presentedElsewhere.insert(sessionID)
        }
        return AgentModeSidebarSessionBuilder.preferredSidebarEntry(
            for: tabID,
            tabName: tabName,
            entries: entries.filter { !presentedElsewhere.contains($0.id) }
        )
    }

    func shouldShowArchivedSession(for stashedTab: StashedTab) -> Bool {
        shouldShowArchivedSession(for: stashedTab, lookup: archivedSidebarSessionLookup())
    }

    private func shouldShowArchivedSession(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> Bool {
        // A bound tab can carry saved Chat history even when its Agent payload is
        // missing or the index still contains only its initial configuration.
        if stashedTab.tab.activeAgentSessionID != nil { return true }
        guard lookup.hasEntries(for: stashedTab.tab.id),
              let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
        else { return false }
        return AgentModeSidebarSessionBuilder.sessionIndexEntryHasConversationContent(entry)
    }

    func archivedSessionDateInfo(for stashedTab: StashedTab) -> SidebarSessionDateInfo {
        archivedSessionDateInfo(for: stashedTab, lookup: archivedSidebarSessionLookup())
    }

    private func archivedSessionDateInfo(
        for stashedTab: StashedTab,
        lookup: ArchivedSidebarSessionLookup
    ) -> SidebarSessionDateInfo {
        archivedSessionDateInfo(
            for: stashedTab,
            entry: archivedSidebarEntry(for: stashedTab, lookup: lookup)
        )
    }

    private func archivedSessionDateInfo(
        for stashedTab: StashedTab,
        entry: AgentSessionIndexEntry?
    ) -> SidebarSessionDateInfo {
        SidebarSessionDateInfo(
            lastEngagementAt: entry?.lastUserMessageAt,
            activityDate: entry.map(AgentSessionRestoreSupport.sidebarActivityDate(for:)) ?? stashedTab.tab.lastModified
        )
    }

    private func archivedSidebarSessionMetadata(
        for stashedTabs: [StashedTab],
        lookup: ArchivedSidebarSessionLookup
    ) -> ArchivedSidebarSessionMetadata {
        var dateInfoByStashedTabID: [UUID: SidebarSessionDateInfo] = [:]
        var sessionIDByStashedTabID: [UUID: UUID] = [:]
        dateInfoByStashedTabID.reserveCapacity(stashedTabs.count)
        sessionIDByStashedTabID.reserveCapacity(stashedTabs.count)

        for stashedTab in stashedTabs {
            let entry = archivedSidebarEntry(for: stashedTab, lookup: lookup)
            dateInfoByStashedTabID[stashedTab.id] = archivedSessionDateInfo(for: stashedTab, entry: entry)
            sessionIDByStashedTabID[stashedTab.id] = stashedTab.tab.activeAgentSessionID ?? entry?.id
        }

        return ArchivedSidebarSessionMetadata(
            dateInfoByStashedTabID: dateInfoByStashedTabID,
            sessionIDByStashedTabID: sessionIDByStashedTabID
        )
    }

    func archivedSessionTabsForSidebarSnapshot(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil,
        prepareSortedRows: Bool
    ) -> ArchivedSidebarSessionTabsSnapshot {
        let lookup = archivedSidebarSessionLookup()
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filteredTabs = filteredArchivedSessionTabs(
            stashedTabs,
            searchText: searchText,
            lookup: lookup
        )
        guard prepareSortedRows else {
            return ArchivedSidebarSessionTabsSnapshot(
                filteredTabs: filteredTabs,
                sortedTabs: [],
                dateInfoByStashedTabID: [:],
                sessionIDByStashedTabID: [:]
            )
        }
        let metadata = archivedSidebarSessionMetadata(for: filteredTabs, lookup: lookup)
        let sortedTabs = sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: stashedTabs.count,
            diagnosticSearchActive: !trimmedSearch.isEmpty,
            dateInfoByID: metadata.dateInfoByStashedTabID
        )
        return ArchivedSidebarSessionTabsSnapshot(
            filteredTabs: filteredTabs,
            sortedTabs: sortedTabs,
            dateInfoByStashedTabID: metadata.dateInfoByStashedTabID,
            sessionIDByStashedTabID: metadata.sessionIDByStashedTabID
        )
    }

    func filteredArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil
    ) -> [StashedTab] {
        filteredArchivedSessionTabs(
            stashedTabs,
            searchText: searchText,
            lookup: archivedSidebarSessionLookup()
        )
    }

    private func filteredArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String?,
        lookup: ArchivedSidebarSessionLookup
    ) -> [StashedTab] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let trimmedSearch = searchText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = AgentSessionSearchQuery.parse(trimmedSearch)
        let filteredTabs = stashedTabs.filter { stashed in
            guard shouldShowArchivedSession(for: stashed, lookup: lookup) else { return false }
            guard !query.isEmpty else { return true }
            let entry = archivedSidebarEntry(for: stashed, lookup: lookup)
            return AgentSessionSearchMatcher.matches(
                query: query,
                fields: archivedSidebarSearchFields(for: stashed, entry: entry)
            )
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.filteredArchivedTabs",
                startMS: startMS,
                fields: [
                    "filteredCount": String(filteredTabs.count),
                    "inputStashedCount": String(stashedTabs.count),
                    "searchActive": String(!trimmedSearch.isEmpty)
                ]
            )
        #endif
        return filteredTabs
    }

    /// Sorts archived tabs that have already been filtered by `filteredArchivedSessionTabs(_:searchText:)`.
    /// Use `sortedArchivedSessionTabs(_:searchText:)` when callers need the full filter + sort behavior.
    func sortedFilteredArchivedSessionTabs(_ filteredTabs: [StashedTab]) -> [StashedTab] {
        sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: filteredTabs.count,
            diagnosticSearchActive: nil,
            lookup: archivedSidebarSessionLookup()
        )
    }

    /// Sorts archived tabs that have already been filtered, preserving search attribution for DEBUG metrics.
    func sortedFilteredArchivedSessionTabs(_ filteredTabs: [StashedTab], searchActive: Bool) -> [StashedTab] {
        sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: filteredTabs.count,
            diagnosticSearchActive: searchActive,
            lookup: archivedSidebarSessionLookup()
        )
    }

    func sortedArchivedSessionTabs(
        _ stashedTabs: [StashedTab],
        searchText: String? = nil
    ) -> [StashedTab] {
        archivedSessionTabsForSidebarSnapshot(
            stashedTabs,
            searchText: searchText,
            prepareSortedRows: true
        ).sortedTabs
    }

    private func archivedSessionDateInfoByID(
        for filteredTabs: [StashedTab],
        lookup: ArchivedSidebarSessionLookup
    ) -> [UUID: SidebarSessionDateInfo] {
        Dictionary(
            filteredTabs.map { stashed in
                (stashed.id, archivedSessionDateInfo(for: stashed, lookup: lookup))
            },
            uniquingKeysWith: { existing, _ in existing }
        )
    }

    private func sortedFilteredArchivedSessionTabs(
        _ filteredTabs: [StashedTab],
        diagnosticInputStashedCount: Int,
        diagnosticSearchActive: Bool?,
        lookup: ArchivedSidebarSessionLookup
    ) -> [StashedTab] {
        let dateInfoByID = archivedSessionDateInfoByID(for: filteredTabs, lookup: lookup)
        return sortedFilteredArchivedSessionTabs(
            filteredTabs,
            diagnosticInputStashedCount: diagnosticInputStashedCount,
            diagnosticSearchActive: diagnosticSearchActive,
            dateInfoByID: dateInfoByID
        )
    }

    private func sortedFilteredArchivedSessionTabs(
        _ filteredTabs: [StashedTab],
        diagnosticInputStashedCount: Int,
        diagnosticSearchActive: Bool?,
        dateInfoByID: [UUID: SidebarSessionDateInfo]
    ) -> [StashedTab] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let sortedTabs = filteredTabs.sorted { lhs, rhs in
            if lhs.tab.isPinned != rhs.tab.isPinned {
                return lhs.tab.isPinned && !rhs.tab.isPinned
            }
            let lhsActivityDate = dateInfoByID[lhs.id]?.activityDate ?? .distantPast
            let rhsActivityDate = dateInfoByID[rhs.id]?.activityDate ?? .distantPast
            if lhsActivityDate != rhsActivityDate {
                return lhsActivityDate > rhsActivityDate
            }
            if lhs.stashedAt != rhs.stashedAt {
                return lhs.stashedAt > rhs.stashedAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        #if DEBUG
            var fields = [
                "filteredCount": String(filteredTabs.count),
                "inputStashedCount": String(diagnosticInputStashedCount)
            ]
            if let diagnosticSearchActive {
                fields["searchActive"] = String(diagnosticSearchActive)
            } else {
                fields["preFiltered"] = "true"
            }
            perfRecorder.durationEvent(
                "sidebar.sortedArchivedTabs",
                startMS: startMS,
                fields: fields
            )
        #endif
        return sortedTabs
    }

    private func makeSessionSidebarStashedTabSignatures(
        for stashedTabs: [StashedTab]
    ) -> [AgentSessionSidebarStashedTabSignature] {
        _ = sessionDirectory.flushPendingBatch()
        return stashedTabs.enumerated().map { index, stashedTab in
            AgentSessionSidebarStashedTabSignature(
                stashedTabID: stashedTab.id,
                stashedAt: stashedTab.stashedAt,
                rawTabName: stashedTab.tab.name,
                tabMetadata: makeSessionSidebarTabMetadataSignature(
                    for: stashedTab.tab,
                    order: index,
                    flushDirectory: false
                )
            )
        }
    }

    /// Session-linked sidebar data source for runtime behavior and navigation.
    /// Include foreground Agent drafts alongside bound sessions, keeping ordinary compose tabs hidden.
    /// A view body passes `whileDrawing: true`, because finishing the comparison publishes. It shows
    /// the rows compared last, and the comparison redraws it.
    func sidebarSessions(for tabs: [ComposeTabState], whileDrawing: Bool = false) -> [SidebarSession] {
        if !whileDrawing { ui.screenUpdates.finish(.sidebarRows) }
        return buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceManager?.activeWorkspaceID,
            includeComposeTabsWithoutAgentSessions: false
        )
    }

    /// Presentation data source for the active Agent Chats list.
    func agentChatsSidebarSessions(for tabs: [ComposeTabState]) -> [SidebarSession] {
        ui.screenUpdates.finish(.sidebarRows)
        return buildSidebarSessions(
            for: tabs,
            workspaceID: workspaceManager?.activeWorkspaceID,
            includeComposeTabsWithoutAgentSessions: true
        )
    }

    func sidebarRunState(for row: SidebarSession, in projection: SidebarListProjection) -> AgentSessionRunState {
        guard let id = row.sessionID else { return .idle }
        if let local = sidebarLiveSessionSnapshot(for: row.tabID) {
            return local.activeAgentSessionID == id ? local.runState : .idle
        }
        guard let writer = projection.foreignWriters[row.tabID], writer.identity.sessionID == id,
              writer.identity.workspaceID == sidebarRuntimeWorkspaceID else { return .idle }
        return writer.state
    }

    private func foreignWriters(
        for signatures: [AgentSessionSidebarTabMetadataSignature], workspaceID: UUID?
    ) -> [UUID: AgentSessionRuntimeStore.WriterRunState] {
        var writers: [UUID: AgentSessionRuntimeStore.WriterRunState] = [:]
        for tab in signatures {
            guard let writer = tab.foreignWriter, writer.identity.workspaceID == workspaceID else { continue }
            writers[tab.tabID] = writer
        }
        return writers
    }

    private func sidebarUnsentForegroundDraftTabIDs(for workspaceID: UUID?, tabs: [ComposeTabState]) -> Set<UUID> {
        guard let workspaceID, sidebarRuntimeWorkspaceID == workspaceID else { return [] }
        return Set(tabs.compactMap { tab in
            guard tab.activeAgentSessionID == nil else { return nil }
            if let live = sidebarLiveSessionSnapshot(for: tab.id) {
                return live.isUnsentForegroundDraft ? tab.id : nil
            }
            return tab.isForegroundAgentDraft ? tab.id : nil
        })
    }

    private func buildSidebarSessions(
        for tabs: [ComposeTabState],
        workspaceID: UUID?,
        includeComposeTabsWithoutAgentSessions: Bool
    ) -> [SidebarSession] {
        let restorePresentation = sidebarRestorePresentationKey
        let unsentForegroundDraftTabIDs = sidebarUnsentForegroundDraftTabIDs(for: workspaceID, tabs: tabs)
        let cacheKey = SidebarSessionRowsCacheKey(
            workspaceID: workspaceID,
            rowContentRevision: ui.sessionSidebar.snapshot.rowContentRevision,
            tabMetadataSignatures: makeSessionSidebarTabMetadataSignatures(for: tabs),
            restorePresentation: restorePresentation,
            unsentForegroundDraftTabIDs: unsentForegroundDraftTabIDs
        )
        let cachedRows = includeComposeTabsWithoutAgentSessions
            ? agentChatsSidebarRowsCache
            : sidebarSessionRowsCache
        if let cachedRows, cachedRows.key == cacheKey {
            return cachedRows.rows
        }
        // Owner pending (§5.3): no outgoing rows and no target rows until the owner installs.
        guard !restorePresentation.isOwnerPending else {
            if includeComposeTabsWithoutAgentSessions {
                agentChatsSidebarRowsCache = (cacheKey, [])
            } else {
                sidebarSessionRowsCache = (cacheKey, [])
            }
            return []
        }

        let currentIndex = ownerValidatedSessionIndex
        let authoritativeSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: tabs.compactMap { tab in
                authoritativeSessionID(for: tab).map { (tab.id, $0) }
            }
        )
        let rowTabs: [ComposeTabState]
        if includeComposeTabsWithoutAgentSessions {
            rowTabs = tabs
        } else {
            let indexEntriesByTabID = Dictionary(grouping: currentIndex.values, by: \.tabID)
            let explicitTabIDBySessionID = Dictionary(
                authoritativeSessionIDByTabID.map { ($0.value, $0.key) },
                uniquingKeysWith: { _, latest in latest }
            )
            rowTabs = tabs.filter { tab in
                if authoritativeSessionIDByTabID[tab.id] != nil
                    || unsentForegroundDraftTabIDs.contains(tab.id)
                {
                    return true
                }
                let candidateEntries = (indexEntriesByTabID[tab.id] ?? []).filter { entry in
                    guard let explicitTabID = explicitTabIDBySessionID[entry.id] else { return true }
                    return explicitTabID == tab.id
                }
                return AgentModeSidebarSessionBuilder.preferredSidebarEntry(
                    for: tab.id,
                    tabName: tab.name,
                    entries: candidateEntries
                ) != nil
            }
        }
        let liveSessionSnapshots = sidebarRuntimeWorkspaceID == workspaceID ? sidebarLiveSessionSnapshots() : [:]
        let rows = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: rowTabs,
            sessionSnapshots: liveSessionSnapshots,
            foreignWriters: foreignWriters(for: cacheKey.tabMetadataSignatures, workspaceID: workspaceID),
            authoritativeSessionIDByTabID: authoritativeSessionIDByTabID,
            sessionIndex: currentIndex,
            sessionListSortDates: ownerValidatedSessionListSortDates,
            foreignParents: Dictionary(cacheKey.tabMetadataSignatures.compactMap { signature -> (UUID, UUID)? in
                guard workspaceID == sessionIndexOwner?.workspaceID,
                      let id = signature.activeAgentSessionID, let parent = signature.foreignParentSessionID,
                      authoritativeSessionIDByTabID[signature.tabID] == id else { return nil }
                return (signature.tabID, parent)
            }, uniquingKeysWith: { first, _ in first }),
            restoreBaseline: ownerValidatedSidebarRestoreBaseline,
            mcpControlledTabIDs: mcpControlledTabIDs,
            perfRecorder: perfRecorder
        ).build()
        if includeComposeTabsWithoutAgentSessions {
            agentChatsSidebarRowsCache = (cacheKey, rows)
        } else {
            sidebarSessionRowsCache = (cacheKey, rows)
        }
        #if DEBUG
            test_sidebarSessionRowsBuildCount &+= 1
        #endif
        return rows
    }

    /// Keys the collapse control folds in the sidebar.
    func collapsibleSidebarThreadKeys(
        for tabs: [ComposeTabState],
        currentTabID _: UUID?,
        searchText: String,
        diagnosticSource _: String? = nil
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let rows = sidebarSessions(for: tabs, whileDrawing: true)
        guard !rows.isEmpty else { return [] }
        return rows.indices.compactMap { index in
            let nextIndex = rows.index(after: index)
            guard nextIndex < rows.endIndex,
                  rows[nextIndex].depth > rows[index].depth
            else { return nil }
            return AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
        }
    }

    func displaySidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        diagnosticSource: String? = nil
    ) -> [SidebarSession] {
        filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText ?? sessionSidebarSearchText,
            diagnosticSource: diagnosticSource
        )
    }

    func defaultCollapsedSidebarThreadKeys(
        for tabs: [ComposeTabState],
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        defaultCollapsedSidebarThreadKeys(
            in: sidebarSessions(for: tabs),
            searchText: searchText
        )
    }

    private func defaultCollapsedSidebarThreadKeys(
        in rows: [SidebarSession],
        searchText: String
    ) -> [AgentSidebarThreadKey] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return rows.indices.compactMap { index -> AgentSidebarThreadKey? in
            let nextIndex = rows.index(after: index)
            guard rows[index].depth > 0,
                  nextIndex < rows.endIndex,
                  rows[nextIndex].depth > rows[index].depth
            else { return nil }
            return AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
        }
    }

    /// Memoized projection consumed by the SwiftUI list. The key names every
    /// correctness input that can change rows: authoritative sidebar generation,
    /// search/collapse/attention state, pagination, selection, workspace identity,
    /// compose/stashed tab state, and archive expansion.
    func sidebarListProjection(
        workspaceID: UUID?,
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab],
        currentTabID: UUID?,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        archivedSessionsExpanded: Bool,
        showComposeTabsWithoutAgentSessions: Bool
    ) -> SidebarListProjection {
        let key = SidebarListProjectionCacheKey(
            workspaceID: workspaceID,
            sidebarSnapshot: sidebarSnapshot,
            currentTabID: currentTabID,
            composeTabMetadataSignatures: makeSessionSidebarTabMetadataSignatures(for: composeTabs),
            stashedTabSignatures: makeSessionSidebarStashedTabSignatures(for: stashedTabs),
            archivedSessionsExpanded: archivedSessionsExpanded,
            showComposeTabsWithoutAgentSessions: showComposeTabsWithoutAgentSessions,
            restorePresentation: sidebarRestorePresentationKey,
            unsentForegroundDraftTabIDs: sidebarUnsentForegroundDraftTabIDs(for: workspaceID, tabs: composeTabs)
        )
        if let cached = sidebarListProjectionCache, cached.key == key {
            return cached.projection
        }

        let existingSelectionIdentities = Set(
            composeTabs.map { AgentSidebarSelectionIdentity.active(tabID: $0.id) }
                + stashedTabs.map {
                    AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
                }
        )
        let canonicalRows = buildSidebarSessions(
            for: composeTabs,
            workspaceID: workspaceID,
            includeComposeTabsWithoutAgentSessions: showComposeTabsWithoutAgentSessions
        )
        let filteredSessions = filteredSidebarSessions(
            canonicalRows,
            inputTabCount: composeTabs.count,
            currentTabID: currentTabID,
            searchText: sidebarSnapshot.searchText,
            diagnosticSource: "listProjection"
        )
        let effectiveVisibleSessionCount = effectiveSidebarVisibleSessionCount(
            filteredSessions: filteredSessions,
            currentTabID: currentTabID,
            visibleSessionCount: sidebarSnapshot.visibleSessionCount
        )
        // Paging takes the *requested* count: the effective count already includes pinned rows,
        // which are exempt from the page cap, and must not be widened twice.
        let pagedSessions = pagedSidebarSessions(
            filteredSessions: filteredSessions,
            currentTabID: currentTabID,
            visibleSessionCount: sidebarSnapshot.visibleSessionCount
        )
        // Owner pending exposes no archived rows, headings or navigation targets either (§5.3).
        let archivedSessionTabs = archivedSessionTabsForSidebarSnapshot(
            key.restorePresentation.isOwnerPending ? [] : stashedTabs,
            searchText: sidebarSnapshot.searchText,
            prepareSortedRows: archivedSessionsExpanded
        )
        let searchActive = !sidebarSnapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let pagedArchivedTabs = searchActive
            ? archivedSessionTabs.sortedTabs
            : Array(archivedSessionTabs.sortedTabs.prefix(sidebarSnapshot.archivedVisibleSessionCount))
        // Selection follows displayed pin, group and date sections, skipping collapsed rows.
        let displayedActiveRows = Self.sidebarDisplayOrder(
            pagedSessions,
            collapsedGroups: sidebarSnapshot.collapsedSidebarGroups,
            searchText: sidebarSnapshot.searchText
        )
        let renderedSelectionOrder = displayedActiveRows.map {
            AgentSidebarSelectionIdentity.active(tabID: $0.tabID)
        } + pagedArchivedTabs.map {
            AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
        }
        assert(Set(renderedSelectionOrder).count == renderedSelectionOrder.count)
        let projection = SidebarListProjection(
            workspaceID: workspaceID,
            foreignWriters: foreignWriters(for: key.composeTabMetadataSignatures, workspaceID: workspaceID),
            isOwnerPending: key.restorePresentation.isOwnerPending,
            filteredSessions: filteredSessions,
            pagedSessions: pagedSessions,
            effectiveVisibleSessionCount: effectiveVisibleSessionCount,
            archivedSessionTabsForHeader: archivedSessionTabs.filteredTabs,
            pagedArchivedSessionTabsForRows: pagedArchivedTabs,
            archivedDateInfoByStashedTabID: archivedSessionTabs.dateInfoByStashedTabID,
            archivedSessionIDByStashedTabID: archivedSessionTabs.sessionIDByStashedTabID,
            defaultCollapseSeedKeys: defaultCollapsedSidebarThreadKeys(
                in: canonicalRows,
                searchText: sidebarSnapshot.searchText
            ),
            existingSelectionIdentities: existingSelectionIdentities,
            renderedSelectionOrder: renderedSelectionOrder
        )
        sidebarListProjectionCache = (key, projection)
        #if DEBUG
            test_sidebarListProjectionBuildCount &+= 1
        #endif
        return projection
    }

    func sidebarBulkMutationTargets(
        selection: Set<AgentSidebarSelectionIdentity>,
        selectionWorkspaceID: UUID?,
        projection: SidebarListProjection,
        composeTabs: [ComposeTabState],
        stashedTabs: [StashedTab]
    ) -> SidebarBulkMutationTargets? {
        guard let workspaceID = projection.workspaceID,
              selectionWorkspaceID == workspaceID
        else { return nil }
        let validSelection = selection.intersection(projection.renderedSelectionOrder)
        guard validSelection == selection else { return nil }
        let activeRowsByID = Dictionary(uniqueKeysWithValues: projection.pagedSessions.map { ($0.tabID, $0) })
        let composeTabsByID = Dictionary(uniqueKeysWithValues: composeTabs.map { ($0.id, $0) })
        let archivedTabsByID = Dictionary(uniqueKeysWithValues: stashedTabs.map { ($0.id, $0) })
        var activeIDs: Set<UUID> = []
        var archivedTargets: Set<PromptViewModel.ArchivedTabMutationTarget> = []
        var stashIDs: Set<UUID> = []
        var pinIDs: Set<UUID> = []
        var unpinIDs: Set<UUID> = []

        for identity in validSelection {
            switch identity {
            case let .active(tabID):
                guard let row = activeRowsByID[tabID], let tab = composeTabsByID[tabID] else { return nil }
                activeIDs.insert(tabID)
                if row.canStash { stashIDs.insert(tabID) }
                if tab.isPinned { unpinIDs.insert(tabID) } else { pinIDs.insert(tabID) }
            case let .archived(stashedTabID, tabID):
                guard archivedTabsByID[stashedTabID]?.tab.id == tabID else { return nil }
                archivedTargets.insert(.init(stashedTabID: stashedTabID, tabID: tabID))
            }
        }

        return SidebarBulkMutationTargets(
            workspaceID: workspaceID,
            activeDeleteTabIDs: activeIDs,
            archivedDeleteTargets: archivedTargets,
            stashTabIDs: stashIDs,
            pinTabIDs: pinIDs,
            unpinTabIDs: unpinIDs
        )
    }

    func filteredSidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        diagnosticSource: String? = nil
    ) -> [SidebarSession] {
        filteredSidebarSessions(
            sidebarSessions(for: tabs),
            inputTabCount: tabs.count,
            currentTabID: currentTabID,
            searchText: searchText ?? sessionSidebarSearchText,
            diagnosticSource: diagnosticSource ?? "unknown"
        )
    }

    private func filteredSidebarSessions(
        _ canonicalSessions: [SidebarSession],
        inputTabCount: Int,
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> [SidebarSession] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let sortedSessions = canonicalSessions
        let source = diagnosticSource.isEmpty ? "unknown" : diagnosticSource
        let effectiveSearchText = searchText
        let searchTrimmed = effectiveSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let result: [SidebarSession]
        if searchTrimmed.isEmpty {
            // Search normalization is demand-driven. Release the last active
            // query's materialized fields when search deactivates so a large
            // workspace does not retain them indefinitely.
            sidebarSearchFieldsMemo.removeAll(keepingCapacity: true)
            result = sidebarRowsApplyingThreadCollapse(
                sortedSessions,
                currentTabID: currentTabID,
                searchText: effectiveSearchText,
                diagnosticSource: source
            )
        } else {
            // Build session ID lookup for ancestor inclusion
            let sessionByID: [UUID: SidebarSession] = Dictionary(
                sortedSessions.compactMap { s -> (UUID, SidebarSession)? in
                    guard let sid = s.sessionID else { return nil }
                    return (sid, s)
                },
                uniquingKeysWith: { _, new in new }
            )

            let query = AgentSessionSearchQuery.parse(searchTrimmed)
            let materializedSearchFields = sidebarSearchFields(for: sortedSessions)

            // Collect direct matches and include their ancestor chain so matching
            // child sessions remain visible in threaded context. Do not inject
            // the active session unless it is an actual match; otherwise sidebar
            // search presents false positives for arbitrary queries.
            var matchedIDs = Set<UUID>()
            for (session, fields) in zip(sortedSessions, materializedSearchFields) {
                if AgentSessionSearchMatcher.matches(query: query, fields: fields) {
                    matchedIDs.insert(session.id)
                    var cursor = session.parentSessionID
                    var visitedSessionIDs: Set<UUID> = []
                    while let pid = cursor,
                          visitedSessionIDs.insert(pid).inserted,
                          let parent = sessionByID[pid]
                    {
                        matchedIDs.insert(parent.id)
                        cursor = parent.parentSessionID
                    }
                }
            }

            let filtered = sortedSessions.filter { matchedIDs.contains($0.id) }
            result = sidebarRowsApplyingThreadCollapse(
                filtered,
                currentTabID: currentTabID,
                searchText: effectiveSearchText,
                diagnosticSource: source
            )
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.filteredSessions",
                startMS: startMS,
                fields: [
                    "canonicalCount": String(sortedSessions.count),
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "filteredCount": String(result.count),
                    "inputTabCount": String(inputTabCount),
                    "searchActive": String(!searchTrimmed.isEmpty),
                    "source": source
                ]
            )
        #endif
        return result
    }

    /// Stored collapsed keys plus currently eligible default-collapse keys not yet handled (§5.6). The
    /// first released projection is therefore already collapsed; the view's later seeding task only
    /// persists the handled set and cannot move rows, paging or sections.
    func effectiveCollapsedSidebarThreadKeys(
        in rows: [SidebarSession],
        searchText: String
    ) -> Set<AgentSidebarThreadKey> {
        let snapshot = ui.sessionSidebar.snapshot
        let pendingDefaults = defaultCollapsedSidebarThreadKeys(in: rows, searchText: searchText)
            .filter { !snapshot.defaultCollapsedThreadKeysHandled.contains($0) }
        guard !pendingDefaults.isEmpty else { return snapshot.collapsedThreadKeys }
        return snapshot.collapsedThreadKeys.union(pendingDefaults)
    }

    private func sidebarRowsApplyingThreadCollapse(
        _ rows: [SidebarSession],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String
    ) -> [SidebarSession] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let source = diagnosticSource.isEmpty ? "unknown" : diagnosticSource
        let collapsedThreadKeys = effectiveCollapsedSidebarThreadKeys(in: rows, searchText: searchText)
        guard !rows.isEmpty else {
            #if DEBUG
                perfRecorder.durationEvent(
                    "sidebar.threadCollapse",
                    startMS: startMS,
                    fields: [
                        "collapsedThreadKeyCount": String(collapsedThreadKeys.count),
                        "displayedRowCount": "0",
                        "hasCurrentTab": String(currentTabID != nil),
                        "hiddenDescendantTotal": "0",
                        "inputRowCount": "0",
                        "searchActive": String(isSearching),
                        "source": source
                    ]
                )
            #endif
            return []
        }
        var parentIndexByIndex = [Int?](repeating: nil, count: rows.count)
        var stack: [Int] = []

        for index in rows.indices {
            while let candidateParentIndex = stack.last,
                  rows[candidateParentIndex].depth >= rows[index].depth
            {
                stack.removeLast()
            }
            parentIndexByIndex[index] = stack.last
            stack.append(index)
        }

        var subtreeSizes = Array(repeating: 1, count: rows.count)
        var subtreeActivityDates = rows.map { sidebarThreadActivityDate(for: $0) }
        var subtreeContainsActiveTab = rows.map { row in
            guard let currentTabID else { return false }
            return row.tabID == currentTabID
        }
        // Count how many rows in each row's subtree carry an unseen
        // run-state attention badge. If a collapsed parent hides a descendant
        // that needs attention, we surface that on the parent's collapsed-
        // count chip.
        let attentionByTabID = ui.sessionSidebar.snapshot.attentionRunStateByTabID
        var subtreeAttentionCounts = rows.map { row in
            attentionByTabID[row.tabID] != nil ? 1 : 0
        }
        for index in rows.indices.reversed() {
            guard let parentIndex = parentIndexByIndex[index] else { continue }
            subtreeSizes[parentIndex] += subtreeSizes[index]
            if subtreeActivityDates[index] > subtreeActivityDates[parentIndex] {
                subtreeActivityDates[parentIndex] = subtreeActivityDates[index]
            }
            subtreeContainsActiveTab[parentIndex] = subtreeContainsActiveTab[parentIndex] || subtreeContainsActiveTab[index]
            subtreeAttentionCounts[parentIndex] += subtreeAttentionCounts[index]
        }

        var hasChildren = Array(repeating: false, count: rows.count)
        for parentIndex in parentIndexByIndex.compactMap(\.self) {
            hasChildren[parentIndex] = true
        }

        var hiddenByCollapsedAncestor = Array(repeating: false, count: rows.count)
        var displayedRows: [SidebarSession] = []
        var hiddenDescendantTotal = 0
        displayedRows.reserveCapacity(rows.count)

        for index in rows.indices {
            guard !hiddenByCollapsedAncestor[index] else { continue }
            let key = AgentSidebarThreadKey.key(sessionID: rows[index].sessionID, tabID: rows[index].tabID)
            let rowIsActive = currentTabID.map { rows[index].tabID == $0 } ?? false
            let descendantContainsActiveTab = subtreeContainsActiveTab[index] && !rowIsActive
            let shouldCollapse = hasChildren[index]
                && !isSearching
                && collapsedThreadKeys.contains(key)
                && !descendantContainsActiveTab
            let hiddenDescendantCount = shouldCollapse ? max(0, subtreeSizes[index] - 1) : 0
            hiddenDescendantTotal += hiddenDescendantCount
            // Subtract the parent's own attention (if any) — the parent row
            // keeps its own indicator and we only want to report attention
            // hidden *beneath* the collapsed chevron.
            let selfAttention = attentionByTabID[rows[index].tabID] != nil ? 1 : 0
            let hiddenAttentionCount = shouldCollapse
                ? max(0, subtreeAttentionCounts[index] - selfAttention)
                : 0

            displayedRows.append(rows[index].withThreadPresentation(
                depth: rows[index].depth,
                threadKey: key,
                hasThreadChildren: hasChildren[index],
                isThreadCollapsed: shouldCollapse,
                hiddenThreadDescendantCount: hiddenDescendantCount,
                hiddenThreadDescendantAttentionCount: hiddenAttentionCount,
                threadActivityDate: subtreeActivityDates[index]
            ))

            guard shouldCollapse, hiddenDescendantCount > 0 else { continue }
            let firstDescendantIndex = index + 1
            let endIndex = min(rows.count, firstDescendantIndex + hiddenDescendantCount)
            for descendantIndex in firstDescendantIndex ..< endIndex {
                hiddenByCollapsedAncestor[descendantIndex] = true
            }
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.threadCollapse",
                startMS: startMS,
                fields: [
                    "collapsedThreadKeyCount": String(collapsedThreadKeys.count),
                    "displayedRowCount": String(displayedRows.count),
                    "hasCurrentTab": String(currentTabID != nil),
                    "hiddenDescendantTotal": String(hiddenDescendantTotal),
                    "inputRowCount": String(rows.count),
                    "searchActive": String(isSearching),
                    "source": source
                ]
            )
        #endif
        return displayedRows
    }

    /// Materializes normalized search fields for `rows`, reusing previously
    /// materialized values whose source inputs are unchanged.
    ///
    /// Returns one entry per element of `rows`, positionally aligned, so callers
    /// index the result by position rather than by row id. That keeps the lookup
    /// total: there is no missing-key case, and therefore no uncounted fallback
    /// that could bypass the memo and under-report the materialization counter.
    ///
    /// The memo is owned by this view model (main actor) and is replaced by the
    /// current row set on every call, so it cannot outgrow the visible sidebar or
    /// retain fields for rows that no longer exist.
    func sidebarSearchFields(for rows: [SidebarSession]) -> [AgentSessionSearchFields] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        var refreshed: [UUID: (source: AgentSessionSearchFieldSource, fields: AgentSessionSearchFields)] = [:]
        refreshed.reserveCapacity(rows.count)
        var result: [AgentSessionSearchFields] = []
        result.reserveCapacity(rows.count)
        var materializedCount = 0
        for row in rows {
            if let cached = sidebarSearchFieldsMemo[row.id], cached.source == row.searchFieldSource {
                refreshed[row.id] = cached
                result.append(cached.fields)
                continue
            }
            let fields = row.makeSearchFields()
            materializedCount += 1
            #if DEBUG
                test_sidebarSearchFieldsMaterializationCount &+= 1
            #endif
            refreshed[row.id] = (row.searchFieldSource, fields)
            result.append(fields)
        }
        sidebarSearchFieldsMemo = refreshed
        #if DEBUG
            // Emitted only on the active-search path. Absence of this event while
            // the sidebar is in use is the live signal that an inactive search box
            // normalized nothing. Counts only — no titles, paths, or ids.
            perfRecorder.increment(
                "sidebar.searchFields.materialized",
                by: materializedCount
            )
            perfRecorder.durationEvent(
                "sidebar.searchFieldsMaterialize",
                startMS: startMS,
                fields: [
                    "rowCount": String(rows.count),
                    "materializedCount": String(materializedCount),
                    "reusedCount": String(rows.count - materializedCount)
                ]
            )
        #endif
        return result
    }

    private func sidebarThreadActivityDate(for row: SidebarSession) -> Date {
        row.lastUserMessageAt ?? row.activityDate
    }

    func effectiveSidebarVisibleSessionCount(
        filteredSessions: [SidebarSession],
        currentTabID: UUID?,
        visibleSessionCount: Int? = nil
    ) -> Int {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let requestedUnpinnedCount = max(0, visibleSessionCount ?? sessionSidebarVisibleSessionCount)
        // Pins and their required visible ancestors are exempt from the ordinary-row page cap.
        #if DEBUG
            let requestedVisibleCount = AgentSidebarSessionPaging.pageRows(
                containingUnpinned: requestedUnpinnedCount, in: filteredSessions
            ).count
        #endif
        let activeIndex = currentTabID.flatMap { tabID in filteredSessions.firstIndex { $0.tabID == tabID } }
        let result = AgentSidebarSessionPaging.pageRows(
            containingUnpinned: requestedUnpinnedCount, in: filteredSessions, throughIndex: activeIndex
        ).count
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.visibleCount.effective",
                startMS: startMS,
                fields: [
                    "activeIndex": activeIndex.map(String.init) ?? "n/a",
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "effectiveVisibleCount": String(result),
                    "expandedForActive": String(result > requestedVisibleCount),
                    "filteredCount": String(filteredSessions.count),
                    "requestedVisibleCount": String(requestedVisibleCount)
                ]
            )
        #endif
        return result
    }

    func effectiveSidebarVisibleSessionCount(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> Int {
        let filtered = filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        return effectiveSidebarVisibleSessionCount(
            filteredSessions: filtered,
            currentTabID: currentTabID,
            visibleSessionCount: visibleSessionCount
        )
    }

    func pagedSidebarSessions(
        filteredSessions: [SidebarSession],
        currentTabID: UUID?,
        visibleSessionCount: Int? = nil
    ) -> [SidebarSession] {
        let activeIndex = currentTabID.flatMap { tabID in filteredSessions.firstIndex { $0.tabID == tabID } }
        return AgentSidebarSessionPaging.pageRows(
            containingUnpinned: max(0, visibleSessionCount ?? sessionSidebarVisibleSessionCount),
            in: filteredSessions, throughIndex: activeIndex
        )
    }

    func pagedSidebarSessions(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> [SidebarSession] {
        let filtered = filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        return pagedSidebarSessions(
            filteredSessions: filtered,
            currentTabID: currentTabID,
            visibleSessionCount: visibleSessionCount
        )
    }

    func sessionSidebarOrderedTabIDs(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil
    ) -> [UUID] {
        filteredSidebarSessions(
            for: tabs,
            currentTabID: currentTabID,
            searchText: searchText
        )
        .map(\.tabID)
    }

    func adjacentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        in tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> UUID? {
        let orderedTabIDs = sidebarDisplayOrder(
            pagedSidebarSessions(
                for: tabs,
                currentTabID: currentTabID,
                searchText: searchText,
                visibleSessionCount: visibleSessionCount
            ),
            searchText: searchText ?? sessionSidebarSearchText
        )
        .map(\.tabID)
        guard !orderedTabIDs.isEmpty else { return nil }
        guard orderedTabIDs.count > 1 else { return orderedTabIDs.first }
        guard let activeTabID,
              let currentIndex = orderedTabIDs.firstIndex(of: activeTabID)
        else {
            return forward ? orderedTabIDs.first : orderedTabIDs.last
        }
        let offset = forward ? 1 : -1
        let nextIndex = (currentIndex + offset + orderedTabIDs.count) % orderedTabIDs.count
        return orderedTabIDs[nextIndex]
    }

    func sessionSidebarShortcutTabID(
        at index: Int,
        in tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String? = nil,
        visibleSessionCount: Int? = nil
    ) -> UUID? {
        guard index >= 0 else { return nil }
        let pagedSessions = sidebarDisplayOrder(
            pagedSidebarSessions(
                for: tabs,
                currentTabID: currentTabID,
                searchText: searchText,
                visibleSessionCount: visibleSessionCount
            ),
            searchText: searchText ?? sessionSidebarSearchText
        )
        guard index < pagedSessions.count else { return nil }
        return pagedSessions[index].tabID
    }

    /// Displayed order for the sidebar, rendering through group and date sections.
    func sidebarDisplayOrder(_ rows: [SidebarSession], searchText: String) -> [SidebarSession] {
        Self.sidebarDisplayOrder(
            rows,
            collapsedGroups: ui.sessionSidebar.snapshot.collapsedSidebarGroups,
            searchText: searchText
        )
    }

    /// Active rows in displayed order, omitting rows hidden by collapsed groups.
    static func sidebarDisplayOrder(
        _ rows: [SidebarSession],
        collapsedGroups: Set<String>,
        searchText: String = ""
    ) -> [SidebarSession] {
        AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(
            for: rows, collapsedGroups: collapsedGroups, searchText: searchText
        )
        .filter { !$0.hidesRow }
        .map(\.session)
    }

    func toggleSidebarGroupCollapsed(_ group: String) {
        // Groups are temporarily expanded during search; do not invert a hidden saved preference.
        guard ui.sessionSidebar.snapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ui.sessionSidebar.toggleGroupCollapsed(group)
    }

    static func adjacentParentSidebarSessionTabID(
        from activeTabID: UUID?,
        forward: Bool,
        rows: [SidebarSession]
    ) -> UUID? {
        let rootIndices = rows.indices.filter { rows[$0].depth == 0 }
        guard !rootIndices.isEmpty else { return nil }
        guard rootIndices.count > 1 else {
            let rootIndex = rootIndices[0]
            let rootTabID = rows[rootIndex].tabID
            guard let activeTabID,
                  let activeIndex = rows.firstIndex(where: { $0.tabID == activeTabID })
            else {
                return rootTabID
            }
            return activeIndex == rootIndex ? nil : rootTabID
        }
        guard let activeTabID,
              let activeIndex = rows.firstIndex(where: { $0.tabID == activeTabID })
        else {
            return rows[forward ? rootIndices[0] : rootIndices[rootIndices.count - 1]].tabID
        }

        let currentRootOrdinal = rootIndices.lastIndex(where: { $0 <= activeIndex }) ?? 0
        let offset = forward ? 1 : -1
        let nextRootOrdinal = (currentRootOrdinal + offset + rootIndices.count) % rootIndices.count
        return rows[rootIndices[nextRootOrdinal]].tabID
    }

    /// Next session (in sidebar order, wrapping) with an unseen completed, failed, or waiting badge.
    /// Follows the rendered group-first order without paging or collapse, then any rows that
    /// rendering hides, so badges in collapsed groups or threads stay reachable.
    func nextAttentionSidebarSessionTabID(from activeTabID: UUID?, in tabs: [ComposeTabState]) -> UUID? {
        let rows = sidebarSessions(for: tabs)
        let displayed = Self.sidebarDisplayOrder(rows, collapsedGroups: []).map(\.tabID)
        let displayedSet = Set(displayed)
        return Self.nextAttentionSidebarSessionTabID(
            from: activeTabID,
            orderedTabIDs: displayed + rows.map(\.tabID).filter { !displayedSet.contains($0) },
            needingAttention: Set(ui.sessionSidebar.snapshot.attentionRunStateByTabID.keys)
        )
    }

    static func nextAttentionSidebarSessionTabID(
        from activeTabID: UUID?,
        orderedTabIDs: [UUID],
        needingAttention: Set<UUID>
    ) -> UUID? {
        guard !needingAttention.isEmpty, !orderedTabIDs.isEmpty else { return nil }
        let start = activeTabID.flatMap { orderedTabIDs.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        for offset in 0 ..< orderedTabIDs.count {
            let tabID = orderedTabIDs[(start + offset) % orderedTabIDs.count]
            if tabID != activeTabID, needingAttention.contains(tabID) { return tabID }
        }
        return nil
    }
}

// MARK: - Worktree visual indicators

@MainActor
extension AgentModeViewModel {
    /// Worktree indicators for `tabID` keyed by logical workspace-root path.
    /// Both the raw and standardized path forms are inserted so callers can
    /// match a workspace root row regardless of how its path was recorded.
    func worktreeIndicatorsByLogicalRootPath(forTabID tabID: UUID) -> [String: AgentWorktreeIndicator] {
        var map: [String: AgentWorktreeIndicator] = [:]
        for indicator in AgentWorktreeIndicatorResolver.indicators(for: worktreeBindingSummaries(forTabID: tabID)) {
            let raw = indicator.logicalRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            map[raw] = indicator
            map[URL(fileURLWithPath: raw).standardizedFileURL.path] = indicator
        }
        return map
    }

    /// Reads the exact live binding or its owner-validated persisted fallback, in binding order.
    func worktreeBindingSummaries(forTabID tabID: UUID) -> [AgentSessionWorktreeBindingSummary] {
        guard let sessionID = boundSessionID(for: tabID) else { return [] }
        if let liveSession = sidebarLiveSessionSnapshot(for: tabID),
           liveSession.activeAgentSessionID == sessionID,
           !liveSession.worktreeBindingSummaries.isEmpty
        {
            return liveSession.worktreeBindingSummaries
        }
        guard let entry = AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: nil, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID)), entry.id == sessionID else { return [] }
        return entry.worktreeBindingSummaries
    }

    /// Worktree merge attentions for `tabID` keyed by logical workspace-root
    /// paths. The active merge attention is attached to every root that is
    /// either bound as the merge source or whose path matches the merge target
    /// worktree path so the workspace roots section can render a `MERGE → X`
    /// capsule without layout jitter.
    func worktreeMergeAttentionsByLogicalRootPath(forTabID tabID: UUID) -> [String: AgentWorktreeMergeAttention] {
        guard let sessionID = boundSessionID(for: tabID),
              let liveSession = sidebarLiveSessionSnapshot(for: tabID),
              liveSession.activeAgentSessionID == sessionID,
              let attention = liveSession.worktreeMergeAttention
        else {
            return [:]
        }
        let bindings = worktreeBindingSummaries(forTabID: tabID)
        var map: [String: AgentWorktreeMergeAttention] = [:]
        let registerPath: (String) -> Void = { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            map[trimmed] = attention
            map[URL(fileURLWithPath: trimmed).standardizedFileURL.path] = attention
        }
        for binding in bindings {
            registerPath(binding.logicalRootPath)
        }
        registerPath(attention.targetPath)
        return map
    }
}
