import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    // MARK: - Worktrees, Worktree Merge, In-App Git Branch Switch & Legacy Migration

    private func w25_mergeAdmission(sessionID: UUID) async throws -> AgentSessionWorktreeRuntime.Admission {
        guard let command = try w25_runtimeCommand(sessionID: sessionID) else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        let admission = try await command.writer.scope.worktrees.admitForExecution(command)
        guard admission.command.writer.scope === scope else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        try admission.requireCurrent()
        return admission
    }

    func w25_previewWorktreeMerge(
        sessionID: UUID,
        repoRoot: String?,
        target: String?,
        workspaceDirectory: URL?,
        contextLines: Int,
        detectRenames: Bool,
        publishArtifacts: Bool,
        graphLimit: Int
    ) async throws -> GitWorktreeMergePreview {
        let admission = try await w25_mergeAdmission(sessionID: sessionID)
        return try await admission.command.writer.scope.worktrees.previewMerge(
            admission: admission,
            repoRoot: repoRoot,
            target: target,
            workspaceDirectory: workspaceDirectory,
            contextLines: contextLines,
            detectRenames: detectRenames,
            publishArtifacts: publishArtifacts,
            graphLimit: graphLimit
        )
    }

    func w25_applyWorktreeMerge(
        sessionID: UUID,
        operationID: String,
        review: Bool,
        timeoutSeconds: TimeInterval,
        commitMessage: String?
    ) async throws -> GitWorktreeMergeApplyResult {
        let admission = try await w25_mergeAdmission(sessionID: sessionID)
        return try await admission.command.writer.scope.worktrees.applyMerge(
            admission: admission,
            operationID: operationID,
            review: review,
            timeoutSeconds: timeoutSeconds,
            commitMessage: commitMessage
        )
    }

    func w25_statusWorktreeMerge(
        sessionID: UUID,
        operationID: String?
    ) async throws -> AgentSessionWorktreeMergeOperation {
        guard let command = try w25_runtimeCommand(sessionID: sessionID) else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        return try command.writer.scope.worktrees.statusMerge(command: command, operationID: operationID)
    }

    func w25_continueWorktreeMerge(
        sessionID: UUID,
        operationID: String,
        commitMessage: String?
    ) async throws -> GitWorktreeMergeApplyResult {
        let admission = try await w25_mergeAdmission(sessionID: sessionID)
        return try await admission.command.writer.scope.worktrees.continueMerge(
            admission: admission,
            operationID: operationID,
            commitMessage: commitMessage
        )
    }

    func w25_abortWorktreeMerge(
        sessionID: UUID,
        operationID: String
    ) async throws -> GitWorktreeMergeAbortResult {
        let admission = try await w25_mergeAdmission(sessionID: sessionID)
        return try await admission.command.writer.scope.worktrees.abortMerge(
            admission: admission,
            operationID: operationID
        )
    }

    func w25_resolveWorktreeBindingState(
        sessionID: UUID,
        tabID: UUID?,
        expectedWorkspaceID: UUID?,
        workspaceFileContextStore: WorkspaceFileContextStore?,
        activeTabSessionIDMatches: Bool,
        isRefusedOrCanonical: Bool,
        hasRefusedActivation: Bool
    ) async -> W25WorktreeBindingLookupResult {
        if isRefusedOrCanonical {
            let resolution = scope.resolveWriter(sessionID: sessionID)
            let handleShared: Bool = if !hasRefusedActivation {
                switch resolution {
                case .unavailable(.absent): false
                case let .unique(writer) where writer.scope === scope: false
                case .unique, .unavailable, .conflicting: true
                }
            } else {
                true
            }
            if handleShared {
                guard case let .unique(writer) = resolution,
                      let expectedWorkspaceID,
                      writer.binding.workspaceID == expectedWorkspaceID,
                      tabID == writer.binding.tabID,
                      activeTabSessionIDMatches,
                      let query = writer.query(), query.commandRejection == nil,
                      !writer.session.worktreeBindingTransitionInProgress,
                      let host = writer.scope.executableHost,
                      let activation = host.workspaceActivation,
                      activation.owns(scope: writer.scope, route: host.route),
                      let lease = activation.catalogFileLease,
                      lease.rootsAreCurrent,
                      lease.resources.files === workspaceFileContextStore
                else {
                    return .init(state: .unavailable, isSharedLiveOwner: true)
                }
                return .init(state: .hydrated(writer.session.worktreeBindings), isSharedLiveOwner: true)
            }
        }
        guard let tabID,
              let session = scope.sessions[tabID],
              session.activeAgentSessionID == sessionID,
              !session.worktreeBindingTransitionInProgress
        else {
            return .init(state: .unavailable, isSharedLiveOwner: false)
        }
        let state: AgentSessionWorktreeBindingState = session.hasLoadedPersistedState
            ? .hydrated(session.worktreeBindings)
            : .unhydrated
        return .init(state: state, isSharedLiveOwner: false)
    }

    func w25_commitWorktreeBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        tabID: UUID
    ) async -> AgentSessionWorktreeRuntime.CommitBindingsResult? {
        guard let session = scope.sessions[tabID] else { return nil }
        return scope.worktrees.commitBindings(bindings, to: session)
    }

    func w25_selectStartedExecutionLocation(
        _ choice: AgentModeViewModel.InitialStartLocation,
        tabID: UUID,
        sessionID: UUID,
        sessionName: String,
        confirmedChange: AgentModeViewModel.ExecutionLocationChangeConfirmation?,
        presentationIsCurrent: @escaping @Sendable () async -> Bool
    ) async -> AgentModeViewModel.ExecutionLocationChangeResult {
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            guard let command = try w25_runtimeCommand(sessionID: sessionID) else {
                throw AgentSessionWorktreeRuntime.TransitionError.unavailable("This thread has no available execution-location writer.")
            }
            let admitted = try await command.writer.scope.worktrees.admitForExecution(command)
            guard admitted.command.writer.scope === scope else {
                throw AgentSessionWorktreeRuntime.TransitionError.stale
            }
            try admitted.requireCurrent()
            admission = admitted
        } catch {
            guard await presentationIsCurrent() else {
                return .blocked("This thread cannot change execution location right now.")
            }
            return .blocked((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        guard await presentationIsCurrent(),
              scope.sessions[tabID]?.activeAgentSessionID == sessionID
        else {
            return .blocked("This thread cannot change execution location right now.")
        }
        return await admission.command.writer.scope.worktrees.changeStartedExecutionLocation(
            choice,
            admission: admission,
            sessionName: sessionName,
            confirmedChange: confirmedChange
        )
    }

    func w25_admitWorktreeTransition(sessionID: UUID) async throws -> AgentSessionWorktreeRuntime.Admission {
        guard let command = try w25_runtimeCommand(sessionID: sessionID) else {
            throw AgentSessionWorktreeRuntime.TransitionError.unavailable("This thread has no available execution-location writer.")
        }
        let admission = try await command.writer.scope.worktrees.admitForExecution(command)
        guard admission.command.writer.scope === scope else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        try admission.requireCurrent()
        return admission
    }

    func w25_transitionWorktreeBindings(
        _ desiredBindings: [AgentSessionWorktreeBinding],
        sessionID: UUID,
        intent: AgentSessionWorktreeRuntime.Intent,
        creationHandle: AgentSessionCreationHandle?,
        startupContext: WorktreeStartupContext?,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint],
        beforeCommit: (@Sendable () async throws -> Void)?,
        revalidateAuthority: (@Sendable () async throws -> Void)?,
        commitAuthority: AgentModeViewModel.W25WorktreeCommitAuthority? = nil,
        afterCommit: (@Sendable () async -> Void)?
    ) async throws -> [AgentSessionWorktreeBinding] {
        let command: AgentSessionRuntimeStore.Command
        do {
            guard let admitted = try w25_runtimeCommand(
                sessionID: sessionID,
                requirement: creationHandle.map { .creation($0) } ?? .restored
            ) else {
                throw MCPError.invalidParams("The requested agent session is not currently available.")
            }
            command = admitted
        } catch {
            throw MCPError.invalidParams("The requested agent session has no available restored or creation writer. \(error.localizedDescription)")
        }
        return try await command.writer.scope.worktrees.transition(
            desiredBindings,
            command: command,
            intent: intent,
            startupContext: startupContext,
            initializationHintsByBindingID: initializationHintsByBindingID,
            beforeCommit: beforeCommit.map { hook in { try await hook() } },
            revalidateAuthority: revalidateAuthority.map { hook in { try await hook() } },
            commitAuthority: commitAuthority,
            afterCommit: afterCommit.map { hook in { Task { await hook() } } }
        )
    }

    func w25_recordInAppGitBranchSwitch(
        tabID: UUID,
        isPrimaryRoot: Bool,
        candidatePaths: [String],
        branch: String,
        head: String?,
        noteText: String,
        activeRunAtSwitchStart: Bool
    ) async -> W25GitBranchSwitchResult? {
        guard let outcome = scope.worktrees.recordInAppGitBranchSwitch(
            tabID: tabID,
            isPrimaryRoot: isPrimaryRoot,
            candidatePaths: candidatePaths,
            branch: branch,
            head: head,
            noteText: noteText,
            activeRunAtSwitchStart: activeRunAtSwitchStart
        ) else { return nil }
        return W25GitBranchSwitchResult(
            didUpdateBinding: outcome.didUpdateBinding,
            didAppendNote: outcome.didAppendNote,
            sessionID: outcome.change.sessionID,
            bindingSummaries: outcome.change.bindingSummaries,
            snapshot: scope.sessions[tabID].map(w25_makeTabSessionSnapshot)
        )
    }

    func w25_permitsLegacyMigrationImport(
        sessionID: UUID,
        workspaceID: UUID,
        tabID: UUID
    ) async -> Bool {
        AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: sessionID) == .live
            && LegacyWorkspaceSessionMigration.permitsRestore(
                tabID: tabID,
                sessionID: sessionID,
                workspaceID: workspaceID,
                in: scope
            )
    }

    func w25_shouldRetryMigratedConversation(
        tabID: UUID,
        expectedSessionID: UUID
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              session.activeAgentSessionID == expectedSessionID
        else { return false }
        let binding = session.currentRestorationBindingToken
        await session.persistedLoadTask?.value
        guard scope.sessions[tabID] === session,
              session.currentRestorationBindingToken == binding,
              session.qualifiedRestorationReadiness.terminalFailure == .missingPayload
        else { return false }
        return true
    }

    // MARK: - Skills & Workspace Paths

    func w25_slashSkillSuggestions(
        query: String,
        explicitTabID: UUID?,
        currentTabID: UUID?,
        activeWorkspaceID: UUID?,
        fallbackSelectedAgent: AgentProviderKind,
        fallbackRunState: AgentSessionRunState,
        workspacePaths: [String],
        suggestionLimit: Int,
        perfRecorder: any AgentModePerfRecording,
        claudeSuggestionsFormatter: @escaping @Sendable (String, [NativeAgentRuntimeSlashCommand], Bool) -> [MentionSuggestion],
        claudeMerger: @escaping @Sendable ([MentionSuggestion], [MentionSuggestion], String) -> [MentionSuggestion],
        mainContextIsCurrent: @escaping @Sendable (UUID?, AgentPersistentSessionBindingIdentity?, AgentProviderKind) async -> Bool
    ) async -> [MentionSuggestion] {
        let sourceTabID = explicitTabID ?? currentTabID
        let sourceSnapshot = sourceTabID.flatMap {
            scope.administration.captureSlashSkillSessionSnapshot(forTabID: $0)
        }
        if explicitTabID != nil {
            guard let sourceSnapshot else { return [] }
            if let bound = sourceSnapshot.persistentBinding, activeWorkspaceID != bound.workspaceID {
                return []
            }
        }
        let sourceSession = sourceTabID.flatMap { scope.sessions[$0] }
        let slashSession: AgentTabSession? = {
            if let sourceSession { return sourceSession }
            guard explicitTabID == nil, fallbackSelectedAgent == .codexExec, let tabID = currentTabID else {
                return nil
            }
            let ephemeralSession = AgentTabSession(tabID: tabID, perfRecorder: perfRecorder)
            ephemeralSession.selectedAgent = fallbackSelectedAgent
            ephemeralSession.runState = fallbackRunState
            return ephemeralSession
        }()
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isExplicitSkillNamespaceQuery = normalizedQuery.hasPrefix("skill:")
        let skillQuery = isExplicitSkillNamespaceQuery ? String(query.dropFirst("skill:".count)) : query
        let agentKind = sourceSnapshot?.selectedAgent ?? slashSession?.selectedAgent ?? fallbackSelectedAgent

        func runtimeStateIsCurrent() -> Bool {
            if let sourceSnapshot, let sourceTabID {
                return scope.administration.matchesSlashSkillSessionSnapshot(sourceSnapshot, tabID: sourceTabID)
            }
            return explicitTabID == nil
                && sourceTabID.flatMap { scope.administration.captureSlashSkillSessionSnapshot(forTabID: $0) } == nil
        }

        var nativeSuggestions: [MentionSuggestion] = isExplicitSkillNamespaceQuery ? [] : (slashSession.map {
            codexCoordinator.nativeSlashCommandSuggestions(
                for: $0,
                query: query,
                limit: suggestionLimit
            )
        } ?? [])
        if agentKind == .claudeCode, !isExplicitSkillNamespaceQuery {
            let runtimeInfo: (commands: [NativeAgentRuntimeSlashCommand], canCompact: Bool)
            if let sourceTabID, sourceSnapshot != nil {
                guard let info = await scope.administration.claudeSlashRuntimeInfo(
                    forTabID: sourceTabID,
                    isCurrent: runtimeStateIsCurrent
                ) else { return [] }
                runtimeInfo = info
            } else {
                guard runtimeStateIsCurrent() else { return [] }
                runtimeInfo = ([], false)
            }
            nativeSuggestions = claudeSuggestionsFormatter(query, runtimeInfo.commands, runtimeInfo.canCompact)
        }

        let nativeNames: Set<String> = switch agentKind {
        case .codexExec where slashSession != nil:
            Set(CodexAgentModeCoordinator.NativeSlashCommand.allCases.map { $0.rawValue.lowercased() })
        case .claudeCode:
            [AgentProviderControlCommand.Kind.compact.rawValue]
        default:
            []
        }

        guard runtimeStateIsCurrent(),
              await mainContextIsCurrent(sourceTabID, sourceSnapshot?.persistentBinding, agentKind)
        else { return [] }

        let catalog = w25_resolvedSkillCatalog()
        let nativeCommandOwner = agentKind == .claudeCode ? "Claude Code" : "Codex"
        if explicitTabID == nil {
            await catalog.refreshIfNeeded(workspacePaths: workspacePaths, agentKind: agentKind)
        } else {
            await catalog.refreshIfNeeded(
                workspacePaths: workspacePaths,
                agentKind: agentKind,
                shouldPublish: runtimeStateIsCurrent
            )
        }

        guard runtimeStateIsCurrent(),
              await mainContextIsCurrent(sourceTabID, sourceSnapshot?.persistentBinding, agentKind)
        else { return [] }

        nativeSuggestions.removeAll {
            !nativeNames.contains($0.relativePath.lowercased()) && catalog.contains(name: $0.relativePath)
        }
        let skillLimit = agentKind == .claudeCode
            ? suggestionLimit
            : max(0, suggestionLimit - nativeSuggestions.count)
        let skillSuggestions = catalog.suggestions(prefix: skillQuery, limit: suggestionLimit)
            .prefix(skillLimit)
            .map { suggestion in
                let description = suggestion.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                let baseSubtitle = (description?.isEmpty == false) ? description : nil
                let collidesWithNativeCommand = nativeNames.contains(suggestion.name.lowercased())
                let relativePath = collidesWithNativeCommand ? "skill:\(suggestion.name)" : suggestion.name
                let displayName = collidesWithNativeCommand ? "/skill:\(suggestion.name)" : "/\(suggestion.name)"
                let subtitle = collidesWithNativeCommand
                    ? ["Slash skill — use /skill:\(suggestion.name) to bypass \(nativeCommandOwner) native /\(suggestion.name)", baseSubtitle]
                    .compactMap(\.self)
                    .joined(separator: " — ")
                    : baseSubtitle
                return MentionSuggestion(
                    displayName: displayName,
                    relativePath: relativePath,
                    kind: .skill,
                    subtitle: subtitle
                )
            }
        if agentKind == .claudeCode {
            return claudeMerger(nativeSuggestions, skillSuggestions, query)
        }
        return nativeSuggestions + skillSuggestions
    }

    func w25_refreshSkillCatalog(
        workspacePaths: [String],
        agentKind: AgentProviderKind?,
        fallbackAgent: AgentProviderKind,
        currentTabID: UUID?,
        force: Bool,
        shouldPublishOnMain: (@Sendable () async -> Bool)? = nil
    ) async {
        let scope = self.scope
        let resolvedAgent = agentKind
            ?? currentTabID.flatMap { scope.sessions[$0]?.selectedAgent }
            ?? fallbackAgent
        if let shouldPublishOnMain, !(await shouldPublishOnMain()) { return }
        let catalog = w25_resolvedSkillCatalog()
        let shouldPublishAsync: (@AgentSessionActor () async -> Bool)? = shouldPublishOnMain.map { check in
            { await check() }
        }
        let shouldPublish: @AgentSessionActor () -> Bool = {
            shouldPublishOnMain == nil
                || (currentTabID.flatMap { scope.sessions[$0]?.selectedAgent } ?? fallbackAgent) == resolvedAgent
        }
        if force {
            await catalog.refresh(
                workspacePaths: workspacePaths,
                agentKind: resolvedAgent,
                shouldPublishAsync: shouldPublishAsync,
                shouldPublish: shouldPublish
            )
        } else {
            await catalog.refreshIfNeeded(
                workspacePaths: workspacePaths,
                agentKind: resolvedAgent,
                shouldPublishAsync: shouldPublishAsync,
                shouldPublish: shouldPublish
            )
        }
    }

    func w25_scheduleSkillCatalogRefresh(
        workspacePaths: [String],
        agentKind: AgentProviderKind?,
        fallbackAgent: AgentProviderKind,
        currentTabID: UUID?
    ) async {
        let resolvedAgent = agentKind
            ?? currentTabID.flatMap { scope.sessions[$0]?.selectedAgent }
            ?? fallbackAgent
        w25_resolvedSkillCatalog().scheduleRefresh(workspacePaths: workspacePaths, agentKind: resolvedAgent)
    }

    func w25_effectiveWorkspacePath(
        tabID: UUID,
        fallbackWorkspacePath: String?
    ) async throws -> String? {
        let bindings = scope.sessions[tabID]?.worktreeBindings ?? []
        return try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
            bindings: bindings,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    // MARK: - Debug Test Support & Stress Harness Drivers

    #if DEBUG
        func w25_testDrainSaveDebounceTasks(
            hasExternalFlushes: Bool,
            beforeWait: (@Sendable () async -> Void)?
        ) async -> (hadDebounces: Bool, inFlightIDs: [UUID]) {
            let debounces = scope.sessions.values.compactMap { session -> Task<Void, Never>? in
                let task = session.saveDebounceTask
                session.saveDebounceTask = nil
                task?.cancel()
                return task
            }
            let inFlightIDs = Array(scope.saveQueue.inFlightSessionIDs)
            guard !debounces.isEmpty || hasExternalFlushes || !inFlightIDs.isEmpty else {
                return (false, [])
            }
            await beforeWait?()
            for task in debounces {
                await task.value
            }
            return (!debounces.isEmpty, inFlightIDs)
        }

        func w25_testWaitForInFlightSave(sessionID: UUID) async {
            await scope.persistence.waitForInFlightSave(sessionID: sessionID)
        }

        func w25_testDrainDerivedTranscriptRefresh(tabID: UUID) async {
            while let session = scope.sessions[tabID], let task = session.derivedTranscriptRefreshTask {
                let generation = session.derivedTranscriptRefreshGeneration
                await task.value
                if session.derivedTranscriptRefreshTask != nil,
                   session.derivedTranscriptRefreshGeneration == generation
                {
                    session.derivedTranscriptRefreshTask = nil
                }
            }
        }

        func w25_testScheduleWorkspaceSwitchBackgroundCleanup(
            targets: [WorkspaceSwitchSessionCleanupTarget],
            reason: String
        ) async {
            workspaceSwitchCleanup.scheduleBackgroundCleanup(targets: targets, reason: reason)
        }

        func w25_testDrainWorkspaceSwitchBackgroundCleanup(
            timeoutNanoseconds: UInt64
        ) async throws {
            try await workspaceSwitchCleanup.test_drainBackgroundCleanup(
                timeoutNanoseconds: timeoutNanoseconds
            )
        }

        func w25_testSetBeforeACPToolIdleWait(_ hook: (@Sendable () async throws -> Void)?) async {
            w25Aux.testBeforeACPToolIdleWait = hook
        }

        func w25_testSetPersistenceSaver(
            _ saver: @escaping @Sendable (AgentSession, any AgentSessionWorkspaceTarget, Int) async throws -> URL
        ) async {
            await w25_setPersistenceSaver(saver)
        }

        nonisolated func w25_testSetAfterProviderInputAugmentationSync(_ hook: (@Sendable () async -> Void)?) {
            w25SnapshotCache.withLock { $0.testAfterProviderInputAugmentation = hook }
        }

        nonisolated func w25_setProviderSwitchStartOverrideSync(
            _ hook: (@AgentSessionActor (AgentTabSession, String, String) async -> Void)?
        ) {
            w25SnapshotCache.withLock { $0.testProviderSwitchStart = hook }
        }

        nonisolated func w25_testSetAfterMCPControlRegistrationSync(_ hook: (@Sendable (UUID) async -> Void)?) {
            w25SnapshotCache.withLock { $0.testAfterMCPControlRegistration = hook }
        }

        nonisolated func w25_testSetAfterConfiguredCreationAcknowledgementSync(
            _ hook: (@Sendable (AgentSessionCreationHandle) async -> Void)?
        ) {
            w25SnapshotCache.withLock { $0.testAfterConfiguredCreationAcknowledgement = hook }
        }

        func w25_installLockBackedTestHooksIfNeeded() {
            if scope.persistence.test_afterConfiguredCreationAcknowledgement == nil {
                scope.persistence.test_afterConfiguredCreationAcknowledgement = { [weak self] handle in
                    if let hook = self?.w25SnapshotCache.withLock({ $0.testAfterConfiguredCreationAcknowledgement }) {
                        await hook(handle)
                    }
                }
            }
            if scope.mcp.test_afterMCPControlRegistration == nil {
                scope.mcp.test_afterMCPControlRegistration = { [weak self] id in
                    if let hook = self?.w25SnapshotCache.withLock({ $0.testAfterMCPControlRegistration }) {
                        await hook(id)
                    }
                }
            }
            if let providerInput = scope.installedProviderInput,
               providerInput.test_afterProviderInputAugmentation == nil
            {
                providerInput.test_afterProviderInputAugmentation = { [weak self] in
                    if let hook = self?.w25SnapshotCache.withLock({ $0.testAfterProviderInputAugmentation }) {
                        await hook()
                    }
                }
            }
        }

        func w25_testSetAfterProviderInputAugmentation(_ hook: (@Sendable () async -> Void)?) async {
            w25_testSetAfterProviderInputAugmentationSync(hook)
            w25_installLockBackedTestHooksIfNeeded()
        }

        func w25_testSetBeforeScheduledACPFollowUpStart(_ hook: (@Sendable () async -> Void)?) async {
            scope.continuation.test_beforeScheduledACPFollowUpStart = hook.map { fn in
                { await fn() }
            }
        }

        func w25_testSetDidFinishScheduledACPFollowUpStart(_ hook: (@Sendable () async -> Void)?) async {
            scope.continuation.test_didFinishScheduledACPFollowUpStart = hook.map { fn in
                { Task { await fn() } }
            }
        }

        func w25_testSetAfterMCPControlRegistration(_ hook: (@Sendable (UUID) async -> Void)?) async {
            w25_testSetAfterMCPControlRegistrationSync(hook)
            w25_installLockBackedTestHooksIfNeeded()
        }

        func w25_testSetAfterConfiguredCreationAcknowledgement(_ hook: (@Sendable (AgentSessionCreationHandle) async -> Void)?) async {
            w25_testSetAfterConfiguredCreationAcknowledgementSync(hook)
            w25_installLockBackedTestHooksIfNeeded()
        }

        func w25_testSetLinkHasActiveOutboundLink(
            _ hook: (@Sendable (DomainAgentSessionLinkEndpointIdentity) async -> Bool)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkHasActiveOutboundLink = hook
        }

        func w25_testSetLinkAuthoritativeRouteToken(
            _ hook: (@Sendable (UUID, Int, UUID) async -> AgentSessionLinkRunCatalogRouteToken?)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = hook
        }

        func w25_testSetLinkAwaitAuthoritativeRouteToken(
            _ hook: (@Sendable (UUID, Int, UUID, TimeInterval) async -> AgentSessionLinkRunCatalogRouteToken?)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken = hook
        }

        func w25_testSetLinkCurrentRouteToken(
            _ hook: (@Sendable (AgentSessionLinkRunCatalogRouteToken, UUID) -> Bool)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkCurrentRunCatalogRouteToken = hook
        }

        func w25_testSetLinkAfterProviderInputRouteReadiness(_ hook: (@Sendable () async -> Void)?) async {
            scope.linkExecution?.test_agentSessionLinkAfterProviderInputRouteReadiness = hook
        }

        func w25_testSetLinkLocalInputDecoration(
            _ hook: (@Sendable (AgentSessionLinkPromptRenderResult) -> AgentSessionLinkLocalInputDecoration?)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkLocalInputDecoration = hook
        }

        func w25_testSetLinkLocalInputReadProof(
            _ hook: (@Sendable (AgentSessionLinkLocalInputDecoration) async -> Bool)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkLocalInputReadProof = hook
        }

        func w25_testSetLinkManagedMetadataProof(
            _ hook: (@Sendable (DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]?)?
        ) async {
            scope.linkExecution?.test_agentSessionLinkManagedMetadataProof = hook
        }

        func w25_testBindingTransitionToken(tabID: UUID) async -> AgentPersistentBindingTransitionToken? {
            scope.sessions[tabID]?.persistentBindingTransitionToken()
        }

        func w25_testSaveCommitToken(tabID: UUID, workspace: WorkspaceModel) async -> AgentSessionSaveCommitToken? {
            guard let session = scope.sessions[tabID] else { return nil }
            return scope.persistence.makeSaveCommitToken(for: session, workspace: workspace)
        }

        func w25_testIsSaveCommitTokenCurrent(_ token: AgentSessionSaveCommitToken) async -> Bool {
            scope.persistence.isSaveCommitTokenCurrent(token, requireWorkspaceMatch: false)
        }

        func w25_testOutstandingProvisionalTargets() async -> [AgentModeViewModel.MCPSessionTarget] {
            Array(scope.mcp.outstandingProvisionalTargets.values)
        }

        private func w25_testEnsureStressSession(
            tabID: UUID,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) -> AgentTabSession {
            if let existing = scope.sessions[tabID] {
                return existing
            }
            let created = scope.makeSession(tabID: tabID, perfRecorder: perfRecorder)
            created.selectedAgent = .codexExec
            created.selectedModelRaw = defaultModelRaw
            created.initializeUnboundConversation(isForegroundDraft: false)
            scope.installSession(created)
            _ = w25_notifySessionChanged(tabID: tabID)
            return created
        }

        func w25_stressPrepareSession(
            tabID: UUID,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) async -> W25TabSessionSnapshot {
            let session = w25_testEnsureStressSession(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
            session.selectedAgent = .codexExec
            session.selectedModelRaw = defaultModelRaw
            session.selectedReasoningEffortRaw = nil
            session.pendingAskUser = nil
            session.clearPendingApprovals()
            session.pendingPermissionsRequest = nil
            session.pendingMCPElicitationRequest = nil
            session.queuedMCPElicitationRequests.removeAll()
            session.pendingApplyEditsReview = nil
            session.waitingPrompt = nil
            session.runningStatusText = "Stress harness running"
            session.runState = .running
            session.transcriptAutoFollowArmingState = .armed
            session.hasLoadedPersistedState = true
            return w25_makeTabSessionSnapshot(session)
        }

        func w25_stressResetTranscript(tabID: UUID) async -> W25TabSessionSnapshot? {
            guard let session = scope.sessions[tabID] else { return nil }
            session.setItemsSilently([], reason: .stressHarnessReset)
            session.clearDerivedTranscriptCaches()
            session.pendingAskUser = nil
            session.clearPendingApprovals()
            session.pendingPermissionsRequest = nil
            session.pendingMCPElicitationRequest = nil
            session.queuedMCPElicitationRequests.removeAll()
            session.pendingApplyEditsReview = nil
            session.waitingPrompt = nil
            session.runningStatusText = nil
            session.runState = .idle
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            session.endCurrentRunAttempt(source: "stress.reset")
            session.provider = nil
            session.agentTask?.cancel()
            session.agentTask = nil
            session.providerSessionID = nil
            session.providerTokenUsageByTurn = []
            session.pendingNonCodexUserInputTokenQueue = []
            session.activeNonCodexTurnTokenAccumulator = nil
            session.clearCodexConversationIdentity()
            session.codexRolloutPath = nil
            session.codexModel = nil
            session.codexReasoningEffort = nil
            session.codexContextUsage = nil
            session.contextUsageSnapshot = nil
            session.contextCompactedAt = nil
            session.codexNeedsReconnect = false
            session.codexController = nil
            session.codexControllerPermissionProfile = nil
            session.codexControllerTaskLabelKind = nil
            claudeCoordinator.test_discardRuntimeState(for: session)
            session.codexEventTask?.cancel()
            session.codexEventTask = nil
            session.codexEventTaskRunID = nil
            session.codexLastEventAt = nil
            session.claudeExpectedTurnIDs = []
            session.claudeSupersedingProtectedTurnIDs = []
            session.hasReconciledPersistedCodexCommandStatus = false
            session.activeReasoningItemID = nil
            session.reasoningItemIDsByGroupID = [:]
            session.pendingAssistantDelta = ""
            session.assistantDeltaFlushTask?.cancel()
            session.assistantDeltaFlushTask = nil
            session.pendingInstructions = []
            session.pendingClaudeSteeringInstructions = []
            session.settlePendingManagedACPSteeringAsNotAccepted()
            session.pendingACPSteeringInstructions = []
            session.codexFallbackPumpTask?.cancel()
            session.codexFallbackPumpTask = nil
            session.codexFallbackQueue = []
            session.codexFallbackDispatchInFlight = nil
            session.codexFallbackHookGateOwnerBlocker = nil
            session.codexPendingTurnKind = nil
            session.codexAuthoritativeActiveTurn = nil
            session.codexAnonymousActiveTurn = nil
            session.codexRoutingObservedTurnID = nil
            session.pendingCommandRunningByKey = [:]
            session.pendingCommandRunningFlushTask?.cancel()
            session.pendingCommandRunningFlushTask = nil
            session.pendingHandoff = .init()
            session.nextSequenceIndex = 0
            session.hasSentFirstMessage = false
            session.transcriptAutoFollowArmingState = .armed
            return w25_makeTabSessionSnapshot(session)
        }

        func w25_stressAppendMockTranscriptMessageSync(
            tabID: UUID,
            role: AgentModeViewModel.MockTranscriptRole,
            text: String,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) {
            let session = w25_testEnsureStressSession(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
            let item: AgentChatItem = switch role {
            case .user:
                .user(text, sequenceIndex: session.nextSequenceIndex)
            case .assistant:
                .assistant(text, sequenceIndex: session.nextSequenceIndex)
            case .assistantInline:
                .assistantInline(text, sequenceIndex: session.nextSequenceIndex)
            case .thinking:
                .thinking(text, sequenceIndex: session.nextSequenceIndex)
            case .system:
                .system(text, sequenceIndex: session.nextSequenceIndex)
            }
            session.appendItem(item)
        }

        func w25_stressAppendStreamingAssistantDeltaSync(
            tabID: UUID,
            delta: String,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) -> W25StressStreamingFlushMetrics? {
            let session = w25_testEnsureStressSession(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
            guard scope.stream.applyAssistantDelta(delta, session: session) else { return nil }
            session.assistantDeltaFlushGeneration &+= 1
            let (request, canAdmitRuntime) = w25MakeAssistantPresentationRequestSync(
                session: session,
                sourceItemsRevision: session.sourceItemsRevision,
                flushGeneration: session.assistantDeltaFlushGeneration
            )
            return W25StressStreamingFlushMetrics(
                sourceItemsRevision: session.sourceItemsRevision,
                flushGeneration: session.assistantDeltaFlushGeneration,
                request: request,
                canAdmitRuntime: canAdmitRuntime
            )
        }

        func w25_stressAppendMockTranscriptMessage(
            tabID: UUID,
            role: AgentModeViewModel.MockTranscriptRole,
            text: String,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) async {
            w25_stressAppendMockTranscriptMessageSync(
                tabID: tabID,
                role: role,
                text: text,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
        }

        func w25_stressAppendStreamingAssistantDelta(
            tabID: UUID,
            delta: String,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) async -> W25StressStreamingFlushMetrics? {
            w25_stressAppendStreamingAssistantDeltaSync(
                tabID: tabID,
                delta: delta,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
        }

        func w25_stressFinalizeStreamingAssistant(
            tabID: UUID
        ) async -> W25StressStreamingFlushMetrics? {
            guard let session = scope.sessions[tabID] else { return nil }
            scope.stream.endActiveAssistantSegment(session)
            session.assistantDeltaFlushGeneration &+= 1
            let (request, canAdmitRuntime) = w25MakeAssistantPresentationRequestSync(
                session: session,
                sourceItemsRevision: session.sourceItemsRevision,
                flushGeneration: session.assistantDeltaFlushGeneration
            )
            return W25StressStreamingFlushMetrics(
                sourceItemsRevision: session.sourceItemsRevision,
                flushGeneration: session.assistantDeltaFlushGeneration,
                request: request,
                canAdmitRuntime: canAdmitRuntime
            )
        }

        func w25_stressSetRunState(
            tabID: UUID,
            state: AgentSessionRunState,
            statusText: String?,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording
        ) async {
            let session = w25_testEnsureStressSession(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
            session.runState = state
            session.runningStatusText = statusText
        }

        func w25_stressSeedTextDerivationFixture(
            tabID: UUID,
            defaultModelRaw: String,
            perfRecorder: any AgentModePerfRecording,
            buildItems: @Sendable (Int) -> [(item: AgentChatItem, bucket: String)]
        ) async -> [String: Int] {
            let session = w25_testEnsureStressSession(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw,
                perfRecorder: perfRecorder
            )
            session.selectedAgent = .codexExec
            session.selectedModelRaw = defaultModelRaw
            session.runState = .completed
            session.runningStatusText = nil
            session.pendingAskUser = nil
            session.clearPendingApprovals()
            session.pendingPermissionsRequest = nil
            session.pendingMCPElicitationRequest = nil
            session.queuedMCPElicitationRequests.removeAll()
            session.pendingApplyEditsReview = nil
            session.waitingPrompt = nil
            session.hasLoadedPersistedState = true

            var appended: [String: Int] = [:]
            let built = buildItems(session.nextSequenceIndex)
            for entry in built {
                session.appendItem(entry.item)
                appended[entry.bucket, default: 0] += 1
            }
            session.transcriptAutoFollowArmingState = .armed
            session.clearDerivedTranscriptCaches()
            return appended
        }

        func w25_stressResetLiveSessionForPersistedStage(
            tabID: UUID,
            sessionID: UUID,
            agentKindRaw: String?,
            agentModelRaw: String?,
            agentReasoningEffortRaw: String?
        ) async -> W25TabSessionSnapshot? {
            guard let liveSession = scope.sessions[tabID],
                  liveSession.activeAgentSessionID == sessionID
            else { return nil }
            liveSession.persistedLoadTask?.cancel()
            liveSession.persistedLoadTask = nil
            liveSession.hasLoadedPersistedState = false
            liveSession.transcriptAutoFollowArmingState = .armed
            let normalized = AgentModelCatalog.normalizeSelection(
                agentRaw: agentKindRaw,
                modelRaw: agentModelRaw
            )
            liveSession.selectedAgent = normalized.agent
            liveSession.selectedModelRaw = normalized.modelRaw
            liveSession.selectedReasoningEffortRaw = agentReasoningEffortRaw
            liveSession.runState = .idle
            liveSession.runningStatusText = nil
            liveSession.setItemsSilently([], reason: .stressHarnessReset)
            liveSession.clearDerivedTranscriptCaches()
            return w25_makeTabSessionSnapshot(liveSession)
        }

        func w25_stressReplayCodexNativeEvent(
            tabID: UUID,
            event: CodexNativeSessionController.Event
        ) async {
            guard let session = scope.sessions[tabID] else { return }
            session.selectedAgent = .codexExec
            await codexCoordinator.test_handleCodexNativeEvent(event, session: session)
        }

        func w25_stressSimulateCodexRepoPromptToolCall(
            tabID: UUID,
            invocationID: UUID?,
            toolName: String,
            args: [String: Value]?
        ) async {
            guard let session = scope.sessions[tabID] else { return }
            codexCoordinator.testSimulateRepoPromptToolCall(
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                session: session
            )
        }

        func w25_stressSimulateCodexRepoPromptToolResult(
            tabID: UUID,
            invocationID: UUID?,
            toolName: String,
            args: [String: Value]?,
            resultJSON: String,
            isError: Bool
        ) async {
            guard let session = scope.sessions[tabID] else { return }
            codexCoordinator.testSimulateRepoPromptToolResult(
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                resultJSON: resultJSON,
                isError: isError,
                session: session
            )
        }

        func w25_stressSimulateCodexBashRunningUpdate(
            tabID: UUID,
            invocationID: UUID?,
            processID: String,
            appendedOutput: String,
            sealsAssistantBoundary: Bool
        ) async {
            guard let session = scope.sessions[tabID] else { return }
            await codexCoordinator.testSimulateBashRunningUpdate(
                invocationID: invocationID,
                processID: processID,
                appendedOutput: appendedOutput,
                sealsAssistantBoundary: sealsAssistantBoundary,
                session: session
            )
        }
    #endif

    nonisolated func w25_setProviderSwitchExactOwnerProbeSync(
        _ probe: (@AgentSessionActor @Sendable (AgentTabSession) -> Bool)?
    ) {
        w25SnapshotCache.withLock { $0.providerSwitchExactOwnerProbe = probe }
    }

    nonisolated func w25_setOpenProviderSwitchPreviewTargetSync(
        _ target: (tabID: UUID, destination: AgentProviderKind)?
    ) {
        w25SnapshotCache.withLock { $0.openProviderSwitchPreviewTarget = target }
    }
}
