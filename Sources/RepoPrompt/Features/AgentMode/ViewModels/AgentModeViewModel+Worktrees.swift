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
            if let live = sessions[authoritativeTabID], live.activeAgentSessionID == sessionID {
                return live.hasLoadedPersistedState ? .hydrated(live.worktreeBindings) : .unhydrated
            }
            // Retain the scalar API's explicit-tab compatibility for a unique
            // persisted claim whose live session has not yet joined the map.
            if let tabID, let live = sessions[tabID], live.activeAgentSessionID == sessionID {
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
        let resolution = runtimeSessionStore.resolveWriter(sessionID: sessionID)
        if refused == nil {
            switch resolution {
            case .unavailable(.absent): return nil
            case let .unique(writer) where writer.scope === runtimeSessionStore: return nil
            case .unique: break
            case .unavailable, .conflicting: return .unavailable
            }
        }
        guard case let .unique(writer) = resolution,
              let workspaceID = (refused ?? sessionIndexOwner)?.workspaceID,
              writer.binding.workspaceID == workspaceID,
              let manager = workspaceManager, manager.activeWorkspaceID == workspaceID,
              tabID == writer.binding.tabID,
              manager.composeTab(for: .init(workspaceID: workspaceID, tabID: writer.binding.tabID))?.activeAgentSessionID == sessionID,
              let query = writer.query(), query.commandRejection == nil,
              !writer.session.worktreeBindingTransitionInProgress,
              let host = writer.scope.executableHost,
              let activation = host.workspaceActivation,
              activation.owns(scope: writer.scope, route: host.route),
              let lease = activation.catalogFileLease,
              lease.rootsAreCurrent,
              lease.resources.files === promptManager?.workspaceFileContextStore
        else { return .unavailable }
        return .hydrated(writer.session.worktreeBindings)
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
        if let shared = sharedLiveOwnerWorktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID
        ) {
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
                  store === promptManager?.workspaceFileContextStore,
                  sharedLiveOwnerWorktreeBindingState(forAgentSessionID: sessionID, tabID: tabID) == shared
            else { return .unavailable }
            return shared
        }
        guard let tabID else { return .unavailable }
        let session = await ensureSessionReady(tabID: tabID)
        guard session.activeAgentSessionID == sessionID,
              !session.worktreeBindingTransitionInProgress
        else { return .unavailable }
        let state = worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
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
    func commitWorktreeBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        to session: TabSession
    ) -> [AgentSessionWorktreeBinding] {
        // Read before the mutation so the notification below can compare effective labels rather
        // than binding fields: this is the single mutation point for a session's worktree binding.
        let previousLocation = worktreeOversightLocationSnapshot(forTabID: session.tabID)
        guard let committed = runtimeSessionStore.worktrees.commitBindings(bindings, to: session) else {
            return session.worktreeBindings
        }
        presentWorktreeBindingChange(committed.change, from: previousLocation)
        return committed.previousBindings
    }

    private func worktreeOversightLocationSnapshot(forTabID tabID: UUID) -> AgentSessionWorktreeRuntime.OversightLocationSnapshot? {
        agentSessionLinkLocationProjection(forTabID: tabID).map(AgentSessionWorktreeRuntime.OversightLocationSnapshot.init)
    }

    private func presentWorktreeGateChange(tabID: UUID) {
        syncComposerUIState(tabID: tabID)
        ui.statusPills.update(makeStatusPillsSnapshot())
    }

    private func presentWorktreeBindingChange(
        _ change: AgentSessionWorktreeRuntime.WorktreeBindingsChange,
        from previousLocation: AgentSessionWorktreeRuntime.OversightLocationSnapshot?
    ) {
        updateWorktreeBindingSummariesInIndex(sessionID: change.sessionID, summaries: change.bindingSummaries)
        syncComposerUIState(tabID: change.tabID)
        syncSidebarUIState(refresh: true, reason: .metadataUpdated)
        ui.statusPills.update(makeStatusPillsSnapshot())
        notifyAgentSessionLinkLocationChange(forTabID: change.tabID, from: previousLocation?.projection)
    }

    func installWorktreeComposition(_ runtime: AgentSessionWorktreeRuntime) {
        runtime.captureResources = { [weak self] command in
            guard let self, workspaceManager?.activeWorkspaceID == command.identity.workspaceID,
                  let manager = workspaceManager else { return nil }
            let store = promptManager?.workspaceFileContextStore
            let paths = manager.activeWorkspace?.repoPaths
            let storageDirectory = manager.activeWorkspace?.customStoragePath
            let fallback = workspacePathProvider()
            return .init(store: store, fallbackWorkspacePath: fallback, declaredRepoPaths: paths ?? [], storageDirectory: storageDirectory, awaitRootReadiness: { [weak manager] in
                guard manager != nil else { throw AgentSessionWorktreeRuntime.TransitionError.stale }
            }, isCurrent: { [weak self, weak manager] in
                guard let self, let manager else { return false }
                return workspaceManager === manager
                    && manager.activeWorkspaceID == command.identity.workspaceID
                    && manager.activeWorkspace?.repoPaths == paths
                    && manager.activeWorkspace?.customStoragePath == storageDirectory
                    && promptManager?.workspaceFileContextStore === store
                    && workspacePathProvider() == fallback
            })
        }
        runtime.presentation = .init(
            gateChanged: { [weak self] tabID in
                await self?.presentWorktreeGateChange(tabID: tabID)
            },
            location: { [weak self] tabID in
                await self?.worktreeOversightLocationSnapshot(forTabID: tabID)
            },
            bindingsChanged: { [weak self] change, previous in
                await self?.presentWorktreeBindingChange(change, from: previous)
            },
            recoveryChanged: { [weak self] in
                await self?.syncTranscriptUIState()
            }
        )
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

    func selectExecutionLocation(
        _ choice: InitialStartLocation,
        for tabID: UUID,
        confirmedChange: ExecutionLocationChangeConfirmation? = nil
    ) async -> ExecutionLocationChangeResult {
        if isEligibleForInitialStartLocation(tabID: tabID, session: sessions[tabID]) {
            selectInitialStartLocation(choice, for: tabID)
            return .applied
        }
        guard tabID == currentTabID,
              let presentingSession = sessions[tabID],
              let props = executionLocationProps(tabID: tabID),
              props.isEnabled,
              let sessionID = presentingSession.activeAgentSessionID
        else {
            return .blocked("This thread cannot change execution location right now.")
        }
        func presentationIsCurrent() -> Bool {
            tabID == currentTabID
                && sessions[tabID] === presentingSession
                && presentingSession.activeAgentSessionID == sessionID
                && executionLocationProps(tabID: tabID)?.isEnabled == true
        }
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            admission = try await admitWorktreeTransition(forSessionID: sessionID)
        } catch {
            guard presentationIsCurrent() else { return .blocked("This thread cannot change execution location right now.") }
            return .blocked((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        guard presentationIsCurrent() else {
            return .blocked("This thread cannot change execution location right now.")
        }
        let sessionName = resolvedSessionDisplayName(for: tabID)
        return await admission.command.writer.scope.worktrees.changeStartedExecutionLocation(
            choice,
            admission: admission,
            sessionName: sessionName,
            confirmedChange: confirmedChange
        )
    }

    /// Canonical hosts borrow their own workspace activation; legacy presenters keep the synchronous
    /// adapter. Admission failures propagate so callers can report the canonical refusal; callers
    /// must revalidate their own presentation currency after the suspension.
    func admitWorktreeTransition(forSessionID sessionID: UUID) async throws -> AgentSessionWorktreeRuntime.Admission {
        guard let command = try runtimeCommand(sessionID: sessionID) else {
            throw AgentSessionWorktreeRuntime.TransitionError.unavailable("This thread has no available execution-location writer.")
        }
        let admission = try await command.writer.scope.worktrees.admitForExecution(command)
        guard admission.command.writer.scope === runtimeSessionStore else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        try admission.requireCurrent()
        return admission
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
        let command: AgentSessionRuntimeStore.Command
        do {
            guard let admitted = try runtimeCommand(
                sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
            ) else { throw MCPError.invalidParams("The requested agent session is not currently available.") }
            command = admitted
        } catch {
            throw MCPError.invalidParams("The requested agent session has no available restored or creation writer. \(error.localizedDescription)")
        }
        return try await command.writer.scope.worktrees.transition(
            desiredBindings, command: command, intent: intent,
            startupContext: startupContext, initializationHintsByBindingID: initializationHintsByBindingID,
            beforeCommit: beforeCommit, revalidateAuthority: revalidateAuthority,
            commitAuthority: commitAuthority, afterCommit: afterCommit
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
        updateWorktreeBindingSummariesInIndex(
            sessionID: session.activeAgentSessionID,
            summaries: session.worktreeBindings.worktreeBindingSummaries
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
        updateWorktreeMergeSummariesInIndex(
            sessionID: session.activeAgentSessionID,
            summaries: session.worktreeMergeOperations.activeWorktreeMergeSummaries
        )
    }
}
