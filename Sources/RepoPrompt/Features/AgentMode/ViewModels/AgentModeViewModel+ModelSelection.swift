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

@MainActor
extension AgentModeViewModel {
    /// Current tab ID from promptManager
    var currentTabID: UUID? {
        #if DEBUG
            if let test_currentTabIDOverride {
                return test_currentTabIDOverride
            }
        #endif
        return promptManager?.activeComposeTabID
    }

    #if DEBUG
        @discardableResult
        func debugBeginSidebarDeleteRequest(tabID: UUID, source: String, reason: String? = nil) -> UUID {
            let sessionID = boundSessionID(for: tabID)
            let wasRunning = tabsWithActiveAgentRun.contains(tabID)
            return perfRecorder.beginSidebarDelete(
                AgentPerfSidebarDeleteBeginContext(
                    tabID: tabID,
                    sessionID: sessionID,
                    source: source,
                    reason: reason,
                    wasCurrentTab: currentTabID == tabID,
                    wasRunning: wasRunning,
                    isMCPControlled: mcpControlledTabIDs.contains(tabID)
                )
            )
        }
    #endif

    var sidebarContentFingerprintTabs: [ComposeTabState] {
        promptManager?.currentComposeTabs ?? workspaceManager?.activeWorkspace?.composeTabs ?? []
    }

    /// Active session for the current tab
    var activeSession: TabSession? {
        guard let tabID = currentTabID else { return nil }
        return sessions[tabID]
    }

    func scopedActiveTranscriptPresentation(for tabID: UUID?) -> AgentTranscriptPresentationSnapshot {
        guard let tabID,
              activeTranscriptPresentation.tabID == tabID
        else {
            return loadingTranscriptPresentationSnapshot(tabID: tabID, revision: 0)
        }
        return activeTranscriptPresentation
    }

    @MainActor
    func rawToolResultPayloadForRendering(tabID: UUID?, itemID: UUID) -> String? {
        let resolvedTabID = tabID
            ?? activeTranscriptPresentation.tabID
            ?? currentTabID
        guard let resolvedTabID else { return nil }
        return runtimeHost.w25_cachedRawToolResultPayload(
            tabID: resolvedTabID,
            itemID: itemID
        )
    }

    func isActiveTranscriptPresentationHydrated(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return activeTranscriptPresentation.tabID == tabID
            && activeTranscriptPresentation.bindingsHydrated
    }

    func activeTranscriptPresentationRevision(for tabID: UUID?) -> Int {
        guard let tabID,
              activeTranscriptPresentation.tabID == tabID
        else {
            return 0
        }
        return activeTranscriptPresentation.revision
    }

    var activeTranscriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot {
        currentTabID.flatMap { runtimeHost.w25_cachedTabSnapshot(for: $0)?.transcriptAnalyticsSnapshot }
            ?? .init(selectedAgent: selectedAgent)
    }

    func modelOptions(
        for agentKind: AgentProviderKind,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption] {
        guard AgentModelCatalog.isAgentAvailable(agentKind, availability: agentAvailabilityContext) else { return [] }
        return W25CodexModelCatalogProjection.modelOptions(
            for: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
    }

    func selectModel(rawModel: String) {
        if rawModel == selectedModelRaw, selectedAgent.usesClaudeTooling,
           let session = activeSession, canSelectModel(rawModel, for: session),
           let effort = ClaudeModelSpecifier(raw: rawModel).explicitEffortLevel
        {
            setClaudeEffortLevel(effort)
        }
        selectedModelRaw = rawModel
    }

    func canMutateCursorComposerModel(expectedSession: TabSession?, expectedTabID: UUID?) -> Bool {
        guard let expectedSession,
              let expectedTabID,
              currentTabID == expectedTabID,
              !isMCPControlled(tabID: expectedTabID),
              let snapshot = runtimeHost.w25_cachedTabSnapshot(for: expectedTabID),
              snapshot.sessionObjectID == ObjectIdentifier(expectedSession),
              snapshot.canMutateCursorComposerModel
        else { return false }
        return canSelectAgentInCurrentChat(.cursor)
    }

    func selectACPModelParameter(
        _ target: ACPModelParameterSelection,
        openCodeDiscoveryKey: OpenCodeACPModelParameterKey? = nil
    ) {
        guard let providerID = selectedAgent.acpProviderID,
              providerID == target.providerID,
              let tabID = currentTabID,
              let session = sessions[tabID],
              let owner = modelSelectionOwner(for: tabID)
        else { return }

        // OpenCode selections must carry a live demand-scoped observation: the click is valid
        // only against the exact (workspace, model) the displayed metadata came from. A missing
        // or mismatched key rejects (never retargets). Cursor uses its static catalogue and
        // needs no such authority.
        let openCodeParameters: OpenCodeACPModelParameterSnapshot?
        let resolvedWorkspacePath: String?
        if providerID == .openCode {
            let observation = openCodeModelParameterObservation
            guard let openCodeDiscoveryKey,
                  let currentObservation = observation,
                  openCodeDiscoveryKey == currentObservation.key,
                  // The click is valid only against the authority derived by the SAME single
                  // operation the projection used. A resolution that now fails returns nil and
                  // rejects; a resolved key (which may legitimately hold workspacePath: nil)
                  // must match the observation's key exactly.
                  openCodeDiscoveryKey == openCodeParameterDiscoveryKey(session: session, modelRaw: selectedModelRaw)
            else { return }
            openCodeParameters = currentObservation
            resolvedWorkspacePath = currentObservation.key.workspacePath
        } else {
            openCodeParameters = nil
            resolvedWorkspacePath = (try? effectiveWorkspacePath(for: session)) ?? workspacePathProvider()
        }

        let agent = selectedAgent
        let modelRaw = selectedModelRaw
        let controlled = isMCPControlled(tabID: tabID)
        enqueueSettingChange { [weak self] host in
            let applied = await host.w25_selectACPModelParameter(
                target,
                owner: owner,
                selectedAgent: agent,
                selectedModelRaw: modelRaw,
                isMCPControlled: controlled,
                workspacePath: resolvedWorkspacePath,
                openCodeParameters: openCodeParameters
            )
            guard let self, runtimeHost === host, applied else { return }
            syncComposerUIState()
            syncRunInteractionUIState()
        }
    }

    func clearCursorModelParameter(_ identity: ACPModelParameterIdentity) {
        guard let owner = modelSelectionOwner(for: currentTabID) else { return }
        let agent = selectedAgent
        let modelRaw = selectedModelRaw
        let controlled = isMCPControlled(tabID: owner.tabID)
        enqueueSettingChange { [weak self] host in
            guard let result = await host.w25_clearCursorModelParameter(
                identity,
                owner: owner,
                selectedAgent: agent,
                selectedModelRaw: modelRaw,
                isMCPControlled: controlled
            ), let self, runtimeHost === host else { return }
            if let clearedModel = result.clearedModel {
                // Removing an override is not a new model selection. Preserve the same base model
                // even if connectivity changed while this menu was open.
                if currentTabID == owner.tabID {
                    isRestoringState = true
                    selectedModelRaw = clearedModel
                    isRestoringState = false
                }
                persistLastUsedModelIfNeeded(agent: .cursor, modelRaw: clearedModel)
            }
            syncComposerUIState()
            syncRunInteractionUIState()
        }
    }

    /// Persist the last-used model for a given agent to UserDefaults.
    private static func persistModelForAgent(agentRaw: String, modelRaw: String) {
        var dict = lastUsedModels()
        dict[agentRaw] = modelRaw
        UserDefaults.standard.set(dict, forKey: lastUsedModelsByAgentKey)
    }

    nonisolated static func lastUsedModels(defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: lastUsedModelsByAgentKey) as? [String: String] ?? [:]
    }

    private static func lastUsedModelRaw(forAgentRaw agentRaw: String) -> String? {
        lastUsedModels()[agentRaw]
    }

    func remoteDefaultSelection(
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) -> AgentSessionResolvedConfiguration {
        let savedAgentRaw = UserDefaults.standard.string(forKey: Self.lastUsedAgentKey)
        let savedModelRaw = savedAgentRaw.flatMap { Self.lastUsedModelRaw(forAgentRaw: $0) }
        let normalized = normalizedSelection(agentRaw: savedAgentRaw, modelRaw: savedModelRaw)
        let discoveryAgent = discoveryAgents?[normalized.agent] ?? remoteSelectableDiscoveryAgent(for: normalized.agent)
        let discoveryModel = discoveryAgent.flatMap {
            Self.discoveryModel(matching: normalized.modelRaw, in: $0)
        }
        let preferredEffort = normalized.agent == .codexExec
            ? CodexAgentToolPreferences.lastUsedReasoningEffort(forModelRaw: normalized.modelRaw)?.rawValue
            : nil
        return AgentSessionResolvedConfiguration(
            agentRaw: normalized.agent.rawValue,
            modelRaw: discoveryModel?.id ?? normalized.modelRaw,
            reasoningEffortRaw: discoveryModel.flatMap {
                try? Self.resolveRemoteReasoningEffort(for: $0, agent: normalized.agent, currentEffort: preferredEffort)
            }
        )
    }

    /// Read the defaults used by a fresh window without borrowing a historical foreground tab.
    /// Catalog inputs may come from a donor, but this function never changes its selection.
    nonisolated static func freshComposerSelection(
        defaults: UserDefaults = .standard,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        preferredAgent: AgentProviderKind? = nil
    ) -> AgentModelCatalog.NormalizedAgentSelection {
        let agent = preferredAgent?.rawValue ?? defaults.string(forKey: lastUsedAgentKey) ?? AgentProviderKind.claudeCode.rawValue
        return AgentModelCatalog.normalizeSelection(
            agentRaw: agent, modelRaw: lastUsedModels(defaults: defaults)[agent], availability: availability,
            codexDynamicModels: codexDynamicModels, preserveUnavailableAgent: true
        )
    }

    func restoreLastUsedAgentSelectionIfNeeded() {
        guard let savedAgentRaw = UserDefaults.standard.string(forKey: Self.lastUsedAgentKey) else { return }
        let savedModelRaw = Self.lastUsedModelRaw(forAgentRaw: savedAgentRaw)
        let normalized = normalizedSelection(
            agentRaw: savedAgentRaw,
            modelRaw: savedModelRaw,
            preserveUnavailableAgent: true
        )
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        isRestoringState = false
    }

    func persistLastUsedModelIfNeeded(agent: AgentProviderKind, modelRaw: String) {
        guard usesProductionAgentDefaultsAndModelPolling else { return }
        guard shouldPersistLastUsedModel(agent: agent, modelRaw: modelRaw) else { return }
        Self.persistModelForAgent(agentRaw: agent.rawValue, modelRaw: modelRaw)
    }

    private func shouldPersistLastUsedModel(agent: AgentProviderKind, modelRaw: String) -> Bool {
        true
    }

    func selectReasoningEffort(_ effort: CodexReasoningEffort?) {
        selectedReasoningEffortRaw = effort?.rawValue
    }

    func reasoningEffortOptionsForCurrentSelection() -> [CodexReasoningEffort] {
        W25CodexModelCatalogProjection.reasoningEffortOptions(
            forModelRaw: selectedModelRaw,
            agentKind: selectedAgent,
            precomputedOptions: cachedCollapsedCodexOptions.isEmpty ? nil : cachedCollapsedCodexOptions
        )
    }

    func updateCodexDynamicModels(_ models: [CodexAppServerClient.RemoteModel]) {
        if codexDynamicModels != models {
            codexDynamicModels = models
            // Rebuild the collapsed option cache eagerly (off the render path) so
            // that reasoningEffortOptionsForCurrentSelection() is cheap in SwiftUI bodies.
            cachedCollapsedCodexOptions = W25CodexModelCatalogProjection.modelOptions(
                for: .codexExec,
                codexDynamicModels: models
            )
            syncComposerUIState()
        }
        // Note: Registry updates are owned exclusively by CodexModelPollingService.
        // Do NOT call AgentModelCatalogRuntime.shared.codexRegistry.updateLiveModels() here.
    }

    func applyCodexSelectionToBindings(modelRaw: String, reasoningEffortRaw: String?) {
        let wasRestoring = isRestoringState
        isRestoringState = true
        selectedModelRaw = modelRaw
        selectedReasoningEffortRaw = reasoningEffortRaw
        isRestoringState = wasRestoring
        syncComposerUIState()
    }

    func setAgentRunActive(_ tabID: UUID, isActive: Bool) {
        let host = runtimeHost
        Task { @MainActor [weak self] in
            let startedAt = await host.w25_applyRunActivity(tabID: tabID, isActive: isActive)
            guard let self, runtimeHost === host else { return }
            publishAgentRunActivity(tabID: tabID, startedAt: startedAt, isActive: isActive)
        }
    }

    private func publishAgentRunActivity(tabID: UUID, startedAt: Date?, isActive: Bool) {
        if isActive {
            tabsWithActiveAgentRun.insert(tabID)
            // A new/resumed run clears any stale "completed in background"
            // badge the user hasn't acknowledged yet. The run-state transition
            // observer also handles this on .running, but some provider paths
            // call setAgentRunActive(true) before session.runState has been
            // observed by the sidebar — clearing here keeps the two in sync.
            acknowledgeSidebarRunAttention(tabID: tabID)
        } else {
            tabsWithActiveAgentRun.remove(tabID)
            // Intentionally do NOT clear/mark attention here. Provider paths
            // sometimes call setAgentRunActive(false) before session.runState
            // has been mutated to its terminal/waiting value — detection must
            // happen from the run-state transition observer instead, which
            // runs when the new runState is actually visible on the session.
        }
        publishActiveAgentRunStartedAt(for: tabID, startedAt: startedAt)
        syncComposerUIState()
    }

    /// Applies run-activity projection only to the exact supplied session.
    /// A recycled tab identifier must not let a predecessor update its successor.
    func setAgentRunActive(_ session: TabSession, isActive: Bool) {
        let host = runtimeHost
        Task { @MainActor [weak self] in
            let result = await host.w25_applyRunActivityForExactSession(session, isActive: isActive)
            guard let self, runtimeHost === host, result.isCurrentSlot else { return }
            publishAgentRunActivity(tabID: result.tabID, startedAt: result.startedAt, isActive: isActive)
        }
    }

    /// `showsReturnedText` repeats, for the tab on screen, what came back to its chat before the window was attached.
    func synchronizeRunPresentationAttachments(previous: [UUID: TabSession], showsReturnedText: Bool = false) {
        w25_syncPresentationWindowState()
        let host = runtimeHost
        let previousObjectIDs = previous.mapValues(ObjectIdentifier.init)
        let canAttach = !hasPreparedForWindowClose && !hasDetachedClosingPresentation
        let callbacks = makeRunPresentationCallbacks(host: host, workspaceOwner: sessionIndexOwner)
        Task { @MainActor [weak self] in
            let updated = await host.w25_synchronizeRunPresentationAttachments(
                previousSessionObjectIDs: previousObjectIDs,
                canAttach: canAttach,
                callbacks: callbacks
            )
            guard let self, runtimeHost === host else { return }
            runPresentationAttachments = updated
            guard showsReturnedText, let tabID = currentTabID, let event = await host.w25UnseenReturn(tabID: tabID),
                  runtimeHost === host, currentTabID == tabID else { return }
            publishDraftRestoration(event)
        }
    }

    func synchronizeRunPresentationAttachmentsAsync(previous: [UUID: TabSession]) async {
        w25_syncPresentationWindowState()
        let host = runtimeHost
        let previousObjectIDs = previous.mapValues(ObjectIdentifier.init)
        let canAttach = !hasPreparedForWindowClose && !hasDetachedClosingPresentation
        let callbacks = makeRunPresentationCallbacks(host: host, workspaceOwner: sessionIndexOwner)
        let updated = await host.w25_synchronizeRunPresentationAttachments(
            previousSessionObjectIDs: previousObjectIDs,
            canAttach: canAttach,
            callbacks: callbacks
        )
        guard runtimeHost === host else { return }
        runPresentationAttachments = updated
    }

    /// A managed lane or saved writer can be installed directly in the host between
    /// workspace adoptions. Only a local visit to its own carrier may pick it up.
    func attachSelectedHostWriterIfNeeded(_ session: TabSession) {
        w25_syncPresentationWindowState()
        let host = runtimeHost
        guard isAgentModeActive,
              let tabID = currentTabID,
              sessions[tabID] === session,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation, !isAwaitingWorkspaceAdoption,
              let workspaceID = workspaceManager?.activeWorkspaceID,
              let carrier = workspaceManager?.uniqueSessionCarrier(tabID: tabID, workspaceID: workspaceID),
              carrier.stashedTabID == nil
        else { return }
        let expectedSessionObjectID = ObjectIdentifier(session)
        let carrierSessionID = carrier.tab.activeAgentSessionID
        let callbacks = makeRunPresentationCallbacks(host: host, workspaceOwner: sessionIndexOwner)
        Task { @MainActor [weak self] in
            let updated = await host.w25_attachSelectedHostWriterIfNeeded(
                tabID: tabID,
                expectedSessionObjectID: expectedSessionObjectID,
                workspaceID: workspaceID,
                carrierSessionID: carrierSessionID,
                callbacks: callbacks
            )
            guard let self, runtimeHost === host else { return }
            runPresentationAttachments = updated
        }
    }

    private static func w25_currentSession(
        in viewModel: AgentModeViewModel,
        tabID: UUID,
        objectID: ObjectIdentifier
    ) -> TabSession? {
        guard let session = viewModel.sessions[tabID], ObjectIdentifier(session) == objectID else { return nil }
        return session
    }

    private func makeRunPresentationCallbacks(
        host: AgentSessionRuntimeHost,
        workspaceOwner: SessionIndexOwner?
    ) -> AgentSessionRuntimeHost.W25RunPresentationCallbacks {
        AgentSessionRuntimeHost.W25RunPresentationCallbacks(
            activityChanged: { [weak self] tabID, objectID, isActive, startedAt in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                publishAgentRunActivity(tabID: tabID, startedAt: startedAt, isActive: isActive)
            },
            refresh: { [weak self] tabID, objectID, urgent, scope in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                requestUIRefresh(tabID: tabID, urgent: urgent, scope: scope)
            },
            turnComplete: { [weak self] tabID, objectID, snapshot, preview in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                notifyAgentTurnComplete(for: snapshot, preview: preview)
            },
            turnFailed: { [weak self] tabID, objectID, snapshot, error in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                notifyAgentTurnFailed(for: snapshot, errorText: error)
            },
            assistantDelta: { [weak self] tabID, objectID, request, canAdmitRuntime in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                admitAssistantPresentationRefresh(request: request, canAdmitRuntime: canAdmitRuntime, session: session)
            },
            derivedTranscript: { [weak self] tabID, objectID, isRunning in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                // While text streams, rebuilt rows wait like the text itself. A refresh in
                // progress reads the result right away.
                if isRunning, ui.screenUpdates.hasWindow, !isActiveUISyncSuppressed,
                   activeTranscriptIdentifies(session)
                {
                    requestUIRefresh(tabID: tabID)
                } else {
                    publishDerivedTranscriptState(for: session)
                }
            },
            prepareTerminal: { [weak self] tabID, objectID in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                removePendingUIRefresh(for: tabID)
            },
            composerClaim: { [weak self] tabID, objectID in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil, currentTabID == tabID else { return }
                syncComposerUIState(tabID: tabID)
            },
            composerStartWithdrawal: { [weak self] tabID, objectID, attemptID in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                finishWithdrawnComposerSubmission(session: session, attemptID: attemptID)
            },
            steerReady: { [weak self] tabID, objectID in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                sendReadyMessages(tabID: tabID, mayInterrupt: false)
            },
            binding: { [weak self] tabID, objectID in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                updateBindingsFromSession(session)
            },
            interaction: { [weak self] tabID, objectID in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil, currentTabID == tabID else { return }
                syncRunInteractionUIState()
            },
            elapsedTime: { [weak self] tabID, objectID, startedAt in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                publishActiveAgentRunStartedAt(for: tabID, startedAt: startedAt)
            },
            runState: { [weak self] tabID, objectID in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                republishTranscriptPresentationForRunStateChangeIfNeeded(session)
            },
            oversightBinding: { [weak self] tabID, objectID in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                agentSessionLinkRepaintCurrentPillIfOwned(session)
            },
            oversightProjection: { [weak self] tabID, objectID, monitorProps in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                monitorPillPropsByEndpoint = monitorProps
                agentSessionLinkProjectionDidChange()
            },
            oversightPolicy: { [weak self] tabID, objectID in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                agentSessionLinkWakePolicyDidChange(session)
            },
            providerSwitchSummary: { [weak self] tabID in
                guard let self, let session = sessions[tabID] else { return }
                providerSwitchGenerationSettled(session)
            },
            worktreeOperations: { [weak self] tabID, objectID in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                publishWorktreeMergeOperationsChange(in: session)
            },
            draftChanged: { [weak self] tabID, objectID, previousText in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                publishDraftTextChange(tabID: tabID, previousText: previousText, session: session)
            },
            draftRestored: { [weak self] tabID, objectID, event in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                publishDraftRestoration(event)
            },
            modelConfiguration: { [weak self] tabID, objectID, selection in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                publishSessionLinkModelConfiguration(session, selection: selection)
            },
            reasoningEffort: { [weak self] tabID, objectID, reasoningEffortRaw in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil, currentTabID == tabID else { return }
                let restoring = isRestoringState
                isRestoringState = true
                defer { isRestoringState = restoring }
                selectedReasoningEffortRaw = reasoningEffortRaw
            },
            mcpControl: { [weak self] tabID, objectID, controlled in
                guard let self, let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) else { return }
                if controlled { mcpControlledTabIDs.insert(tabID) }
                else { mcpControlledTabIDs.remove(tabID) }
                if tabID == currentTabID { updateBindingsFromSession(session) }
            },
            hydration: { [weak self] tabID, objectID, event, modelRaw, reasoningEffortRaw in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil else { return }
                switch event {
                case let .sortDate(date):
                    if let date { sessionIndexStore.setSortDate(date, forTabID: tabID) }
                    else { sessionIndexStore.removeSortDate(forTabID: tabID) }
                case let .restored(entry):
                    if tabID == currentTabID {
                        applyCodexSelectionToBindings(
                            modelRaw: modelRaw,
                            reasoningEffortRaw: reasoningEffortRaw
                        )
                    }
                    applyLocalSessionIndexUpsert(entry)
                }
            },
            saveCommitted: { [weak self, weak host] tabID, objectID, receipt, count in
                guard let self, let host, runtimeHost === host,
                      let session = Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID),
                      !hasDetachedClosingPresentation, !hasPreparedForWindowClose else { return }
                publishSessionSave(session, receipt: receipt, canonicalItemCount: count)
            },
            codexSelection: { [weak self] tabID, objectID, modelRaw, reasoningEffortRaw in
                guard let self, Self.w25_currentSession(in: self, tabID: tabID, objectID: objectID) != nil, currentTabID == tabID else { return }
                applyCodexSelectionToBindings(
                    modelRaw: modelRaw,
                    reasoningEffortRaw: reasoningEffortRaw
                )
            },
            seed: { [weak self] seed in
                guard let self else { return }
                if seed.isActive { tabsWithActiveAgentRun.insert(seed.tabID) }
                else { tabsWithActiveAgentRun.remove(seed.tabID) }
                if seed.isMCPControlled { mcpControlledTabIDs.insert(seed.tabID) }
                else { mcpControlledTabIDs.remove(seed.tabID) }
                publishActiveAgentRunStartedAt(for: seed.tabID, startedAt: seed.activeAgentRunStartedAt)
                if let session = Self.w25_currentSession(in: self, tabID: seed.tabID, objectID: seed.sessionObjectID) {
                    publishDerivedTranscriptState(for: session)
                }
            },
            isWindowPresentationCurrent: { [windowState = w25_presentationWindowState] expectedWorkspaceID in
                windowState.withLock { state in
                    state.workspaceOwnerWorkspaceID == expectedWorkspaceID && state.workspaceOwnerIsCurrent
                }
            },
            isPresenterHostCurrent: { [windowState = w25_presentationWindowState, hostID = ObjectIdentifier(host)] in
                windowState.withLock { $0.runtimeHostObjectID == hostID }
            },
            hasPreparedForWindowClose: { [windowState = w25_presentationWindowState] in
                windowState.withLock { $0.hasPreparedForWindowClose }
            },
            hasDetachedClosingPresentation: { [windowState = w25_presentationWindowState] in
                windowState.withLock { $0.hasDetachedClosingPresentation }
            },
            isActivelyPresenting: { [windowState = w25_presentationWindowState] tabID in
                windowState.withLock { $0.currentTabID == tabID }
            },
            canPublishActiveTranscriptBindings: { [windowState = w25_presentationWindowState] tabID, _ in
                windowState.withLock { state in
                    guard !state.hasPreparedForWindowClose, !state.hasDetachedClosingPresentation else { return false }
                    if state.currentTabID == tabID { return true }
                    guard state.allowsHeadlessActiveTranscriptBindingPublication else { return false }
                    return state.activeTranscriptPresentationTabID == nil
                        || state.activeTranscriptPresentationTabID == tabID
                }
            },
            sessionDisplayName: { [windowState = w25_presentationWindowState] tabID in
                windowState.withLock { $0.tabDisplayNamesByID[tabID] }
            }
        )
    }

    /// Window close and project switch both leave through here, while the window's own tools
    /// setting is still installed.
    func detachRunPresentation() {
        w25_syncPresentationWindowState()
        let host = runtimeHost
        let toolsEnabled = mcpServer.map { !$0.windowToolsExplicitlyDisabled }
        runPresentationAttachments.removeAll()
        Task { @AgentSessionActor in
            host.w25_detachRunPresentation(toolsEnabled: toolsEnabled)
        }
    }

    func detachRunPresentationAsync() async {
        w25_syncPresentationWindowState()
        let host = runtimeHost
        let toolsEnabled = mcpServer.map { !$0.windowToolsExplicitlyDisabled }
        runPresentationAttachments.removeAll()
        await host.w25_detachRunPresentation(toolsEnabled: toolsEnabled)
    }

    func publishActiveAgentRunStartedAt(for tabID: UUID, session: TabSession?) {
        let nextStartedAt = session != nil ? runtimeHost.w25_cachedTabSnapshot(for: tabID)?.activeAgentRunStartedAt : nil
        publishActiveAgentRunStartedAt(for: tabID, startedAt: nextStartedAt)
    }

    private func publishActiveAgentRunStartedAt(for tabID: UUID, startedAt: Date?) {
        if tabID == currentTabID, activeAgentRunStartedAt != startedAt {
            activeAgentRunStartedAt = startedAt
        }
    }

    func modelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind
    ) -> String {
        W25CodexModelCatalogProjection.selectedModelDisplayName(
            rawModel: rawModel,
            agentKind: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func inputBarModelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind
    ) -> String {
        AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agentKind,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            includeEffortSuffix: false
        )
    }

    var agentAvailabilityContext: AgentModelCatalog.AvailabilityContext {
        promptManager?.apiSettingsViewModel?.agentModeAvailabilityContext ?? .current
    }

    var hasAvailableAgentProviders: Bool {
        !availableAgents.isEmpty
    }

    var isSelectedAgentAvailable: Bool {
        AgentModelCatalog.isAgentAvailable(selectedAgent, availability: agentAvailabilityContext)
    }

    var canSendWithCurrentProvider: Bool {
        isSelectedAgentAvailable
            && !(selectedAgent == .codexExec && CodexManagedSessionFence.shared.isFenced)
    }

    var unavailableSelectedAgentMessage: String? {
        guard !isSelectedAgentAvailable else { return nil }
        return unavailableAgentMessage(for: selectedAgent)
    }

    func unavailableAgentMessage(for agent: AgentProviderKind) -> String {
        if let message = agent.switchedOffMessage { return message }
        if hasAvailableAgentProviders {
            return "\(agent.displayName) is not connected. Fork or start a new chat to switch providers, or connect it in Settings."
        }
        return "Connect a CLI provider in Settings before starting Agent Mode."
    }

    func isModelRawValid(
        _ rawModel: String,
        for agent: AgentProviderKind
    ) -> Bool {
        AgentModelCatalog.isValid(
            rawModel: rawModel,
            for: agent,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels
        )
    }

    func defaultModelRaw(for agent: AgentProviderKind) -> String {
        AgentModelCatalog.defaultModelRaw(for: agent, availability: agentAvailabilityContext, codexDynamicModels: codexDynamicModels)
    }

    func normalizedSelection(
        agentRaw: String?,
        modelRaw: String?,
        preserveUnavailableAgent: Bool = false
    ) -> AgentModelCatalog.NormalizedAgentSelection {
        AgentModelCatalog.normalizeSelection(
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            availability: agentAvailabilityContext,
            codexDynamicModels: codexDynamicModels,
            preserveUnavailableAgent: preserveUnavailableAgent
        )
    }

    func refreshAvailableAgents() {
        availableAgents = AgentModelCatalog.selectableAgents(availability: agentAvailabilityContext)
        syncComposerUIState()
    }

    func handleAgentProviderAvailabilityChanged() {
        refreshAvailableAgents()
        defer { updateDynamicModelPolling() }
        guard selectedAgent.switchedOffMessage == nil else { return }
        let tabID = currentTabID
        let canNormalize = tabID.flatMap { runtimeHost.w25_cachedTabSnapshot(for: $0)?.canNormalizeProviderAvailability } ?? true
        guard canNormalize else {
            return
        }
        let normalized = normalizedSelection(agentRaw: selectedAgent.rawValue, modelRaw: selectedModelRaw)
        guard normalized.agent != selectedAgent || normalized.modelRaw.caseInsensitiveCompare(selectedModelRaw) != .orderedSame else {
            return
        }
        isRestoringState = true
        selectedAgent = normalized.agent
        selectedModelRaw = normalized.modelRaw
        isRestoringState = false
        let host = runtimeHost
        Task {
            await host.w25_applyProviderAvailabilityNormalization(
                tabID: tabID,
                agent: normalized.agent,
                modelRaw: normalized.modelRaw
            )
        }
        syncAllActiveUIState()
    }

    func updateDynamicModelPolling(startCursorPolling: Bool = true) {
        guard usesProductionAgentDefaultsAndModelPolling, !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
        updateCodexModelPolling()
        updateOpenCodeModelPolling()
        updateCursorModelPolling(startPolling: startCursorPolling)
        updateGrokBuildModelPolling(startPolling: startCursorPolling)
        updateAntigravityModelPolling(startPolling: startCursorPolling)
    }

    func updateCodexModelPolling() {
        guard usesProductionAgentDefaultsAndModelPolling, selectedAgent == .codexExec, selectedAgent.switchedOffMessage == nil,
              !hasPreparedForWindowClose, !hasDetachedClosingPresentation
        else {
            stopCodexModelsSubscription()
            return
        }
        guard codexModelsSubscriptionTask == nil else { return }
        codexModelsSubscriptionTask = Task { [weak self] in
            guard !Task.isCancelled, AgentProviderKind.codexExec.switchedOffMessage == nil else { return }
            let stream = await CodexModelPollingService.shared.subscribe()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { return }
                guard snapshot.isAuthorizedForPublication, selectedAgent == .codexExec else { continue }
                updateCodexDynamicModels(snapshot.models)
                if let tabID = currentTabID,
                   let selection = await runtimeHost.w25_normalizeCodexSelectionIfNeeded(
                       tabID: tabID,
                       preservingExplicitEffort: true
                   ),
                   !Task.isCancelled, snapshot.isAuthorizedForPublication, currentTabID == tabID
                {
                    applyCodexSelectionToBindings(
                        modelRaw: selection.modelRaw,
                        reasoningEffortRaw: selection.reasoningEffortRaw
                    )
                }
            }
        }
    }

    func stopCodexModelsSubscription() {
        codexModelsSubscriptionTask?.cancel()
        codexModelsSubscriptionTask = nil
    }

    private func updateOpenCodeModelPolling() {
        if selectedAgent == .openCode, selectedAgent.switchedOffMessage == nil {
            startOpenCodeModelsSubscriptionIfNeeded()
        } else {
            stopOpenCodeModelsSubscription()
        }
    }

    private func makeACPModelsSubscription(
        for agent: AgentProviderKind,
        subscribe: @escaping @Sendable (String?) async -> AsyncStream<some Sendable>
    ) -> Task<Void, Never> {
        AgentOnboardingGate.discoveryTask { [weak self] in
            guard agent.switchedOffMessage == nil, let workspace = self?.workspacePathProvider else { return }
            let stream = await subscribe(workspace())
            for await _ in stream {
                guard !Task.isCancelled, let self else { return }
                guard agent.switchedOffMessage == nil else { continue }
                acpDynamicModelRevision &+= 1
                await syncSelectedACPModelFromRegistryIfNeeded(for: agent)
                syncComposerUIState()
            }
        }
    }

    private func startOpenCodeModelsSubscriptionIfNeeded() {
        guard openCodeModelsSubscriptionTask == nil else { return }
        openCodeModelsSubscriptionTask = makeACPModelsSubscription(for: .openCode, subscribe: openCodeCatalogStream)
    }

    func stopOpenCodeModelsSubscription() {
        openCodeModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask = nil
        cancelOpenCodeModelParameterObservation()
    }

    // MARK: - Demand-scoped OpenCode model-parameter observation

    //
    // The view model (not the polling actor) owns interest in the composer's displayed target.
    // Reconcile before publishing committed composer state, including restored bindings and
    // automatic model adoption. An unchanged tab + canonical discovery key keeps its subscription;
    // a changed target cancels + clears synchronously before acquisition. Deliveries must still
    // match the captured target and generation, so stale streams cannot overwrite newer state.
    //
    // The workspace key uses the same source that builds that tab's run request
    // (`effectiveWorkspacePath(for:)` — worktree bindings with the workspace fallback), not the
    // polling service's preferred workspace.
    //
    // Acquisition, the projection, and the setter all derive their authority through ONE
    // operation (`openCodeParameterDiscoveryKey`), so they can never disagree: a resolution
    // failure returns no key and every consumer withholds authority identically, while a
    // resolved key may legitimately carry `workspacePath: nil` (no binding, no fallback)
    // without being confused with "resolution failed".

    /// The single authority derivation for OpenCode model-parameter acquisition, rendering, and
    /// selection. Returns `nil` when the session's effective workspace fails to resolve —
    /// withholding authority rather than discovering from a fallback root — so a failed
    /// resolution is never collapsed into the (legitimate) nil-workspace key. A non-nil key is a
    /// successful resolution that may still hold `workspacePath: nil` as a distinct context.
    /// Internal (not `private`) so the `+ComposerUI` extension can project the same key.
    func openCodeParameterDiscoveryKey(session: TabSession?, modelRaw: String) -> OpenCodeACPModelParameterKey? {
        let workspacePath: String?
        if let session {
            do {
                workspacePath = try effectiveWorkspacePath(for: session)
            } catch {
                return nil
            }
        } else {
            workspacePath = workspacePathProvider()
        }
        return OpenCodeACPModelParameterKey(workspacePath: workspacePath, modelRaw: modelRaw)
    }

    func reconcileOpenCodeModelParameterObservation() {
        guard usesProductionAgentDefaultsAndModelPolling, !isRestoringState else { return }
        // The catalogue subscription owns the polling lifetime. Composer refreshes after a
        // stop (mode exit, workspace switch, window close) must not restart discovery.
        guard openCodeModelsSubscriptionTask != nil,
              selectedAgent == .openCode,
              let tabID = currentTabID,
              // Trim to agree with the probe view, which trims before building its key. A
              // whitespace-only model would otherwise pass here and fail inside discovery,
              // leaving the control silently absent rather than unavailable.
              !selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = openCodeParameterDiscoveryKey(session: sessions[tabID], modelRaw: selectedModelRaw)
        else {
            cancelOpenCodeModelParameterObservation()
            return
        }
        guard openCodeModelParameterObservationTarget?.tabID != tabID
            || openCodeModelParameterObservationTarget?.key != key
        else { return }

        cancelOpenCodeModelParameterObservation()
        openCodeModelParameterObservationTarget = (tabID, key)
        let generation = openCodeModelParameterObservationGeneration
        let modelRaw = selectedModelRaw
        let workspacePath = key.workspacePath
        let streamProvider = openCodeModelParameterStreamProvider
        openCodeModelParameterObservationTask = AgentOnboardingGate.discoveryTask { [weak self, workspacePath, modelRaw] in
            let stream = await streamProvider(workspacePath, modelRaw)
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { return }
                // A rejected delivery rejects only this snapshot, never the subscription. The
                // loop's exit conditions are cancellation and stream termination (checked
                // above); a stale task exits via `guard !Task.isCancelled` on the next event, so
                // `continue` leaks nothing. Using `return` here would let one stray or late
                // foreign snapshot permanently kill an otherwise unchanged subscription.
                guard openCodeModelParameterObservationGeneration == generation,
                      currentTabID == tabID,
                      selectedAgent == .openCode,
                      openCodeModelParameterObservationTarget?.key == key,
                      // Same construction as acquisition: a resolved key (possibly nil-workspace)
                      // matches; a resolution that would now fail yields no key and rejects.
                      snapshot.key == key,
                      key == openCodeParameterDiscoveryKey(session: sessions[tabID], modelRaw: selectedModelRaw)
                else { continue }
                openCodeModelParameterObservation = snapshot
                syncComposerUIState()
            }
        }
    }

    private func cancelOpenCodeModelParameterObservation() {
        openCodeModelParameterObservationTarget = nil
        openCodeModelParameterObservationTask?.cancel()
        openCodeModelParameterObservationTask = nil
        openCodeModelParameterObservation = nil
        openCodeModelParameterObservationGeneration &+= 1
    }

    #if DEBUG
        /// Test support: install a demand-scoped OpenCode model-parameter observation directly,
        /// synchronously, bypassing the async subscription stream. Picker/selection tests use
        /// this to drive `acpModelParameterControls` and the setter without a live ACP process.
        /// `nil` clears any observation.
        func test_setOpenCodeModelParameterObservation(_ observation: OpenCodeACPModelParameterSnapshot?) {
            cancelOpenCodeModelParameterObservation()
            openCodeModelParameterObservation = observation
            // Stamp the observation's identity so a later composer publish reconciles to a no-op
            // instead of cancelling the injection. Without this the seam only survives while
            // production polling happens to be disabled — an invariant every test using it would
            // otherwise have to know and preserve.
            if let observation, let tabID = currentTabID {
                openCodeModelParameterObservationTarget = (tabID, observation.key)
            }
        }
    #endif

    private func updateCursorModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .cursor, selectedAgent.switchedOffMessage == nil else {
            stopCursorModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.cursor, availability: agentAvailabilityContext)
        else {
            return
        }
        startCursorModelsSubscriptionIfNeeded()
    }

    private func startCursorModelsSubscriptionIfNeeded() {
        guard cursorModelsSubscriptionTask == nil else { return }
        cursorModelsSubscriptionTask = makeACPModelsSubscription(for: .cursor) { workspacePath in
            await CursorACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    func stopCursorModelsSubscription() {
        cursorModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask = nil
    }

    private func updateGrokBuildModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .grokBuild, selectedAgent.switchedOffMessage == nil else {
            stopGrokBuildModelsSubscription()
            return
        }
        guard startPolling,
              AgentModelCatalog.isAgentAvailable(.grokBuild, availability: agentAvailabilityContext)
        else {
            return
        }
        startGrokBuildModelsSubscriptionIfNeeded()
    }

    private func startGrokBuildModelsSubscriptionIfNeeded() {
        guard grokBuildModelsSubscriptionTask == nil else { return }
        grokBuildModelsSubscriptionTask = makeACPModelsSubscription(for: .grokBuild) { workspacePath in
            await GrokBuildACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func stopGrokBuildModelsSubscription() {
        grokBuildModelsSubscriptionTask?.cancel()
        grokBuildModelsSubscriptionTask = nil
    }

    private func updateAntigravityModelPolling(startPolling: Bool = true) {
        guard selectedAgent == .antigravity, selectedAgent.switchedOffMessage == nil else {
            antigravityModelsSubscriptionTask?.cancel()
            antigravityModelsSubscriptionTask = nil
            return
        }
        guard startPolling, AgentModelCatalog.isAgentAvailable(.antigravity, availability: agentAvailabilityContext) else { return }
        guard antigravityModelsSubscriptionTask == nil else { return }
        antigravityModelsSubscriptionTask = makeACPModelsSubscription(for: .antigravity) { workspacePath in
            await AntigravityACPModelPollingService.shared.subscribe(workspacePath: workspacePath)
        }
    }

    private func syncSelectedACPModelFromRegistryIfNeeded(for agent: AgentProviderKind) async {
        guard Self.shouldAdoptDiscoveredPreferredModel(for: agent) else { return }
        guard selectedAgent == agent,
              let providerID = agent.acpProviderID,
              let snapshot = AgentModelCatalogRuntime.shared.acpRegistry.resolvedSnapshot(for: providerID),
              let preferredModelRaw = snapshot.preferredModelRaw
        else {
            return
        }

        let trimmedSelection = selectedModelRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIsDefault = trimmedSelection.isEmpty
            || trimmedSelection.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        let selectedOption = snapshot.option(matching: selectedModelRaw)
        let selectedIsPlaceholder = selectedIsDefault || selectedOption?.isPlaceholderDefault == true
        guard selectedIsPlaceholder else { return }
        guard selectedModelRaw.caseInsensitiveCompare(preferredModelRaw) != .orderedSame else { return }

        isRestoringState = true
        selectedModelRaw = preferredModelRaw
        isRestoringState = false
        await runtimeHost.w25_adoptDiscoveredACPPreferredModel(
            tabID: currentTabID,
            agent: agent,
            preferredModelRaw: preferredModelRaw
        )
        persistLastUsedModelIfNeeded(agent: agent, modelRaw: preferredModelRaw)
    }

    private nonisolated static func shouldAdoptDiscoveredPreferredModel(
        for agent: AgentProviderKind
    ) -> Bool {
        // Grok's default sends no model mutation. Cursor's release catalog is the
        // selection authority, while discovery only reconciles runtime capabilities.
        agent != .grokBuild && agent != .cursor
    }

    #if DEBUG
        @_spi(TestSupport)
        public nonisolated static func test_shouldAdoptDiscoveredPreferredModel(
            for agent: AgentProviderKind
        ) -> Bool {
            shouldAdoptDiscoveredPreferredModel(for: agent)
        }
    #endif
}

private enum W25CodexModelCatalogProjection {
    static func modelOptions(
        for agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        includeClaudeEffortVariants: Bool = true
    ) -> [AgentModelOption] {
        let options = AgentModelCatalog.options(
            for: agentKind,
            availability: availability,
            codexDynamicModels: codexDynamicModels,
            includeClaudeEffortVariants: includeClaudeEffortVariants
        )
        guard agentKind == .codexExec else { return options }
        return collapseCodexModelOptions(options)
    }

    static func selectedModelDisplayName(
        rawModel: String,
        agentKind: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> String {
        if agentKind == .codexExec,
           let option = modelOptions(
               for: .codexExec,
               availability: availability,
               codexDynamicModels: codexDynamicModels
           ).first(where: {
               $0.rawValue.caseInsensitiveCompare(rawModel) == .orderedSame
           })
        {
            return option.displayName
        }
        return AgentModelCatalog.displayName(
            for: rawModel,
            agentKind: agentKind,
            availability: availability,
            codexDynamicModels: codexDynamicModels
        )
    }

    static func reasoningEffortOptions(
        forModelRaw rawModel: String,
        agentKind: AgentProviderKind,
        precomputedOptions: [AgentModelOption]? = nil
    ) -> [CodexReasoningEffort] {
        guard agentKind == .codexExec else { return [] }
        let options = precomputedOptions ?? modelOptions(for: .codexExec)
        let normalizedRaw = AgentCodexSelectionPolicy.normalizedModelRaw(from: rawModel)
        let option = options.first(where: {
            $0.rawValue.caseInsensitiveCompare(normalizedRaw) == .orderedSame
        }) ?? defaultCodexModelOption(from: options)
        return option?.supportedReasoningEfforts ?? []
    }

    private static func defaultCodexModelOption(from options: [AgentModelOption]) -> AgentModelOption? {
        options.first(where: {
            $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame && $0.isProviderDefault
        }) ?? options.first(where: {
            $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
        })
    }

    private static func collapseCodexModelOptions(_ options: [AgentModelOption]) -> [AgentModelOption] {
        struct Collapsed {
            var rawValue: String
            var displayName: String
            var description: String?
            var isPlaceholderDefault: Bool
            var isProviderDefault: Bool
            var supported: Set<CodexReasoningEffort>
            var defaultEffort: CodexReasoningEffort?
        }

        var byRaw: [String: Collapsed] = [:]
        var order: [String] = []

        for option in options {
            let specifier = CodexModelSpecifier(raw: option.rawValue)
            let normalizedRaw = option.isPlaceholderDefault
                ? AgentModel.defaultModel.rawValue
                : CodexServiceTierVariantCatalog.serviceTierAwareBaseID(for: option.rawValue)
            let key = normalizedRaw.lowercased()
            if byRaw[key] == nil {
                let isDefaultPlaceholder =
                    normalizedRaw.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
                order.append(key)
                byRaw[key] = Collapsed(
                    rawValue: normalizedRaw,
                    displayName: isDefaultPlaceholder
                        ? AgentModel.defaultModel.displayName
                        : codexDisplayName(forBaseModel: normalizedRaw),
                    description: option.description,
                    isPlaceholderDefault: option.isPlaceholderDefault,
                    isProviderDefault: option.isProviderDefault,
                    supported: [],
                    defaultEffort: option.defaultReasoningEffort
                )
            }
            if option.isPlaceholderDefault { byRaw[key]?.isPlaceholderDefault = true }
            if option.isProviderDefault { byRaw[key]?.isProviderDefault = true }
            if byRaw[key]?.description?.isEmpty ?? true { byRaw[key]?.description = option.description }
            if let explicitDefault = option.defaultReasoningEffort { byRaw[key]?.defaultEffort = explicitDefault }
            if let parsedEffort = specifier.reasoningEffort {
                byRaw[key]?.supported.insert(parsedEffort)
                if option.isProviderDefault { byRaw[key]?.defaultEffort = parsedEffort }
            }
            for supported in option.supportedReasoningEfforts {
                byRaw[key]?.supported.insert(supported)
            }
        }

        var collapsed: [AgentModelOption] = []
        for key in order {
            guard let record = byRaw[key] else { continue }
            let orderedEfforts = CodexReasoningEffort.displayOrder.filter { record.supported.contains($0) }
            collapsed.append(
                AgentModelOption(
                    rawValue: record.rawValue,
                    displayName: record.displayName,
                    description: record.description,
                    isPlaceholderDefault: record.isPlaceholderDefault,
                    isProviderDefault: record.isProviderDefault,
                    supportedReasoningEfforts: orderedEfforts,
                    defaultReasoningEffort: record.defaultEffort
                )
            )
        }
        let insertionOrderByRaw = Dictionary(
            collapsed.enumerated().map { index, option in
                (option.rawValue.lowercased(), index)
            },
            uniquingKeysWith: { existing, _ in existing }
        )
        return collapsed.sorted { lhs, rhs in
            if lhs.isPlaceholderDefault != rhs.isPlaceholderDefault {
                return lhs.isPlaceholderDefault && !rhs.isPlaceholderDefault
            }
            if AIModel.codexBaseModelPrecedes(lhs.rawValue, rhs.rawValue) { return true }
            if AIModel.codexBaseModelPrecedes(rhs.rawValue, lhs.rawValue) { return false }
            let leftInsertionOrder = insertionOrderByRaw[lhs.rawValue.lowercased()] ?? Int.max
            let rightInsertionOrder = insertionOrderByRaw[rhs.rawValue.lowercased()] ?? Int.max
            if leftInsertionOrder != rightInsertionOrder {
                return leftInsertionOrder < rightInsertionOrder
            }
            return ModelPickerStringOrdering.precedes(lhs.displayName, rhs.displayName)
        }
    }

    private static func codexDisplayName(forBaseModel rawModel: String) -> String {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawModel }
        let normalized = trimmed
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let tokens = normalized.split(separator: " ").map { token -> String in
            let value = String(token)
            let lower = value.lowercased()
            switch lower {
            case "gpt": return "GPT"
            case "codex": return "Codex"
            case "openai": return "OpenAI"
            case "max": return "Max"
            default:
                if lower.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil {
                    return value
                }
                return lower.capitalized
            }
        }
        return tokens.joined(separator: " ").replacingOccurrences(
            of: "(?i)\\bGPT ([0-9]+(?:\\.[0-9]+)*)\\b",
            with: "GPT-$1",
            options: .regularExpression
        )
    }
}
