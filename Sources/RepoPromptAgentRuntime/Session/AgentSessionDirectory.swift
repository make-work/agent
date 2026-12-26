import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Read-only main-thread directory of live runtime sessions for UI rows, badges, and titles.
///
/// Updated in coalesced batches from `AgentSessionRuntimeStore`. Snapshots may lag slightly behind
/// the authoritative runtime actor, so this directory never decides command admission, writer
/// ownership, or persistence eligibility.
@MainActor
package final class AgentSessionDirectory {
    /// Stable slot identity for one session object inside one runtime scope.
    // swiftformat:disable:next redundantSendable
    package struct EntryKey: Hashable, Sendable {
        package let scopeID: UUID
        package let tabID: UUID

        package init(scopeID: UUID, tabID: UUID) {
            self.scopeID = scopeID
            self.tabID = tabID
        }
    }

    /// Sendable projection of an active worktree merge operation for sidebar/row attention badges.
    // swiftformat:disable:next redundantSendable
    package struct MergeSummary: Equatable, Identifiable, Sendable {
        package let id: String
        package let statusRaw: String
        package let sourceWorktreeID: String
        package let sourceLabel: String
        package let sourceBranch: String?
        package let sourcePath: String
        package let targetWorktreeID: String
        package let targetLabel: String
        package let targetBranch: String?
        package let targetPath: String
        package let repositoryID: String
        package let repoKey: String
        package let conflictFileCount: Int
        package let updatedAt: Date

        package init(
            id: String,
            statusRaw: String,
            sourceWorktreeID: String,
            sourceLabel: String,
            sourceBranch: String?,
            sourcePath: String,
            targetWorktreeID: String,
            targetLabel: String,
            targetBranch: String?,
            targetPath: String,
            repositoryID: String,
            repoKey: String,
            conflictFileCount: Int,
            updatedAt: Date
        ) {
            self.id = id
            self.statusRaw = statusRaw
            self.sourceWorktreeID = sourceWorktreeID
            self.sourceLabel = sourceLabel
            self.sourceBranch = sourceBranch
            self.sourcePath = sourcePath
            self.targetWorktreeID = targetWorktreeID
            self.targetLabel = targetLabel
            self.targetBranch = targetBranch
            self.targetPath = targetPath
            self.repositoryID = repositoryID
            self.repoKey = repoKey
            self.conflictFileCount = max(0, conflictFileCount)
            self.updatedAt = updatedAt
        }

        package init(_ summary: AgentSessionWorktreeMergeSummary) {
            self.init(
                id: summary.id,
                statusRaw: summary.status.rawValue,
                sourceWorktreeID: summary.sourceWorktreeID,
                sourceLabel: summary.sourceLabel,
                sourceBranch: summary.sourceBranch,
                sourcePath: summary.sourcePath,
                targetWorktreeID: summary.targetWorktreeID,
                targetLabel: summary.targetLabel,
                targetBranch: summary.targetBranch,
                targetPath: summary.targetPath,
                repositoryID: summary.repositoryID,
                repoKey: summary.repoKey,
                conflictFileCount: summary.conflictFileCount,
                updatedAt: summary.updatedAt
            )
        }

        package var worktreeMergeSummary: AgentSessionWorktreeMergeSummary? {
            guard let status = AgentSessionWorktreeMergeOperation.Status(rawValue: statusRaw) else {
                return nil
            }
            return AgentSessionWorktreeMergeSummary(
                id: id,
                status: status,
                sourceWorktreeID: sourceWorktreeID,
                sourceLabel: sourceLabel,
                sourceBranch: sourceBranch,
                sourcePath: sourcePath,
                targetWorktreeID: targetWorktreeID,
                targetLabel: targetLabel,
                targetBranch: targetBranch,
                targetPath: targetPath,
                repositoryID: repositoryID,
                repoKey: repoKey,
                conflictFileCount: conflictFileCount,
                updatedAt: updatedAt
            )
        }
    }

    /// Read-only value snapshot of one live session for UI rows, badges, and titles.
    /// Carries no live session reference and grants no command authority.
    // swiftformat:disable:next redundantSendable
    package struct Entry: Equatable, Sendable {
        package let scopeID: UUID
        package let tabID: UUID
        package let sessionID: UUID?
        package let workspaceID: UUID?
        package let bindingTabID: UUID?
        package let incarnationID: UUID?
        package let bindingGeneration: UUID?
        package let bindingTransitionGeneration: UInt64
        /// True only when this entry resolved as a unique, live, non-retiring writer when snapshotted.
        /// Informational display provenance only; never use to admit a command.
        package let isUniqueLiveWriter: Bool
        package let isConflicting: Bool
        package let isRetiring: Bool
        package let isLaneArchiving: Bool
        package let isAwaitingWorkspaceAdoption: Bool
        package let isRetainedChild: Bool
        /// The host presents this chat's open tab, so only its last presenter may repair that tab.
        /// False for a chat running from its saved copy, which never writes the tab.
        package let isRepairedByPresenter: Bool
        package let title: String?
        package let runState: AgentSessionRunState
        package let runningStatusText: String?
        package let isMCPControlled: Bool
        package let hasPendingInteraction: Bool
        package let hasLoadedPersistedState: Bool
        package let itemsIsEmpty: Bool
        package let transcriptTurnsIsEmpty: Bool
        package let isUnsentForegroundDraft: Bool
        package let parentSessionID: UUID?
        package let createdByOverseerSessionID: UUID?
        package let lastActivityAt: Date
        package let lastUserMessageAt: Date?
        package let activeAgentRunStartedAt: Date?
        package let agentKindRaw: String
        package let selectedModelRaw: String
        package let worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary]
        package let activeWorktreeMergeSummaries: [MergeSummary]

        package init(
            scopeID: UUID,
            tabID: UUID,
            sessionID: UUID? = nil,
            workspaceID: UUID? = nil,
            bindingTabID: UUID? = nil,
            incarnationID: UUID? = nil,
            bindingGeneration: UUID? = nil,
            bindingTransitionGeneration: UInt64 = 0,
            isUniqueLiveWriter: Bool = false,
            isConflicting: Bool = false,
            isRetiring: Bool = false,
            isLaneArchiving: Bool = false,
            isAwaitingWorkspaceAdoption: Bool = false,
            isRetainedChild: Bool = false,
            isRepairedByPresenter: Bool = false,
            title: String? = nil,
            runState: AgentSessionRunState = .idle,
            runningStatusText: String? = nil,
            isMCPControlled: Bool = false,
            hasPendingInteraction: Bool = false,
            hasLoadedPersistedState: Bool = false,
            itemsIsEmpty: Bool = true,
            transcriptTurnsIsEmpty: Bool = true,
            isUnsentForegroundDraft: Bool = false,
            parentSessionID: UUID? = nil,
            createdByOverseerSessionID: UUID? = nil,
            lastActivityAt: Date = Date(),
            lastUserMessageAt: Date? = nil,
            activeAgentRunStartedAt: Date? = nil,
            agentKindRaw: String = AgentProviderKind.claudeCode.rawValue,
            selectedModelRaw: String = "",
            worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = [],
            activeWorktreeMergeSummaries: [MergeSummary] = []
        ) {
            self.scopeID = scopeID
            self.tabID = tabID
            self.sessionID = sessionID
            self.workspaceID = workspaceID
            self.bindingTabID = bindingTabID
            self.incarnationID = incarnationID
            self.bindingGeneration = bindingGeneration
            self.bindingTransitionGeneration = bindingTransitionGeneration
            self.isUniqueLiveWriter = isUniqueLiveWriter
            self.isConflicting = isConflicting
            self.isRetiring = isRetiring
            self.isLaneArchiving = isLaneArchiving
            self.isAwaitingWorkspaceAdoption = isAwaitingWorkspaceAdoption
            self.isRetainedChild = isRetainedChild
            self.isRepairedByPresenter = isRepairedByPresenter
            self.title = title
            self.runState = runState
            self.runningStatusText = runningStatusText
            self.isMCPControlled = isMCPControlled
            self.hasPendingInteraction = hasPendingInteraction
            self.hasLoadedPersistedState = hasLoadedPersistedState
            self.itemsIsEmpty = itemsIsEmpty
            self.transcriptTurnsIsEmpty = transcriptTurnsIsEmpty
            self.isUnsentForegroundDraft = isUnsentForegroundDraft
            self.parentSessionID = parentSessionID
            self.createdByOverseerSessionID = createdByOverseerSessionID
            self.lastActivityAt = lastActivityAt
            self.lastUserMessageAt = lastUserMessageAt
            self.activeAgentRunStartedAt = activeAgentRunStartedAt
            self.agentKindRaw = agentKindRaw
            self.selectedModelRaw = selectedModelRaw
            self.worktreeBindingSummaries = worktreeBindingSummaries
            self.activeWorktreeMergeSummaries = activeWorktreeMergeSummaries
        }

        package var key: EntryKey {
            EntryKey(scopeID: scopeID, tabID: tabID)
        }

        package var hasConversationContent: Bool {
            !itemsIsEmpty || !transcriptTurnsIsEmpty
        }

        package var selectedAgent: AgentProviderKind? {
            AgentProviderKind(rawValue: agentKindRaw)
        }

        /// Informational display provenance only (e.g. sidebar badge seeding). Never command admission.
        package var writerIdentity: AgentSessionRuntimeStore.WriterIdentity? {
            guard isUniqueLiveWriter,
                  let sessionID,
                  let workspaceID,
                  let incarnationID,
                  let bindingGeneration
            else { return nil }
            let binding = AgentPersistentSessionBindingIdentity(
                tabID: bindingTabID ?? tabID,
                sessionID: sessionID,
                generation: bindingGeneration,
                workspaceID: workspaceID
            )
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: binding,
                bindingTransitionGeneration: bindingTransitionGeneration
            )
            return AgentSessionRuntimeStore.WriterIdentity(
                scopeID: scopeID,
                incarnationID: incarnationID,
                workspaceID: workspaceID,
                restoration: token
            )
        }

        package var writerRunState: AgentSessionRuntimeStore.WriterRunState? {
            guard let writerIdentity else { return nil }
            return AgentSessionRuntimeStore.WriterRunState(identity: writerIdentity, state: runState)
        }

        package var worktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] {
            activeWorktreeMergeSummaries.compactMap(\.worktreeMergeSummary)
        }
    }

    /// Coalesced delta or replacement batch submitted from any actor.
    // swiftformat:disable:next redundantSendable
    package struct Batch: Equatable, Sendable {
        package var upserts: [Entry]
        package var removals: [EntryKey]
        package var removedScopeIDs: [UUID]

        package init(
            upserts: [Entry] = [],
            removals: [EntryKey] = [],
            removedScopeIDs: [UUID] = []
        ) {
            self.upserts = upserts
            self.removals = removals
            self.removedScopeIDs = removedScopeIDs
        }

        package var isEmpty: Bool {
            upserts.isEmpty && removals.isEmpty && removedScopeIDs.isEmpty
        }
    }

    /// Immutable read-only directory snapshot published on the main actor.
    // swiftformat:disable:next redundantSendable
    package struct Snapshot: Equatable, Sendable {
        package static let empty = Snapshot(revision: 0, entriesByKey: [:])

        package fileprivate(set) var revision: UInt64
        package private(set) var entriesByKey: [EntryKey: Entry]
        fileprivate private(set) var keysByScopeID: [UUID: Set<EntryKey>]
        private var keysBySessionID: [UUID: Set<EntryKey>]
        private var keysByWorkspaceID: [UUID: Set<EntryKey>]

        package init(revision: UInt64, entriesByKey: [EntryKey: Entry]) {
            self.revision = revision
            self.entriesByKey = entriesByKey
            var byScope: [UUID: Set<EntryKey>] = [:]
            var bySession: [UUID: Set<EntryKey>] = [:]
            var byWorkspace: [UUID: Set<EntryKey>] = [:]
            for (key, entry) in entriesByKey {
                byScope[key.scopeID, default: []].insert(key)
                if let sessionID = entry.sessionID {
                    bySession[sessionID, default: []].insert(key)
                }
                if let workspaceID = entry.workspaceID {
                    byWorkspace[workspaceID, default: []].insert(key)
                }
            }
            keysByScopeID = byScope
            keysBySessionID = bySession
            keysByWorkspaceID = byWorkspace
        }

        /// Replaces or removes one entry and moves only its own index keys.
        fileprivate mutating func set(_ entry: Entry?, for key: EntryKey) {
            let previous = entriesByKey[key]
            entriesByKey[key] = entry
            Self.move(key, from: previous?.scopeID, to: entry?.scopeID, in: &keysByScopeID)
            Self.move(key, from: previous?.sessionID, to: entry?.sessionID, in: &keysBySessionID)
            Self.move(key, from: previous?.workspaceID, to: entry?.workspaceID, in: &keysByWorkspaceID)
        }

        private static func move(_ key: EntryKey, from old: UUID?, to new: UUID?, in index: inout [UUID: Set<EntryKey>]) {
            guard old != new else { return }
            if let old {
                index[old]?.remove(key)
                if index[old]?.isEmpty == true {
                    index[old] = nil
                }
            }
            if let new {
                index[new, default: []].insert(key)
            }
        }

        package static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
            lhs.revision == rhs.revision && lhs.entriesByKey == rhs.entriesByKey
        }

        package func entry(scopeID: UUID, tabID: UUID) -> Entry? {
            entriesByKey[EntryKey(scopeID: scopeID, tabID: tabID)]
        }

        package func entries(inScope scopeID: UUID) -> [Entry] {
            (keysByScopeID[scopeID] ?? []).compactMap { entriesByKey[$0] }
        }

        package func entriesByTabID(inScope scopeID: UUID) -> [UUID: Entry] {
            var result: [UUID: Entry] = [:]
            for key in keysByScopeID[scopeID] ?? [] {
                if let entry = entriesByKey[key] {
                    result[key.tabID] = entry
                }
            }
            return result
        }

        package func entries(forSessionID sessionID: UUID) -> [Entry] {
            (keysBySessionID[sessionID] ?? []).compactMap { entriesByKey[$0] }
        }

        package func entries(inWorkspace workspaceID: UUID) -> [Entry] {
            (keysByWorkspaceID[workspaceID] ?? []).compactMap { entriesByKey[$0] }
        }

        package func uniqueEntry(forSessionID sessionID: UUID, workspaceID: UUID? = nil) -> Entry? {
            let matches = entries(forSessionID: sessionID)
            guard matches.count == 1, let entry = matches.first,
                  entry.isUniqueLiveWriter, !entry.isConflicting,
                  !entry.isRetiring, !entry.isAwaitingWorkspaceAdoption
            else { return nil }
            if let workspaceID, entry.workspaceID != workspaceID {
                return nil
            }
            return entry
        }

        package func writerRunState(
            workspaceID: UUID,
            tabID: UUID,
            sessionID: UUID
        ) -> AgentSessionRuntimeStore.WriterRunState? {
            guard let entry = uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID),
                  entry.tabID == tabID
            else { return nil }
            return entry.writerRunState
        }

        package func foreignParent(
            workspaceID: UUID,
            tabID: UUID,
            sessionID: UUID,
            excluding scopeID: UUID
        ) -> UUID? {
            guard let entry = uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID),
                  entry.scopeID != scopeID,
                  entry.tabID == tabID,
                  (entry.bindingTabID ?? entry.tabID) == tabID,
                  entry.isRetainedChild,
                  !entry.isLaneArchiving,
                  let parent = entry.parentSessionID,
                  parent != sessionID
            else { return nil }
            return parent
        }

        package func hasRunningSession(inWorkspace workspaceID: UUID) -> Bool {
            entries(inWorkspace: workspaceID).contains {
                $0.sessionID != nil && !$0.isRetiring && $0.runState.isActive
            }
        }
    }

    /// Notification emitted after a coalesced batch changes the published directory snapshot.
    // swiftformat:disable:next redundantSendable
    package struct Change: Equatable, Sendable {
        package let snapshot: Snapshot
        package let changedSessionIDs: Set<UUID>
        package let changedWorkspaceIDs: Set<UUID>
        package let changedScopeIDs: Set<UUID>

        package var revision: UInt64 {
            snapshot.revision
        }
    }

    package typealias DrainScheduler = @Sendable (@escaping @Sendable () -> Void) -> Void

    private struct PendingMailbox: Sendable {
        var fullReplacement: [EntryKey: Entry]?
        var upserts: [EntryKey: Entry] = [:]
        var removals: Set<EntryKey> = []
        var removedScopeIDs: Set<UUID> = []
        var hasScheduledDrain = false

        var hasPendingWork: Bool {
            fullReplacement != nil || !upserts.isEmpty || !removals.isEmpty || !removedScopeIDs.isEmpty
        }
    }

    package private(set) var snapshot = Snapshot.empty
    #if DEBUG
        package var test_entriesVisited = 0
    #endif

    private var changeObservers: [UUID: AsyncStream<Change>.Continuation] = [:]
    private var snapshotObservers: [UUID: AsyncStream<Snapshot>.Continuation] = [:]
    private nonisolated let mailbox = OSAllocatedUnfairLock(initialState: PendingMailbox())
    private nonisolated let drainScheduler: DrainScheduler?

    /// Nonisolated so runtime actors can construct and hold a `nonisolated let directory`
    /// while all reads and snapshot publication remain isolated to the main actor.
    package nonisolated init(drainScheduler: DrainScheduler? = nil) {
        self.drainScheduler = drainScheduler
    }

    // MARK: - Read-only main-actor queries

    package var revision: UInt64 {
        snapshot.revision
    }

    package func entry(scopeID: UUID, tabID: UUID) -> Entry? {
        snapshot.entry(scopeID: scopeID, tabID: tabID)
    }

    package func entries(inScope scopeID: UUID) -> [Entry] {
        snapshot.entries(inScope: scopeID)
    }

    package func entriesByTabID(inScope scopeID: UUID) -> [UUID: Entry] {
        snapshot.entriesByTabID(inScope: scopeID)
    }

    package func entries(forSessionID sessionID: UUID) -> [Entry] {
        snapshot.entries(forSessionID: sessionID)
    }

    package func entries(inWorkspace workspaceID: UUID) -> [Entry] {
        snapshot.entries(inWorkspace: workspaceID)
    }

    package func uniqueEntry(forSessionID sessionID: UUID, workspaceID: UUID? = nil) -> Entry? {
        snapshot.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID)
    }

    package func writerRunState(
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID
    ) -> AgentSessionRuntimeStore.WriterRunState? {
        snapshot.writerRunState(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
    }

    package func foreignParent(
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        excluding scopeID: UUID
    ) -> UUID? {
        snapshot.foreignParent(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, excluding: scopeID)
    }

    package func hasRunningSession(inWorkspace workspaceID: UUID) -> Bool {
        snapshot.hasRunningSession(inWorkspace: workspaceID)
    }

    /// Observe coalesced directory changes on the main actor.
    /// Slow readers receive the newest snapshot and can compare `change.revision` against their last seen revision.
    package func observeChanges() -> AsyncStream<Change> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Change>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeChangeObserver(id) }
        }
        changeObservers[id] = continuation
        return stream
    }

    /// Observe complete directory snapshots on the main actor.
    package func observeSnapshots() -> AsyncStream<Snapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSnapshotObserver(id) }
        }
        snapshotObservers[id] = continuation
        return stream
    }

    private func removeChangeObserver(_ id: UUID) {
        changeObservers[id] = nil
    }

    private func removeSnapshotObserver(_ id: UUID) {
        snapshotObservers[id] = nil
    }

    // MARK: - Any-actor batched ingestion (never blocks caller on main)

    /// Coalesces a delta batch from any thread or actor without waiting on the main actor.
    package nonisolated func enqueue(_ batch: Batch) {
        guard !batch.isEmpty else { return }
        let shouldSchedule = mailbox.withLock { state -> Bool in
            for scopeID in batch.removedScopeIDs {
                if var replacement = state.fullReplacement {
                    replacement = replacement.filter { $0.key.scopeID != scopeID }
                    state.fullReplacement = replacement
                } else {
                    state.removedScopeIDs.insert(scopeID)
                    state.upserts = state.upserts.filter { $0.key.scopeID != scopeID }
                    state.removals = state.removals.filter { $0.scopeID != scopeID }
                }
            }
            for key in batch.removals {
                if state.fullReplacement != nil {
                    state.fullReplacement?.removeValue(forKey: key)
                } else {
                    state.upserts.removeValue(forKey: key)
                    state.removals.insert(key)
                }
            }
            for entry in batch.upserts {
                let key = entry.key
                if state.fullReplacement != nil {
                    state.fullReplacement?[key] = entry
                } else {
                    state.removals.remove(key)
                    state.upserts[key] = entry
                }
            }
            guard !state.hasScheduledDrain else { return false }
            state.hasScheduledDrain = true
            return true
        }
        if shouldSchedule {
            scheduleMainDrain()
        }
    }

    package nonisolated func enqueue(upserts: [Entry] = [], removals: [EntryKey] = []) {
        enqueue(Batch(upserts: upserts, removals: removals))
    }

    package nonisolated func enqueueScopeRemoval(scopeID: UUID) {
        enqueue(Batch(removedScopeIDs: [scopeID]))
    }

    /// Replaces the entire directory snapshot in one coalesced batch.
    package nonisolated func enqueueFullSnapshot(_ entries: [Entry]) {
        var map: [EntryKey: Entry] = [:]
        map.reserveCapacity(entries.count)
        for entry in entries {
            map[entry.key] = entry
        }
        let snapshot = map
        let shouldSchedule = mailbox.withLock { state -> Bool in
            state.fullReplacement = snapshot
            state.upserts.removeAll(keepingCapacity: false)
            state.removals.removeAll(keepingCapacity: false)
            state.removedScopeIDs.removeAll(keepingCapacity: false)
            guard !state.hasScheduledDrain else { return false }
            state.hasScheduledDrain = true
            return true
        }
        if shouldSchedule {
            scheduleMainDrain()
        }
    }

    /// Synchronously drains any already-enqueued batches on the main actor.
    /// Does not reach back into `AgentSessionRuntimeStore`.
    @discardableResult
    package func flushPendingBatch() -> Bool {
        drainPendingBatch()
    }

    private nonisolated func scheduleMainDrain() {
        if let drainScheduler {
            drainScheduler { [weak self] in
                Task { await self?.drainPendingBatch() }
            }
            return
        }
        Task { [weak self] in
            await self?.drainPendingBatch()
        }
    }

    @discardableResult
    private func drainPendingBatch() -> Bool {
        let pending = mailbox.withLock { state -> PendingMailbox? in
            state.hasScheduledDrain = false
            guard state.hasPendingWork else { return nil }
            let taken = state
            state.fullReplacement = nil
            state.upserts.removeAll(keepingCapacity: true)
            state.removals.removeAll(keepingCapacity: true)
            state.removedScopeIDs.removeAll(keepingCapacity: true)
            return taken
        }
        guard let pending else { return false }

        // A nil value removes the entry. Later sources win: removals, then upserts.
        var updates: [EntryKey: Entry?] = [:]
        if let replacement = pending.fullReplacement {
            for key in snapshot.entriesByKey.keys {
                updates.updateValue(nil, forKey: key)
            }
            updates.merge(replacement.mapValues(Optional.some)) { $1 }
        } else {
            for scopeID in pending.removedScopeIDs {
                for key in snapshot.keysByScopeID[scopeID] ?? [] {
                    updates.updateValue(nil, forKey: key)
                }
            }
            for key in pending.removals {
                updates.updateValue(nil, forKey: key)
            }
            updates.merge(pending.upserts.mapValues(Optional.some)) { $1 }
        }

        var changedSessionIDs: Set<UUID> = []
        var changedWorkspaceIDs: Set<UUID> = []
        var changedScopeIDs: Set<UUID> = []

        func record(_ entry: Entry) {
            changedScopeIDs.insert(entry.scopeID)
            if let sessionID = entry.sessionID {
                changedSessionIDs.insert(sessionID)
            }
            if let workspaceID = entry.workspaceID {
                changedWorkspaceIDs.insert(workspaceID)
            }
        }

        for (key, newEntry) in updates {
            #if DEBUG
                test_entriesVisited += 1
            #endif
            let oldEntry = snapshot.entriesByKey[key]
            guard oldEntry != newEntry else { continue }
            if let oldEntry {
                record(oldEntry)
            }
            if let newEntry {
                record(newEntry)
            }
            snapshot.set(newEntry, for: key)
        }
        // Every recorded entry names its scope, so no scope means nothing changed.
        guard !changedScopeIDs.isEmpty else { return false }
        snapshot.revision &+= 1

        let change = Change(
            snapshot: snapshot,
            changedSessionIDs: changedSessionIDs,
            changedWorkspaceIDs: changedWorkspaceIDs,
            changedScopeIDs: changedScopeIDs
        )
        for observer in changeObservers.values {
            observer.yield(change)
        }
        for observer in snapshotObservers.values {
            observer.yield(snapshot)
        }
        return true
    }
}
