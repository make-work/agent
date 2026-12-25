import Combine
import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    func worktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID?,
        resolutionSnapshot: PersistentBindingResolutionSnapshot
    ) -> AgentSessionWorktreeBindingState {
        switch persistentBindingResolution(for: sessionID, using: resolutionSnapshot) {
        case let .unique(authoritativeTabID):
            if let live = w25_tabSessionSnapshotsByTabID[authoritativeTabID],
               live.activeAgentSessionID == sessionID
            {
                return live.hasLoadedPersistedState ? .hydrated(live.worktreeBindings) : .unhydrated
            }
            // Retain the scalar API's explicit-tab compatibility for a unique
            // persisted claim whose live session has not yet joined the map.
            if let tabID, let live = w25_tabSessionSnapshotsByTabID[tabID],
               live.activeAgentSessionID == sessionID
            {
                return live.hasLoadedPersistedState ? .hydrated(live.worktreeBindings) : .unhydrated
            }
            return .unhydrated
        case .notFound, .ambiguous:
            return .unavailable
        }
    }

    func worktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID? = nil
    ) -> AgentSessionWorktreeBindingState {
        worktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID,
            resolutionSnapshot: makePersistentBindingResolutionSnapshot(for: [sessionID])
        )
    }

    /// Resolves a set of session IDs against one immutable authority snapshot.
    /// Callers that project many tabs must use this instead of repeating the
    /// scalar lookup, which would rebuild live and persisted claims per session.
    func worktreeBindingStates(
        forAgentSessionIDs sessionIDs: Set<UUID>
    ) -> [UUID: AgentSessionWorktreeBindingState] {
        guard !sessionIDs.isEmpty else { return [:] }
        let snapshot = makePersistentBindingResolutionSnapshot()
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { sessionID in
            guard case let .unique(tabID) = persistentBindingResolution(for: sessionID, using: snapshot) else {
                return (sessionID, AgentSessionWorktreeBindingState.unavailable)
            }
            let state = sharedLiveOwnerWorktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
                ?? worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID, resolutionSnapshot: snapshot)
            return (sessionID, state)
        })
    }

    /// A workspace can have a peer writer even after successful adoption. Only nil permits
    /// local lookup or hydration. An ambiguous or stale writer must fail closed.
    func sharedLiveOwnerWorktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID?
    ) -> AgentSessionWorktreeBindingState? {
        let refused = refusedWorkspaceActivationOwner
        guard refused != nil || canonicalWorkspaceHostPreparation != nil else { return nil }
        let localScopeID = w25_runtimeScopeID ?? runtimeHost.scope.id
        let matches = sessionDirectory.snapshot.entries(forSessionID: sessionID)
        if refused == nil {
            if matches.isEmpty { return nil }
            if matches.count == 1, let only = matches.first,
               only.isUniqueLiveWriter, !only.isConflicting,
               !only.isRetiring, !only.isAwaitingWorkspaceAdoption,
               only.scopeID == localScopeID
            {
                return nil
            }
        }
        guard matches.count == 1, let entry = matches.first,
              entry.isUniqueLiveWriter, !entry.isConflicting,
              !entry.isRetiring, !entry.isAwaitingWorkspaceAdoption,
              let workspaceID = (refused ?? sessionIndexOwner)?.workspaceID,
              entry.workspaceID == workspaceID,
              let manager = workspaceManager, manager.activeWorkspaceID == workspaceID,
              let bindingTabID = entry.bindingTabID,
              tabID == bindingTabID,
              manager.composeTab(for: .init(workspaceID: workspaceID, tabID: bindingTabID))?.activeAgentSessionID == sessionID,
              entry.hasLoadedPersistedState
        else { return .unavailable }
        if let cached = Self.w25_liveWorktreeBindingsBySessionID[sessionID],
           cached.scopeID == entry.scopeID
        {
            guard !cached.transitionInProgress,
                  cached.workspaceFileContextStore === promptManager?.workspaceFileContextStore
            else { return .unavailable }
            return .hydrated(cached.bindings)
        }
        if entry.worktreeBindingSummaries.isEmpty {
            return .hydrated([])
        }
        return .unavailable
    }

    func mcpWorktreeBindingState(sessionID: UUID, tabID: UUID?) -> AgentSessionWorktreeBindingState {
        if let shared = sharedLiveOwnerWorktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID
        ) {
            return shared
        }
        return worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
    }

    func worktreeBindings(forAgentSessionID sessionID: UUID, tabID: UUID? = nil) -> [AgentSessionWorktreeBinding] {
        worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID).bindings ?? []
    }

    func releaseSessionWorktreeOwnership(sessionID: UUID?) async {
        guard let sessionID, let workspaceFileContextStore else { return }
        await WorkspaceRootBindingProjectionMaterializer(store: workspaceFileContextStore).release(sessionID: sessionID)
    }

    func resolveWorktreeBindingStateEnsuringOwnership(
        sessionID: UUID,
        tabID: UUID?
    ) async -> AgentSessionWorktreeBindingState {
        let refused = refusedWorkspaceActivationOwner
        let expectedWorkspaceID = (refused ?? sessionIndexOwner)?.workspaceID
        let activeTabSessionIDMatches: Bool = {
            guard let workspaceID = expectedWorkspaceID,
                  let manager = workspaceManager,
                  manager.activeWorkspaceID == workspaceID,
                  let tabID
            else { return false }
            return manager.composeTab(for: .init(workspaceID: workspaceID, tabID: tabID))?.activeAgentSessionID == sessionID
        }()
        let isRefusedOrCanonical = refused != nil || canonicalWorkspaceHostPreparation != nil
        let initialLookup = await runtimeHost.w25_resolveWorktreeBindingState(
            sessionID: sessionID,
            tabID: tabID,
            expectedWorkspaceID: expectedWorkspaceID,
            workspaceFileContextStore: promptManager?.workspaceFileContextStore,
            activeTabSessionIDMatches: activeTabSessionIDMatches,
            isRefusedOrCanonical: isRefusedOrCanonical,
            hasRefusedActivation: refused != nil
        )
        if initialLookup.isSharedLiveOwner {
            let shared = initialLookup.state
            // A replica can verify the writer's ownership, but must never replace or release it.
            guard case let .hydrated(bindings) = shared, !bindings.isEmpty else { return shared }
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                return .unavailable
            }
            guard let store = promptManager?.workspaceFileContextStore,
                  await store.sessionWorktreeOwnershipCovers(
                      ownerID: sessionID,
                      bindingFingerprint: AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings),
                      physicalRootPaths: Set(bindings.map(\.worktreeRootPath))
                  ),
                  store === promptManager?.workspaceFileContextStore
            else { return .unavailable }
            let recheck = await runtimeHost.w25_resolveWorktreeBindingState(
                sessionID: sessionID,
                tabID: tabID,
                expectedWorkspaceID: expectedWorkspaceID,
                workspaceFileContextStore: store,
                activeTabSessionIDMatches: activeTabSessionIDMatches,
                isRefusedOrCanonical: isRefusedOrCanonical,
                hasRefusedActivation: refused != nil
            )
            guard recheck.isSharedLiveOwner, recheck.state == shared else { return .unavailable }
            return shared
        }
        guard let tabID else { return .unavailable }
        _ = await ensureSessionReady(tabID: tabID)
        let lookup = await runtimeHost.w25_resolveWorktreeBindingState(
            sessionID: sessionID,
            tabID: tabID,
            expectedWorkspaceID: expectedWorkspaceID,
            workspaceFileContextStore: promptManager?.workspaceFileContextStore,
            activeTabSessionIDMatches: activeTabSessionIDMatches,
            isRefusedOrCanonical: false,
            hasRefusedActivation: false
        )
        let state = lookup.state
        guard case let .hydrated(bindings) = state else { return state }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        } catch {
            return .unavailable
        }
        guard let store = promptManager?.workspaceFileContextStore else { return .unavailable }
        let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
        if bindings.isEmpty {
            await materializer.release(sessionID: sessionID)
            return state
        }
        guard let projection = await materializer.materialize(sessionID: sessionID, bindings: bindings),
              projection.isFullyMaterialized
        else {
            return .unavailable
        }
        return state
    }

    @discardableResult
    func w25_commitWorktreeBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        tabID: UUID
    ) async -> [AgentSessionWorktreeBinding] {
        let previousLocation = worktreeOversightLocationSnapshot(forTabID: tabID)
        guard let committed = await runtimeHost.w25_commitWorktreeBindings(bindings, tabID: tabID) else {
            return w25_tabSessionSnapshotsByTabID[tabID]?.worktreeBindings ?? []
        }
        w25_tabSessionSnapshotsByTabID[tabID]?.worktreeBindings = bindings
        presentWorktreeBindingChange(committed.change, from: previousLocation)
        return committed.previousBindings
    }

    @discardableResult
    func commitWorktreeBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        to session: TabSession
    ) -> [AgentSessionWorktreeBinding] {
        // W4-REMOVE: sync compat for tests (NewWindowInitialSelectionTests,
        // AgentSessionLinkLocationPresentationRefreshTests) & MCPControlPlane.
        let tabID = w25_tabID(for: session) ?? session.tabID
        let previousLocation = worktreeOversightLocationSnapshot(forTabID: tabID)
        guard let committed = runtimeSessionStore.worktrees.commitBindings(bindings, to: session) else {
            return w25_tabSessionSnapshotsByTabID[tabID]?.worktreeBindings ?? []
        }
        w25_tabSessionSnapshotsByTabID[tabID]?.worktreeBindings = bindings
        presentWorktreeBindingChange(committed.change, from: previousLocation)
        return committed.previousBindings
    }

    func worktreeOversightLocationSnapshot(forTabID tabID: UUID) -> AgentSessionWorktreeRuntime.OversightLocationSnapshot? {
        agentSessionLinkLocationProjection(forTabID: tabID).map(AgentSessionWorktreeRuntime.OversightLocationSnapshot.init)
    }

    func presentWorktreeGateChange(tabID: UUID) {
        syncComposerUIState(tabID: tabID)
        ui.statusPills.update(makeStatusPillsSnapshot())
    }

    func presentWorktreeBindingChange(
        _ change: AgentSessionWorktreeRuntime.WorktreeBindingsChange,
        from previousLocation: AgentSessionWorktreeRuntime.OversightLocationSnapshot?
    ) {
        updateWorktreeBindingSummariesInIndex(sessionID: change.sessionID, summaries: change.bindingSummaries)
        syncComposerUIState(tabID: change.tabID)
        syncSidebarUIState(refresh: true, reason: .metadataUpdated)
        ui.statusPills.update(makeStatusPillsSnapshot())
        notifyAgentSessionLinkLocationChange(forTabID: change.tabID, from: previousLocation?.projection)
    }

    typealias ExecutionLocationTransitionError = AgentSessionWorktreeRuntime.TransitionError

    private struct ExecutionLocationContext {
        let logicalRoot: WorkspaceRootRef
        let repo: GitRepoDescriptor
    }

    func availableExecutionWorktrees(for tabID: UUID) async throws -> [AgentExecutionWorktreeSelection] {
        guard executionLocationProps(tabID: tabID) != nil else {
            throw ExecutionLocationTransitionError.unavailable("Execution location is unavailable for this tab.")
        }
        let context = try await executionLocationContext()
        let localPath = CheckoutPathIdentity(context.logicalRoot.standardizedFullPath)
        let selections = try await VCSService.shared.listGitWorktrees(at: context.repo.rootURL)
            .filter { CheckoutPathIdentity($0.path) != localPath }
            .map(Self.executionWorktreeSelection(from:))
        return Self.dedupedExecutionWorktreeSelections(selections)
            .sorted { lhs, rhs in
                if lhs.isPrunable != rhs.isPrunable {
                    return !lhs.isPrunable
                }
                let labelOrder = lhs.label.localizedCaseInsensitiveCompare(rhs.label)
                return labelOrder == .orderedSame ? lhs.path < rhs.path : labelOrder == .orderedAscending
            }
    }

    private func w25_isExecutionLocationPresentationCurrent(
        tabID: UUID,
        presentingSessionObjectID: ObjectIdentifier?,
        sessionID: UUID
    ) -> Bool {
        guard tabID == currentTabID,
              executionLocationProps(tabID: tabID)?.isEnabled == true
        else { return false }
        if let presentingSessionObjectID,
           let currentSnap = w25_tabSessionSnapshotsByTabID[tabID]
        {
            return currentSnap.sessionObjectID == presentingSessionObjectID
                && currentSnap.activeAgentSessionID == sessionID
        }
        return true
    }

    func selectExecutionLocation(
        _ choice: InitialStartLocation,
        for tabID: UUID,
        confirmedChange: ExecutionLocationChangeConfirmation? = nil
    ) async -> ExecutionLocationChangeResult {
        if isEligibleForInitialStartLocation(tabID: tabID, snapshot: statusPillsSessionSnapshot(for: tabID)) {
            selectInitialStartLocation(choice, for: tabID)
            return .applied
        }
        guard tabID == currentTabID,
              let props = executionLocationProps(tabID: tabID),
              props.isEnabled
        else {
            return .blocked("This thread cannot change execution location right now.")
        }
        let sessionID: UUID? = if let cached = w25_tabSessionSnapshotsByTabID[tabID]?.activeAgentSessionID {
            cached
        } else {
            await runtimeHost.w25_activeSessionID(forTabID: tabID)
        }
        guard let sessionID else {
            return .blocked("This thread cannot change execution location right now.")
        }
        let presentingSessionObjectID = w25_tabSessionSnapshotsByTabID[tabID]?.sessionObjectID
        let sessionName = resolvedSessionDisplayName(for: tabID)
        await runtimeHost.w25_updateWorkspaceInputs(w25_captureWorkspaceInputs())
        return await runtimeHost.w25_selectStartedExecutionLocation(
            choice,
            tabID: tabID,
            sessionID: sessionID,
            sessionName: sessionName,
            confirmedChange: confirmedChange,
            presentationIsCurrent: { [weak self] in
                await self?.w25_isExecutionLocationPresentationCurrent(
                    tabID: tabID,
                    presentingSessionObjectID: presentingSessionObjectID,
                    sessionID: sessionID
                ) ?? false
            }
        )
    }

    /// Canonical hosts borrow their own workspace activation; legacy presenters keep the synchronous
    /// adapter. Admission failures propagate so callers can report the canonical refusal; callers
    /// must revalidate their own presentation currency after the suspension.
    func admitWorktreeTransition(forSessionID sessionID: UUID) async throws -> AgentSessionWorktreeRuntime.Admission {
        await runtimeHost.w25_updateWorkspaceInputs(w25_captureWorkspaceInputs())
        return try await runtimeHost.w25_admitWorktreeTransition(sessionID: sessionID)
    }

    @discardableResult
    func transitionWorktreeBindings(
        _ desiredBindings: [AgentSessionWorktreeBinding],
        forSessionID sessionID: UUID,
        intent: WorktreeBindingTransitionIntent,
        creationHandle: AgentSessionCreationHandle? = nil,
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = [:],
        beforeCommit: (@MainActor () async throws -> Void)? = nil,
        revalidateAuthority: (@MainActor () async throws -> Void)? = nil,
        commitAuthority: (@MainActor (@MainActor () throws -> Void) throws -> Void)? = nil,
        afterCommit: (@MainActor () -> Void)? = nil
    ) async throws -> [AgentSessionWorktreeBinding] {
        let sendableBefore: (@Sendable () async throws -> Void)? = beforeCommit.map { hook in
            { try await hook() }
        }
        let sendableRevalidate: (@Sendable () async throws -> Void)? = revalidateAuthority.map { hook in
            { try await hook() }
        }
        let sendableAfter: (@Sendable () async -> Void)? = afterCommit.map { hook in
            { await hook() }
        }
        await runtimeHost.w25_updateWorkspaceInputs(w25_captureWorkspaceInputs())
        return try await runtimeHost.w25_transitionWorktreeBindings(
            desiredBindings,
            sessionID: sessionID,
            intent: intent,
            creationHandle: creationHandle,
            startupContext: startupContext,
            initializationHintsByBindingID: initializationHintsByBindingID,
            beforeCommit: sendableBefore,
            revalidateAuthority: sendableRevalidate,
            commitAuthority: commitAuthority,
            afterCommit: sendableAfter
        )
    }

    typealias ExecutionDestinationIdentity = AgentSessionWorktreeRuntime.ExecutionDestinationIdentity

    nonisolated static func executionRootMappings(_ bindings: [AgentSessionWorktreeBinding]) -> [String: ExecutionDestinationIdentity] {
        AgentSessionWorktreeRuntime.executionRootMappings(bindings)
    }

    private func executionLocationContext() async throws -> ExecutionLocationContext {
        guard let workspace = workspaceManager?.activeWorkspace,
              let primaryRoot = workspace.repoPaths.first, let promptManager
        else {
            throw ExecutionLocationTransitionError.unavailable("Execution location requires an active project workspace.")
        }
        let visibleRoots = await promptManager.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        let primaryPath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath((primaryRoot as NSString).expandingTildeInPath) ?? primaryRoot
        guard let logicalRoot = visibleRoots.first(where: {
            (AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.standardizedFullPath) ?? $0.standardizedFullPath) == primaryPath
        }) else {
            throw ExecutionLocationTransitionError.unavailable("Load the primary workspace root before selecting an execution location.")
        }
        guard let resolvedRepo = await VCSService.shared.resolveRepo(from: URL(fileURLWithPath: primaryPath)),
              resolvedRepo.backendKind == .git
        else {
            throw ExecutionLocationTransitionError.unavailable("Existing and new worktrees require a Git-backed primary workspace root.")
        }
        return ExecutionLocationContext(logicalRoot: logicalRoot, repo: GitRepoDescriptor(rootURL: resolvedRepo.rootURL))
    }

    func updateWorktreeBindingSummariesInIndex(
        sessionID: UUID?,
        summaries: [AgentSessionWorktreeBindingSummary]
    ) {
        guard let sessionID,
              var entry = ownerValidatedSessionIndex[sessionID]
        else {
            return
        }
        entry.worktreeBindingSummaries = summaries
        applyLocalSessionIndexUpsert(entry)
    }

    func updateWorktreeBindingSummariesInIndex(for session: TabSession) {
        guard let tabID = w25_tabID(for: session),
              let snap = w25_tabSessionSnapshotsByTabID[tabID]
        else { return }
        updateWorktreeBindingSummariesInIndex(
            sessionID: snap.activeAgentSessionID,
            summaries: snap.worktreeBindings.worktreeBindingSummaries
        )
    }

    func updateWorktreeMergeSummariesInIndex(
        sessionID: UUID?,
        summaries: [AgentSessionWorktreeMergeSummary]
    ) {
        guard let sessionID,
              var entry = ownerValidatedSessionIndex[sessionID]
        else {
            return
        }
        entry.activeWorktreeMergeSummaries = summaries
        applyLocalSessionIndexUpsert(entry)
    }

    func updateWorktreeMergeSummariesInIndex(for session: TabSession) {
        guard let tabID = w25_tabID(for: session),
              let snap = w25_tabSessionSnapshotsByTabID[tabID]
        else { return }
        updateWorktreeMergeSummariesInIndex(
            sessionID: snap.activeAgentSessionID,
            summaries: snap.worktreeMergeOperations.activeWorktreeMergeSummaries
        )
    }
}
