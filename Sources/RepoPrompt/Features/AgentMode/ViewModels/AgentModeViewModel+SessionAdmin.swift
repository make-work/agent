import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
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
import SwiftUI

extension AgentModeViewModel {
    /// Clear the chat transcript for the current tab
    func clearChat() {
        guard let tabID = currentTabID else { return }
        clearChat(tabID: tabID)
    }

    /// Clear the chat transcript for a specific tab
    func clearChat(tabID: UUID) {
        Task { @MainActor [weak self] in
            await self?.clearChatAsync(tabID: tabID)
        }
    }

    func clearChatAsync(tabID: UUID) async {
        guard let session = await runtimeHost.w25ClearChatSync(
            tabID: tabID,
            approvalStore: applyEditsApprovalStore
        ) else { return }

        ui.transcript.clearDisclosureChoices(for: tabID)
        sessionIndexStore.removeSortDate(forTabID: tabID)
        applyTranscriptAutoFollowArmingState(.armed, to: session)
        if tabID == currentTabID {
            updateBindingsFromSession(session)
        }
    }

    /// Rename the visible agent session for a tab.
    ///
    /// Agent-mode sidebar rows are session-first, but the user-facing title is also
    /// mirrored through the compose tab so window/tab UI and persisted workspace
    /// state stay in sync.
    @discardableResult
    func renameSession(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        to newName: String,
        onlyIfDefaultName: Bool = false
    ) async throws -> Bool {
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let session = try requireCurrentAgentSessionLifecycleTarget(target, intent: .setStatus)
        if await AgentSessionRuntimeHost.w25SessionBlocksProviderOperationsSync(session) {
            throw MCPError.invalidParams(AgentSessionSubscriptionBinding.notRunnableMessage)
        }
        // The presenter writes to the active workspace. Validate the same record here, including
        // a nil binding, instead of looking up the first matching UUID across workspaces.
        guard let workspaceManager, let promptManager, promptManager.workspaceManager === workspaceManager,
              let workspace = workspaceManager.activeWorkspace, workspace.id == target.workspaceID,
              !workspaceManager.isPreparingForWindowClose, workspace.consolidatedIntoWorkspaceID == nil,
              !workspace.composeTabsDecodeWasLossy
        else { return false }
        let matches = workspace.composeTabs.filter { $0.id == target.tabID }
        let sessionActiveID = await AgentSessionRuntimeHost.w25SessionActiveIDSync(session)
        guard matches.count == 1, let tab = matches.first,
              tab.activeAgentSessionID == target.identity?.sessionID,
              sessionActiveID == target.identity?.sessionID,
              !onlyIfDefaultName || (tab.hasDefaultName && tab.name != validatedName),
              promptManager.renameComposeTab(target.tabID, to: validatedName)
        else { return false }
        if let identitySessionID = target.identity?.sessionID {
            saveRenamedSession(identitySessionID, tabID: target.tabID, name: validatedName, source: "renameSession.lifecycleAuthority")
        }
        return true
    }

    private func prepareRenameSession(
        tabID: UUID,
        to newName: String
    ) -> (sessionID: UUID, validatedName: String, host: AgentSessionRuntimeHost)? {
        guard w25_liveTabSnapshot(for: tabID)?.blocksProviderOperations != true else { return nil }
        let validatedName = AgentSession.validatedName(newName)
        guard !validatedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        // A tab that refuses the new name must not leave its chat's file with a different one.
        guard promptManager?.renameComposeTab(tabID, to: validatedName) != false else { return nil }

        guard let sessionID = boundSessionID(for: tabID) else { return nil }
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.name = validatedName
            applyLocalSessionIndexUpsert(entry)
        }
        return (sessionID: sessionID, validatedName: validatedName, host: runtimeHost)
    }

    private func finishRenameSessionAsync(
        sessionID: UUID,
        tabID: UUID,
        validatedName: String,
        host: AgentSessionRuntimeHost
    ) async {
        guard runtimeHost === host else { return }
        if await host.w25IsSessionBlockingProviderOperationsSync(tabID: tabID) { return }
        if let session = await host.w25UnboundLiveSessionSync(tabID: tabID) {
            _ = await installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: sessionID,
                on: session,
                invalidateAsyncWork: true
            )
        }
        await saveRenamedSessionAsync(
            sessionID,
            tabID: tabID,
            name: validatedName,
            source: "renameSession",
            host: host
        )
    }

    private func enqueueRenamePersistenceTask(
        tabID: UUID,
        prepared: (sessionID: UUID, validatedName: String, host: AgentSessionRuntimeHost)
    ) -> Task<Void, Never> {
        let host = prepared.host
        let sessionID = prepared.sessionID
        let validatedName = prepared.validatedName
        return enqueueRename(tabID: tabID, host: host) { viewModel, host in
            await viewModel.finishRenameSessionAsync(
                sessionID: sessionID,
                tabID: tabID,
                validatedName: validatedName,
                host: host
            )
        }
    }

    @discardableResult
    private func enqueueRename(
        tabID: UUID,
        host: AgentSessionRuntimeHost,
        operation: @escaping @MainActor (AgentModeViewModel, AgentSessionRuntimeHost) async -> Void
    ) -> Task<Void, Never> {
        let prior = w25_renamePersistenceTasksByTabID[tabID]?.task
        let id = UUID()
        let task = Task { @MainActor [weak self, weak host] in
            await prior?.value
            guard let self else { return }
            defer {
                if w25_renamePersistenceTasksByTabID[tabID]?.id == id {
                    w25_renamePersistenceTasksByTabID[tabID] = nil
                }
            }
            if let host {
                await operation(self, host)
            }
        }
        w25_renamePersistenceTasksByTabID[tabID] = (id, task)
        return task
    }

    func renameSession(tabID: UUID, to newName: String) {
        guard let prepared = prepareRenameSession(tabID: tabID, to: newName) else { return }
        _ = enqueueRenamePersistenceTask(tabID: tabID, prepared: prepared)
    }

    func renameSessionAsync(tabID: UUID, to newName: String) async {
        guard let prepared = prepareRenameSession(tabID: tabID, to: newName) else { return }
        let task = enqueueRenamePersistenceTask(tabID: tabID, prepared: prepared)
        await task.value
    }

    func renameSessionIfMatchingAsync(
        workspaceID: UUID,
        tabID: UUID,
        expectedActiveSessionID: UUID?,
        to newName: String
    ) async -> Bool {
        guard let manager = workspaceManager,
              manager.activeWorkspaceID == workspaceID,
              let before = manager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
              before.activeAgentSessionID == expectedActiveSessionID,
              before.name != newName
        else { return false }
        await renameSessionAsync(tabID: tabID, to: newName)
        return true
    }

    /// Every chat rename ends here, after its tab has the new name. While a chat is open anywhere,
    /// only its owner writes the file; rewriting it from here could replace newer messages.
    private func saveRenamedSession(_ sessionID: UUID, tabID: UUID, name: String, source: String) {
        if var entry = ownerValidatedSessionIndex[sessionID] {
            entry.name = name
            applyLocalSessionIndexUpsert(entry)
        }
        enqueueRename(tabID: tabID, host: runtimeHost) { viewModel, host in
            await viewModel.saveRenamedSessionAsync(sessionID, tabID: tabID, name: name, source: source, host: host)
        }
    }

    #if DEBUG
        func test_waitForPendingRenames() async {
            let pending = w25_renamePersistenceTasksByTabID.values.map(\.task)
            for task in pending {
                await task.value
            }
        }
    #endif

    private func saveRenamedSessionAsync(
        _ sessionID: UUID,
        tabID: UUID,
        name: String,
        source: String,
        host: AgentSessionRuntimeHost
    ) async {
        let workspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let shouldRenamePersisted = await host.w25SaveRenamedSessionSync(
            sessionID: sessionID,
            tabID: tabID,
            name: name,
            source: source,
            workspaceID: workspace?.id
        )
        guard shouldRenamePersisted, let workspace else { return }
        let workspaceID = workspace.id
        // The window may show another workspace before this finishes, so look only in the chat's own.
        let isLatestName: @MainActor @Sendable () -> Bool = { [self] in
            let tab = workspaceManager?.composeTab(for: .init(workspaceID: workspaceID, tabID: tabID))
            return tab == nil || tab?.name == name
        }
        let isWanted: @Sendable () async -> Bool = {
            guard await host.w25IsWriterAbsentSync(sessionID: sessionID) else { return false }
            return await isLatestName()
        }
        try? await dataService.renameAgentSession(id: sessionID, to: name, for: workspace, isWanted: isWanted)
        // Opened meanwhile: its owner takes the name.
        guard isLatestName() else { return }
        await host.w25RenameLiveSessionIfUnique(
            sessionID: sessionID,
            expectedWorkspaceID: workspaceID,
            to: name
        )
    }

    func cleanupACPStateForDeletedSession(_ session: TabSession) async {
        await runtimeHost.w25CleanupACPState(session: session)
    }

    typealias DeletedAgentSessionCleanupResult = AgentModeDeletedSessionCleanupResult

    @discardableResult
    private func cleanUpDeletedSessionRuntime(
        _ session: TabSession, localOnlyWhileCurrent: AgentSessionAdministrationRuntime.LocalCleanupCurrencyCheck? = nil
    ) async -> ProviderConversationCleanupOutcome? {
        let action = GlobalSettingsStore.shared.providerConversationCleanupAction()
        return await runtimeHost.w25CleanUpDeletedSessionRuntime(
            session: session,
            action: action,
            registry: providerConversationCleanupRegistry,
            approvalStore: applyEditsApprovalStore,
            localOnlyWhileCurrent: localOnlyWhileCurrent,
            teardownApplyEditsSync: { [self] in
                await teardownApplyEditsApprovalSessionSync(for: $0, cleanupScope: true)
            },
            teardownMCPControl: { [self] session, publish in
                await teardownMCPControl(
                    for: session,
                    cleanupSessionStore: true,
                    publishChanges: publish,
                    publishDetachedControlChange: publish
                )
            }
        )
    }

    @discardableResult
    func cleanupProviderConversationForDeletedAgentSession(_ session: TabSession) async -> ProviderConversationCleanupOutcome? {
        await runtimeHost.w25CleanupProviderConversation(
            session: session,
            action: GlobalSettingsStore.shared.providerConversationCleanupAction(),
            registry: providerConversationCleanupRegistry
        )
    }

    @discardableResult
    func cleanupProviderConversationForPersistedAgentSession(_ agentSession: AgentSession) async -> ProviderConversationCleanupOutcome? {
        let action = GlobalSettingsStore.shared.providerConversationCleanupAction()
        let handle = agentSession.resolvedProviderCleanupHandle
        guard let handle else { return nil }
        let outcome = await providerConversationCleanupRegistry.cleanup(handle, action: action)
        logProviderConversationCleanupOutcome(outcome, action: action, handle: handle)
        return outcome
    }

    private func logProviderConversationCleanupOutcome(
        _ outcome: ProviderConversationCleanupOutcome,
        action: ProviderConversationCleanupAction,
        handle: ProviderConversationCleanupHandle
    ) {
        #if DEBUG
            print("[AgentModeVM] provider conversation cleanup action=\(action.rawValue) provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
    }

    /// Settle a committed local deletion without hydrating a missing runtime or contacting a
    /// provider's conversation store. A successor binding owns all tab-local state.
    func finalizeOwnedSubagentDeletions(
        _ sessionIDs: Set<UUID>, workspaceID: UUID, workspaceReferenceIDs: Set<UUID>,
        expectedTabIDs: [UUID: UUID]
    ) async -> (runtime: Set<UUID>, references: Set<UUID>) {
        guard !sessionIDs.isEmpty else { return ([], []) }
        let retiringHost = runtimeHost
        let bindings = await retiringHost.w25PrepareOwnedSubagentDeletions(
            sessionIDs: sessionIDs,
            workspaceID: workspaceID,
            expectedTabIDs: expectedTabIDs
        )
        // Clear the departed bindings' tab flags before teardown can yield to a successor.
        let departingTabs = Set(bindings.map(\.tabID))
        let runFlagsChanged = !tabsWithActiveAgentRun.isDisjoint(with: departingTabs)
        let controlFlagsChanged = !mcpControlledTabIDs.isDisjoint(with: departingTabs)
        batchingOwnedSubagentSidebarFlags = true
        if runFlagsChanged { tabsWithActiveAgentRun.subtract(departingTabs) }
        if controlFlagsChanged { mcpControlledTabIDs.subtract(departingTabs) }
        batchingOwnedSubagentSidebarFlags = false

        var failures = Set<UUID>()
        var removedTabs = Set<UUID>()
        var retireProviders: [@AgentSessionActor () async -> Void] = []
        let cleanupAction = GlobalSettingsStore.shared.providerConversationCleanupAction()
        for binding in bindings {
            let tabID = binding.tabID
            let id = binding.sessionID
            guard let retire = await retiringHost.w25CleanUpAndDetachOwnedSubagent(
                binding: binding,
                action: cleanupAction,
                registry: providerConversationCleanupRegistry,
                approvalStore: applyEditsApprovalStore,
                retirementOverride: ownedSubagentRetirementOverride,
                teardownApplyEditsSync: { [self] in
                    await teardownApplyEditsApprovalSessionSync(for: $0, cleanupScope: true)
                },
                teardownMCPControl: { [self] session, publish in
                    await teardownMCPControl(
                        for: session,
                        cleanupSessionStore: true,
                        publishChanges: publish,
                        publishDetachedControlChange: publish
                    )
                }
            ) else {
                failures.insert(id)
                continue
            }
            retireProviders.append(retire)
            removePendingUIRefresh(for: tabID)
            if activeSessionLoadInProgressTabID == tabID { activeSessionLoadInProgressTabID = nil }
            removeRuntimeSession(tabID: tabID)
            removedTabs.insert(tabID)
        }
        if workspaceManager?.activeWorkspaceID == workspaceID || lastKnownWorkspaceSnapshot?.id == workspaceID {
            for id in sessionIDs {
                await releaseSessionWorktreeOwnership(sessionID: id)
            }
        }
        // Each closure owns detached instances, not the current tab binding. Do not add one
        // controller shutdown interval per deleted session to the receipt latency.
        await withTaskGroup(of: Void.self) { group in
            for retire in retireProviders {
                group.addTask { await retire() }
            }
        }
        let workspaceReferences = workspaceReferenceIDs.subtracting(failures)
        let referenceFailures = await workspaceManager?.settleDeletedAgentSessionReferences(
            workspaceReferences, workspaceID: workspaceID, expectedTabIDs: expectedTabIDs
        ) ?? workspaceReferences
        if var snapshot = lastKnownWorkspaceSnapshot, snapshot.id == workspaceID {
            let settled = sessionIDs.subtracting(failures).subtracting(referenceFailures)
            for index in snapshot.composeTabs.indices where snapshot.composeTabs[index].activeAgentSessionID.map(settled.contains) == true {
                snapshot.composeTabs[index].activeAgentSessionID = nil
            }
            for index in snapshot.stashedTabs.indices where snapshot.stashedTabs[index].tab.activeAgentSessionID.map(settled.contains) == true {
                snapshot.stashedTabs[index].tab.activeAgentSessionID = nil
            }
            lastKnownWorkspaceSnapshot = snapshot
        }
        let runtimeChanged = !removedTabs.isEmpty || runFlagsChanged || controlFlagsChanged
        if sessionIndexStore.sessionIndexOwner?.workspaceID == workspaceID,
           sessionIndexStore.applyLocalRemovals(sessionIDs: sessionIDs)
        {
            // The index delegate publishes the already settled flag and index state.
        } else if runtimeChanged {
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        }
        if runtimeChanged { syncComposerUIState() }
        if let manager = workspaceManager {
            for id in workspaceReferences.subtracting(referenceFailures) {
                guard manager.activeWorkspaceID == workspaceID, let tabID = expectedTabIDs[id],
                      let workspace = manager.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace,
                      let tab = workspace.composeTabs.first(where: { $0.id == tabID })
                      ?? workspace.stashedTabs.first(where: { $0.tab.id == tabID })?.tab,
                      tab.activeAgentSessionID == nil, sidebarLiveSessionSnapshot(for: tabID) == nil
                else { continue }
                if currentTabID == tabID { onTabChanged(tabID) }
                postAgentSessionBindingDidChange(tabID: tabID, previousSessionID: id, sessionID: nil)
            }
        }
        return (failures, referenceFailures.union(workspaceReferenceIDs.intersection(failures)))
    }

    @discardableResult
    func finalizeDeletedAgentSessionReferences(
        sessionID: UUID,
        workspaceID: UUID?,
        knownTabIDs: Set<UUID> = [],
        reason: String
    ) async -> DeletedAgentSessionCleanupResult {
        #if DEBUG
            let finalizeStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let cleanupRegistration = await AgentRunSessionStore.currentRegistration(for: sessionID)
        var affectedTabIDs = knownTabIDs
        if let indexedTabID = ownerValidatedSessionIndex[sessionID]?.tabID {
            affectedTabIDs.insert(indexedTabID)
        }

        let liveTabIDs = await runtimeHost.w25LiveTabIDs(forSessionID: sessionID)
        let stateCleanupTabIDs = knownTabIDs.union(liveTabIDs)
        affectedTabIDs.formUnion(liveTabIDs)

        var clearedComposeTabIDs = Set<UUID>()
        var clearedStashedTabIDs = Set<UUID>()
        if let workspaceManager {
            for carrier in workspaceManager.sessionCarriers(sessionIDs: [sessionID])
                where workspaceID == nil || carrier.workspaceID == workspaceID
            {
                let tabID = carrier.tab.id
                guard workspaceManager.compareAndSetActiveAgentSessionID(
                    expected: sessionID, replacement: nil, forTabID: tabID, inWorkspaceID: carrier.workspaceID
                ) else { continue }
                if carrier.stashedTabID == nil {
                    clearedComposeTabIDs.insert(tabID)
                } else {
                    clearedStashedTabIDs.insert(tabID)
                }
                affectedTabIDs.insert(tabID)
            }
        }
        if var snapshot = lastKnownWorkspaceSnapshot,
           workspaceID == nil || snapshot.id == workspaceID
        {
            var didChangeSnapshot = false
            for tabIndex in snapshot.composeTabs.indices where snapshot.composeTabs[tabIndex].activeAgentSessionID == sessionID {
                affectedTabIDs.insert(snapshot.composeTabs[tabIndex].id)
                snapshot.composeTabs[tabIndex].activeAgentSessionID = nil
                didChangeSnapshot = true
            }
            for stashedIndex in snapshot.stashedTabs.indices where snapshot.stashedTabs[stashedIndex].tab.activeAgentSessionID == sessionID {
                affectedTabIDs.insert(snapshot.stashedTabs[stashedIndex].tab.id)
                snapshot.stashedTabs[stashedIndex].tab.activeAgentSessionID = nil
                didChangeSnapshot = true
            }
            if didChangeSnapshot {
                lastKnownWorkspaceSnapshot = snapshot
            }
        }

        let cleanupAction = GlobalSettingsStore.shared.providerConversationCleanupAction()
        for tabID in stateCleanupTabIDs {
            removePendingUIRefresh(for: tabID)
            if activeSessionLoadInProgressTabID == tabID {
                activeSessionLoadInProgressTabID = nil
            }
            sessionIndexStore.removeSortDate(forTabID: tabID)
            tabsWithActiveAgentRun.remove(tabID)
            mcpControlledTabIDs.remove(tabID)

            let shouldRemove = await runtimeHost.w25CleanUpDeletedSessionTabIfMatching(
                tabID: tabID,
                expectedSessionID: sessionID,
                action: cleanupAction,
                registry: providerConversationCleanupRegistry,
                approvalStore: applyEditsApprovalStore,
                teardownApplyEditsSync: { [self] in
                    await teardownApplyEditsApprovalSessionSync(for: $0, cleanupScope: true)
                },
                teardownMCPControl: { [self] session, publish in
                    await teardownMCPControl(
                        for: session,
                        cleanupSessionStore: true,
                        publishChanges: publish,
                        publishDetachedControlChange: publish
                    )
                },
                cleanupLegacyRouting: { [self] boundSessionID, liveSession in
                    await cleanupLegacyMCPRunRoutingIfPresent(
                        boundSessionID: boundSessionID,
                        liveSession: liveSession,
                        reason: reason
                    )
                }
            )
            if shouldRemove { removeRuntimeSession(tabID: tabID) }
        }

        await releaseSessionWorktreeOwnership(sessionID: sessionID)
        removeSessionIndex(sessionID: sessionID)
        if let cleanupRegistration {
            await AgentRunSessionStore.cleanup(registration: cleanupRegistration)
        }

        for tabID in clearedComposeTabIDs.union(clearedStashedTabIDs) {
            postAgentSessionBindingDidChange(
                tabID: tabID,
                previousSessionID: sessionID,
                sessionID: nil
            )
        }

        let activeTabID = currentTabID
        if activeTabID.map(affectedTabIDs.contains) == true {
            onTabChanged(activeTabID)
        } else if activeTabID == nil, !affectedTabIDs.isEmpty {
            onTabChanged(nil)
        }
        syncSidebarUIState(refresh: true, reason: .sessionIndex)

        let result = DeletedAgentSessionCleanupResult(
            affectedTabIDs: affectedTabIDs,
            clearedComposeTabIDs: clearedComposeTabIDs,
            clearedStashedTabIDs: clearedStashedTabIDs
        )
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.finalizeDeletedReferences",
                startMS: finalizeStartMS,
                fields: [
                    "sessionID": sessionID.uuidString,
                    "affectedTabCount": String(result.affectedTabIDs.count),
                    "clearedComposeCount": String(result.clearedComposeTabIDs.count),
                    "clearedStashedCount": String(result.clearedStashedTabIDs.count)
                ]
            )
        #endif
        return result
    }

    /// Delete a session completely. Its tab closes too, unless `closesTab` says otherwise.
    @discardableResult
    func deleteSession(
        tabID: UUID,
        workspace: WorkspaceModel,
        closesTab: ((ComposeTabState) -> Bool)? = nil
    ) async throws -> ProviderConversationCleanupOutcome? {
        #if DEBUG
            let deleteSessionStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let sessionID = boundSessionID(for: tabID)
        let host = runtimeHost
        let (preparation, liveSession) = try await host.w25PrepareSessionForDeletion(
            tabID: tabID,
            expectedSessionID: sessionID,
            approvalStore: applyEditsApprovalStore
        )
        if let sessionID {
            do {
                try await dataService.deleteAgentSession(id: sessionID, for: workspace)
            } catch {
                if let liveSession {
                    await host.w25RestoreDirtyAfterFailedDelete(session: liveSession)
                }
                throw error
            }
        }

        var providerCleanupOutcome: ProviderConversationCleanupOutcome?
        if let session = liveSession {
            removePendingUIRefresh(for: tabID)
            providerCleanupOutcome = await cleanUpDeletedSessionRuntime(session)
        }
        await cleanupLegacyMCPRunRoutingIfPresent(
            boundSessionID: sessionID,
            liveSession: liveSession,
            reason: "session_delete"
        )
        let workspaceID = workspace.id
        if let sessionID {
            removeSessionIndex(sessionID: sessionID)
        } else {
            removeSessionIndex(forTabID: tabID)
        }
        if await host.w25FinishDeletedSessionDraft(tabID: tabID, session: liveSession), runtimeHost === host {
            removeRuntimeSession(tabID: tabID)
            tabsWithActiveAgentRun.remove(tabID)
            mcpControlledTabIDs.remove(tabID)
            sessionIndexStore.removeSortDate(forTabID: tabID)
            removePendingUIRefresh(for: tabID)
            await w25_sessionMutationTailTask?.value
        } else if let liveSession, runtimeHost !== host {
            await host.w25_removeSession(tabID: tabID, matching: liveSession)
        }
        let keepsTab = closesTab.flatMap { closesTab in
            workspaceManager?.collectMCPTabContextComposeSnapshot(
                tabID: tabID, workspaceID: workspaceID, captureActiveUIState: true, flushPendingUISelection: true
            ).map { !closesTab($0.snapshot) }
        } ?? false
        if !keepsTab {
            _ = await promptManager?.removeComposeTabs(withIDs: [tabID], expandCascade: false, isMutationContextCurrent: { [self] in
                let draft = host.w25CachedDraftState(for: tabID)
                return runtimeHost === host && sidebarLiveSessionSnapshot(for: tabID) == nil && tabDraftText[tabID] == nil
                    && !preparation.hasDraftIntake && pendingFileIntakesByTabID[tabID] == nil
                    && draft.pendingAttachments.isEmpty && draft.pendingTaggedFiles.isEmpty
                    && !AgentUnsentTextStore.shared.hasRecordedInput(for: tabID, in: workspaceID)
                    && workspaceManager?.activeWorkspaceID == workspaceID
                    && workspaceManager?.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspaceID) == sessionID
            })
        }
        if let sessionID {
            await finalizeDeletedAgentSessionReferences(
                sessionID: sessionID,
                workspaceID: workspaceID,
                knownTabIDs: [tabID],
                reason: "session_delete"
            )
        } else {
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.vm.deleteSession",
                startMS: deleteSessionStartMS,
                tabID: tabID,
                fields: [
                    "tabID": tabID.uuidString,
                    "sessionID": sessionID?.uuidString ?? "nil"
                ]
            )
        #endif
        return providerCleanupOutcome
    }

    /// Last activity timestamp for sorting tabs in the UI
    func lastActivityDate(for tabID: UUID) -> Date {
        if let date = sidebarLiveSessionSnapshot(for: tabID)?.lastActivityAt {
            return date
        }
        if let tab = promptManager?.currentComposeTabs.first(where: { $0.id == tabID }) {
            return tab.lastModified
        }
        return .distantPast
    }

    /// Last user message timestamp for sorting tabs (user messages and question responses count)
    func lastUserMessageDate(for tabID: UUID) -> Date? {
        if let snapshot = sidebarLiveSessionSnapshot(for: tabID),
           let date = snapshot.lastUserMessageAt ?? snapshot.lastUserInteractionDate
        {
            return date
        }
        return sessionListSortDate(for: tabID)
    }

    /// Check if a tab has an agent session (in memory or persisted on disk)
    func hasAgentSession(for tabID: UUID) -> Bool {
        // Check in-memory sessions first (O(1) dictionary lookup)
        if sidebarLiveSessionSnapshot(for: tabID) != nil {
            return true
        }
        // Check cached metadata from disk (includes sessions without user messages)
        if ownerValidatedSessionIndex.values.contains(where: { $0.tabID == tabID }) {
            return true
        }
        // Check if tab has a persisted agent session ID via workspaceManager
        if let tabState = workspaceManager?.composeTab(with: tabID),
           tabState.activeAgentSessionID != nil
        {
            return true
        }
        return false
    }

    func hasLinkedAgentSession(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return explicitActiveSessionID(for: tabID) != nil
    }

    /// Returns true when a new-session click should be ignored because the current tab is still untouched.
    /// This prevents creating multiple consecutive empty sessions.
    func shouldSwallowNewSessionClick(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        if let snapshot = runtimeHost.w25_cachedTabSnapshot(for: tabID) {
            return snapshot.isUntouchedForNewSessionSwallow && !hasLinkedAgentSession(for: tabID)
        }
        return !hasLinkedAgentSession(for: tabID)
    }

    func shouldSwallowNewSessionClickAsync(for tabID: UUID?) async -> Bool {
        guard let tabID else { return false }
        return await runtimeHost.w25IsSessionUntouchedForNewSessionSwallow(
            tabID: tabID,
            hasLinkedSession: hasLinkedAgentSession(for: tabID)
        )
    }

    typealias FreshSessionCreation = AgentSessionCreationHandle

    func captureFreshSessionCreation(
        tab: ComposeTabState, claim: AgentSessionCreationClaim
    ) async -> FreshSessionCreation? {
        guard !isAwaitingWorkspaceAdoption, workspaceManager?.activeWorkspaceID == claim.workspaceID,
              tab.activeAgentSessionID == nil || tab.activeAgentSessionID == claim.sessionID,
              sidebarLiveSessionSnapshot(for: tab.id) == nil else { return nil }
        // Build the complete blocked runtime before either the runtime map or tab carrier exposes it.
        let session = await makeSession(for: tab.id)
        _ = await installPersistentSessionBinding(
            sessionID: claim.sessionID, on: session, mutationTarget: .runtimeOnly,
            invalidateAsyncWork: false, freshCreation: claim
        )
        guard let handle = await runtimeHost.w25FinalizeCapturedFreshCreationSync(
            session: session,
            claim: claim,
            tabActiveAgentSessionID: tab.activeAgentSessionID,
            tabName: tab.name
        ) else { return nil }
        await installRuntimeSessionAsync(session)
        await markSessionAsFreshlyCreatedAsync(session)
        return handle
    }

    func freshSessionCreationIsCurrent(_ creation: FreshSessionCreation) -> Bool {
        guard let workspaceManager else { return false }
        return AgentSessionCarrierPublication.matches(creation, in: runtimeHost, manager: workspaceManager)
    }

    func requireCurrentCreationPreparation(_ handle: AgentSessionCreationHandle) async throws {
        let isCurrent = freshSessionCreationIsCurrent(handle)
        try await runtimeHost.w25RequireCurrentCreationPreparationSync(
            handle,
            isCurrentCreation: isCurrent
        )
    }

    /// Runtime ownership is independent of the tab/window that presented this command.
    /// Local composition may address only its own exact writer; metadata never supplies a fallback.
    func runtimeCommand(
        sessionID: UUID, requirement: AgentSessionRuntimeStore.CommandRequirement = .restored
    ) async throws -> AgentSessionRuntimeStore.Command? {
        try await runtimeHost.w25RuntimeCommandSync(sessionID: sessionID, requirement: requirement)
    }

    func runtimeWriter(sessionID: UUID, expectedWorkspaceID: UUID? = nil) async throws -> AgentSessionRuntimeStore.Writer? {
        try await AgentSessionRuntimeHost.w25RuntimeWriterSync(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
    }

    func requireLocalMCPRuntimeWriter(sessionID: UUID, expectedWorkspaceID: UUID?) async throws {
        try await runtimeHost.w25RequireLocalMCPRuntimeWriterSync(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID)
    }

    func requireSessionConfigurationAdmission(
        _ session: TabSession, creationHandle: AgentSessionCreationHandle?
    ) async throws {
        let isCurrent = creationHandle.map { freshSessionCreationIsCurrent($0) } ?? false
        try await runtimeHost.w25RequireSessionConfigurationAdmission(
            session,
            creationHandle: creationHandle,
            isCurrentCreation: isCurrent
        )
    }

    func failSessionCreation(_ handle: AgentSessionCreationHandle?, message: String) {
        let host = runtimeHost
        let isCurrent = handle.map { freshSessionCreationIsCurrent($0) } ?? false
        Task { [weak host] in
            await host?.w25FailSessionCreation(handle, message: message, isCurrentCreation: isCurrent)
        }
    }

    func captureSessionCreationRetry(for session: TabSession) async -> AgentSessionCreationHandle? {
        await runtimeHost.w25CaptureSessionCreationRetry(
            for: session,
            isCurrentCreation: { [self] in freshSessionCreationIsCurrent($0) }
        )
    }

    @discardableResult
    func commitConfiguredSessionCreation(target: MCPSessionTarget) async -> Bool {
        guard let handle = target.creationHandle else {
            guard let workspaceID = workspaceManager?.activeWorkspaceID,
                  let sessionID = target.sessionID,
                  await runtimeHost.w25CheckCommittedTargetAdmission(tabID: target.tabID, sessionID: sessionID),
                  await (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil else { return false }
            return true
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID,
              await (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil,
              await commitConfiguredSessionCreation(handle: handle),
              await (try? requireCurrentMCPWorkspaceTarget(target, expectedWorkspaceID: workspaceID)) != nil else { return false }
        // Configured durability is the completed-creation boundary. Later caller cancellation
        // must not invoke provisional rollback against the acknowledged new session.
        mcpAcceptSessionTarget(target)
        return true
    }

    @discardableResult
    func commitConfiguredSessionCreation(handle: AgentSessionCreationHandle) async -> Bool {
        if case .durablySaved = await commitConfiguredSessionCreationResult(handle: handle) {
            return true
        }
        return false
    }

    func commitConfiguredSessionCreationResult(
        handle: AgentSessionCreationHandle
    ) async -> AgentSessionSaveCoreResult {
        await w25_initialBootstrapTask?.value
        await runtimeHost.w25_updateWorkspaceInputs(w25_captureWorkspaceInputs())
        let result = await runtimeHost.w25CommitConfiguredCreation(handle)
        return await publishCreationIfSaved(handle, result: result)
    }

    func publishCreationIfSaved(
        _ handle: AgentSessionCreationHandle, result: AgentSessionSaveCoreResult
    ) async -> AgentSessionSaveCoreResult {
        guard case let .durablySaved(token) = result,
              await runtimeHost.w25HasUnpublishedCarrier(handle: handle) else { return result }
        guard let workspaceManager, token == handle.bindingToken else { return .deferred("The destination changed before publication.") }
        let scope = runtimeSessionStore
        return await AgentSessionCarrierPublication.publish(handle, in: scope, manager: workspaceManager) { [self] in
            self.workspaceManager === workspaceManager && runtimeSessionStore === scope
        } persist: { [self] in
            #if DEBUG
                if let test_persistHandoffCarrier { return await test_persistHandoffCarrier(handle) }
            #endif
            return await workspaceManager.persistAgentCarrier(token.bindingIdentity)
        }
    }

    /// Retry restoration of the same identity. An absent payload is never a new-session claim.
    @discardableResult
    func retrySessionRestoration(tabID: UUID, expectedSession: TabSession? = nil) async -> Bool {
        guard let retry = await runtimeHost.w25BeginSessionRestorationRetry(
            tabID: tabID,
            expectedSession: expectedSession
        ) else { return false }
        w25_applyTabSessionSnapshot(retry.snapshot)
        await loadSessionFromDisk(for: retry.session)
        let outcome = await runtimeHost.w25FinishSessionRestorationRetry(
            tabID: tabID,
            session: retry.session,
            expectedToken: retry.token
        )
        if outcome.shouldApplyBindings, currentTabID == tabID {
            applySessionToBindings(retry.session)
        }
        return outcome.isAuthoritative
    }

    /// The banner passes a receipt captured from its exact observed runtime and ready stamp.
    @discardableResult
    func retrySessionInitialSave(_ handle: AgentSessionCreationHandle) async -> Bool {
        guard handle.expectedConfigurationStamp != nil,
              freshSessionCreationIsCurrent(handle),
              await runtimeHost.w25CreationHandleIsCurrent(handle) else { return false }
        return await commitConfiguredSessionCreation(handle: handle)
    }

    /// Whether `tabID` is currently an unsent foreground draft opened by New Session
    /// and not yet bound to a canonical Agent session.
    func isUnsentForegroundDraft(tabID: UUID) -> Bool {
        if let isDraft = sidebarLiveSessionSnapshot(for: tabID)?.isUnsentForegroundDraft {
            return isDraft
        }
        guard let workspaceManager, let workspaceID = workspaceManager.activeWorkspaceID,
              !isAwaitingWorkspaceAdoption, sidebarRuntimeWorkspaceID == workspaceID
        else { return false }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)
        return workspaceManager.composeTab(for: identity)?.isForegroundAgentDraft == true
    }

    /// Opening a composer is a presentation request. The first message owns the new
    /// Agent writer and its configured save.
    func openNewAgentComposer() async {
        _ = await openNewAgentComposer(initialSelection: nil, admit: { true })
    }

    /// Setup may reuse an untouched matching foreground draft. It never retargets a draft,
    /// changes the last-used provider, or falls back to creating a session.
    func openNewAgentComposer(
        initialSelection: AgentModelCatalog.NormalizedAgentSelection?, admit: @escaping @MainActor () -> Bool
    ) async -> UUID? {
        guard let promptManager, let workspaceManager else { return nil }
        let host = runtimeHost
        let workspaceID = workspaceManager.activeWorkspaceID
        let originalTab = currentTabID
        func isCurrent() -> Bool {
            runtimeHost === host && workspaceManager.activeWorkspaceID == workspaceID && !isAwaitingWorkspaceAdoption
                && (initialSelection == nil || (originalTab == currentTabID && !Task.isCancelled && admit()))
        }
        let activated = await host.w25HasWorkspaceActivation()
        guard isCurrent() else { return nil }
        guard activated, workspaceManager.activeWorkspace?.isEphemeral == false else {
            guard initialSelection == nil else { return nil }
            return await createAndActivateSessionTab()
        }
        // A retry after failed folder validation or focus can find the tab we just created.
        // Refresh on the runtime actor so pending text and attachment operations are drained first.
        if let initialSelection, let originalTab, isUnsentForegroundDraft(tabID: originalTab) {
            let snapshot = await host.w25RefreshTabSnapshot(for: originalTab)
            guard isCurrent() else { return nil }
            if let snapshot, let draft = sessions[originalTab], ObjectIdentifier(draft) == snapshot.sessionObjectID,
               snapshot.isUnsentForegroundComposer, snapshot.isUntouchedForNewSessionSwallow, !hasLinkedAgentSession(for: originalTab),
               snapshot.draftText.isEmpty, !snapshot.hasDraftIntake, !snapshot.isComposerSubmissionInFlight,
               snapshot.worktreeBindings.isEmpty, !snapshot.bindingTransitionInProgress, !snapshot.hasPendingHandoffProviderSwitch,
               let composer = snapshot.composerSessionSnapshot, !composer.hasSelectedWorkflow, composer.queuedMessages.isEmpty,
               composer.runState == .idle, composer.selectedAgent == initialSelection.agent, composer.selectedModelRaw == initialSelection.modelRaw
            {
                return originalTab
            }
        }
        // Saved text can return after a force-quit only to a tab that is on disk.
        guard case let .created(tab) = await promptManager.createBlankComposeTab(
            onAgentDraftCreated: { [self] tab in
                guard isCurrent(), sidebarLiveSessionSnapshot(for: tab.id) == nil else { return false }
                #if DEBUG
                    test_beforeNewComposerDraft?(tab.id)
                #endif
                let draft = await makeSession(for: tab.id, initialSelection: initialSelection)
                defer {
                    if sessions[tab.id] !== draft { w25_tabIDBySessionObjectID[ObjectIdentifier(draft)] = nil }
                }
                guard isCurrent() else { return false }
                await host.w25InitializeUnboundForegroundDraftSync(draft)
                await installRuntimeSessionAsync(draft, ifCurrent: { isCurrent() })
                guard isCurrent(), sessions[tab.id] === draft else {
                    if runtimeHost === host, sessions[tab.id] === draft { removeRuntimeSession(tabID: tab.id) }
                    else { await host.w25_removeSession(tabID: tab.id, matching: draft) }
                    return false
                }
                return true
            }
        ), currentTabID == tab.id else { return nil }
        if let initialSelection {
            guard runtimeHost === host, admit(), let draft = sessions[tab.id] else { return nil }
            await applySessionToBindingsAsync(draft)
            guard !Task.isCancelled, admit(), runtimeHost === host, currentTabID == tab.id, sessions[tab.id] === draft,
                  isUnsentForegroundDraft(tabID: tab.id), selectedAgent == initialSelection.agent, selectedModelRaw == initialSelection.modelRaw,
                  let snapshot = composerSessionSnapshot(for: tab.id), snapshot.selectedAgent == initialSelection.agent,
                  snapshot.selectedModelRaw == initialSelection.modelRaw, snapshot.runState == .idle,
                  snapshot.operationAdmissionFailureMessage == nil, !snapshot.bindingTransitionInProgress else { return nil }
            // The handoff owns focus after its final folder and account checks.
        } else {
            promptManager.requestUserComposerActivation(tabID: tab.id)
        }
        return tab.id
    }

    func createAndActivateSessionTab(composerClaim: AgentComposerSubmitClaim? = nil) async -> UUID? {
        guard let promptManager, let workspaceManager else { return nil }
        let host = runtimeHost
        let requiresCarrier = await host.w25HasWorkspaceActivation() && workspaceManager.activeWorkspace?.isEphemeral == false
        var creation: FreshSessionCreation?
        guard case let .created(createdTab) = await promptManager.createBlankComposeTab(
            createAgentSession: true, schedulesWorkspaceSave: !requiresCarrier,
            onAgentSessionCreated: { [self] tab, claim in
                guard runtimeHost === host, let handle = await captureFreshSessionCreation(tab: tab, claim: claim) else { return false }
                if let composerClaim {
                    guard await host.w25AliasComposerSubmissionSync(composerClaim: composerClaim, handle: handle) else {
                        if runtimeHost === host, await host.w25SessionMatchesSync(tabID: tab.id, session: handle.session) {
                            removeRuntimeSession(tabID: tab.id)
                        }
                        return false
                    }
                    movePendingComposerSubmission(composerClaim, to: tab.id)
                }
                creation = handle
                return true
            }
        ), let creation else { return nil }
        #if DEBUG
            await test_afterFreshForegroundSessionCreation?(creation)
        #endif
        guard freshSessionCreationIsCurrent(creation), runtimeHost === host else { return nil }
        if requiresCarrier {
            guard await workspaceManager.persistAgentCarrier(creation.bindingToken.bindingIdentity),
                  freshSessionCreationIsCurrent(creation), runtimeHost === host
            else {
                failSessionCreation(creation, message: "The workspace could not save this new chat.")
                return nil
            }
        }
        let save: AgentSessionSaveCoreResult
        if let composerClaim {
            await w25_initialBootstrapTask?.value
            await host.w25_updateWorkspaceInputs(w25_captureWorkspaceInputs())
            save = await host.w25CommitFirstSendCreation(creation, claim: composerClaim)
        } else {
            save = await commitConfiguredSessionCreationResult(handle: creation)
        }
        guard case .durablySaved = save, freshSessionCreationIsCurrent(creation) else { return nil }
        // The new row is admitted to the baseline (appended within its pin group) on the next sidebar
        // synchronization and selected immediately; existing rows keep their positions (§5.4).
        if currentTabID == createdTab.id {
            updateBindingsFromSession(creation.session)
            promptManager.requestUserComposerActivation(tabID: createdTab.id)
        }
        return createdTab.id
    }
}
