import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentSessionDataService {
    /// An absent history is empty. An existing but unreadable or unindexed history is unknown.
    func linkCensusMetadata(for workspace: AgentSessionWorkspaceDescriptor) async throws -> [AgentSessionMeta]? {
        guard let cached = try await fastMetadataRecordsIfAvailable(for: workspace) else {
            return try existingAgentSessionsFolder(for: workspace) == nil ? [] : nil
        }
        return cached.records.compactMap {
            guard $0.workspaceID == workspace.id else { return nil }
            return $0.agentSessionMeta(lastModifiedOverride: $0.lastActivityAt)
        }
    }
}

extension AgentSessionLinkSubagentCensus {
    /// Prefer explicit carrier bindings. Older stashes may have only the compose tab ID.
    struct TabMembership: Equatable {
        private var activeSessions = Set<UUID>()
        private var activeTabs = Set<UUID>()
        private var stashedSessions = Set<UUID>()
        private var unboundStashes = Set<UUID>()

        init(_ claims: [DomainProtectedAgentIdentity]) {
            for claim in claims {
                if claim.location == .composed {
                    activeTabs.insert(claim.tabID)
                    if let id = claim.activeAgentSessionID { activeSessions.insert(id) }
                } else if let id = claim.activeAgentSessionID {
                    stashedSessions.insert(id)
                } else {
                    unboundStashes.insert(claim.tabID)
                }
            }
        }

        func isStashed(_ id: UUID, tabID: UUID?) -> Bool {
            if activeSessions.contains(id) { return false }
            if stashedSessions.contains(id) { return true }
            guard let tabID, !activeTabs.contains(tabID) else { return false }
            return unboundStashes.contains(tabID)
        }
    }

    @AgentSessionActor
    init(
        metadata: [AgentSessionMeta],
        entries: [UUID: AgentSessionIndexEntry],
        sessions: [AgentTabSession],
        tabs: TabMembership,
        titles: [UUID: String] = [:],
        deletion: AgentSessionDeletionRegistry? = nil
    ) {
        let deletion = deletion ?? .shared
        var parents: [UUID: UUID] = [:]
        let persisted = metadata.compactMap { row -> Record? in
            guard !deletion.isPermanentlyDeleted(sessionID: row.id) else { return nil }
            parents[row.id] = row.parentSessionID
            return Record(
                sessionID: row.id,
                parentSessionID: row.parentSessionID,
                isLiveInFlight: false,
                isStashed: tabs.isStashed(row.id, tabID: row.composeTabID),
                name: row.name,
                lastActivityAt: row.lastModified
            )
        }
        let index = entries.values.compactMap { row -> Record? in
            guard !deletion.isPermanentlyDeleted(sessionID: row.id) else { return nil }
            parents[row.id] = row.parentSessionID
            return Record(
                sessionID: row.id,
                parentSessionID: row.parentSessionID,
                isLiveInFlight: false,
                isStashed: tabs.isStashed(row.id, tabID: row.tabID),
                name: row.name,
                lastActivityAt: row.savedAt
            )
        }
        let live = sessions.compactMap { session -> Record? in
            guard let id = session.activeAgentSessionID, !deletion.isPermanentlyDeleted(sessionID: id) else { return nil }
            return Record(
                sessionID: id, parentSessionID: session.parentSessionID ?? (session.hasLoadedPersistedState ? nil : parents[id]),
                isLiveInFlight: session.runState.isActive, isStashed: tabs.isStashed(id, tabID: session.tabID),
                name: titles[id], lastActivityAt: session.lastActivityAt
            )
        }
        self.init(persisted: persisted, index: index, live: live)
    }
}

/// One partition per observed workspace, retained by its independent activations. No presenter required.
@AgentSessionActor
final class AgentSessionLinkCensusStore {
    private let workspaceID: UUID
    private weak var runtime: AgentSessionRuntimeStore?
    private var descriptor: AgentSessionWorkspaceDescriptor?
    private var generation = 0
    private var tabRevision: UInt64?
    private var tabs: AgentSessionLinkSubagentCensus.TabMembership?
    private var metadata: [AgentSessionMeta]?
    private(set) var available = false
    private var bindings: Task<Void, Never>?
    private var subscriptions: [AnyCancellable] = []
    private var indexObservationTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    #if DEBUG
        private(set) var indexObservationStarts = 0
    #endif
    private(set) var census = AgentSessionLinkSubagentCensus()
    let changed = PassthroughSubject<Set<UUID>, Never>()

    init(workspaceID: UUID, runtime: AgentSessionRuntimeStore) {
        self.workspaceID = workspaceID
        self.runtime = runtime
        let changes = runtime.observeWriterBindings()
        bindings = Task { [weak self] in
            for await _ in changes {
                guard let self, !Task.isCancelled else { return }
                rebuild(reconcile: true)
            }
        }
        rebuild(reconcile: true)
    }

    deinit {
        bindings?.cancel()
        indexObservationTasks.values.forEach { $0.cancel() }
    }

    func acceptTabs(_ claims: [DomainProtectedAgentIdentity], revision: UInt64) {
        guard tabRevision.map({ $0 < revision }) ?? true else { return }
        tabRevision = revision
        let next = AgentSessionLinkSubagentCensus.TabMembership(claims)
        guard next != tabs else { return }
        tabs = next
        rebuild()
    }

    func prime(from activation: AgentSessionHostWorkspaceActivation) {
        Task { [weak self, weak activation] in
            guard let self, let activation, activation.isCurrent, generation == 0 else { return }
            await refresh(from: activation)
        }
    }

    func refresh(from activation: AgentSessionHostWorkspaceActivation) async {
        generation &+= 1
        let request = generation
        if let document = activation.workspaceLease?.snapshot.document, document.workspaceID == workspaceID {
            if descriptor?.registeredDocumentURL != document.fileURL || descriptor == nil {
                descriptor = (try? WorkspaceModel.sessionWorkspace(from: document)).map { AgentSessionWorkspaceDescriptor($0) }
            }
        }
        if let descriptor, let cached = try? await AgentSessionDataService.shared.linkCensusMetadata(for: descriptor) {
            guard generation == request, activation.isCurrent, !Task.isCancelled else { return }
            metadata = cached
        }
        guard generation == request, activation.isCurrent, !Task.isCancelled else { return }
        rebuild()
    }

    func rebuild(reconcile: Bool = false) {
        guard let runtime else { return }
        let sessions = runtime.censusSessions(workspaceID: workspaceID)
        var ready = metadata != nil
        var entries: [UUID: AgentSessionIndexEntry] = [:]
        var titles: [UUID: String] = [:]
        if reconcile {
            subscriptions.removeAll()
        }
        var activeIndexIDs: Set<ObjectIdentifier> = []
        for host in runtime.retainedExecutionHosts {
            guard let activation = host.workspaceActivation, activation.key.owner.workspaceID == workspaceID, activation.isCurrent else { continue }
            let index = activation.activations
            let indexID = ObjectIdentifier(index)
            if activeIndexIDs.insert(indexID).inserted {
                if indexObservationTasks[indexID] == nil { observeIndex(index, id: indexID) }
                let snapshot = index.w25_snapshot()
                if snapshot.readyOwner?.workspaceID == workspaceID, snapshot.ownerValidatedSessionListCacheReady { ready = true }
                if snapshot.owner?.workspaceID == workspaceID {
                    entries.merge(snapshot.ownerValidatedSessionIndex) { $0.savedAt > $1.savedAt ? $0 : $1 }
                }
            }
            for session in host.scope.sessions.values {
                guard let id = session.activeAgentSessionID else { continue }
                titles[id] = activation.oversightTitle(tabID: session.tabID, sessionID: id)
            }
        }
        for id in indexObservationTasks.keys where !activeIndexIDs.contains(id) {
            indexObservationTasks.removeValue(forKey: id)?.cancel()
        }
        if reconcile {
            for session in sessions {
                session.parentSessionIDDidChangeSignal
                    .sink { [weak self] _ in
                        Task { [weak self] in
                            self?.rebuild()
                        }
                    }.store(in: &subscriptions)
                session.runStateDidChangeSignal
                    .map(\.isActive)
                    .prepend(session.runState.isActive)
                    .removeDuplicates()
                    .dropFirst()
                    .sink { [weak self, weak session] _ in
                        Task { [weak self, weak session] in
                            guard let self, let session else { return }
                            handleSessionRunStateChanged(session)
                        }
                    }.store(in: &subscriptions)
            }
        }
        guard let tabs else { return }
        let next = AgentSessionLinkSubagentCensus(metadata: metadata ?? [], entries: entries, sessions: sessions, tabs: tabs, titles: titles)
        // Poll reads the replacement even when a swap leaves aggregate counts unchanged.
        let parents = next.changedParents(comparedTo: census)
        census = next
        let availabilityChanged = ready != available
        available = ready
        // An empty set refreshes every observed parent on an availability transition.
        if availabilityChanged { changed.send([]) }
        else if !parents.isEmpty { changed.send(parents) }
    }

    /// A save changes a child's name and activity, not who its parent is or whether it counts.
    private func refreshDetails(of ids: Set<UUID>) {
        guard let runtime, tabs != nil else { return }
        let activations = runtime.retainedExecutionHosts.compactMap { host -> AgentSessionHostWorkspaceActivation? in
            guard let activation = host.workspaceActivation,
                  activation.key.owner.workspaceID == workspaceID, activation.isCurrent else { return nil }
            return activation
        }
        for id in ids {
            // Windows on one workspace each have an index; the newest save wins, as in `rebuild`.
            let entry = activations.compactMap { activation -> AgentSessionIndexEntry? in
                let snapshot = activation.activations.w25_snapshot()
                return snapshot.owner?.workspaceID == workspaceID ? snapshot.ownerValidatedSessionIndex[id] : nil
            }.max { $0.savedAt < $1.savedAt }
            guard let entry else { continue }
            var session: AgentTabSession?
            if case let .unique(writer) = runtime.resolveWriter(sessionID: id) {
                session = writer.session
            }
            let title = session.flatMap { session in
                activations.compactMap { $0.oversightTitle(tabID: session.tabID, sessionID: id) }.first
            }
            guard census.updateDetails(
                for: id, parent: entry.parentSessionID, name: title ?? entry.name,
                activity: session?.lastActivityAt ?? entry.savedAt
            ) else { return rebuild() }
        }
    }

    private func handleSessionRunStateChanged(_ session: AgentTabSession) {
        guard let id = session.activeAgentSessionID,
              let parent = census.updateRunning(session.runState.isActive, for: id, activity: session.lastActivityAt)
        else { return }
        changed.send([parent])
    }

    /// A rebuild consumes snapshots. Only an index publication can request another read.
    private func observeIndex(_ index: AgentWorkspaceSessionIndexStore, id: ObjectIdentifier) {
        #if DEBUG
            indexObservationStarts += 1
        #endif
        indexObservationTasks[id] = Task { [weak self, weak index] in
            guard !Task.isCancelled, let changes = await index?.observeSnapshotChanges() else { return }
            for await sessionIDs in changes {
                guard !Task.isCancelled else { return }
                if let sessionIDs {
                    self?.refreshDetails(of: sessionIDs)
                } else {
                    self?.rebuild()
                }
            }
        }
    }
}
