import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

struct AgentUnavailableTabClose {
    let target: AgentUnavailableTabRemovalTarget
    let chatProof: ChatDataService.SavedChatAbsenceProof
}

struct AgentUnavailableTabRemovalTarget: Equatable {
    let archiving: Bool
    let carrier: ComposeTabState
    let attempt: AgentPersistedLoadAttempt
    let origin: AgentMissingPayloadOrigin
    let activationGeneration: Int
}

@MainActor
extension AgentModeViewModel {
    enum SidebarDeleteAdmission {
        case ordinary
        case missing(TabSession)
        case refused(String)
    }

    private static func w25_sameWorkspaceStorage(_ lhs: WorkspaceModel, _ rhs: WorkspaceModel) -> Bool {
        lhs.id == rhs.id && WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: lhs, root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL == WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: rhs, root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL
    }

    private func w25_hasOtherWindowClaim(
        carrier: ComposeTabState,
        workspace: WorkspaceModel
    ) -> Bool {
        WindowStatesManager.shared.allWindows.contains { window in
            guard window.windowID != windowID else { return false }
            if window.promptManager.hasActiveContextBuilderWorkForTab?(carrier.id) == true
                || !window.oracleViewModel.confirmsNoResidentChat(for: carrier, workspaceID: workspace.id)
            {
                return true
            }
            guard let other = window.workspaceManager.activeWorkspace,
                  Self.w25_sameWorkspaceStorage(other, workspace)
            else { return false }
            return window.workspaceManager.modelRoutingTab(workspaceID: workspace.id, tabID: carrier.id) != nil
        }
    }

    /// Explicit deletion only: point-read untouched saved payloads without materializing healthy
    /// runtimes. Only a missing candidate goes through the qualified restoration attempt.
    func prepareSidebarDeleteSession(tabID: UUID, sessionID: UUID, workspace: WorkspaceModel) async -> SidebarDeleteAdmission {
        let changed = "The requested chat changed before removal."
        let unavailable = "This session could not be restored. Retry loading it or create a new session; its saved data has not been replaced."
        func contextIsCurrent() -> Bool {
            guard !Task.isCancelled, !isAwaitingWorkspaceAdoption,
                  let current = workspaceManager?.activeWorkspace,
                  current.id == workspace.id, Self.w25_sameWorkspaceStorage(current, workspace),
                  workspaceManager?.composeTab(with: tabID)?.activeAgentSessionID == sessionID
            else { return false }
            return true
        }
        guard contextIsCurrent() else { return .refused(changed) }
        let resident = sessions[tabID]
        let hasNotStartedRecord = if case .notStarted? = transcriptRestoration.record(for: tabID)?.phase {
            true
        } else {
            false
        }
        let residentStatus = await runtimeHost.w25_inspectSidebarDeleteResident(
            tabID: tabID,
            sessionID: sessionID,
            hasNotStartedRecord: hasNotStartedRecord,
            hasProducer: transcriptRestoration.producer(for: tabID) != nil
        )
        guard contextIsCurrent() else { return .refused(changed) }
        switch residentStatus {
        case .absent, .needsDiskCheck:
            break
        case .ordinary:
            return .ordinary
        case .missing:
            guard let resident = sessions[tabID] else { return .refused(changed) }
            return .missing(resident)
        case let .refused(message):
            return .refused(message)
        }
        let saved: AgentSession?
        do {
            saved = try await AgentSessionDataService.shared.readSavedConversation(id: sessionID, for: workspace)
        } catch {
            return .refused(unavailable)
        }
        guard contextIsCurrent(), sessions[tabID] === resident else { return .refused(changed) }
        if resident != nil {
            let recheckNotStarted = if case .notStarted? = transcriptRestoration.record(for: tabID)?.phase {
                true
            } else {
                false
            }
            let recheckStatus = await runtimeHost.w25_inspectSidebarDeleteResident(
                tabID: tabID,
                sessionID: sessionID,
                hasNotStartedRecord: recheckNotStarted,
                hasProducer: transcriptRestoration.producer(for: tabID) != nil
            )
            guard case .needsDiskCheck = recheckStatus else { return .refused(changed) }
        }
        // A valid payload stays on the established ordinary preflight, including clean replicas
        // and prepared owners. Do not hydrate it merely to classify a delete command.
        if saved != nil {
            return .ordinary
        }
        if let owners = preparedSessionRuntimes,
           await runtimeHost.w25_hasPreparedRuntime(owners, sessionID: sessionID)
        {
            return .refused(unavailable)
        }
        let loaded = await ensureSessionReady(tabID: tabID)
        guard contextIsCurrent(), sessions[tabID] === loaded else { return .refused(changed) }
        switch await runtimeHost.w25_classifyLoadedSidebarDeleteSession(tabID: tabID, sessionID: sessionID) {
        case .ordinary:
            return .ordinary
        case .missing:
            return .missing(loaded)
        case let .refused(message):
            return .refused(message)
        }
    }

    /// Tab-ID recovery entry point decoupled from live `AgentTabSession` references in views.
    func prepareUnavailableTabClose(tabID: UUID, retry: AgentTranscriptRetryTarget? = nil) async -> AgentUnavailableTabClose? {
        guard let session = sessions[tabID] else { return nil }
        return await prepareUnavailableTabClose(for: session, retry: retry)
    }

    /// Only the interactive recovery action may offer an archive instead of removal.
    /// Sidebar deletion and bulk operations still require absence of all Chat history.
    func prepareUnavailableTabClose(for session: TabSession, retry: AgentTranscriptRetryTarget? = nil) async -> AgentUnavailableTabClose? {
        guard let tabID = w25_tabID(for: session),
              let workspace = workspaceManager?.activeWorkspace,
              currentTabID == tabID,
              let candidate = await captureUnavailableTabRemovalAsync(tabID: tabID, session: session, archiving: true)
        else { return nil }
        if let retry {
            guard retry.attemptID == candidate.attempt.attemptID,
                  retry.target == transcriptPaneInput(tabID: tabID, session: session).target
            else { return nil }
        }
        guard let proof = await ChatDataService.savedChatAbsenceProof(workspace: workspace),
              !Task.isCancelled, currentTabID == tabID,
              await captureUnavailableTabRemovalAsync(tabID: tabID, session: session, archiving: true) == candidate,
              ChatDataService.isSavedChatAbsenceProofCurrent(proof, workspace: workspace)
        else { return nil }
        guard let target = proof.containsChat(for: candidate.carrier)
            ? candidate
            : await captureUnavailableTabRemovalAsync(tabID: tabID, session: session, archiving: false)
        else { return nil }
        return .init(target: target, chatProof: proof)
    }

    private func captureUnavailableTabRemovalAsync(
        tabID: UUID,
        session: TabSession,
        archiving: Bool
    ) async -> AgentUnavailableTabRemovalTarget? {
        guard let candidate = captureUnavailableTabRemoval(for: session, archiving: archiving),
              let workspace = workspaceManager?.activeWorkspace
        else { return nil }
        let document = workspaceManager?.qualifiedUnavailableTabDocument(for: workspace)
        let hasRecordMatchingAttempt = transcriptRestoration.record(for: tabID)?.attempt == candidate.attempt
        let hasProducer = transcriptRestoration.producer(for: tabID) != nil
        let runtimeOK = await runtimeHost.w25_verifyUnavailableTabRuntime(
            tabID: tabID,
            workspace: workspace,
            document: document,
            attempt: candidate.attempt,
            origin: candidate.origin,
            hasRecordMatchingAttempt: hasRecordMatchingAttempt,
            hasProducer: hasProducer
        )
        guard runtimeOK,
              captureUnavailableTabRemoval(for: session, archiving: archiving) == candidate
        else { return nil }
        return candidate
    }

    func captureUnavailableTabRemoval(for session: TabSession, archiving: Bool = false) -> AgentUnavailableTabRemovalTarget? {
        guard let tabID = w25_tabID(for: session),
              let manager = workspaceManager, let promptManager,
              let workspace = manager.activeWorkspace,
              !manager.isSwitchingWorkspace, !hasPreparedForWindowClose,
              currentTabID == workspace.activeComposeTabID,
              promptManager.activeComposeTabID == workspace.activeComposeTabID,
              sessions[tabID] === session,
              let carrier = manager.modelRoutingTab(workspaceID: workspace.id, tabID: tabID),
              !promptManager.dirtyTabIDs.contains(tabID),
              currentTabID != tabID || promptManager.promptText.isEmpty,
              carrier.promptText.isEmpty,
              let oracleViewModel,
              oracleViewModel.canDetachChatTab(carrier, workspaceID: workspace.id, archiving: archiving),
              let record = transcriptRestoration.record(for: tabID),
              case let .settled(attempt, .missingPayload) = record.phase,
              attempt.scope == transcriptPresentationScope(for: session),
              let origin = record.missingOrigin, carrier.activeAgentSessionID == origin.writer.sessionID,
              unavailableTabRuntimeSnapshotIsCurrent(tabID: tabID, session: session, attempt: attempt, origin: origin, workspace: workspace)
        else { return nil }

        guard !w25_hasOtherWindowClaim(carrier: carrier, workspace: workspace) else { return nil }
        return .init(archiving: archiving, carrier: carrier, attempt: attempt, origin: origin, activationGeneration: sessionActivationGeneration)
    }

    private func unavailableTabRuntimeSnapshotIsCurrent(
        tabID: UUID,
        session: TabSession,
        attempt: AgentPersistedLoadAttempt,
        origin: AgentMissingPayloadOrigin,
        workspace: WorkspaceModel
    ) -> Bool {
        guard sessions[tabID] === session,
              let snapshot = w25_liveTabSnapshot(for: tabID, session: session),
              snapshot.terminalFailure == .missingPayload,
              snapshot.persistentBinding == origin.writer.restoration.bindingIdentity,
              snapshot.bindingTransitionGeneration == origin.writer.restoration.bindingTransitionGeneration,
              transcriptRestoration.record(for: tabID)?.attempt == attempt,
              snapshot.sourceItemsRevision == attempt.sourceItemsRevision,
              let document = workspaceManager?.qualifiedUnavailableTabDocument(for: workspace),
              AgentMissingPayloadOrigin(writer: origin.writer, workspace: workspace, document: document) == origin,
              !snapshot.bindingTransitionInProgress,
              !snapshot.isMCPControlled,
              !snapshot.runState.isActive,
              snapshot.worktreeBindings.isEmpty,
              !snapshot.isDirty,
              snapshot.draftText.isEmpty,
              tabDraftText[tabID]?.isEmpty != false,
              runtimeHost.w25CachedDraftText(for: tabID).isEmpty,
              snapshot.pendingUserTurnState.attachments.isEmpty,
              snapshot.pendingUserTurnState.taggedFileAttachments.isEmpty,
              !saveInFlightSessionIDs.contains(origin.writer.sessionID),
              !snapshot.hasPersistedLoadTask,
              transcriptRestoration.producer(for: tabID) == nil
        else { return false }
        return true
    }

    func removeUnavailableTab(
        _ target: AgentUnavailableTabRemovalTarget,
        savedChatProof: ChatDataService.SavedChatAbsenceProof? = nil,
        isMutationContextCurrent: @escaping @MainActor () -> Bool = { true },
        onProjectionRemovalCommitted: PromptViewModel.ComposeTabsProjectionRemovalCallback? = nil
    ) async -> PromptViewModel.UnavailableTabRemovalOutcome {
        let tabID = target.carrier.id
        let workspaceID = target.origin.writer.workspaceID
        guard let session = sessions[tabID], let promptManager,
              let workspace = workspaceManager?.activeWorkspace, workspace.id == workspaceID,
              let membership = await runtimeHost.w25_membershipIdentity(forTabID: tabID)
        else { return .refused }
        let runtimeVerified = await runtimeHost.w25_verifyUnavailableTabRuntime(
            tabID: tabID,
            workspace: workspace,
            document: workspaceManager?.qualifiedUnavailableTabDocument(for: workspace),
            attempt: target.attempt,
            origin: target.origin,
            hasRecordMatchingAttempt: transcriptRestoration.record(for: tabID)?.attempt == target.attempt,
            hasProducer: transcriptRestoration.producer(for: tabID) != nil
        )
        guard runtimeVerified else { return .refused }
        let proof: ChatDataService.SavedChatAbsenceProof? = if let savedChatProof,
                                                               ChatDataService.isSavedChatAbsenceProofCurrent(savedChatProof, workspace: workspace)
        {
            savedChatProof
        } else {
            await ChatDataService.savedChatAbsenceProof(workspace: workspace)
        }
        guard let proof, isMutationContextCurrent() else { return .refused }
        return await promptManager.removeUnavailableComposeTab(
            target.carrier, workspaceID: workspaceID, archiving: target.archiving,
            isMutationContextCurrent: isMutationContextCurrent,
            onProjectionRemovalCommitted: onProjectionRemovalCommitted,
            validate: {
                // Deliver will-change before the final admission check, not after carrier commit.
                self.objectWillChange.send()
                guard self.captureUnavailableTabRemoval(for: session, archiving: target.archiving) == target,
                      let workspace = self.workspaceManager?.activeWorkspace
                else { return false }
                let location = WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
                return proof.containsChat(for: target.carrier) == target.archiving
                    && ChatDataService.isSavedChatAbsenceProofCurrent(proof, workspace: workspace)
                    && AgentSessionDataService.shared.confirmsMissingSavedConversation(
                        id: target.origin.writer.sessionID, location: location
                    )
            },
            detach: {
                await self.performUnavailableTabDetachment(
                    tabID: tabID,
                    workspaceID: workspaceID,
                    session: session,
                    target: target,
                    membership: membership
                )
            }
        )
    }

    private func performUnavailableTabDetachment(
        tabID: UUID,
        workspaceID: UUID,
        session: TabSession,
        target: AgentUnavailableTabRemovalTarget,
        membership: AgentSessionRuntimeStore.MembershipIdentity
    ) async -> Bool {
        guard sessions[tabID] === session else { return true }
        if let cachedSnapshot = w25_tabSessionSnapshotsByTabID[tabID] {
            guard cachedSnapshot.persistentBinding == target.origin.writer.restoration.bindingIdentity,
                  cachedSnapshot.bindingTransitionGeneration == target.origin.writer.restoration.bindingTransitionGeneration
            else { return false }
        }
        if let snapshot = w25_liveTabSnapshot(for: tabID, session: session) {
            guard snapshot.persistentBinding == target.origin.writer.restoration.bindingIdentity,
                  snapshot.bindingTransitionGeneration == target.origin.writer.restoration.bindingTransitionGeneration
            else { return false }
        }
        let workspace = workspaceManager?.composeTabCarrierWorkspace(workspaceID: workspaceID)?.workspace
        if let workspace {
            guard !workspace.composeTabs.contains(where: { $0.id == tabID }),
                  workspace.stashedTabs.filter({ $0.tab.id == tabID }).map(\.tab) == (target.archiving ? [target.carrier] : [])
            else { return false }
        }
        guard await runtimeHost.w25_detachUnavailableSession(
            tabID: tabID,
            membership: membership,
            expectedRestoration: target.origin.writer.restoration,
            archiving: target.archiving,
            workspaceID: workspaceID
        ) else { return false }
        // The host's notification can clear the mirror before this resumes. Finish cleanup
        // for the original tab, but leave any replacement session or restoration alone.
        if let current = sessions[tabID], current !== session { return true }
        if let attempt = transcriptRestoration.record(for: tabID)?.attempt, attempt != target.attempt { return false }
        transcriptRestoration.removeTab(tabID)
        detachUnavailableRuntimeSession(tabID: tabID, original: session)
        if sessions[tabID] == nil {
            removePendingUIRefresh(for: tabID)
            tabDraftText.removeValue(forKey: tabID)
        }
        return sessions[tabID] !== session
    }
}
