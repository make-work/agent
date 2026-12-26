import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Retains file roots for execution against the existing domain authority. The lease
/// proves readable resources, not an Agent writer or permission to mutate a workspace.
@MainActor
struct AgentHostWorkspaceResources {
    enum Failure: LocalizedError {
        case authorityUnavailable, contextUnavailable, rootsChanged, contextChanged
        case workspaceFilesUnavailable

        var errorDescription: String? {
            if case .workspaceFilesUnavailable = self { return "Reconnect the workspace folders before using project files or a worktree." }
            return nil
        }
    }

    enum SnapshotAuthority {
        case canonical
        case readOverlay
    }

    nonisolated let files: WorkspaceFileContextStore
    nonisolated let contexts: DomainContextStore?
    private(set) var runtimeAttachment: RuntimeAttachment?

    @MainActor
    final class RuntimeAttachment {
        let registry: WorkspaceRuntimeRegistry
        let lease: WorkspaceRuntimeLease
        private nonisolated let releasedLock = OSAllocatedUnfairLock(initialState: false)

        init(registry: WorkspaceRuntimeRegistry, lease: WorkspaceRuntimeLease) {
            self.registry = registry
            self.lease = lease
        }

        deinit {
            let shouldRelease = releasedLock.withLock { released in
                guard !released else { return false }
                released = true
                return true
            }
            if shouldRelease {
                let registry = registry
                let viewportID = lease.viewportID
                Task { _ = await registry.release(viewportID: viewportID) }
            }
        }

        func release() async {
            let shouldRelease = releasedLock.withLock { released in
                guard !released else { return false }
                released = true
                return true
            }
            guard shouldRelease else { return }
            _ = await registry.release(viewportID: lease.viewportID)
        }
    }

    static func attach(
        workspaceID: UUID, rootPaths: [String], registry: WorkspaceRuntimeRegistry, contexts: DomainContextStore?
    ) async -> Self {
        let lease = await registry.acquire(workspaceID: workspaceID, viewportID: .agentHost(UUID()), rootPaths: rootPaths)
        var resources = Self(files: lease.runtime.fileContextStore, contexts: contexts)
        resources.runtimeAttachment = RuntimeAttachment(registry: registry, lease: lease)
        return resources
    }

    func releaseRuntimeAttachment() async {
        await runtimeAttachment?.release()
    }

    #if DEBUG
        /// Deterministic suspension point right after root retention, before post-retention validation.
        var test_afterRetainRootsBeforeRecheck: (@MainActor () async -> Void)?
    #endif

    func withContexts(_ contexts: DomainContextStore?) -> AgentHostWorkspaceResources {
        var copy = AgentHostWorkspaceResources(files: files, contexts: contexts)
        copy.runtimeAttachment = runtimeAttachment
        #if DEBUG
            copy.test_afterRetainRootsBeforeRecheck = test_afterRetainRootsBeforeRecheck
        #endif
        return copy
    }

    nonisolated func workspaceSnapshot(
        for workspaceID: UUID,
        authority: SnapshotAuthority
    ) async -> DomainWorkspaceSnapshot? {
        switch authority {
        case .canonical:
            await contexts?.canonicalWorkspaceSnapshot(workspaceID)
        case .readOverlay:
            await contexts?.workspaceSnapshot(workspaceID)
        }
    }

    /// Visible chats need a canonical workspace document even when its project files
    /// are unavailable. Root loading grants a separate capability for this host.
    /// The checks belong to the caller's actor, so they are awaited there.
    /// Agents get every folder or none. `keepsAvailableFolders` serves outside apps, whose tools
    /// go on with the folders that are there, as in a window; see `Lease.hasEveryFolder`.
    func prepareVisibleWorkspace(
        _ original: DomainWorkspaceSnapshot,
        fileSystemSettings: FileSystemSettingsSnapshot,
        keepsAvailableFolders: Bool = false,
        authority: SnapshotAuthority = .canonical,
        isCurrent: () async -> Bool
    ) async throws -> Lease {
        if authority == .canonical {
            try await WorkspaceOpeningAvailability.requireAvailable(original)
        } else {
            guard original.health.acceptsMutations else {
                throw WorkspaceOpeningAvailability.documentUnavailable
            }
            if !keepsAvailableFolders {
                let target = WorkspaceOpeningAvailability.Target(
                    folders: original.document.metadata.loadableRepoPaths,
                    document: nil
                )
                let availability = try await WorkspaceOpeningAvailability.inspect(target)
                if availability != .available { throw availability }
            }
        }
        guard await isCurrent() else { throw Failure.authorityUnavailable }
        var pendingRetentions: [WorkspaceFileContextStore.RootRetention] = []
        let result: Result<Lease, Error>
        do {
            result = try await .success(prepareVisibleWorkspaceLease(
                original, fileSystemSettings: fileSystemSettings, keepsAvailableFolders: keepsAvailableFolders,
                authority: authority, isCurrent: isCurrent, pendingRetentions: &pendingRetentions
            ))
        } catch {
            result = .failure(error)
        }
        // The completed lease retains the exact roots. A cancelled candidate can
        // release its temporary holds without pruning roots needed by another owner.
        for retention in pendingRetentions {
            await files.releaseRootRetention(retention)
        }
        return try result.get()
    }

    private func prepareVisibleWorkspaceLease(
        _ original: DomainWorkspaceSnapshot,
        fileSystemSettings: FileSystemSettingsSnapshot,
        keepsAvailableFolders: Bool,
        authority: SnapshotAuthority,
        isCurrent: () async -> Bool,
        pendingRetentions: inout [WorkspaceFileContextStore.RootRetention]
    ) async throws -> Lease {
        let paths = original.document.metadata.canonicalLoadableRepoPaths
        let rootIDs: [UUID]
        let access: AgentWorkspaceFileAccess
        do {
            var loaded: [UUID] = []
            let probe = WorkspaceRootDirectoryProbe()
            if !paths.isEmpty, !keepsAvailableFolders {
                guard try await probe.run(paths: paths, attemptID: UUID(), checkpoint: nil) == nil else {
                    throw Failure.workspaceFilesUnavailable
                }
            }
            for path in paths {
                try Task.checkCancellation()
                guard await isCurrent() else { throw CancellationError() }
                if keepsAvailableFolders, try await probe.run(paths: [path], attemptID: UUID(), checkpoint: nil) != nil { continue }
                let retained = try await files.loadOrJoinAndRetainPrimaryRoot(
                    path: path, fileSystemSettings: fileSystemSettings
                )
                loaded.append(retained.root.id)
                pendingRetentions.append(retained.retention)
            }
            rootIDs = loaded
            access = .workspace
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            guard await isCurrent() else { throw Failure.authorityUnavailable }
            rootIDs = []
            access = try .conversationOnly(in: FileManager.default.temporaryDirectory)
        }
        do {
            return try await acquire(
                workspaceID: original.document.workspaceID, rootIDs: rootIDs, authority: authority,
                fileAccess: access, allowsMissingFolders: keepsAvailableFolders,
                matchesSnapshot: { $1.changesOnlyOtherChats(since: $0, besides: nil) }, admits: {
                    $0.document.fileURL == original.document.fileURL
                        && $0.document.metadata.canonicalLoadableRepoPaths == paths
                }
            )
        } catch {
            access.release()
            throw error
        }
    }

    /// Roots must already have been loaded through this store's ordinary bounded load API and
    /// cover the canonical workspace paths. An actually empty workspace needs no root retention.
    /// This retains resources and a read receipt, NOT writer, mutation, consent or run admission.
    func acquire(
        context identity: DomainContextIdentity,
        rootIDs: [UUID],
        authority: SnapshotAuthority = .readOverlay
    ) async throws -> Lease {
        try await acquire(workspaceID: identity.workspaceID, rootIDs: rootIDs, authority: authority) { snapshot in
            snapshot.contexts.contains { $0.metadata.identity == identity && $0.health != .removed }
        }
    }

    /// Saved starts prove a carrier in the canonical document, including stashed tabs which
    /// intentionally are not selectable domain contexts.
    func acquire(
        workspaceID: UUID,
        rootIDs: [UUID],
        authority: SnapshotAuthority = .canonical,
        matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) async -> Bool)? = nil,
        admits: (DomainWorkspaceSnapshot) async -> Bool
    ) async throws -> Lease {
        try await acquire(
            workspaceID: workspaceID, rootIDs: rootIDs, authority: authority,
            fileAccess: .workspace, matchesSnapshot: matchesSnapshot, admits: admits
        )
    }

    private func acquire(
        workspaceID: UUID, rootIDs: [UUID], authority: SnapshotAuthority,
        fileAccess: AgentWorkspaceFileAccess, allowsMissingFolders: Bool = false,
        matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) async -> Bool)? = nil,
        admits: (DomainWorkspaceSnapshot) async -> Bool
    ) async throws -> Lease {
        let matchesSnapshot = authority == .canonical ? matchesSnapshot : nil
        try Task.checkCancellation()
        guard contexts != nil else { throw Failure.authorityUnavailable }
        guard let snapshot = await workspaceSnapshot(for: workspaceID, authority: authority),
              snapshot.health != .removed, await admits(snapshot)
        else { throw Failure.contextUnavailable }
        let paths = snapshot.document.metadata.canonicalLoadableRepoPathSet
        let requestedRoots: [WorkspaceRootRef]
        let retention: WorkspaceFileContextStore.RootRetention?
        if fileAccess.permitsWorkspaceFiles {
            let requestedIDs = Set(rootIDs)
            requestedRoots = await files.rootRefs().filter { requestedIDs.contains($0.id) }
            let requestedPaths = Set(requestedRoots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) })
            guard requestedRoots.count == requestedIDs.count,
                  requestedPaths == paths || (allowsMissingFolders && requestedPaths.isSubset(of: paths))
            else { throw Failure.rootsChanged }
            try Task.checkCancellation()
            retention = try await files.retainRoots(ids: rootIDs)
        } else {
            requestedRoots = []
            retention = nil
        }
        do {
            #if DEBUG
                await test_afterRetainRootsBeforeRecheck?()
            #endif
            try Task.checkCancellation()
            guard let after = await workspaceSnapshot(for: workspaceID, authority: authority),
                  after.health != .removed, await admits(after),
                  await matchesSnapshot?(snapshot, after) ?? after.isInSameExecutionLineage(as: snapshot)
            else { throw Failure.contextChanged }
            guard after.document.metadata.canonicalLoadableRepoPathSet == paths else { throw Failure.rootsChanged }
            if let retention, await !files.isRootRetentionCurrent(retention) { throw Failure.rootsChanged }
            try Task.checkCancellation()
            return Lease(
                resources: self, snapshot: after, snapshotAuthority: authority,
                roots: requestedRoots, retention: retention, fileAccess: fileAccess
            )
        } catch {
            if let retention { await files.releaseRootRetention(retention) }
            throw error
        }
    }

    final class Lease: @unchecked Sendable {
        private struct Holdings {
            var isReleased = false
            var isInvalidated = false
            var gitData: (root: WorkspaceRootRef, retention: WorkspaceFileContextStore.RootRetention)?
        }

        let resources: AgentHostWorkspaceResources
        let snapshot: DomainWorkspaceSnapshot
        let snapshotAuthority: SnapshotAuthority
        let roots: [WorkspaceRootRef]
        let fileAccess: AgentWorkspaceFileAccess
        private let retention: WorkspaceFileContextStore.RootRetention?
        private let rootOwner: Lease?
        private let holdings = OSAllocatedUnfairLock(initialState: Holdings())

        var isReleased: Bool {
            holdings.withLock { $0.isReleased }
        }

        fileprivate init(
            resources: AgentHostWorkspaceResources,
            snapshot: DomainWorkspaceSnapshot,
            snapshotAuthority: SnapshotAuthority,
            roots: [WorkspaceRootRef],
            retention: WorkspaceFileContextStore.RootRetention?,
            fileAccess: AgentWorkspaceFileAccess,
            rootOwner: Lease? = nil
        ) {
            self.resources = resources
            self.snapshot = snapshot
            self.snapshotAuthority = snapshotAuthority
            self.roots = roots
            self.retention = retention
            self.fileAccess = fileAccess
            self.rootOwner = rootOwner
        }

        /// Root lifetime revocation is independently readable after any actor hop. Context
        /// document currency remains the domain authority's async check, never a local mirror.
        var rootsAreCurrent: Bool {
            !isReleased && (retention?.rootLifetimesAreCurrent ?? true) && (rootOwner?.rootsAreCurrent ?? true)
        }

        /// False while a project folder is missing.
        var hasEveryFolder: Bool {
            Set(roots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) })
                == snapshot.document.metadata.canonicalLoadableRepoPathSet
        }

        var projectPaths: [String] {
            fileAccess.permitsWorkspaceFiles ? snapshot.document.metadata.canonicalLoadableRepoPaths : []
        }

        func executionDirectory(for bindings: [RepoPromptDomainRuntime.AgentSessionWorktreeBinding]) throws -> String? {
            guard fileAccess.permitsWorkspaceFiles || bindings.isEmpty else { throw Failure.workspaceFilesUnavailable }
            return fileAccess.workingDirectory(primaryWorkspacePath: projectPaths.first)
        }

        /// The same retained roots can outlive a presentation/document revision. Mutation
        /// callers must prove their canonical carrier separately, never reacquire replacement roots.
        func retainedRootsAreCurrent() async -> Bool {
            guard rootsAreCurrent else { return false }
            if let retention, await !resources.files.isRootRetentionCurrent(retention) { return false }
            return rootsAreCurrent
        }

        func lookupContext(for source: AgentWorkspaceLookupContextSource) async throws -> WorkspaceLookupContext {
            guard fileAccess.permitsWorkspaceFiles else { throw Failure.workspaceFilesUnavailable }
            guard await retainedRootsAreCurrent() else { throw Failure.rootsChanged }
            let lookup = try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: source, visibleRoots: roots, store: resources.files, usesRetainedRoots: true
            )
            guard await retainedRootsAreCurrent() else { throw Failure.rootsChanged }
            return lookup
        }

        /// `matchesSnapshot` can keep a canonical lease whose workspace changed outside the input it
        /// captured. An overlay or exact lease never uses it.
        func isCurrent(
            requiresExactSnapshot: Bool = false,
            matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) -> Bool)? = nil,
            isolation _: isolated (any Actor)? = #isolation
        ) async -> Bool {
            let matchesSnapshot = snapshotAuthority == .canonical ? matchesSnapshot : nil
            let alreadyInvalidated = holdings.withLock { $0.isInvalidated }
            guard !alreadyInvalidated, rootsAreCurrent,
                  let current = await resources.workspaceSnapshot(
                      for: snapshot.document.workspaceID, authority: snapshotAuthority
                  ),
                  matchesSnapshot?(snapshot, current) ?? current.isInSameExecutionLineage(as: snapshot),
                  !requiresExactSnapshot || current == snapshot
            else {
                holdings.withLock { $0.isInvalidated = true }
                return false
            }
            let rootsValid = await retainedRootsAreCurrent()
            return holdings.withLock { state in
                if !rootsValid {
                    state.isInvalidated = true
                }
                return rootsValid && !state.isInvalidated
            }
        }

        /// A request captures fresh canonical bytes while borrowing this activation's existing
        /// root retention. Context edits do not allocate another root lease or update old receipts.
        func capture(context: DomainContextIdentity) async throws -> Lease {
            try await capture(workspaceID: context.workspaceID) { current in
                current.contexts.contains { $0.metadata.identity == context && $0.health != .removed }
            }
        }

        func capture(
            workspaceID: UUID,
            authority: SnapshotAuthority? = nil,
            matchesSnapshot: ((DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) -> Bool)? = nil,
            isolation _: isolated (any Actor)? = #isolation,
            admits: (DomainWorkspaceSnapshot) -> Bool
        ) async throws -> Lease {
            let effectiveAuthority = authority ?? snapshotAuthority
            let matchesSnapshot = effectiveAuthority == .canonical ? matchesSnapshot : nil
            try Task.checkCancellation()
            guard rootsAreCurrent, workspaceID == snapshot.document.workspaceID,
                  let current = await resources.workspaceSnapshot(for: workspaceID, authority: effectiveAuthority),
                  current.health != .removed, admits(current)
            else { throw Failure.contextUnavailable }
            let declaredPaths = snapshot.document.metadata.canonicalLoadableRepoPathSet
            guard current.document.metadata.canonicalLoadableRepoPathSet == declaredPaths,
                  await retainedRootsAreCurrent()
            else { throw Failure.rootsChanged }
            guard let after = await resources.workspaceSnapshot(for: workspaceID, authority: effectiveAuthority),
                  after.health != .removed, admits(after),
                  matchesSnapshot?(current, after) ?? after.isInSameExecutionLineage(as: current)
            else { throw Failure.contextChanged }
            guard after.document.metadata.canonicalLoadableRepoPathSet == declaredPaths else {
                throw Failure.rootsChanged
            }
            try Task.checkCancellation()
            guard rootsAreCurrent else { throw Failure.rootsChanged }
            return Lease(
                resources: resources, snapshot: after, snapshotAuthority: effectiveAuthority,
                roots: roots, retention: retention, fileAccess: fileAccess, rootOwner: rootOwner ?? self
            )
        }

        /// Loads the folder with the workspace's saved Git diffs and keeps it as long as the project folders.
        func gitDataRoot(at path: String, fileSystemSettings: FileSystemSettingsSnapshot) async throws -> WorkspaceRootRef {
            let owner = rootOwner ?? self
            if let held = owner.holdings.withLock({ $0.gitData }), held.retention.rootLifetimesAreCurrent { return held.root }
            let loaded = try await resources.files.loadOrJoinGitDataRoot(path: path, fileSystemSettings: fileSystemSettings)
            let (isHeld, replaced) = owner.holdings.withLock { holdings -> (Bool, WorkspaceFileContextStore.RootRetention?) in
                guard !holdings.isReleased else { return (false, loaded.retention) }
                let previous = holdings.gitData
                holdings.gitData = loaded
                return (true, previous?.retention)
            }
            if let replaced { await resources.files.releaseRootRetention(replaced) }
            guard isHeld else { throw Failure.rootsChanged }
            return loaded.root
        }

        func release() async {
            let (wasReleased, gitData) = holdings.withLock { holdings in
                defer { holdings.isReleased = true }
                return (holdings.isReleased, holdings.gitData)
            }
            guard !wasReleased, rootOwner == nil else { return }
            if let gitData { await resources.files.releaseRootRetention(gitData.retention) }
            if let retention { await resources.files.releaseRootRetention(retention) }
            fileAccess.release()
        }
    }
}

extension DomainWorkspaceSnapshot {
    /// Returns true when `self` belongs to the same unbroken presentation-only lineage as `baseline`:
    /// same workspace identity/file/roots/health/contexts, monotonic working revision, and identical
    /// store-maintained `executionRevision` and `executionContentDigest`. Any intermediate
    /// execution-relevant edit—even one later reverted to matching bytes—advances `executionRevision`
    /// permanently and fails closed here.
    func isInSameExecutionLineage(as baseline: DomainWorkspaceSnapshot) -> Bool {
        if self == baseline { return true }
        guard health != .removed, baseline.health != .removed, health == baseline.health,
              document.workspaceID == baseline.document.workspaceID,
              document.fileURL == baseline.document.fileURL,
              document.metadata.repoPaths == baseline.document.metadata.repoPaths,
              revisions.workingRevision >= baseline.revisions.workingRevision,
              executionRevision == baseline.executionRevision,
              document.executionContentDigest == baseline.document.executionContentDigest,
              contexts.count == baseline.contexts.count
        else { return false }
        for (lhs, rhs) in zip(contexts, baseline.contexts) {
            guard lhs.metadata.identity == rhs.metadata.identity,
                  lhs.health != .removed, rhs.health != .removed,
                  lhs.health == rhs.health
            else { return false }
        }
        return true
    }

    /// `baseline` with nothing changed since except other chats and this chat's presentation-only
    /// fields, such as its name and pin. A change to this chat's input still fails after it is
    /// undone, as does a chat that was removed and added back. Folders or health that changed and
    /// changed back between two checks pass, because the input is right when it is sent.
    /// Pass nil before any chat's content has been read.
    func changesOnlyOtherChats(since baseline: DomainWorkspaceSnapshot, besides tabID: UUID?) -> Bool {
        if isInSameExecutionLineage(as: baseline) { return true }
        guard health != .removed, health == baseline.health, hasSamePlacement(as: baseline),
              revisions.workingRevision >= baseline.revisions.workingRevision
        else { return false }
        let own = contexts.first { $0.metadata.identity.contextID == tabID }
        let original = baseline.contexts.first { $0.metadata.identity.contextID == tabID }
        guard let own, let original else { return own == nil && original == nil }
        // A reload can pair changed bytes with an old revision, so compare the content too.
        return own.revisions.executionRevision == original.revisions.executionRevision
            && own.metadata.hasSameExecutionContent(as: original.metadata)
    }
}
