import Combine
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptHTTPProviders
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

extension OracleViewModel {
    // MARK: - Externally Used Methods

    @MainActor
    func setupSendPromptAction() {
        promptViewModel.sendPromptAction = { [weak self] in
            Task { [weak self] in
                guard let self else { return }
                await sendPromptFromPromptViewModel()
            }
        }
    }

    /// Invalidate prepared and incoming sends before yielding to the worker being drained.
    @MainActor
    func deleteSession(_ session: ChatSession) async {
        let admission = OracleHistoryAdmission.shared
        guard admission.close(.session(session.workspaceID, session.id), workspace: workspaceForOracleAdmission(session.workspaceID)) else { return }
        defer { admission.reopen(.session(session.workspaceID, session.id)) }
        let invalidateDeletedSnapshot = captureChatSessionCatalogDeletionFence(for: session.workspaceID, sessionID: session.id)
        await OracleBackgroundInvocationRegistry.shared.drainSingle(chatID: session.id)
        guard invalidateDeletedSnapshot.isCurrent() else { return }
        do {
            if try await deleteOracleGroupIfNeeded(containing: session) { return }
        } catch {
            setSessionOperationError(error.asFriendlyString())
            return
        }
        setSessionOperationError(nil)
        sessionSwitchGeneration += 1
        if invalidateDeletedSnapshot.isCurrent(), isSessionStreaming(session.id) {
            await cancelAIResponse(
                in: session.id,
                skipPartialParseAndSave: true,
                cleanupOwnerIsCurrent: invalidateDeletedSnapshot.isCurrent
            )
        }
        if invalidateDeletedSnapshot.isCurrent() { clearMCPSessionUIState(for: session.id) }
        do {
            var target = session.fileURL
            if target == nil, let id = session.workspaceID, let workspace = workspaceManager.workspace(withID: id) {
                // A first save that claimed publication before close may still be writing its file.
                await ChatDataService.drainFileSaveQueue()
                target = try await chatData.oracleSession(id: session.id, workspace: workspace)?.fileURL
            }
            if let target, invalidateDeletedSnapshot.isCurrent() {
                guard let workspace = workspaceForOracleAdmission(session.workspaceID) else { throw OracleGroupClaimError.conflict }
                try await chatData.deleteChatSessionFile(target, id: session.id, for: workspace)
            }
        } catch {
            setSessionOperationError(error.asFriendlyString())
            return
        }

        await OracleBackgroundInvocationRegistry.shared.removeSettledSingles(chatID: session.id)
        #if DEBUG
            await workspaceChatSessionDeletionBeforeCommitForTesting?(session.id)
        #endif
        guard invalidateDeletedSnapshot.isCurrent() else { return }
        invalidateDeletedSnapshot.invalidate()
        withAnimation {
            guard let idx = sessions.firstIndex(where: { $0.id == session.id }) else { return }
            purgeSessionStorage(session.id)
            sessions.remove(at: idx)

            if let tabID = session.composeTabID,
               workspaceManager.activeChatSessionID(forTabID: tabID) == session.id
            {
                let replacement = sessions
                    .filter { $0.composeTabID == tabID }
                    .sorted(by: { $0.savedAt > $1.savedAt })
                    .first
                workspaceManager.setActiveChatSessionID(replacement?.id, forTabID: tabID)
            }

            // If the deleted session was active, pick a new session or create one
            if session.id == currentSessionID {
                Task { [weak self] in
                    await self?.ensureActiveSessionForCurrentTab(createIfMissing: true)
                }
            }
        }
    }

    // MARK: - Clearing All Chats

    @MainActor
    func clearAllChats() async {
        // Capture the owner before any cancellation or disk suspension.
        guard let activeWS = workspaceManager.activeWorkspace else {
            print("No active workspace found; nothing to clear.")
            return
        }

        let admission = OracleHistoryAdmission.shared
        guard admission.close(.workspace(activeWS.id), workspace: activeWS) else { return }
        defer { admission.reopen(.workspace(activeWS.id)) }
        let invalidateDeletedSnapshot = captureChatSessionCatalogDeletionFence(for: activeWS.id)
        OracleConversationHistory.cancelSingles(workspaceID: activeWS.id)
        await OracleBackgroundInvocationRegistry.shared.closeAll(workspaceID: activeWS.id).value
        await admission.drainGroups(workspaceID: activeWS.id)
        await cancelAllActiveSessionStreams(cleanupOwnerIsCurrent: invalidateDeletedSnapshot.isCurrent)
        await drainTrackedAutosaves(for: activeWS.id)
        guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }

        // 2) Delete chat JSON files only for this workspace
        do {
            _ = try await chatData.chatSessionFiles(for: activeWS, requiringCompleteHistory: true)
            guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await store.deleteAllGroups(
                ownerKind: "app-tab",
                identifierPrefix: "workspace:\(activeWS.id.uuidString):tab:",
                validateDeletion: chatData.groupDeletionGuard(for: activeWS, requiringCompleteHistory: true)
            )
            let files = try await chatData.chatSessionFiles(for: activeWS, requiringCompleteHistory: true)
            for file in files {
                try await chatData.deleteChatSessionFile(file, id: nil, for: activeWS, requiringCompleteHistory: true)
            }
            guard try await chatData.chatSessionFiles(for: activeWS, requiringCompleteHistory: true).isEmpty
            else { throw WorkspaceSessionLocation.Failure.conflictingHistory }
        } catch {
            setSessionOperationError(error.asFriendlyString())
            return
        }
        setSessionOperationError(nil)
        await OracleBackgroundInvocationRegistry.shared.removeSettledWorkspace(activeWS.id)

        // 3) An obsolete deletion must not clear a successor workspace/root's runtime state.
        guard invalidateDeletedSnapshot.isCurrent(), isActiveChatWorkspace(activeWS) else { return }
        invalidateDeletedSnapshot.invalidate()
        sessions.removeAll()
        dropMessagesSafely()
        cleanupShadowHolders()
        clearAllSessionStorage()
        currentSessionID = nil

        if let workspace = workspaceManager.activeWorkspace {
            for tab in workspace.composeTabs {
                workspaceManager.setActiveChatSessionID(nil, forTabID: tab.id)
            }
        }

        await startNewChatSession()
    }

    @MainActor
    func handleActiveComposeTabChanged(tabID: UUID?, userInitiated: Bool = false) async {
        refreshSessionLists()
        guard !isSwitchingTabsForSession, let tabID, tabID == promptViewModel.activeComposeTabID else { return }
        _ = await ensureActiveSessionForCurrentTab(createIfMissing: true, fromPresentation: !userInitiated)
    }

    @MainActor
    @discardableResult
    func ensureActiveSessionForCurrentTab(createIfMissing: Bool = true, fromPresentation: Bool = false) async -> UUID? {
        guard let tabID = promptViewModel.activeComposeTabID else { return nil }

        if let activeID = workspaceManager.activeChatSessionID(forTabID: tabID),
           sessions.contains(where: { $0.id == activeID })
        {
            if fromPresentation, activeID == currentSessionID { return activeID }
            await switchToSession(activeID, setActiveForTab: false)
            return currentSessionID == activeID ? activeID : nil
        }

        if let candidate = sessions(forTabID: tabID)
            .sorted(by: { $0.savedAt > $1.savedAt })
            .first
        {
            workspaceManager.setActiveChatSessionID(candidate.id, forTabID: tabID)
            if fromPresentation, candidate.id == currentSessionID { return candidate.id }
            await switchToSession(candidate.id, setActiveForTab: false)
            return candidate.id
        }

        guard createIfMissing else { return nil }
        await startNewChatSession(tabID: tabID, fromPresentation: fromPresentation)
        return currentSessionID
    }

    @MainActor
    @discardableResult
    func ensureSessionLoadedForBackground(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async -> ChatSession? {
        guard contextBuilderScope?.isLive != false else { return nil }
        let needsLoad = sessionNeedsMessageLoad(session)
        guard needsLoad else { return session }

        var resolved = session
        if session.isListStub {
            do {
                guard let workspace = workspaceManager.activeWorkspace,
                      session.workspaceID == nil || session.workspaceID == workspace.id,
                      let full = try await chatData.oracleSession(id: session.id, workspace: workspace),
                      full.composeTabID == session.composeTabID, isActiveChatWorkspace(workspace) else { return nil }
                resolved = full
            } catch {
                print("Warning: Failed to load full session for background use: \(error)")
                return nil
            }
        }

        guard contextBuilderScope?.isLive != false else { return nil }
        if let idx = sessions.firstIndex(where: { $0.id == resolved.id }) {
            sessions[idx] = resolved
        }
        await reloadSessionFromMemory(resolved, contextBuilderScope: contextBuilderScope)
        return resolved
    }

    @MainActor
    func ensureTabForSession(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async -> UUID? {
        guard contextBuilderScope?.isLive != false else { return nil }
        if let tabID = session.composeTabID,
           workspaceManager.composeTab(with: tabID) != nil
        {
            return tabID
        }

        guard let workspaceID = workspaceManager.activeWorkspaceID,
              session.workspaceID == nil || session.workspaceID == workspaceID else { return nil }
        // An in-flight reply needs a registered destination for the writer to attest the move.
        // Otherwise a failed assignment can veto creation before the tab appears.
        let registerFirst = OracleHistoryAdmission.shared.activeTurn(for: session.id) != nil
        func link(_ tab: ComposeTabState) async -> Bool {
            guard let current = sessions.first(where: { $0.id == session.id }),
                  current.composeTabID == session.composeTabID, current.workspaceID == session.workspaceID else { return false }
            return await assignSession(session.id, toTabID: tab.id, setActiveForTab: false)
        }
        guard let newTab = await promptViewModel.createBackgroundComposeTab(
            strategy: .blank, name: session.name, onCreated: registerFirst ? nil : link
        ) else { return nil }
        if registerFirst, await !link(newTab) { return nil }

        // A registered tab may have been edited or claimed while the assignment was saving.
        guard workspaceManager.activeWorkspaceID == workspaceID,
              var tab = workspaceManager.composeTab(for: .init(workspaceID: workspaceID, tabID: newTab.id)),
              tab.activeAgentSessionID == newTab.activeAgentSessionID,
              tab.activeChatSessionID == nil || tab.activeChatSessionID == session.id else { return nil }
        if tab.selection == newTab.selection {
            tab.selection = StoredSelection(selectedPaths: session.selectedFilePaths, slices: [:], codemapAutoEnabled: true)
            guard workspaceManager.updateComposeTabStoredOnly(tab, inWorkspaceID: workspaceID) else { return nil }
        }
        return tab.id
    }

    @MainActor
    @discardableResult
    func assignSession(_ sessionID: UUID, toTabID tabID: UUID, setActiveForTab: Bool) async -> Bool {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        let observed = sessions[idx]
        var proposal = observed
        proposal.composeTabID = tabID
        // A new chat has no disk owner yet. Keep its first write ordered with queued input.
        if observed.fileURL == nil { sessions[idx] = proposal }
        scheduleMetadataSave(for: proposal, observed: observed)
        if observed.fileURL != nil {
            guard let workspaceID = observed.workspaceID else { return false }
            await drainTrackedAutosaves(for: workspaceID, sessionID: sessionID)
            guard workspaceManager.activeWorkspaceID == workspaceID,
                  sessions.contains(where: { $0.id == sessionID && $0.composeTabID == tabID }) else { return false }
        }
        refreshSessionLists()
        if setActiveForTab {
            workspaceManager.setActiveChatSessionID(sessionID, forTabID: tabID)
        }
        return true
    }

    // MARK: - Workspace Switch Handling

    /// Catalog ownership is bookkeeping, not permission authority. Same-owner hydration must
    /// retain live messages, queries and pins; explicit per-session reload still reads disk.
    func prepareChatSessionCatalog(for workspace: WorkspaceModel) {
        let storagePath = workspace.customStoragePath?.standardizedFileURL
        if chatSessionCatalogWorkspaceID != nil,
           chatSessionCatalogWorkspaceID != workspace.id || chatSessionCatalogStoragePath != storagePath
        {
            invalidateWorkspaceChatSessionLoads()
            sessions.removeAll()
            dropMessagesSafely()
            cleanupShadowHolders()
            clearAllSessionStorage()
            currentSessionID = nil
        }
        chatSessionCatalogWorkspaceID = workspace.id
        chatSessionCatalogStoragePath = storagePath
        hydrateActiveOracleTurns(workspaceID: workspace.id)
    }

    /// Logical deletion invalidates every older disk snapshot, including disk-only entries.
    func invalidateWorkspaceChatSessionLoads() {
        workspaceChatSessionLoadGeneration += 1
    }

    /// Capture before deletion suspends; an old owner must not invalidate a successor's restore.
    func captureChatSessionCatalogDeletionFence(
        for workspaceID: UUID?, sessionID: UUID? = nil
    ) -> (invalidate: @MainActor () -> Void, isCurrent: @MainActor () -> Bool) {
        let ownerID = chatSessionCatalogWorkspaceID
        let storagePath = chatSessionCatalogStoragePath
        // Legacy disk headers can omit workspaceID. Only exact current-catalog membership
        // supplies that bookkeeping fallback; it never grants continuation or routing authority.
        let belongsToOwner = workspaceID == ownerID ||
            (workspaceID == nil && sessions.contains { $0.id == sessionID })
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return chatSessionCatalogWorkspaceID == ownerID && chatSessionCatalogStoragePath == storagePath
        }
        return ({ [weak self] in
            guard let self, ownerID != nil, belongsToOwner, isCurrent() else { return }
            invalidateWorkspaceChatSessionLoads()
        }, isCurrent)
    }

    func isActiveChatWorkspace(_ workspace: WorkspaceModel?) -> Bool {
        workspace?.id == workspaceManager.activeWorkspace?.id &&
            workspace?.customStoragePath?.standardizedFileURL == workspaceManager.activeWorkspace?.customStoragePath?.standardizedFileURL &&
            workspace?.registeredDocumentURL?.standardizedFileURL == workspaceManager.activeWorkspace?.registeredDocumentURL?.standardizedFileURL
    }

    @MainActor
    func handleWorkspaceSwitched(to newWorkspace: WorkspaceModel?) async {
        // A delayed listener callback must not clear a newer workspace's runtime ownership.
        guard isActiveChatWorkspace(newWorkspace) else { return }
        if let newWorkspace { prepareChatSessionCatalog(for: newWorkspace) }
        invalidateWorkspaceChatSessionLoads()
        let chatSessionLoadGeneration = workspaceChatSessionLoadGeneration

        #if DEBUG
            let chatWorkspaceSwitchStartMS = restorePerfRecorder.timestampMSIfEnabled()
            restorePerfRecorder.event(
                "chat.workspaceSwitch.begin",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(newWorkspace?.id),
                    "hasWorkspace": "\(newWorkspace != nil)",
                    "sessionsBefore": "\(sessions.count)",
                    "currentSessionID": restorePerfRecorder.shortID(currentSessionID)
                ]
            )
        #endif
        // If there's no new workspace, clear sessions or do fallback
        guard let workspace = newWorkspace else {
            chatSessionCatalogWorkspaceID = nil
            chatSessionCatalogStoragePath = nil
            // Clear sessions
            #if DEBUG
                let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            sessions.removeAll()
            dropMessagesSafely()
            cleanupShadowHolders()
            clearAllSessionStorage()
            currentSessionID = nil
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.clearState",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                        "outcome": "clearedNoWorkspace",
                        "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 1) Clear any current sessions
        #if DEBUG
            let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        #if DEBUG
            restorePerfRecorder.event(
                "chat.workspaceSwitch.clearState",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // 2) Load all sessions from the newly active workspace's Chats/ folder
        #if DEBUG
            var listedFiles: [URL] = []
            let listSessionsStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        do {
            let files = try await chatData.chatSessionFiles(for: workspace)
            #if DEBUG
                listedFiles = files
            #endif
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(files.count)",
                        "outcome": "success",
                        "duration": listSessionsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            #if DEBUG
                let loadStubsStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            let batch = try await chatData.listedChatSessionStubs(
                from: files, for: workspace,
                maxConcurrent: workspaceSwitchChatStubLoadConcurrency
            )

            #if DEBUG
                await workspaceChatSessionLoadBeforePublicationForTesting?(workspace.id, chatSessionLoadGeneration)
            #endif

            guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
                  isActiveChatWorkspace(workspace)
            else {
                #if DEBUG
                    restorePerfRecorder.event(
                        "chat.workspaceSwitch.loadStubs",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "fileCount": "\(files.count)",
                            "loaded": "\(batch.loadedCount)",
                            "failed": "\(batch.failedCount)",
                            "mode": "boundedConcurrent",
                            "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                            "outcome": "staleDiscarded",
                            "duration": loadStubsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                    restorePerfRecorder.event(
                        "chat.workspaceSwitch.end",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "sessionsAfter": "\(sessions.count)",
                            "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                            "outcome": "staleDiscarded",
                            "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                        ]
                    )
                #endif
                return
            }

            for failure in batch.failures {
                print("Could not load session at \(failure.fileURL): \(failure.message)")
            }
            // Live entries may have been admitted or updated after the disk snapshot began.
            // Never replace their authority, loaded messages or active query ownership with stubs.
            let liveIDs = Set(sessions.map(\.id))
            sessions.append(contentsOf: batch.sessions.filter { !liveIDs.contains($0.id) })
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.loadStubs",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(batch.requestedCount)",
                        "loaded": "\(batch.loadedCount)",
                        "failed": "\(batch.failedCount)",
                        "mode": "boundedConcurrent",
                        "concurrencyLimit": "\(workspaceSwitchChatStubLoadConcurrency)",
                        "outcome": "success",
                        "duration": loadStubsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } catch {
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.listSessions",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "fileCount": "\(listedFiles.count)",
                        "outcome": "error",
                        "duration": listSessionsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            print("Error listing chat sessions in new workspace: \(error)")
        }

        guard chatSessionLoadGeneration == workspaceChatSessionLoadGeneration,
              isActiveChatWorkspace(workspace)
        else {
            #if DEBUG
                restorePerfRecorder.event(
                    "chat.workspaceSwitch.end",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "sessionsAfter": "\(sessions.count)",
                        "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                        "outcome": "staleBeforeEnsureActiveSession",
                        "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // Suppression belongs only to implicit restoration, never a retained live chat.
        skipAutosaveCurrentSessionOnce = currentSessionID == nil
        defer { skipAutosaveCurrentSessionOnce = false }

        #if DEBUG
            let ensureActiveSessionStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        await ensureActiveSessionForCurrentTab(createIfMissing: true, fromPresentation: true)
        #if DEBUG
            restorePerfRecorder.event(
                "chat.workspaceSwitch.ensureActiveSession",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "duration": ensureActiveSessionStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            restorePerfRecorder.event(
                "chat.workspaceSwitch.end",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "sessionsAfter": "\(sessions.count)",
                    "currentSessionID": restorePerfRecorder.shortID(currentSessionID),
                    "outcome": "completed",
                    "duration": chatWorkspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    // MARK: - Session Management

    /// Creates a brand-new ChatSession object, clearing the in-memory messages.
    /// If there’s an old session with unsaved messages, tries to save it first.
    @MainActor
    @discardableResult
    func startNewChatSession(
        id: UUID = UUID(),
        name: String = "New Chat",
        workspaceID: UUID? = nil,
        tabID: UUID? = nil,
        agentModeSessionID: UUID? = nil,
        agentModeRunID: UUID? = nil,
        oracleGroupID: UUID? = nil,
        oracleLaneIndex: Int? = nil,
        oracleGroupSize: Int? = nil,
        oracleModelRaw: String? = nil,
        activateInUI: Bool = true,
        setActiveForTab: Bool = true,
        reuseBlankSession: Bool = true,
        fromPresentation: Bool = false
    ) async -> UUID? {
        _ = fromPresentation
        // An older switch could finish while we look for a reusable blank chat.
        if activateInUI { invalidatePendingSessionSwitch() }
        if let activeWorkspace = workspaceManager.activeWorkspace,
           workspaceID == nil || workspaceID == activeWorkspace.id
        {
            prepareChatSessionCatalog(for: activeWorkspace)
        }
        let resolvedTabID = tabID ?? promptViewModel.activeComposeTabID

        // If there's already a blank session with that name, just switch to it
        if reuseBlankSession {
            var reusableIndex: Int?
            for (idx, candidate) in sessions.enumerated()
                where candidate.name == name
                && candidate.effectiveMessageCount == 0
                && candidate.composeTabID == resolvedTabID
                && candidate.agentModeSessionID == agentModeSessionID
                && candidate.agentModeRunID == agentModeRunID
            {
                if await OracleBackgroundInvocationRegistry.shared.singleReservation(chatID: candidate.id) == nil {
                    reusableIndex = idx
                    break
                }
            }
            if let existingIndex = reusableIndex {
                let existingID = sessions[existingIndex].id
                if setActiveForTab, let resolvedTabID {
                    workspaceManager.setActiveChatSessionID(existingID, forTabID: resolvedTabID)
                }
                if activateInUI {
                    currentSessionID = existingID
                    setDisplayedSession(existingID)
                    promptViewModel.selectedPromptIDsForChat.removeAll()
                    promptViewModel.updateSelectedInstructions()
                    unloadNonCurrentSessions()
                }
                return existingID
            }
        }

        // Attempt saving the existing session if we have unsaved messages
        if let existingSession = currentSession {
            let hasMessages = !(messageStore[existingSession.id]?.isEmpty ?? messages.isEmpty)
            if hasMessages, !isSessionStreaming(existingSession.id) {
                autosaveChatHistory(for: existingSession.id, force: true)
            }
        }

        if activateInUI {
            promptViewModel.selectedPromptIDsForChat.removeAll()
            promptViewModel.updateSelectedInstructions()
        }

        // Capture current selections so the session restores them later
        let currentSelectedPaths: [String]
        let currentSelectedPrompts: [UUID]
        if !activateInUI, let resolvedTabID,
           let tab = workspaceManager.composeTab(with: resolvedTabID)
        {
            currentSelectedPaths = tab.selection.selectedPaths
            currentSelectedPrompts = tab.selectedMetaPromptIDs
        } else {
            currentSelectedPaths = promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            currentSelectedPrompts = Array(promptViewModel.selectedPromptIDs)
        }
        let preferredModelName = promptViewModel.preferredModel
        let selectedChatPresetId = promptViewModel.selectedChatPresetID

        let newSession = ChatSession(
            id: id,
            workspaceID: workspaceID ?? workspaceManager.activeWorkspace?.id,
            composeTabID: resolvedTabID,
            agentModeSessionID: agentModeSessionID,
            agentModeRunID: agentModeRunID,
            oracleGroupID: oracleGroupID,
            oracleLaneIndex: oracleLaneIndex,
            oracleGroupSize: oracleGroupSize,
            oracleModelRaw: oracleModelRaw,
            name: name,
            selectedFilePaths: currentSelectedPaths,
            selectedPromptIDs: currentSelectedPrompts,
            preferredAIModel: preferredModelName,
            selectedChatPresetID: selectedChatPresetId
        )
        sessions.append(newSession)
        if setActiveForTab, let resolvedTabID {
            workspaceManager.setActiveChatSessionID(newSession.id, forTabID: resolvedTabID)
        }
        ensureSessionStorage(newSession.id)
        if activateInUI {
            currentSessionID = newSession.id
            // Clear messages but preserve ephemeral state
            dropMessagesSafely()
            setDisplayedSession(newSession.id)
            updateLatestTokenCounts()
            // Unload non-current sessions to reduce memory pressure
            unloadNonCurrentSessions()
        }
        return newSession.id
    }

    // MARK: - Clone Sessions for Agent Fork

    /// Clone the captured history only while both handoff endpoints and selections still match.
    /// Read stubs without hydrating the live Oracle model across a workspace change.
    @MainActor
    func cloneChatSessions(
        _ sourceSessions: [ChatSession], activeID: UUID?, toTabID destTabID: UUID, isCurrent: @MainActor () -> Bool
    ) async -> UUID? {
        var firstClone: UUID?
        var activeClone: UUID?
        for sourceSession in sourceSessions {
            guard isCurrent() else { return nil }
            func matchesSource(_ chat: ChatSession) -> Bool {
                chat.id == sourceSession.id && chat.workspaceID == sourceSession.workspaceID
                    && chat.composeTabID == sourceSession.composeTabID && chat.agentModeSessionID == sourceSession.agentModeSessionID
            }
            let fullSession: ChatSession
            if sourceSession.isListStub {
                guard let workspace = workspaceManager.activeWorkspace,
                      sourceSession.workspaceID == nil || sourceSession.workspaceID == workspace.id,
                      let loaded = try? await chatData.oracleSession(id: sourceSession.id, workspace: workspace),
                      isActiveChatWorkspace(workspace), matchesSource(loaded) else { continue }
                fullSession = loaded
            } else {
                fullSession = sourceSession
            }
            guard isCurrent() else { return nil }
            // Disk saves apply their own timestamp, so compare the list revision to the
            // captured list entry and the disk identity to its requested owner.
            guard sessions.contains(where: { matchesSource($0) && $0.savedAt == sourceSession.savedAt }) else { continue }

            let clonedID = UUID()

            // StoredMessage is a value type — copy directly.
            // Use the fully-loaded session's messages (StoredMessage) rather than
            // the live messageStore (AIChatMessage) since we're creating a ChatSession.
            var cloned = ChatSession(
                id: clonedID,
                workspaceID: fullSession.workspaceID,
                composeTabID: destTabID,
                // Handoff clones become destination-tab legacy history. Keeping source
                // Agent Mode ownership would hide them from the destination owner-filtered UI.
                agentModeSessionID: nil,
                agentModeRunID: nil,
                name: fullSession.name,
                savedAt: Date(),
                fileURL: nil,
                messages: fullSession.messages,
                selectedFilePaths: fullSession.selectedFilePaths,
                selectedPromptIDs: fullSession.selectedPromptIDs,
                preferredAIModel: fullSession.preferredAIModel,
                selectedChatPresetID: fullSession.selectedChatPresetID,
                oracleExecutionAuthority: fullSession.oracleExecutionAuthority
            )

            // Persist the clone and capture the file URL so the stub can resolve it later
            do {
                cloned = try await autosaveSession(cloned)
            } catch {
                print("[OracleVM] Warning: failed to persist cloned session \(clonedID): \(error)")
                continue
            }

            guard isCurrent() else { return nil }
            sessions.append(cloned.listStub())
            if firstClone == nil { firstClone = clonedID }
            if fullSession.id == activeID { activeClone = clonedID }
        }

        guard let selected = activeClone ?? firstClone, isCurrent() else { return nil }
        workspaceManager.setActiveChatSessionID(selected, forTabID: destTabID)
        refreshSessionLists()
        return selected
    }

    /// Forks the current chat session from the specified message ID.
    @MainActor
    @discardableResult
    func forkChatSession(from messageId: UUID, in sessionID: UUID) async -> UUID? {
        let generation = sessionSwitchGeneration
        guard isCurrentEditTarget(sessionID, generation: generation), let originalSession = currentSession,
              OracleHistoryAdmission.shared.activeTurn(for: sessionID)?.edit == nil else { return nil }

        // Find the index of the message to fork from
        let liveMessages = messageStore[originalSession.id] ?? messages
        guard let forkMessageIndex = liveMessages.firstIndex(where: { $0.id == messageId }) else {
            return nil
        }

        // Ensure the original session is saved before forking
        do {
            try await autosaveSession(originalSession)
        } catch {
            print("Warning: Failed to save original session before forking: \(error)")
            // Continue anyway, but log the warning
        }

        guard isCurrentEditTarget(sessionID, generation: generation) else { return nil }
        var newSession = makeFork(of: originalSession)
        newSession.messages = liveMessages.prefix(through: forkMessageIndex).map(Self.storedMessage)
        sessions.append(newSession)
        await switchToSession(newSession.id)
        guard isCurrentEditTarget(newSession.id, generation: generation + 1) else { return nil }
        autosaveChatHistory()
        return newSession.id
    }

    func makeFork(of originalSession: ChatSession) -> ChatSession {
        // Determine a unique name for the forked session
        // First, extract the base name by removing any existing fork indicators
        let baseName: String
        let existingForkMatch = originalSession.name.range(of: #" \(Forked(?: \d+)?\)$"#, options: .regularExpression)
        if let match = existingForkMatch {
            baseName = String(originalSession.name[..<match.lowerBound])
        } else {
            baseName = originalSession.name
        }

        // Find the highest fork count for this base name
        var maxForkCount = 0
        for session in sessions {
            if session.name == baseName {
                // Base name exists without fork indicator
                maxForkCount = max(maxForkCount, 0)
            } else if session.name.hasPrefix(baseName + " (Forked") {
                // Extract the fork count from the name
                if session.name == baseName + " (Forked)" {
                    maxForkCount = max(maxForkCount, 1)
                } else if let countMatch = session.name.range(of: #"\(Forked (\d+)\)$"#, options: .regularExpression) {
                    let countStr = session.name[countMatch].dropFirst("(Forked ".count).dropLast(")".count)
                    if let count = Int(countStr) {
                        maxForkCount = max(maxForkCount, count)
                    }
                }
            }
        }

        // Create the new name with the next fork count
        let nextForkCount = maxForkCount + 1
        let newName = nextForkCount == 1 ? "\(baseName) (Forked)" : "\(baseName) (Forked \(nextForkCount))"

        // Create the new forked session
        return ChatSession(
            id: UUID(), // New unique ID
            workspaceID: originalSession.workspaceID,
            composeTabID: originalSession.composeTabID,
            name: newName,
            savedAt: Date(), // Will be updated on save
            fileURL: nil, // New session, no file yet
            selectedFilePaths: originalSession.selectedFilePaths,
            selectedPromptIDs: originalSession.selectedPromptIDs, // Same as above
            preferredAIModel: originalSession.preferredAIModel,
            selectedChatPresetID: originalSession.selectedChatPresetID,
            oracleExecutionAuthority: originalSession.oracleExecutionAuthority
        )
    }

    private func invalidatePendingSessionSwitch() {
        guard sessionSwitchInProgressID != nil else { return }
        sessionSwitchGeneration += 1
        setSessionSwitchInProgressID(nil)
    }

    @MainActor
    func switchToSession(_ id: UUID, setActiveForTab: Bool = true) async {
        guard currentSessionID != id else {
            if sessionSwitchInProgressID != id { invalidatePendingSessionSwitch() }
            return
        }

        guard let existingSession = sessions.first(where: { $0.id == id }) else { return }

        sessionSwitchGeneration += 1
        let switchGeneration = sessionSwitchGeneration
        setSessionSwitchInProgressID(id)
        defer {
            if sessionSwitchGeneration == switchGeneration {
                setSessionSwitchInProgressID(nil)
            }
        }

        // Autosave – but *skip once* if this is the implicit blank chat that was
        // created right after a workspace switch.
        if skipAutosaveCurrentSessionOnce {
            skipAutosaveCurrentSessionOnce = false // consume the ticket
        } else {
            if let currentSessionID, !isSessionStreaming(currentSessionID) {
                autosaveChatHistory(for: currentSessionID)
            }
        }

        guard let targetTabID = await ensureTabForSession(existingSession),
              sessionSwitchGeneration == switchGeneration else { return }
        if setActiveForTab {
            workspaceManager.setActiveChatSessionID(id, forTabID: targetTabID)
        }

        if promptViewModel.activeComposeTabID != targetTabID {
            isSwitchingTabsForSession = true
            await promptViewModel.switchComposeTab(targetTabID, focusIntent: .preservesLiveText)
            isSwitchingTabsForSession = false
        }
        guard sessionSwitchGeneration == switchGeneration else { return }

        guard let assigned = sessions.first(where: { $0.id == id && $0.composeTabID == targetTabID }),
              let resolvedSession = await ensureSessionLoadedForBackground(assigned),
              sessionSwitchGeneration == switchGeneration else { return }

        currentSessionID = id
        setDisplayedSession(id)
        updateLatestTokenCounts()
        updateUpcomingInputTokenText()
        guard sessionSwitchGeneration == switchGeneration else { return }
        await workspaceManager.restoreChatSessionState(resolvedSession, restoreSelection: false)
        guard sessionSwitchGeneration == switchGeneration else { return }
        unloadNonCurrentSessions()
    }

    /// Selects a session by its short ID (e.g., "plan-ABC123")
    @MainActor
    func selectSession(byShortID shortID: String) {
        guard let session = sessions.first(where: { $0.shortID == shortID }) else { return }
        Task {
            await switchToSession(session.id)
        }
    }

    @MainActor
    func reloadCurrentSession() async {
        if let currentSessionID, isSessionStreaming(currentSessionID) {
            print("Cannot reload current session while AI streaming is in progress.")
            return
        }
        guard let session = currentSession else {
            print("No current session to reload.")
            return
        }

        if let fileURL = session.fileURL {
            await loadChatSession(from: fileURL)
        } else {
            dropMessagesSafely()
            await reloadSessionFromMemory(session)
        }
    }

    /// Recompute *all* prompt- vs. completion-token totals, divide by 1 000, and show "k" notation
    @MainActor
    func updateLatestTokenCounts() {
        // Cancel any in-flight calculation first
        latestTokenCountsTask?.cancel()

        // Snapshot the data we need on the main thread first
        let aiMessagesSnapshot = messages.filter { !$0.isUser }

        // Spawn the heavy work in background and keep a handle
        let task = Task.detached { [weak self] in
            guard let self else { return }

            // Filter only messages that already have counts
            let aiMessagesWithCounts = aiMessagesSnapshot.filter {
                $0.promptTokens != nil && $0.completionTokens != nil
            }

            // If nothing finalised yet – fallback quickly
            guard !aiMessagesWithCounts.isEmpty else {
                await MainActor.run {
                    self.setTokenDisplayText("")
                    // Clear handle – finished
                    self.latestTokenCountsTask = nil
                }
                return
            }

            // Sum tokens & costs
            let totalInput = aiMessagesWithCounts.reduce(0) { $0 + ($1.promptTokens ?? 0) }
            let totalOutput = aiMessagesWithCounts.reduce(0) { $0 + ($1.completionTokens ?? 0) }
            let totalCost = aiMessagesWithCounts.compactMap(\.cost).reduce(0, +)

            func fmt(_ n: Int) -> String {
                let k = Double(n) / 1000
                return k.truncatingRemainder(dividingBy: 1) == 0
                    ? String(format: "%.0f", k)
                    : String(format: "%.1f", k)
            }
            let display: String = {
                if totalCost > 0 {
                    let costStr = String(format: "%.3f", totalCost)
                    return "Total tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out | ~$\(costStr)"
                } else {
                    return "Total Tok: \(fmt(totalInput))k in | \(fmt(totalOutput))k out"
                }
            }()

            // Publish back on main thread
            await MainActor.run {
                self.setTokenDisplayText(display)
                // Clear handle – finished
                self.latestTokenCountsTask = nil
            }
        }
        latestTokenCountsTask = task
    }

    // MARK: - Message Cleanup Helpers

    @MainActor
    func clearMessagesGradually() {
        messageReaper.drain(&messages)
    }

    @MainActor
    func dropMessagesSafely() {
        isBatchLoadingMessages = true
        defer { isBatchLoadingMessages = false }
        let messageIds = Set(messages.map(\.id))
        clearMessagesGradually()
        for id in messageIds {
            if let sessionID = sessionIDByMessageId[id],
               streamingSessions.contains(sessionID)
            {
                continue
            }
        }
        // Reserve for upcoming load; avoids thrash on re-fill
        messages.reserveCapacity(512)
    }

    @MainActor
    func cleanupShadowHolders() {
        ephemeralState.clearAll()
    }

    @MainActor
    func unloadNonCurrentSessions() {
        guard let currentSessionID else { return }
        let pinnedSessions = Set(pinnedSessionRefCounts.keys)
        let recentSessions = Set(recentDisplayedSessionIDs.prefix(recentDisplayedSessionLimit))
        let finalizingSessions = Set(finalizingAIResponses.compactMap { sessionIDByMessageId[$0] })
        let protectedSessions = Set([currentSessionID])
            .union(streamingSessions)
            .union(pinnedSessions)
            .union(recentSessions)
            .union(finalizingSessions)

        for idx in sessions.indices {
            guard !protectedSessions.contains(sessions[idx].id) else { continue }
            // Only stub sessions that have a fileURL (so they can be reloaded)
            guard sessions[idx].fileURL != nil else { continue }
            // Skip sessions that are already stubs
            guard !sessions[idx].isListStub else { continue }

            sessions[idx] = sessions[idx].listStub()
        }

        for sessionID in messageStore.keys where !protectedSessions.contains(sessionID) {
            purgeSessionStorage(sessionID)
        }
    }

    // MARK: - Load/Save from Disk

    /// Loads the specified file (a ChatSession JSON) from disk, then updates in-memory.
    func loadChatSession(from fileURL: URL) async {
        do {
            let name = fileURL.deletingPathExtension().lastPathComponent
            guard let workspace = workspaceManager.activeWorkspace, name.hasPrefix("ChatSession-"),
                  let id = UUID(uuidString: String(name.dropFirst("ChatSession-".count))),
                  let session = try await chatData.oracleSession(id: id, workspace: workspace),
                  session.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == fileURL.standardizedFileURL.resolvingSymlinksInPath().path,
                  isActiveChatWorkspace(workspace)
            else { throw ChatSessionError.invalidFilename("Cannot reload a chat outside the active workspace.") }
            dropMessagesSafely()
            if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[idx] = session
            } else {
                sessions.append(session)
            }
            currentSessionID = session.id
            await reloadSessionFromMemory(session)
            unloadNonCurrentSessions()
            promptViewModel.MarkDirty()
        } catch {
            print("Error loading chat session: \(error)")
        }
    }

    @MainActor
    func reloadSessionFromMemory(
        _ session: ChatSession,
        contextBuilderScope: ContextBuilderOracleLaneScope? = nil
    ) async {
        guard contextBuilderScope?.isLive != false else { return }
        let shouldAffectDisplayed = session.id == currentSessionID
        if shouldAffectDisplayed, contextBuilderScope == nil {
            // Scoped background loads stage their replacement until the post-await guard, so
            // expiry during parsing cannot leave an empty displayed transcript or loading flag.
            isBatchLoadingMessages = true
            clearMessagesGradually()
        }

        // Stable sorting preserves saved order when legacy messages share a sequence index.
        let sortedMessages = session.messages.sorted { $0.sequenceIndex < $1.sequenceIndex }
        var parsedMessages = [AIChatMessage?](repeating: nil, count: sortedMessages.count)
        await withTaskGroup(of: (Int, AIChatMessage).self) { group in
            for (index, storedMessage) in sortedMessages.enumerated() {
                group.addTask {
                    (index, Self.parseSingleRawMessage(storedMessage))
                }
            }
            for await (index, message) in group {
                parsedMessages[index] = message
            }
        }

        guard contextBuilderScope?.isLive != false else { return }
        installSessionMessages(parsedMessages.compactMap(\.self), for: session.id, shouldAffectDisplayed: shouldAffectDisplayed)
        // Batch finished – re-enable token updates and do a single refresh
        if shouldAffectDisplayed {
            isBatchLoadingMessages = false
            updateLatestTokenCounts()
            updateUpcomingInputTokenText()
            await workspaceManager.restoreChatSessionState(session, restoreSelection: false)
        }

        // (updateUpcomingInputTokenText already called above)
    }

    func installSessionMessages(_ replacement: [AIChatMessage], for sessionID: UUID, shouldAffectDisplayed: Bool) {
        if let existing = messageStore[sessionID] {
            for message in existing {
                sessionIDByMessageId.removeValue(forKey: message.id)
            }
        }
        // A reload can change the model label even when the message count is unchanged.
        objectWillChange.send()
        ensureSessionStorage(sessionID)
        nextSequenceIndexBySession[sessionID] = (replacement.last?.sequenceIndex ?? -1) + 1
        messageStore[sessionID] = replacement
        for msg in replacement {
            registerMessage(msg.id, sessionID: sessionID)
        }

        if shouldAffectDisplayed {
            setCurrentQueryId(nil)
            setDisplayedSession(sessionID)
        } else if currentSessionID == sessionID {
            messages = replacement
        }

        transcriptChanges.send(sessionID)
    }

    /*
     @MainActor
     func refreshSavedHistoryList() {
         _ = chatHistoryManager.listSavedHistories()
     }
     */

    /// Return the exact committed session, including its file URL and any hydrated rows.
    /// If the session has no workspace assigned, fails.
    @discardableResult
    func autosaveSession(_ session: ChatSession, basedOn original: ChatSession? = nil, observed: ChatSession? = nil) async throws -> ChatSession {
        // Every app-managed Chat file save enters through this MainActor owner. Register
        // before hopping to storage so projection admission cannot race its submission.
        if let tabID = session.composeTabID {
            beginTabChatWork(for: tabID)
        }
        defer {
            if let tabID = session.composeTabID {
                endTabChatWork(for: tabID)
            }
        }
        // Must have a workspace
        guard let wsId = session.workspaceID,
              let ws = workspaceManager.workspaces.first(where: { $0.id == wsId })
        else {
            throw ChatSessionError.invalidFilename("Session is missing a valid workspaceID.")
        }

        let ticket = try OracleHistoryAdmission.shared.captureWrite(workspaceID: wsId, sessionID: session.id)
        guard OracleHistoryAdmission.shared.activeTurn(for: session.id)?.edit == nil else { throw CancellationError() }
        let turn = OracleHistoryAdmission.shared.physicalTurn(for: session.id, in: ws)
        let captured = observed ?? session
        let saved = try await chatData.saveChatSession(session, for: ws, basedOn: original ?? captured, observed: captured, turn: turn, writeTicket: ticket)
        if original == nil, let index = sessions.firstIndex(where: { $0.id == session.id && $0.savedAt == session.savedAt }) {
            var updated = sessions[index].isListStub ? saved.listStub() : saved
            updated.copyNameAndOwnership(from: sessions[index], changedSince: session)
            // Publish a staged tab move only if the catalog still has its original owner.
            if sessions[index].composeTabID == captured.composeTabID { updated.composeTabID = saved.composeTabID }
            sessions[index] = updated
        }
        return saved
    }

    // MARK: - Loading All Sessions

    /// Load all chat sessions from all known workspaces.
    /// (Used once at init, or if you want to refresh everything.)
    @MainActor
    func loadSessionsFromWorkspace() async {
        await handleWorkspaceSwitched(to: workspaceManager.activeWorkspace)
    }

    nonisolated static func storedMessage(_ msg: AIChatMessage) -> StoredMessage {
        StoredMessage(
            id: msg.id, isUser: msg.isUser, rawText: msg.content, timestamp: msg.timestamp, sequenceIndex: msg.sequenceIndex,
            allowedFilePaths: msg.allowedFilePaths.isEmpty ? nil : msg.allowedFilePaths,
            fileAttachments: msg.fileAttachments.isEmpty ? nil : msg.fileAttachments,
            promptTokens: msg.promptTokens, completionTokens: msg.completionTokens, cost: msg.cost, modelName: msg.modelName
        )
    }

    /// Reconcile even when no autosave was deferred. A later rename must see the winning transcript.
    func reconcileEditConflict(base: ChatSession, rows: [AIChatMessage], workspace: WorkspaceModel) async -> Bool {
        guard let winner = try? await chatData.oracleSession(id: base.id, workspace: workspace) else { return false }
        let conflict = await Task.detached { () -> (saved: [AIChatMessage], unsaved: [AIChatMessage])? in
            // A failed rename or a refreshed timestamp does not make older replies authoritative.
            guard winner.canContinueHistory(of: base, in: workspace), !winner.hasSameTranscript(as: base) else { return nil }
            let known = Dictionary(base.messages.map { ($0.id, $0.rawText) }, uniquingKeysWith: { first, _ in first })
            let incoming = Dictionary(winner.messages.map { ($0.id, $0.rawText) }, uniquingKeysWith: { first, _ in first })
            let unsaved = rows.filter { !$0.content.isEmpty && known[$0.id] != $0.content && incoming[$0.id] != $0.content }
            return (winner.messages.map(Self.parseSingleRawMessage), unsaved)
        }.value
        guard let conflict, let index = sessions.firstIndex(where: { $0.id == base.id }) else { return false }
        // Switching chats can evict the captured rows. Recovery is independent of replacing live UI.
        for row in conflict.unsaved {
            editor(for: row.id, in: base.id).begin(row.content)
        }
        guard messageStore[base.id] == rows else { return true }
        if sessions[index].name != base.name, sessions[index].name != winner.name {
            setSessionOperationError("Couldn’t rename “\(base.name)” to “\(sessions[index].name)” because the chat changed in another window. Review it and try again.")
        }
        sessions[index] = winner
        installSessionMessages(conflict.saved, for: base.id, shouldAffectDisplayed: currentSessionID == base.id)
        // Replacing the source must leave shared message IDs routed to the displayed fork.
        if let currentSessionID, currentSessionID != base.id, let current = messageStore[currentSessionID] {
            for message in current where sessionIDByMessageId[message.id] != currentSessionID {
                registerMessage(message.id, sessionID: currentSessionID)
            }
        }
        return true
    }

    // MARK: - Autosave

    func scheduleMetadataSave(for session: ChatSession, observed: ChatSession) {
        scheduleTrackedAutosave(for: session) { [weak self] previous in
            guard let self else { return nil }
            var proposal = previous?.committed ?? session
            proposal.copyNameAndOwnership(from: session, changedSince: observed)
            do {
                return try await autosaveSession(proposal, observed: previous?.committed ?? observed)
            } catch {
                setSessionOperationError("Couldn’t save changes to “\(session.name)”. Reopen the chat and try again.")
                return nil
            }
        }
    }

    @discardableResult
    func scheduleTrackedAutosave(
        for session: ChatSession,
        matching base: ChatSession? = nil,
        submittedControls: ChatSession? = nil,
        onInvalidation: @escaping () -> Void = {},
        operation: @escaping @MainActor (TrackedAutosave.Snapshot?) async -> ChatSession?
    ) -> Bool {
        // Reject stale snapshots at capture, even if the task wouldn't start until the edit releases its turn.
        guard let workspaceID = session.workspaceID,
              base != nil || OracleHistoryAdmission.shared.activeTurn(for: session.id)?.edit == nil,
              let ticket = try? OracleHistoryAdmission.shared.capture(workspaceID: workspaceID),
              OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: session.id, groupID: session.oracleGroupID) else { return false }
        let taskID = UUID()
        if let tabID = session.composeTabID {
            beginTabChatWork(for: tabID)
        }
        // A follow-up mutation may have been captured before the preceding write updated the catalog.
        let previous = autosaveTasksByWorkspaceID[workspaceID]?[session.id]?.task
        let task = Task<TrackedAutosave.Snapshot?, Never> { [weak self] in
            defer {
                if let tabID = session.composeTabID { OracleHistoryAdmission.shared.endTabWork(tabID) }
                self?.finishTrackedAutosave(workspaceID: workspaceID, sessionID: session.id, taskID: taskID)
            }
            let prior = await previous?.value
            guard OracleHistoryAdmission.shared.isCurrent(ticket, sessionID: session.id, groupID: session.oracleGroupID) else {
                onInvalidation()
                return nil
            }
            guard let saved = await operation(prior) else { return prior }
            return (saved, submittedControls ?? prior?.submittedControls)
        }
        autosaveTasksByWorkspaceID[workspaceID, default: [:]][session.id] = TrackedAutosave(id: taskID, task: task)
        return true
    }

    func drainTrackedAutosaves(for workspaceID: UUID, sessionID: UUID? = nil) async {
        while let tasks = autosaveTasksByWorkspaceID[workspaceID] {
            if let sessionID {
                guard let tracked = tasks[sessionID] else { return }
                _ = await tracked.task.value
            } else {
                for tracked in tasks.values {
                    _ = await tracked.task.value
                }
            }
        }
    }

    private func finishTrackedAutosave(workspaceID: UUID, sessionID: UUID, taskID: UUID) {
        guard autosaveTasksByWorkspaceID[workspaceID]?[sessionID]?.id == taskID else { return }
        autosaveTasksByWorkspaceID[workspaceID]?.removeValue(forKey: sessionID)
        if autosaveTasksByWorkspaceID[workspaceID]?.isEmpty == true {
            autosaveTasksByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    /// Update the current session’s data from in-memory `messages` & tasks, then save to disk.
    @MainActor
    func autosaveChatHistory(force: Bool = false) {
        guard let currentSessionID else { return }
        autosaveChatHistory(for: currentSessionID, force: force)
    }

    @MainActor
    func autosaveChatHistory(
        for sessionID: UUID,
        force: Bool = false,
        matching base: ChatSession? = nil,
        observed: ChatSession? = nil,
        controls: ChatSession? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard let session = sessions.first(where: { $0.id == sessionID }), let workspaceID = session.workspaceID,
              let liveMessages = messageStore[sessionID] ?? (sessionID == currentSessionID ? messages : nil)
        else {
            completion?(false)
            return
        }

        let isOracleControlled = oracleControlledResponseIDs.contains {
            sessionIDByMessageId[$0] == sessionID
        }
        let usesPromptSelections = !isOracleControlled && !workspaceManager.isPreparingForWindowClose && session.workspaceID == workspaceManager.activeWorkspaceID && Self.shouldUseLivePromptStateForAutosave(
            sessionID: sessionID,
            currentSessionID: currentSessionID,
            sessionComposeTabID: session.composeTabID,
            activeComposeTabID: promptViewModel.activeComposeTabID
        )
        var sessionCopy = session
        if let controls {
            sessionCopy.selectedFilePaths = controls.selectedFilePaths
            sessionCopy.selectedPromptIDs = controls.selectedPromptIDs
            sessionCopy.preferredAIModel = controls.preferredAIModel
            sessionCopy.selectedChatPresetID = controls.selectedChatPresetID
        } else if usesPromptSelections {
            sessionCopy.selectedFilePaths = promptViewModel.fileManager.selectedFiles.map(\.fullPath)
            sessionCopy.selectedPromptIDs = Array(promptViewModel.selectedPromptIDsForChat)
            sessionCopy.preferredAIModel = promptViewModel.preferredModel
            sessionCopy.selectedChatPresetID = promptViewModel.selectedChatPresetID
        }

        let displayed = usesPromptSelections && controls == nil && displayedControlBaseline?.composeTabID == session.composeTabID
            ? displayedControlBaseline : nil
        let liveBase = displayed ?? session
        if !force, sessionID == currentSessionID, !session.isListStub, deferredEditSaves[sessionID]?.controls == nil,
           autosaveTasksByWorkspaceID[workspaceID]?[sessionID] == nil,
           session.messages.count == liveMessages.count,
           session.messages.last?.id == liveMessages.last?.id,
           session.messages.last?.rawText == liveMessages.last?.content,
           (liveBase.preferredAIModel ?? "") == (sessionCopy.preferredAIModel ?? ""),
           liveBase.selectedChatPresetID == sessionCopy.selectedChatPresetID,
           Set(liveBase.selectedFilePaths) == Set(sessionCopy.selectedFilePaths),
           Set(liveBase.selectedPromptIDs) == Set(sessionCopy.selectedPromptIDs)
        {
            oracleViewModelDebugLog("autosaveChatHistory -> skipped (no meaningful changes)")
            completion?(true)
            return
        }

        if deferredEditSaves[sessionID] != nil {
            // Capture controls before the outgoing tab loses focus. A later rename only changes the name.
            if usesPromptSelections { deferredEditSaves[sessionID]?.controls = sessionCopy.listStub() }
            deferredEditSaves[sessionID]?.completions.append(completion)
            return
        }

        sessionCopy.messages = liveMessages.map(Self.storedMessage)
        // An empty live transcript after deleting the last row is not an unloaded stub.
        if !session.isListStub { sessionCopy.messageCount = nil }
        let captured = observed ?? session
        let generation = sessionSwitchGeneration

        let submitted = usesPromptSelections || controls != nil ? sessionCopy.listStub() : nil
        let scheduled = scheduleTrackedAutosave(
            for: sessionCopy, matching: base, submittedControls: submitted, onInvalidation: { completion?(false) }
        ) { [weak self] previous in
            guard let self else { return nil }
            let original = previous?.committed ?? captured
            do {
                var updated = sessionCopy
                if let base {
                    guard let workspaceID = base.workspaceID, let workspace = workspaceManager.workspace(withID: workspaceID) else { throw CancellationError() }
                    let ticket = try OracleHistoryAdmission.shared.captureWrite(workspaceID: workspaceID, sessionID: sessionID)
                    updated = try await chatData.saveOracleSession(sessionCopy, for: workspace, matching: base, writeTicket: ticket, requireCurrent: {})
                } else {
                    var intent = captured
                    if submitted != nil, let prior = previous?.submittedControls ?? displayed, prior.composeTabID == captured.composeTabID {
                        intent.observeSubmittedControls(prior)
                    }
                    updated = try await autosaveSession(sessionCopy, basedOn: original, observed: intent)
                }
                let committed = updated
                if let idx = sessions.firstIndex(where: { $0.id == sessionCopy.id }) {
                    // Keep only the active session loaded; list entries should be lightweight.
                    // Skip stubbing if a caller has pinned the session.
                    if sessionCopy.id != currentSessionID, !isSessionPinned(sessionCopy.id) {
                        updated = updated.listStub()
                    }
                    updated.copyNameAndOwnership(from: sessions[idx], changedSince: session)
                    sessions[idx] = updated
                    if usesPromptSelections, controls == nil, generation == sessionSwitchGeneration, sessionSwitchInProgressID == nil,
                       currentSessionID == sessionID, workspaceManager.activeWorkspaceID == workspaceID, !workspaceManager.isPreparingForWindowClose,
                       updated.composeTabID == session.composeTabID, promptViewModel.activeComposeTabID == updated.composeTabID
                    {
                        // Only chat prompts can be restored without replacing tab selection or applying preset settings.
                        if updated.selectedPromptIDs != sessionCopy.selectedPromptIDs,
                           promptViewModel.selectedPromptIDsForChat == Set(sessionCopy.selectedPromptIDs)
                        {
                            promptViewModel.restoreChatPromptSelectionFromSession(updated.selectedPromptIDs)
                        }
                        displayedControlBaseline = submitted
                        displayedControlBaseline?.selectedPromptIDs = updated.selectedPromptIDs
                    }
                }
                unloadNonCurrentSessions()
                workspaceManager.pollAndSaveState()
                completion?(true)
                return committed
            } catch {
                if case ChatDataError.transcriptChanged = error, let workspace = workspaceForOracleAdmission(session.workspaceID) {
                    _ = await reconcileEditConflict(base: original, rows: liveMessages, workspace: workspace)
                    setSessionOperationError("This chat was edited in another window. The older copy wasn’t saved.")
                } else if let base, let workspace = workspaceForOracleAdmission(base.workspaceID) {
                    #if DEBUG
                        await beforeDeferredEditReconciliationForTesting?()
                    #endif
                    _ = await reconcileEditConflict(base: base, rows: liveMessages, workspace: workspace)
                }
                print("Autosave failed: \(error)")
                completion?(false)
                return nil
            }
        }
        if !scheduled { completion?(false) }
    }
}
