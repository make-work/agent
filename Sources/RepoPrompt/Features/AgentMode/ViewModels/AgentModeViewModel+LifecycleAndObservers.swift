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
    @MainActor
    final class WindowCloseState {
        fileprivate var hasPrepared = false
        fileprivate var hasDetachedPresentation = false
        fileprivate var preparationTask: Task<Void, Never>?
    }

    var hasPreparedForWindowClose: Bool {
        windowCloseState.hasPrepared
    }

    var hasDetachedClosingPresentation: Bool {
        windowCloseState.hasDetachedPresentation
    }

    /// Transitional app composition for the scope-owned link executor.
    func installBootstrapPlaceholderLinkExecution() {
        Task { [weak self] in
            await self?.w25_bootstrapRuntimeHostComposition(useBootstrapPlaceholderLinks: true)
        }
    }

    #if DEBUG
        /// Legacy test-only fallback for fixtures constructed without `MCPDomainRuntime` / canonical
        /// workspace host preparation.
        func installLegacyLinkExecution() {
            Task { [weak self] in
                await self?.w25_bootstrapRuntimeHostComposition(useBootstrapPlaceholderLinks: false, usesSharedSkillCatalog: false)
            }
        }
    #endif

    @discardableResult
    func w25_ensureRunService() async -> AgentModeRunService {
        let host = runtimeHost
        if let existing = await AgentSessionActor.run(body: { host.scope.execution }) {
            return existing
        }
        let hasActivation = await AgentSessionActor.run { host.workspaceActivation != nil }
        let hasCanonical = canonicalWorkspaceHostPreparation != nil || hasActivation
        precondition(!hasCanonical, "Compose canonical execution before attaching presentation.")
        let execution = await makeRunServiceAsync()
        return await AgentSessionActor.run {
            if let existing = host.scope.execution {
                return existing
            }
            host.scope.installExecution(execution)
            return execution
        }
    }

    /// Composition installs concrete execution services independently of the optional UI attachment.
    func configureCodexRuntime(_ coordinator: CodexAgentModeCoordinator) {
        let routeID = windowID
        let approvalStore = applyEditsApprovalStore
        let enabler = mcpServerEnabler
        Task { [runtimeHost] in
            await runtimeHost.w25_configureCodexRuntime(
                coordinator,
                routeID: routeID,
                approvalStore: approvalStore,
                mcpServerEnabler: enabler
            )
        }
    }

    func makeRunServiceAsync(
        mcpServerEnabler: MCPServerEnabler? = nil,
        connectionPolicyInstaller: ConnectionPolicyInstaller? = nil,
        expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)? = nil
    ) async -> AgentModeRunService {
        let host = runtimeHost
        let resolvedEnabler = mcpServerEnabler ?? self.mcpServerEnabler
        let resolvedInstaller = connectionPolicyInstaller ?? self.connectionPolicyInstaller
        let resolvedArmer: @Sendable (MCPBootstrapLeaseSpec) async -> Bool = expectedPIDPolicyArmer ?? { spec in
            guard spec.requiresExpectedAgentPID, let clientName = spec.clientName else {
                return !spec.requiresExpectedAgentPID
            }
            return await ServerNetworkManager.shared.requireExpectedAgentPIDForPendingPolicy(
                for: clientName,
                runID: spec.runID,
                windowID: spec.windowID
            )
        }
        let shouldManageCodex = shouldManageCodexTooling
        let toolCanceller = mcpRunToolCanceller
        let perf = perfRecorder
        let windowState = w25_presentationWindowState
        return await AgentSessionActor.run {
            let publication = host.scope.mcp
            let dependencies = AgentModeRunService.Dependencies(
                windowID: host.route.identity.routeID,
                connectionPolicyInstaller: resolvedInstaller,
                expectedPIDPolicyArmer: resolvedArmer,
                mcpServerEnabler: resolvedEnabler,
                codexCoordinator: host.codexCoordinator,
                claudeCoordinator: host.claudeCoordinator,
                shouldManageCodexTooling: shouldManageCodex,
                providerRuntimePermissionResolver: { [providerBindingService = host.providerBindingService] agent, profile in
                    providerBindingService.runtimePermission(for: agent, profile: profile)
                },
                bindPendingOracleReviewContext: { tabID, runID in
                    publication.mcpBindPendingAgentRunOracleReviewContext(tabID: tabID, runID: runID)
                },
                cancelMCPToolsForRun: { runID, reason in
                    _ = toolCanceller(runID, reason)
                },
                awaitNoActiveMCPTools: { [weak aux = host.w25Aux, tools = host.route.toolExecutionRuntime] runID in
                    #if DEBUG
                        if let hook = aux?.testBeforeACPToolIdleWait {
                            try await hook()
                            return
                        }
                    #endif
                    try await tools.awaitNoActiveToolExecutions(runID: runID)
                },
                activeAgentRunWaitQuery: { [tools = host.route.toolExecutionRuntime] runID in
                    tools.hasActiveChildAgentRunWaits(runID: runID)
                },
                childAgentRunWaitDrainTimeoutSeconds: AgentSessionRuntimeHost.childAgentRunWaitDrainTimeoutSeconds
            )
            let inputEnvSource = host.w25RuntimeInputEnvironmentSource(
                hadWorkspaceOwner: host.workspaceActivation != nil,
                workspace: { [weak host] in
                    let active = host?.w25Aux.workspaceInputs.activeWorkspace
                    return (active?.id, active != nil)
                }
            )
            return host.makeExecution(
                dependencies: dependencies,
                inputEnvironmentForSession: { _ in
                    inputEnvSource()
                },
                sessionTitle: { session in
                    AgentSessionRestoreSupport.normalizedSessionTitle(
                        windowState.withLock { $0.tabDisplayNamesByID[session.tabID] }
                    )
                },
                prepareLaunch: { nil },
                perfRecorder: perf
            )
        }
    }

    func startFollowUpRun(for session: TabSession, instruction: TabSession.PendingInstruction) async {
        guard let tabID = w25_tabID(for: session) else { return }
        await startFollowUpRun(tabID: tabID, instruction: instruction)
    }

    func startFollowUpRun(tabID: UUID, instruction: TabSession.PendingInstruction) async {
        let workspacePaths = currentWorkspacePaths()
        await runtimeHost.w25_startFollowUpRun(
            tabID: tabID,
            instruction: instruction,
            workspacePaths: workspacePaths,
            startLegacyLaunch: { [weak self] targetTabID, text, attachments, tags, options, startOutcome in
                guard let self else { return }
                _ = await self.startAgentRun(
                    tabID: targetTabID,
                    initialMessage: text,
                    attachments: attachments,
                    taggedFileAttachments: tags,
                    directStartOptions: options,
                    startOutcome: startOutcome
                )
            }
        )
    }

    func toggleComputerUse(tabID: UUID, expectedSessionIdentity: ObjectIdentifier) async {
        guard currentTabID == tabID,
              let session = sessions[tabID], ObjectIdentifier(session) == expectedSessionIdentity
        else { return }
        let toggle = await runtimeHost.w25_toggleComputerUse(
            tabID: tabID,
            expectedSessionIdentity: expectedSessionIdentity
        )
        switch toggle.action {
        case .ignored, .revoked:
            break
        case .needsArming:
            if let message = await armComputerUseForLocalUser(
                tabID: tabID,
                expectedSessionIdentity: expectedSessionIdentity
            ), !message.isEmpty {
                await runtimeHost.w25_appendErrorToSessionIfCurrent(
                    tabID: tabID,
                    expectedSessionIdentity: expectedSessionIdentity,
                    message: message
                )
            }
        }
        requestUIRefresh(tabID: tabID, urgent: true)
    }

    /// No activation is published until consent and asynchronous eligibility both succeed.
    func armComputerUseForLocalUser(
        session: TabSession,
        inputIsCurrent: @escaping @Sendable () async -> Bool = { true },
        confirmOptIn: (() async -> Bool)? = nil
    ) async -> String? {
        guard let tabID = w25_tabID(for: session) else {
            return CodexComputerUseWorkflow.ineligibleMessage
        }
        return await armComputerUseForLocalUser(
            tabID: tabID,
            expectedSessionIdentity: ObjectIdentifier(session),
            inputIsCurrent: inputIsCurrent,
            confirmOptIn: confirmOptIn
        )
    }

    func armComputerUseForLocalUser(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        inputIsCurrent: @escaping @Sendable () async -> Bool = { true },
        confirmOptIn: (() async -> Bool)? = nil
    ) async -> String? {
        guard await inputIsCurrent(),
              currentTabID == tabID,
              let session = sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else { return CodexComputerUseWorkflow.ineligibleMessage }
        let host = runtimeHost
        let attachment = runPresentationAttachments[expectedSessionIdentity]
        let focusGeneration = sessionActivationGeneration
        let prep = await host.w25_prepareComputerUseArming(
            tabID: tabID,
            expectedSessionIdentity: expectedSessionIdentity,
            expectedAttachment: attachment
        )
        let requestID: UUID
        let binding: AgentPersistentSessionBindingIdentity?
        let generation: UInt64
        let bindingToken: AgentSessionRestorationBindingToken?
        let runtimeMessage: String?
        let isComputerUseEnabled: Bool
        switch prep.outcome {
        case let .ineligible(message):
            return message
        case .alreadyArmed:
            return nil
        case let .busy(message):
            return message
        case let .ready(reqID, b, gen, token, reqMsg, enabled):
            requestID = reqID
            binding = b
            generation = gen
            bindingToken = token
            runtimeMessage = reqMsg
            isComputerUseEnabled = enabled
        }
        guard let attachment else {
            await host.w25_clearComputerUseArmingRequest(tabID: tabID, requestID: requestID)
            return CodexComputerUseWorkflow.ineligibleMessage
        }
        requestUIRefresh(tabID: tabID, urgent: true)
        func presenterIsCurrent() async -> Bool {
            guard await inputIsCurrent() else { return false }
            return !Task.isCancelled
                && runtimeHost === host
                && currentTabID == tabID
                && sessions[tabID].map(ObjectIdentifier.init) == expectedSessionIdentity
                && sessionActivationGeneration == focusGeneration
        }
        func verifyStillCurrent() async -> (Bool, String?) {
            guard await presenterIsCurrent() else { return (false, nil) }
            let check = await host.w25_verifyComputerUseArmingOrigin(
                tabID: tabID,
                expectedSessionIdentity: expectedSessionIdentity,
                expectedAttachment: attachment,
                requestID: requestID,
                expectedBinding: binding,
                expectedGeneration: generation,
                isAwaitingWorkspaceAdoption: isAwaitingWorkspaceAdoption
            )
            let isStillCurrent = await presenterIsCurrent()
            return (check.isCurrent && isStillCurrent, check.operationAdmissionFailureMessage)
        }
        func performArming() async -> String? {
            let (initialOK, _) = await verifyStillCurrent()
            guard initialOK else { return CodexComputerUseWorkflow.ineligibleMessage }
            if let runtimeMessage { return runtimeMessage }
            if !isComputerUseEnabled {
                let accepted: Bool = if let confirmOptIn {
                    await confirmOptIn()
                } else {
                    await presentComputerUseOptIn()
                }
                guard accepted else { return "" }
                let (afterOptInOK, _) = await verifyStillCurrent()
                guard afterOptInOK else { return CodexComputerUseWorkflow.ineligibleMessage }
                GlobalSettingsStore.shared.setCodexComputerUseEnabled(true)
            }
            let (beforeHydrationOK, _) = await verifyStillCurrent()
            guard beforeHydrationOK else { return CodexComputerUseWorkflow.ineligibleMessage }
            let hydrated = await ensureSessionReady(tabID: tabID)
            guard ObjectIdentifier(hydrated) == expectedSessionIdentity else {
                return CodexComputerUseWorkflow.ineligibleMessage
            }
            let (afterHydrationOK, admissionFailure) = await verifyStillCurrent()
            guard afterHydrationOK else { return CodexComputerUseWorkflow.ineligibleMessage }
            if let admissionFailure {
                return admissionFailure
            }
            var creation: AgentSessionCreationHandle?
            guard await w25_ensureSessionBoundToTab(tabID: tabID, onCreated: { creation = $0 }) != nil else {
                return CodexComputerUseWorkflow.ineligibleMessage
            }
            let armedBindingToken = creation?.bindingToken ?? bindingToken
            if let creation, await !commitConfiguredSessionCreation(handle: creation) {
                return "This session could not be saved before enabling Computer Use. Retry Saving first."
            }
            let presenterCheck: @Sendable () async -> Bool = {
                await presenterIsCurrent()
            }
            return await host.w25_armCodexComputerUse(
                tabID: tabID,
                expectedSessionIdentity: expectedSessionIdentity,
                expectedAttachment: attachment,
                requestID: requestID,
                armedBindingToken: armedBindingToken,
                isAwaitingWorkspaceAdoption: isAwaitingWorkspaceAdoption,
                presenterStillCurrent: presenterCheck
            )
        }
        let result = await performArming()
        await host.w25_clearComputerUseArmingRequest(tabID: tabID, requestID: requestID)
        requestUIRefresh(tabID: tabID, urgent: true)
        return result
    }

    private func presentComputerUseOptIn() async -> Bool {
        guard let window = WindowStatesManager.shared.window(withID: windowID)?.nsWindow,
              window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Turn on Computer Use?"
        alert.informativeText = "Codex can control apps on your Mac in this chat when you ask. macOS may ask you to allow \(MCPFilesystemIdentity.current.productDisplayName) to use Apple Events."
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    func observeOverseerProjection() {
        // The subscription is owned by this presenter. Passing self as the publisher's
        // object filter would retain it even after its presentation lease is released.
        NotificationCenter.default.publisher(for: .agentSessionLinkOverseerProjectionDidChange)
            .sink { [weak self] notification in
                guard let self, notification.object as? AgentModeViewModel === self else { return }
                syncComposerUIState()
            }
            .store(in: &cancellables)
    }

    func setupObservers() {
        if let secureStore = providerBindingService.preferences.securePermissions {
            NotificationCenter.default.publisher(for: .agentPermissionPresentationDidChange, object: secureStore)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let session = activeSession, let tabID = currentTabID else { return }
                    if updatePermissionBindingState(from: session, syncUI: false) {
                        syncComposerUIState(tabID: tabID)
                        ui.statusPills.update(makeStatusPillsSnapshot())
                    }
                }
                .store(in: &cancellables)
            NotificationCenter.default.publisher(for: .agentPermissionSecureStoreDidChange, object: secureStore)
                .filter { notification in
                    notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String == AgentPermissionSecureDomain.antigravity.rawValue
                }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.providerPreferenceDidChange(.antigravity, bumpProviderBindingRevision: false)
                }
                .store(in: &cancellables)
        }
        guard let promptManager else { return }
        installPromptManagerCascadeResolvers(promptManager)
        installAgentSessionLifecycleProjectionAuthority()

        // Observe post-storage tab changes. This notification does not replay the current value;
        // setAgentModeActive(true) remains the explicit activation bootstrap.
        NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .sink { [weak self] notification in
                guard let self,
                      let notificationWindowID = notification.userInfo?["windowID"] as? Int,
                      notificationWindowID == windowID
                else {
                    return
                }
                onTabChanged(notification.userInfo?["tabID"] as? UUID)
            }
            .store(in: &cancellables)

        // Required persistence is the only vetoable removal phase.
        listeners.addToken(
            promptManager.setComposeTabsRemovalPreflight(prepareExactStash: { [weak self] bindings, workspaceID in
                guard let self else { return { [] } }
                return await self.prepareExactStashRuntimeCleanup(bindings: bindings, workspaceID: workspaceID)
            }) { [weak self] tabIDs, reason, workspaceID in
                guard let self else { return .proceed }
                return await preflightComposeTabsRemoval(tabIDs, reason: reason, workspaceID: workspaceID)
            }
        ) { [weak promptManager] token in
            promptManager?.removeComposeTabsRemovalPreflight(token)
        }
        listeners.addToken(
            promptManager.addComposeTabsDidRemoveListener { [weak self] tabIDs, reason, workspaceID in
                guard let self else { return [] }
                return await handleComposeTabsDidRemove(tabIDs, reason: reason, workspaceID: workspaceID)
            }
        ) { [weak promptManager] token in
            promptManager?.removeComposeTabsDidRemoveListener(token)
        }

        // Early pane invalidation (§4.5): record each emitted active workspace ID (delivered in willSet)
        // and resynchronize; never installs an owner or starts a load.
        workspaceManager?.$activeWorkspaceID
            .sink { [weak self] emittedWorkspaceID in
                guard let self else { return }
                emittedActiveWorkspace = .init(
                    workspaceID: emittedWorkspaceID,
                    duringSwitch: workspaceManager?.isSwitchingWorkspace == true,
                    switchOperationID: workspaceManager?.activeWorkspaceSwitch?.operationID
                )
                w25_pushWorkspaceInputs()
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                    if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                        syncComposerUIState()
                    }
                }
            }
            .store(in: &cancellables)
        // Switch start/finish re-evaluates awaiting targets (emitted value; the flag is not re-read).
        workspaceManager?.$activeWorkspaceSwitch
            .sink { [weak self] activity in
                guard let self else { return }
                activeSwitchOperationID = activity?.operationID
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                    if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                        syncComposerUIState()
                    }
                }
                if activity == nil {
                    // Re-evaluate again after the manager finishes the switch operation (§3/§4.5).
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        ui.sharedSession.current?.retryHandoffAfterWorkspaceSwitch()
                        guard !isActiveUISyncSuppressed else { return }
                        syncTranscriptUIState()
                        if isAgentModeActive || isAwaitingWorkspaceAdoption || refusedWorkspaceActivationOwner != nil || workspaceSwitchInFlight {
                            syncComposerUIState()
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // Observe workspace changes
        listeners.addToken(
            workspaceManager?.addWorkspaceDidSwitchListener(label: "agentMode") { [weak self] workspace in
                guard let self else { return }
                let owner = sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
                queuedWorkspaceSwitchOwner = owner
                beginDestructiveWorkspaceAdoption(owner)
                logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 0)
                Task { @MainActor in
                    #if DEBUG
                        defer { self.test_afterWorkspaceSwitchAdoptionCompleted?(owner) }
                    #endif
                    await Self.performingWorkspaceAdoptionFor.withValue(ObjectIdentifier(self)) {
                        #if DEBUG
                            await self.test_beforeWorkspaceSwitchAdoption?(owner)
                        #endif
                        await self.performWorkspaceAdoption(workspace, owner: owner)
                    }
                }
                #if DEBUG
                    test_afterWorkspaceSwitchAdoptionQueued?(owner)
                #endif
            }
        ) { [weak workspaceManager] token in
            workspaceManager?.removeWorkspaceDidSwitchListener(token)
        }

        // Save before workspace saves
        listeners.addToken(
            workspaceManager?.addBeforeSaveListener { [weak self] _ in
                guard let self else { return }
                persistCurrentSession()
            }
        ) { [weak workspaceManager] token in
            workspaceManager?.removeBeforeSaveListener(token)
        }

        if let apiSettingsViewModel = promptManager.apiSettingsViewModel {
            // Level-triggered: the current availability is replayed on subscription and
            // later changes arrive deduplicated by value.
            apiSettingsViewModel.$agentAvailability
                .combineLatest(apiSettingsViewModel.$isCLIAvailabilityInitialized)
                .filter(\.1)
                .map(\.0)
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.handleAgentProviderAvailabilityChanged()
                }
                .store(in: &cancellables)
            Publishers.CombineLatest(
                apiSettingsViewModel.$contextBuilderVerifiedCLIProviders,
                apiSettingsViewModel.$isContextBuilderProviderValidationComplete
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncAllActiveUIState()
            }
            .store(in: &cancellables)
        }

        // Observe workspace file-system deltas and invalidate the skill catalog
        // when changes touch skill directories (.agents/skills/ or .claude/skills/).
        // Mark dirty immediately (so any concurrent `refreshIfNeeded` will rescan),
        // then debounce the eager pre-fetch to coalesce bursts (e.g. multi-file installs).
        skillCatalogDeltaObservationTask?.cancel()
        let workspaceFileContextStore = promptManager.workspaceFileContextStore
        skillCatalogDeltaObservationTask = Task { @MainActor [weak self] in
            let stream = await workspaceFileContextStore.fileSystemDeltaEvents()
            for await event in stream {
                guard let self, containsSkillPathDelta(event) else { continue }
                let rootPath = event.rootPath
                Task { [runtimeHost] in
                    await runtimeHost.w25_markSkillCatalogDirty(folder: rootPath, reason: "fs_delta")
                }
                skillCatalogRefreshDebounceTask?.cancel()
                skillCatalogRefreshDebounceTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: 300_000_000)
                        await self?.refreshSkillCatalogAfterFileChange()
                    } catch {
                        // Cancellation is expected while coalescing bursts of file-system deltas.
                    }
                }
            }
        }

        workflowStore.$customWorkflows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.revalidateSelectedCustomWorkflows()
            }
            .store(in: &cancellables)
    }

    func w25_recordLifecycleEvent(_ event: AgentSessionLifecycleAuthority.Event) {
        Task { [runtimeHost] in
            await runtimeHost.w25_recordLifecycleEvent(event)
        }
    }

    private func w25_validateLifecycleMutationTarget(
        expected: AgentSessionLifecycleAuthority.Identity,
        current: AgentSessionLifecycleAuthority.ProtectionClaim?
    ) -> Result<AgentSessionLifecycleAuthority.MutationTarget, AgentSessionLifecycleAuthority.RejectionReason> {
        guard let current else { return .failure(.tabMissing) }
        guard current.identity.tabID == expected.tabID else { return .failure(.tabMissing) }
        guard current.identity.sessionID == expected.sessionID else {
            return .failure(.sessionIdentityChanged)
        }
        guard current.identity.persistentBindingGeneration == expected.persistentBindingGeneration else {
            return .failure(.bindingGenerationChanged)
        }
        guard current.identity.bindingTransitionGeneration == expected.bindingTransitionGeneration else {
            return .failure(.transitionGenerationChanged)
        }
        return .success(.init(tabID: expected.tabID, identity: expected))
    }

    func installAgentSessionLifecycleProjectionAuthority() {
        workspaceManager?.setAgentSessionProjectionReconciler { [weak self] projected, current, repairBaselines in
            guard let self else {
                return AgentSessionLifecycleAuthority.ProjectionOutcome(
                    workspaces: projected,
                    protectedWorkspaceIDs: [],
                    protectedClaimCount: 0,
                    newlyRequiredRepairWorkspaceIDs: []
                )
            }
            let outcome = w25_lifecycleReconciler.reconcileProjection(
                projectedWorkspaces: projected,
                currentWorkspaces: current,
                claims: agentSessionLifecycleProtectionClaims(in: current),
                repairBaselines: repairBaselines,
                recordEvent: { [weak self] event in
                    self?.w25_recordLifecycleEvent(event)
                }
            )
            if !outcome.adoptedHostContextCommitIDs.isEmpty {
                let commitIDs = outcome.adoptedHostContextCommitIDs
                Task { [runtimeHost] in
                    await runtimeHost.w25_settleHostContextCommits(commitIDs)
                }
            }
            return outcome
        }
        workspaceManager?.setLocalForegroundDraftComposeTabPredicate { [weak self] workspaceID, tabID in
            guard let self, !isAwaitingWorkspaceAdoption,
                  let tab = workspaceManager?.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
                  tab.activeAgentSessionID == nil
            else { return false }
            guard let snapshot = w25_tabSessionSnapshotsByTabID[tabID] else {
                // Reopening does not hydrate every tab. A stored pin still protects
                // its own draft without creating a runtime writer for it.
                return tab.isForegroundAgentDraft && tab.isPinned
            }
            guard snapshot.isUnsentForegroundComposer else { return false }
            let draftText = tabDraftText[tabID]?.text ?? snapshot.draftText
            let hasUnsent = AgentUnsentTextStore.shared.hasRecordedInput(for: tabID, in: workspaceID)
            return tabID == currentTabID
                || tab.isPinned
                || !draftText.isEmpty
                || hasUnsent
                || !snapshot.pendingUserTurnState.attachments.isEmpty
                || !snapshot.pendingUserTurnState.taggedFileAttachments.isEmpty
                || snapshot.isCreating
        }
    }

    private func agentSessionLifecycleProtectionClaims(
        in workspaces: [WorkspaceModel]
    ) -> [AgentSessionLifecycleAuthority.ProtectionClaim] {
        let ownedWorkspaceID = workspaceManager?.activeWorkspaceID
        let directorySnapshot = sessionDirectory.snapshot
        return workspaces.flatMap { workspace in
            workspace.composeTabs.compactMap { tab in
                let sessionID = tab.activeAgentSessionID
                let directoryEntry = sessionID.flatMap {
                    directorySnapshot.uniqueEntry(forSessionID: $0, workspaceID: workspace.id)
                }
                if directoryEntry?.isLaneArchiving == true {
                    return nil
                }
                if let sessionID, workspaceManager?.hasActiveProvisionalAgentSession(workspaceID: workspace.id, sessionID: sessionID) == true {
                    return nil
                }
                if sessionID == nil,
                   workspace.id == ownedWorkspaceID,
                   tab.isForegroundAgentDraft || w25_tabSessionSnapshotsByTabID[tab.id]?.isUnsentForegroundComposer == true
                {
                    return nil
                }
                let localSnapshot = w25_tabSessionSnapshotsByTabID[tab.id]
                var isLive = false
                var bindingGeneration: UUID?
                var transitionGeneration: UInt64 = 0
                var hasActiveRun = false
                var hostContextWrites: AgentSessionLifecycleAuthority.HostContextWrites?
                var presentedHostPrompt: String?

                if let sessionID, !w25_hasCanonicalWorkspaceActivation,
                   let local = localSnapshot,
                   local.activeAgentSessionID == sessionID,
                   !local.isCreating
                {
                    isLive = true
                    bindingGeneration = local.persistentBinding?.generation
                    transitionGeneration = local.bindingTransitionGeneration
                    hasActiveRun = local.runState.isActive
                } else if let sessionID,
                          let entry = directoryEntry,
                          entry.tabID == tab.id,
                          !entry.isRetiring,
                          w25_runtimeScopeID == nil || entry.scopeID == w25_runtimeScopeID
                {
                    isLive = true
                    bindingGeneration = entry.bindingGeneration ?? localSnapshot?.persistentBinding?.generation
                    transitionGeneration = entry.bindingTransitionGeneration
                    hasActiveRun = entry.runState.isActive || tabsWithActiveAgentRun.contains(tab.id)
                    hostContextWrites = w25_hostContextWritesByTabID[tab.id]
                    if hostContextWrites != nil,
                       let workspaceManager, !workspaceManager.isSwitchingWorkspace,
                       ownedWorkspaceID == workspace.id,
                       let selected = workspaceManager.promptViewModel.presentedComposeTabSelection,
                       selected.workspaceID == workspace.id, selected.tabID == tab.id,
                       !workspaceManager.isSnapshotCommitSuspended(forTabID: tab.id)
                    {
                        presentedHostPrompt = workspaceManager.promptViewModel.promptText
                    }
                }

                guard isLive || (workspace.id == ownedWorkspaceID && tab.isPinned) else { return nil }
                return AgentSessionLifecycleAuthority.ProtectionClaim(
                    identity: AgentSessionLifecycleAuthority.Identity(
                        workspaceID: workspace.id,
                        tabID: tab.id,
                        sessionID: sessionID,
                        persistentBindingGeneration: bindingGeneration,
                        bindingTransitionGeneration: transitionGeneration
                    ),
                    tab: tab,
                    isLive: isLive,
                    isActive: workspace.activeComposeTabID == tab.id,
                    isPinned: tab.isPinned,
                    hasActiveRun: hasActiveRun,
                    hostContextWrites: hostContextWrites,
                    presentedHostPrompt: presentedHostPrompt
                )
            }
        }
    }

    /// Narrow lifecycle-identity adapter.
    func agentSessionLifecycleIdentity(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionLifecycleAuthority.Identity? {
        guard !runtimeHost.scope.isPendingRemoval(tabID: tabID) else { return nil }
        if let snapshot = w25_liveTabSnapshot(for: tabID),
           snapshot.activeAgentSessionID == expectedSessionID,
           let workspaceID = workspaceManager?.agentSessionLifecycleWorkspaceID(
               tabID: tabID, sessionID: expectedSessionID
           )
        {
            return AgentSessionLifecycleAuthority.Identity(
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: expectedSessionID,
                persistentBindingGeneration: snapshot.persistentBinding?.generation,
                bindingTransitionGeneration: snapshot.bindingTransitionGeneration
            )
        }
        _ = sessionDirectory.flushPendingBatch()
        if let scopeID = w25_runtimeScopeID ?? w25EnsureScopeIDCached(),
           let entry = sessionDirectory.snapshot.entry(scopeID: scopeID, tabID: tabID),
           entry.sessionID == expectedSessionID,
           let workspaceID = workspaceManager?.agentSessionLifecycleWorkspaceID(
               tabID: tabID, sessionID: expectedSessionID
           )
        {
            return AgentSessionLifecycleAuthority.Identity(
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: expectedSessionID,
                persistentBindingGeneration: entry.bindingGeneration,
                bindingTransitionGeneration: entry.bindingTransitionGeneration
            )
        }
        return nil
    }

    private func agentSessionLifecycleClaim(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionLifecycleAuthority.ProtectionClaim? {
        guard let identity = agentSessionLifecycleIdentity(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ),
            let workspace = workspaceManager?.workspace(withID: identity.workspaceID),
            let tab = workspace.composeTabs.first(where: { $0.id == tabID })
        else { return nil }
        let isRunning = w25_tabSessionSnapshotsByTabID[tabID]?.runState.isActive
            ?? tabsWithActiveAgentRun.contains(tabID)
        return AgentSessionLifecycleAuthority.ProtectionClaim(
            identity: identity,
            tab: tab,
            isLive: true,
            isActive: workspace.activeComposeTabID == tabID,
            isPinned: tab.isPinned,
            hasActiveRun: isRunning
        )
    }

    func resolveAgentSessionLifecycleMutationTarget(
        tabID: UUID,
        expectedSessionID: UUID?,
        intent: AgentSessionLifecycleAuthority.Intent
    ) throws -> AgentSessionLifecycleAuthority.MutationTarget {
        let currentSessionID = w25_tabSessionSnapshotsByTabID[tabID]?.activeAgentSessionID
            ?? w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: tabID)?.sessionID }
        guard let expectedSessionID else {
            guard workspaceManager?.composeTab(with: tabID) != nil else {
                throw MCPError.invalidParams("The Agent session target no longer exists; bind the current context again.")
            }
            if let sessionID = currentSessionID,
               let identity = agentSessionLifecycleIdentity(
                   tabID: tabID,
                   expectedSessionID: sessionID
               )
            {
                return .init(tabID: tabID, identity: identity)
            }
            return .init(tabID: tabID, identity: nil, unboundWorkspaceID: workspaceManager?.activeWorkspaceID)
        }

        guard let current = agentSessionLifecycleClaim(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ) else {
            w25_recordLifecycleEvent(.init(
                caller: .agentSessionControl,
                intent: intent,
                phase: .mutationValidation,
                decision: .rejected,
                identity: nil,
                previousSessionID: expectedSessionID,
                currentSessionID: currentSessionID,
                isPinned: workspaceManager?.composeTab(with: tabID)?.isPinned ?? false,
                isLive: w25_tabSessionSnapshotsByTabID[tabID] != nil || sessions[tabID] != nil,
                isActive: workspaceManager?.activeWorkspace?.activeComposeTabID == tabID,
                isProtected: false,
                workspaceSaveResult: "not_applicable",
                reason: AgentSessionLifecycleAuthority.RejectionReason.sessionIdentityChanged.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session binding changed before this operation completed; bind the current context again."
            )
        }
        return .init(tabID: tabID, identity: current.identity)
    }

    @discardableResult
    func requireCurrentAgentSessionLifecycleTarget(
        _ target: AgentSessionLifecycleAuthority.MutationTarget,
        intent: AgentSessionLifecycleAuthority.Intent
    ) throws -> TabSession? {
        guard let expected = target.identity else {
            guard workspaceManager?.composeTab(with: target.tabID) != nil else {
                throw MCPError.invalidParams("The Agent session target no longer exists; bind the current context again.")
            }
            return sessions[target.tabID]
        }
        guard let expectedSessionID = expected.sessionID else {
            throw MCPError.invalidParams(
                "The Agent session target has no session identity; no mutation was applied."
            )
        }
        let current = agentSessionLifecycleClaim(
            tabID: expected.tabID,
            expectedSessionID: expectedSessionID
        )
        switch w25_validateLifecycleMutationTarget(expected: expected, current: current) {
        case .success:
            return sessions[target.tabID]
        case let .failure(reason):
            let currentSessionID = w25_tabSessionSnapshotsByTabID[target.tabID]?.activeAgentSessionID
                ?? w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: target.tabID)?.sessionID }
            w25_recordLifecycleEvent(.init(
                caller: .agentSessionControl,
                intent: intent,
                phase: .mutationValidation,
                decision: .rejected,
                identity: expected,
                previousSessionID: expected.sessionID,
                currentSessionID: currentSessionID,
                isPinned: current?.isPinned ?? false,
                isLive: current?.isLive ?? false,
                isActive: current?.isActive ?? false,
                isProtected: current?.isProtected ?? false,
                workspaceSaveResult: "not_applicable",
                reason: reason.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session identity changed before this operation completed; no mutation was applied."
            )
        }
    }

    func recordAgentSessionProviderLifecycle(
        target: MCPSessionTarget,
        phase: AgentSessionLifecycleAuthority.Phase,
        decision: AgentSessionLifecycleAuthority.Decision,
        reason: String
    ) {
        let claim = target.lifecycleIdentity.flatMap { identity in
            identity.sessionID.flatMap { sessionID in
                agentSessionLifecycleClaim(tabID: identity.tabID, expectedSessionID: sessionID)
            }
        }
        let currentSessionID = w25_tabSessionSnapshotsByTabID[target.tabID]?.activeAgentSessionID
            ?? w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: target.tabID)?.sessionID }
        w25_recordLifecycleEvent(.init(
            caller: .providerLifecycle,
            intent: .providerStart,
            phase: phase,
            decision: decision,
            identity: target.lifecycleIdentity,
            previousSessionID: target.sessionID,
            currentSessionID: currentSessionID,
            isPinned: claim?.isPinned ?? false,
            isLive: claim?.isLive ?? false,
            isActive: claim?.isActive ?? false,
            isProtected: claim?.isProtected ?? false,
            workspaceSaveResult: target.lifecycleIdentity == nil ? "not_admitted" : "binding_persisted",
            reason: reason
        ))
    }

    /// Final lifecycle-admission fence used immediately before provider dispatch.
    func requireCurrentAgentSessionLifecycleAdmission(
        _ target: MCPSessionTarget
    ) throws {
        let currentSessionID = w25_tabSessionSnapshotsByTabID[target.tabID]?.activeAgentSessionID
            ?? w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: target.tabID)?.sessionID }
        guard let sessionID = target.sessionID,
              let identity = target.lifecycleIdentity,
              identity.sessionID == Optional(sessionID)
        else {
            w25_recordLifecycleEvent(.init(
                caller: .providerLifecycle,
                intent: .providerStart,
                phase: .beforeProviderStart,
                decision: .rejected,
                identity: target.lifecycleIdentity,
                previousSessionID: target.sessionID,
                currentSessionID: currentSessionID,
                isPinned: workspaceManager?.composeTab(with: target.tabID)?.isPinned ?? false,
                isLive: w25_tabSessionSnapshotsByTabID[target.tabID] != nil || sessions[target.tabID] != nil,
                isActive: workspaceManager?.activeWorkspace?.activeComposeTabID == target.tabID,
                isProtected: false,
                workspaceSaveResult: "not_admitted",
                reason: AgentSessionLifecycleAuthority.RejectionReason.sessionMissing.rawValue
            ))
            throw MCPError.invalidParams(
                "The Agent session did not retain a durable lifecycle identity. No provider was started."
            )
        }
        _ = try requireCurrentAgentSessionLifecycleTarget(
            .init(tabID: target.tabID, identity: identity),
            intent: .providerStart
        )
        if let recoveryClaim = target.recoveryClaim {
            let snapshot = w25_tabSessionSnapshotsByTabID[target.tabID]
            let snapshotIsAuthoritativeForHandle = target.creationHandle.map { handle in
                snapshot?.persistentBinding == handle.bindingToken.bindingIdentity
                    && snapshot?.bindingTransitionGeneration == handle.bindingToken.bindingTransitionGeneration
                    && snapshot?.isCreating == false
                    && snapshot?.isInterrupted == false
                    && snapshot?.terminalFailure == nil
            } ?? false
            let claimState = runtimeHost.w25SnapshotCache.withLock {
                $0.provisionalClaimStateByRecoveryID[recoveryClaim.identity.recoveryID]
            } ?? .provisional
            if claimState == .accepted, let handle = target.creationHandle,
               freshSessionCreationIsCurrent(handle),
               snapshotIsAuthoritativeForHandle
            {
                try requireSettledClaimlessMCPSessionTarget(target, discardAuthorityID: nil)
                return
            }
            guard outstandingProvisionalMCPSessionTargetMatches(target),
                  claimState == .provisional,
                  mcpSessionTargetDiscardAuthorityIsCurrent(target),
                  pendingMCPSessionTargetDiscards[recoveryClaim.identity.recoveryID] == nil,
                  retiringMCPSessionTargetDiscardSessionIDByRecoveryID[
                      recoveryClaim.identity.recoveryID
                  ] == nil
            else {
                throw MCPError.invalidParams(
                    "The Agent session recovery claim changed before provider dispatch."
                )
            }
        } else {
            try requireSettledClaimlessMCPSessionTarget(target, discardAuthorityID: nil)
        }
    }

    func installPromptManagerCascadeResolvers(_ promptManager: PromptViewModel) {
        promptManager.composeTabCascadeResolver = { [weak self] tabIDs, reason in
            guard let self else { return .init() }
            return await self.sessionTreeCascadePlan(composeTabIDs: tabIDs, includingStashed: reason == .close)
        }
        promptManager.stashedTabCascadeResolver = { [weak self] stashedTabIDs in
            guard let self else { return .init() }
            return await self.sessionTreeCascadePlan(stashedTabIDs: stashedTabIDs)
        }
        promptManager.agentSessionCascadeSnapshotResolver = makeAgentSessionCascadeSnapshotResolver()
    }

    private func makeAgentSessionCascadeSnapshotResolver() -> PromptViewModel.AgentSessionCascadeSnapshotResolver {
        { [weak self] composeTabIDs, archivedTargets, reason in
            guard let self else { return .init() }
            var plan = sessionTreeCascadePlan(composeTabIDs: composeTabIDs, includingStashed: reason == .close)
            let archivedPlan = sessionTreeCascadePlan(
                stashedTabIDs: Set(archivedTargets.map(\.stashedTabID))
            )
            plan.composeTabIDs.formUnion(archivedPlan.composeTabIDs)
            plan.archivedTargets.formUnion(archivedPlan.archivedTargets)
            return plan
        }
    }

    func isComposeTabProtectedFromSidebarArchiveSuggestion(_ tabID: UUID) -> Bool {
        if tabsWithActiveAgentRun.contains(tabID) {
            return true
        }
        if let snapshot = w25_tabSessionSnapshotsByTabID[tabID] {
            return snapshot.isUnsentForegroundComposer
                || snapshot.runState.isActive
                || snapshot.isMCPControlled
                || snapshot.hasPendingInteraction
        }
        if let scopeID = w25_runtimeScopeID,
           let entry = sessionDirectory.snapshot.entry(scopeID: scopeID, tabID: tabID)
        {
            return entry.isUnsentForegroundDraft
                || entry.runState.isActive
                || entry.isMCPControlled
                || entry.hasPendingInteraction
        }
        return true
    }

    func sessionTreeCascadePlan(
        composeTabIDs: Set<UUID> = [],
        stashedTabIDs: Set<UUID> = [],
        includingStashed: Bool = true
    ) -> PromptViewModel.AgentSessionCascadePlan {
        let rootSessionIDs = sessionTreeRootSessionIDs(composeTabIDs: composeTabIDs, stashedTabIDs: stashedTabIDs)
        guard !rootSessionIDs.isEmpty else {
            return .init()
        }
        let nodes = sessionTreeNodes()
        let descendantSessionIDs = descendantSessionTreeIDs(startingWith: rootSessionIDs, nodes: nodes)
        var composeDescendantTabIDs: Set<UUID> = []
        var stashedDescendantTabIDs: Set<UUID> = []
        for sessionID in descendantSessionIDs {
            guard let node = nodes[sessionID] else { continue }
            composeDescendantTabIDs.formUnion(node.composeTabIDs)
            if includingStashed {
                stashedDescendantTabIDs.formUnion(node.stashedTabIDs)
            }
        }
        composeDescendantTabIDs.subtract(composeTabIDs)
        stashedDescendantTabIDs.subtract(stashedTabIDs)
        return .init(
            composeTabIDs: composeDescendantTabIDs,
            archivedTargets: archivedMutationTargets(for: stashedDescendantTabIDs)
        )
    }

    private func archivedMutationTargets(
        for stashedTabIDs: Set<UUID>
    ) -> Set<PromptViewModel.ArchivedTabMutationTarget> {
        let stashedTabs = workspaceManager?.activeWorkspace?.stashedTabs ?? []
        return Set(stashedTabs.compactMap { stashedTab -> PromptViewModel.ArchivedTabMutationTarget? in
            guard stashedTabIDs.contains(stashedTab.id) else { return nil }
            return .init(stashedTabID: stashedTab.id, tabID: stashedTab.tab.id)
        })
    }

    private func sessionTreeRootSessionIDs(
        composeTabIDs: Set<UUID>,
        stashedTabIDs: Set<UUID>
    ) -> Set<UUID> {
        let currentWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let composeTabsByID = Dictionary(
            uniqueKeysWithValues: (promptManager?.currentComposeTabs ?? currentWorkspace?.composeTabs ?? [])
                .map { ($0.id, $0) }
        )
        let stashedTabsByID = Dictionary(
            uniqueKeysWithValues: (currentWorkspace?.stashedTabs ?? [])
                .map { ($0.id, $0) }
        )
        var rootSessionIDs: Set<UUID> = []
        for tabID in composeTabIDs {
            let composeTab = composeTabsByID[tabID]
            if let sessionID = composeTab.flatMap({ authoritativeSessionID(for: $0) })
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: composeTab?.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID))?.id
            {
                rootSessionIDs.insert(sessionID)
            }
        }
        for stashedTabID in stashedTabIDs {
            guard let stashedTab = stashedTabsByID[stashedTabID] else { continue }
            if let sessionID = authoritativeSessionID(for: stashedTab.tab)
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: stashedTab.tab.id))?.id
            {
                rootSessionIDs.insert(sessionID)
            }
        }
        return rootSessionIDs
    }

    func sessionTreeNodes() -> [UUID: SessionTreeNode] {
        let currentWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let composeTabs = promptManager?.currentComposeTabs ?? currentWorkspace?.composeTabs ?? []
        let stashedTabs = currentWorkspace?.stashedTabs ?? []
        let validComposeTabIDs = Set(composeTabs.map(\.id))
        let validStashedTabIDs = Set(stashedTabs.map(\.tab.id))
        let allTabs = composeTabs + stashedTabs.map(\.tab)
        var explicitSessionIDByTabID: [UUID: UUID] = [:]
        var explicitTabIDBySessionID: [UUID: UUID] = [:]
        for tab in allTabs {
            guard let sessionID = authoritativeSessionID(for: tab) else { continue }
            explicitSessionIDByTabID[tab.id] = sessionID
            explicitTabIDBySessionID[sessionID] = tab.id
        }
        var nodes: [UUID: SessionTreeNode] = [:]

        func merge(
            sessionID: UUID,
            parentSessionID: UUID?,
            composeTabID: UUID? = nil,
            stashedTabID: UUID? = nil
        ) {
            var node = nodes[sessionID] ?? SessionTreeNode()
            if node.parentSessionID == nil,
               let parentSessionID,
               parentSessionID != sessionID
            {
                node.parentSessionID = parentSessionID
            }
            if let composeTabID {
                node.composeTabIDs.insert(composeTabID)
            }
            if let stashedTabID {
                node.stashedTabIDs.insert(stashedTabID)
            }
            nodes[sessionID] = node
        }

        for (sessionID, parentSessionID) in provisionalParentSessionIDBySessionID {
            merge(sessionID: sessionID, parentSessionID: parentSessionID)
        }
        var liveSnapshotsByTabID = w25_tabSessionSnapshotsByTabID
        for (tabID, snapshot) in runtimeHost.w25SnapshotCache.withLock({ $0.tabSnapshots }) {
            liveSnapshotsByTabID[tabID] = snapshot
        }
        for snapshot in liveSnapshotsByTabID.values where validComposeTabIDs.contains(snapshot.tabID) {
            guard let sessionID = snapshot.activeAgentSessionID else { continue }
            if let explicitSessionID = explicitSessionIDByTabID[snapshot.tabID],
               explicitSessionID != sessionID
            {
                continue
            }
            merge(
                sessionID: sessionID,
                parentSessionID: snapshot.hasLoadedPersistedState ? snapshot.parentSessionID : nil,
                composeTabID: snapshot.tabID
            )
        }
        if let scopeID = w25_runtimeScopeID {
            for entry in sessionDirectory.snapshot.entries(inScope: scopeID) where validComposeTabIDs.contains(entry.tabID) {
                guard liveSnapshotsByTabID[entry.tabID] == nil,
                      let sessionID = entry.sessionID
                else { continue }
                if let explicitSessionID = explicitSessionIDByTabID[entry.tabID],
                   explicitSessionID != sessionID
                {
                    continue
                }
                merge(
                    sessionID: sessionID,
                    parentSessionID: entry.hasLoadedPersistedState ? entry.parentSessionID : nil,
                    composeTabID: entry.tabID
                )
            }
        }
        for entry in ownerValidatedSessionIndex.values {
            guard validComposeTabIDs.contains(entry.tabID) || validStashedTabIDs.contains(entry.tabID) else {
                continue
            }
            if let explicitSessionID = explicitSessionIDByTabID[entry.tabID],
               explicitSessionID != entry.id
            {
                continue
            }
            if let explicitTabID = explicitTabIDBySessionID[entry.id],
               explicitTabID != entry.tabID
            {
                continue
            }
            merge(
                sessionID: entry.id,
                parentSessionID: entry.parentSessionID,
                composeTabID: validComposeTabIDs.contains(entry.tabID) ? entry.tabID : nil
            )
        }
        for tab in composeTabs {
            if let sessionID = explicitSessionIDByTabID[tab.id]
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tab.id, tabName: tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tab.id))?.id
            {
                merge(sessionID: sessionID, parentSessionID: nil, composeTabID: tab.id)
            }
        }
        for stashedTab in stashedTabs {
            if let sessionID = explicitSessionIDByTabID[stashedTab.tab.id]
                ?? AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: stashedTab.tab.id, tabName: stashedTab.tab.name, entries: sessionIndexStore.ownerValidatedEntries(forTabID: stashedTab.tab.id))?.id
            {
                merge(sessionID: sessionID, parentSessionID: nil, stashedTabID: stashedTab.id)
            }
        }
        return nodes
    }

    private func descendantSessionTreeIDs(
        startingWith rootSessionIDs: Set<UUID>,
        nodes: [UUID: SessionTreeNode]
    ) -> Set<UUID> {
        guard !rootSessionIDs.isEmpty else { return [] }
        var childrenByParent: [UUID: Set<UUID>] = [:]
        for (sessionID, node) in nodes {
            guard let parentSessionID = node.parentSessionID,
                  parentSessionID != sessionID
            else {
                continue
            }
            childrenByParent[parentSessionID, default: []].insert(sessionID)
        }
        var visited: Set<UUID> = []
        var stack = Array(rootSessionIDs)
        while let sessionID = stack.popLast() {
            guard visited.insert(sessionID).inserted else { continue }
            if let children = childrenByParent[sessionID] {
                stack.append(contentsOf: children)
            }
        }
        return visited
    }

    static func reconciledCustomWorkflowSelection(
        _ selectedWorkflow: AgentWorkflowDefinition?,
        against customWorkflows: [AgentWorkflowDefinition]
    ) -> AgentWorkflowDefinition? {
        guard let selectedWorkflow else { return nil }
        guard let customID = selectedWorkflow.customID else {
            return selectedWorkflow
        }
        return customWorkflows.first(where: { $0.customID == customID }) ?? selectedWorkflow
    }

    static func pendingUserTurnState(from session: TabSession?) -> PendingUserTurnState {
        guard let session else {
            return PendingUserTurnState(
                workflow: nil,
                attachments: [],
                taggedFileAttachments: [],
                initialStartLocation: .local
            )
        }
        return w25_pendingUserTurnStateByObjectID[ObjectIdentifier(session)] ?? PendingUserTurnState(
            workflow: nil,
            attachments: [],
            taggedFileAttachments: [],
            initialStartLocation: .local
        )
    }

    func installPendingUserTurnState(_ pendingState: PendingUserTurnState, on destinationSession: TabSession) {
        let objectID = ObjectIdentifier(destinationSession)
        Self.w25_pendingUserTurnStateByObjectID[objectID] = pendingState
        guard let tabID = w25_tabID(for: destinationSession) else { return }
        w25_pendingUserTurnStateByTabID[tabID] = pendingState
        Task { [runtimeHost] in
            await runtimeHost.w25_installPendingUserTurnState(pendingState, tabID: tabID)
        }
    }

    func clearPendingUserTurnState(on session: TabSession?) {
        guard let session else { return }
        let objectID = ObjectIdentifier(session)
        let empty = PendingUserTurnState(
            workflow: nil,
            attachments: [],
            taggedFileAttachments: [],
            initialStartLocation: .local
        )
        Self.w25_pendingUserTurnStateByObjectID[objectID] = empty
        guard let tabID = w25_tabID(for: session) else { return }
        w25_pendingUserTurnStateByTabID[tabID] = empty
        Task { [runtimeHost] in
            await runtimeHost.w25_clearPendingUserTurnState(tabID: tabID)
        }
    }

    private func revalidateSelectedCustomWorkflows() {
        let customWorkflows = workflowStore.customWorkflows
        let targetTabID = currentTabID
        Task { [weak self] in
            guard let self else { return }
            let result = await runtimeHost.w25_reconcileCustomWorkflows(
                customWorkflows,
                currentTabID: targetTabID
            )
            if let updated = result.updatedCurrentTabWorkflow, currentTabID == targetTabID {
                selectedWorkflow = updated
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
    }

    func loadOpenChatBeforeFirstShow() {
        loadsOpenChatBeforeFirstShow = true
        if let tabID = pendingTabIDForLoad { onTabChanged(tabID) }
    }

    /// Toggle whether agent mode UI is active (used to defer heavy session loads).
    func setAgentModeActive(_ isActive: Bool) {
        #if DEBUG
            let activationStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let activationCount = isActive ? restorePerfRecorder.nextAgentActivationTrueCount() : nil
            let workspaceIDForLog = workspaceManager?.activeWorkspace?.id
        #endif
        isAgentModeActive = isActive
        loadsOpenChatBeforeFirstShow = false
        NotificationService.shared.agentNotifications.visibilityMayHaveChanged()
        guard isActive else {
            #if DEBUG
                restorePerfRecorder.log(
                    "agentActivation.inactive windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog))"
                )
            #endif
            if canonicalWorkspaceHostPreparation == nil, !w25_hasCanonicalWorkspaceActivation {
                Task { [runtimeHost] in
                    await runtimeHost.w25_stopLegacyCoordinatorsIfNoActivation()
                }
            }
            stopCodexModelsSubscription()
            stopOpenCodeModelsSubscription()
            stopCursorModelsSubscription()
            let cancelledOwner = activeSessionIndexRefreshToken?.owner
            cancelSessionIndexRefresh()
            // Not a terminal cancellation: keep the baseline/join deferred-inactive until the same owner
            // reactivates or tears down; the selected side settles not-presented (§5.5).
            if let owner = cancelledOwner ?? currentPaneOwner {
                sessionIndexStore.deferSidebarRestoreIndex(.agentModeInactive, owner: owner)
                // Selected hydration is intentionally deferred; never force a load for sidebar release.
                recordSidebarRestoreSelected(.settled(.notPresented), owner: owner)
            }
            return
        }
        updateCodexModelPolling()
        let targetTabID = pendingTabIDForLoad ?? currentTabID
        #if DEBUG
            let targetTabIDForLog = targetTabID?.uuidString.prefix(8).description ?? "nil"
            restorePerfRecorder.log(
                "agentActivation.begin windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog)) activationTrueCount=\(activationCount ?? 0) targetTabID=\(targetTabIDForLog) sessionCount=\(sessions.count) indexedSessionCount=\(sessionIndex.count)"
            )
        #endif
        pendingTabIDForLoad = nil
        activeSessionLoadInProgressTabID = targetTabID
        if let workspace = workspaceManager?.activeWorkspace,
           let owner = sessionIndexOwner,
           sessionIndexStore.isOwnerCurrent(owner),
           owner.workspaceID == workspace.id
        {
            sessionIndexStore.setSessionListCacheReady(false, for: owner)
            refreshSessionListCache(for: workspace, owner: owner)
        }
        #if DEBUG
            let tabChangeStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        onTabChanged(targetTabID)
        #if DEBUG
            if let activationStartMS {
                let tabChangeDuration = tabChangeStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                restorePerfRecorder.log(
                    "agentActivation.end windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspaceIDForLog)) activationTrueCount=\(activationCount ?? 0) targetTabID=\(targetTabIDForLog) onTabChanged=\(tabChangeDuration) total=\(restorePerfRecorder.formatElapsedMS(since: activationStartMS))"
                )
            }
        #endif
    }

    /// Removes observer registrations owned by this view model.
    ///
    /// Called from `prepareForWindowClose()` (the primary teardown path). Not
    /// called from `deinit`, which is nonisolated and cannot safely hop to
    /// @MainActor — see `deinit` and `WindowState.deinit` for the rationale.
    private func unregisterObserverRegistrations() {
        listeners.removeAll()
        cancellables.removeAll()
    }

    /// Only an independent activation can keep its originating resources without a window.
    func preservableExecutionHost() -> AgentSessionRuntimeHost? {
        let host = runtimeHost
        guard host.route.identity.kind == .independent, !w25_hostIsRetiring, w25_isHostPreservable else {
            return nil
        }
        return host
    }

    /// Withdraw this presenter before window teardown can suspend. The scope remains admitted.
    func detachExecutionForWindowClose() -> AgentSessionRuntimeHost? {
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
              let host = preservableExecutionHost()
        else { return nil }
        Task { [host] in
            _ = await host.w25_retainHostForWindowDetach()
        }
        ui.sharedSession.closeForWindow()
        windowCloseState.hasDetachedPresentation = true
        w25_syncPresentationWindowState()
        withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        detachRunPresentation()
        cleanUpClosingPresentation()
        retireEmptyDetachedHost(host)
        return host
    }

    func retireEmptyDetachedHost(_ host: AgentSessionRuntimeHost) {
        Task { [host] in
            await host.w25_retireEmptyHostIfIdle()
        }
    }

    func prepareForWindowClose() async {
        if let task = windowCloseState.preparationTask {
            await task.value
            return
        }
        guard !hasPreparedForWindowClose, !hasDetachedClosingPresentation else { return }
        if detachExecutionForWindowClose() == nil { await retireAndCancelRuntime() }
    }

    /// Quit and a non-preserving close explicitly retire the runtime. Do not reconsider detach.
    func retireRuntimeForClosingOrQuit() async {
        await retireAndCancelRuntime()
    }

    #if DEBUG
        /// Fixture cleanup deliberately retires/cancels the runtime, even after window close
        /// becomes presentation-only. Characterisation tests still call the real close entry.
        func test_retireAndCancelFixture() async {
            await retireAndCancelRuntime()
            await runtimeHost.w25_waitForAttachmentRetention()
            await test_drainSessionPersistenceAfterWindowClose()
        }
    #endif

    private func retireAndCancelRuntime() async {
        if let task = windowCloseState.preparationTask {
            await task.value
            return
        }
        guard !hasPreparedForWindowClose else { return }
        windowCloseState.hasPrepared = true
        w25_syncPresentationWindowState()
        w25_hostIsRetiring = true
        ui.sharedSession.closeForWindow()
        workspaceAdoption?.refuse()
        let closeAdmissionTask = closeOracleBackgroundWindowAdmission()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await closeAdmissionTask.value
            await performWindowClosePreparation()
        }
        windowCloseState.preparationTask = task
        await task.value
        windowCloseState.preparationTask = nil
        await detachRunPresentationAsync()
    }

    private func cleanUpClosingPresentation() {
        workspaceAdoption?.refuse()
        queuedWorkspaceSwitchOwner = nil
        unregisterObserverRegistrations()
        stopCodexModelsSubscription()
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        visibleTabSnapshotFetchTask?.cancel()
        visibleTabSnapshotFetchTask = nil
        visibleTabSnapshotFetchNeedsRerun = false
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()
        cancelSessionIndexRefresh()
        // Teardown drops the ephemeral restoration join/baseline; nothing publishes into a successor.
        sessionIndexStore.abandonSidebarRestore(owner: nil)
    }

    private func performWindowClosePreparation() async {
        cleanUpClosingPresentation()
        await runtimeHost.w25_cancelAllWorkspaceSwitchBackgroundCleanup()
        await w25_drainPendingDraftWrites()
        await runtimeHost.w25_beginAndDrainWindowCloseRetirement(
            windowID: windowID,
            approvalStore: applyEditsApprovalStore,
            cancelRun: { [weak self] tabID in
                guard let self else { return }
                await self.cancelAgentRun(tabID: tabID, origin: .internalLifecycle)
            },
            releaseWorktree: { [weak self] sessionID in
                guard let self else { return }
                await releaseSessionWorktreeOwnership(sessionID: sessionID)
            }
        )
        // Window teardown drops ephemeral presentation state; late producers find no current attempt.
        transcriptRestoration.removeAll()
        liveActivationContinuation = nil
        activeTranscriptPresentationScope = nil
    }

    func stopCodexSessionsForManagedLogout() async {
        await runtimeHost.w25_stopCodexSessionsForManagedLogout(
            approvalStore: applyEditsApprovalStore,
            cancelRun: { [weak self] tabID in
                guard let self else { return }
                await cancelAgentRun(
                    tabID: tabID,
                    completion: .terminalTeardownCompleted,
                    origin: .internalLifecycle
                )
            }
        )
    }

    func prepareSessionForWindowClose(_ session: TabSession) async {
        guard let tabID = w25_tabID(for: session) else { return }
        removePendingUIRefresh(for: tabID)
        await runtimeHost.w25_prepareSessionForWindowClose(
            tabID: tabID,
            approvalStore: applyEditsApprovalStore,
            cancelRun: { [weak self] targetTabID in
                guard let self else { return }
                await cancelAgentRun(tabID: targetTabID, origin: .internalLifecycle)
            },
            releaseWorktree: { [weak self] sessionID in
                guard let self else { return }
                await releaseSessionWorktreeOwnership(sessionID: sessionID)
            }
        )
    }
}

// MARK: - Main-Actor Lifecycle Projection Reconciler

/// Main-actor workspace/tab projection reconciler matching `AgentSessionLifecycleAuthority.reconcileProjection`.
@MainActor
final class MainActorLifecycleProjectionReconciler {
    private struct ProjectionTabState: Equatable {
        let composeTabs: [ComposeTabState]
        let stashedTabs: [StashedTab]

        init(_ workspace: WorkspaceModel) {
            composeTabs = workspace.composeTabs
            stashedTabs = workspace.stashedTabs
        }
    }

    private enum RepairedProjectionState: Equatable {
        case tabs(ProjectionTabState)
        case restoredWorkspace(WorkspaceModel)
    }

    private struct RepairNotificationState {
        let baseline: AgentSessionLifecycleAuthority.ProjectionRepairBaseline
        var lastNotifiedRepair: RepairedProjectionState?
    }

    private var repairNotificationsByWorkspaceID: [UUID: RepairNotificationState] = [:]

    func reconcileProjection(
        projectedWorkspaces: [WorkspaceModel],
        currentWorkspaces: [WorkspaceModel],
        claims: [AgentSessionLifecycleAuthority.ProtectionClaim],
        repairBaselines: [UUID: AgentSessionLifecycleAuthority.ProjectionRepairBaseline] = [:],
        recordEvent: (AgentSessionLifecycleAuthority.Event) -> Void
    ) -> AgentSessionLifecycleAuthority.ProjectionOutcome {
        let protectedClaims = claims.filter(\.isProtected)
        let currentByID = Dictionary(
            currentWorkspaces.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let protectedIDs = Set(protectedClaims.map(\.identity.workspaceID))
        repairNotificationsByWorkspaceID = repairNotificationsByWorkspaceID.filter {
            protectedIDs.contains($0.key) && currentByID[$0.key]?.isEphemeral == false
        }
        for (workspaceID, baseline) in repairBaselines
            where protectedIDs.contains(workspaceID) && currentByID[workspaceID]?.isEphemeral == false
        {
            if let previous = repairNotificationsByWorkspaceID[workspaceID]?.baseline,
               case let .working(previousRevision, _) = previous,
               case let .working(revision, _) = baseline,
               revision < previousRevision
            {
                continue
            }
            if repairNotificationsByWorkspaceID[workspaceID]?.baseline != baseline {
                repairNotificationsByWorkspaceID[workspaceID] = RepairNotificationState(baseline: baseline)
            }
        }
        guard !protectedClaims.isEmpty else {
            return .init(
                workspaces: projectedWorkspaces,
                protectedWorkspaceIDs: [],
                protectedClaimCount: 0,
                newlyRequiredRepairWorkspaceIDs: []
            )
        }

        let claimsByWorkspace = Dictionary(grouping: protectedClaims, by: { $0.identity.workspaceID })
        var reconciled = projectedWorkspaces
        var protectedWorkspaceIDs = Set<UUID>()
        var protectedClaimCount = 0
        var newlyRequiredRepairWorkspaceIDs = Set<UUID>()
        var adoptedHostContextCommitIDs = Set<UUID>()
        var adoptedHostContextTabs: [WorkspaceSelectionIdentity: AgentSessionLifecycleAuthority.HostContextCommit] = [:]

        for (workspaceID, workspaceClaims) in claimsByWorkspace {
            guard let currentWorkspace = currentByID[workspaceID] else { continue }
            let projectedIndex: Int
            if let existingIndex = reconciled.firstIndex(where: { $0.id == workspaceID }) {
                projectedIndex = existingIndex
            } else {
                reconciled.append(currentWorkspace)
                projectedIndex = reconciled.index(before: reconciled.endIndex)
                protectedWorkspaceIDs.insert(workspaceID)
                protectedClaimCount += workspaceClaims.count
                if requiresRepairNotification(
                    workspaceID: workspaceID,
                    baseline: repairBaselines[workspaceID],
                    repairedState: .restoredWorkspace(currentWorkspace)
                ) {
                    newlyRequiredRepairWorkspaceIDs.insert(workspaceID)
                    recordProjectionProtection(
                        claims: workspaceClaims,
                        previousTabs: [],
                        reason: "workspace_missing_from_projection",
                        recordEvent: recordEvent
                    )
                }
                continue
            }

            let previous = reconciled[projectedIndex]
            var next = previous
            let protectedTabIDs = Set(workspaceClaims.map(\.identity.tabID))
            next.stashedTabs.removeAll { protectedTabIDs.contains($0.tab.id) }

            let previousTabsByID = Dictionary(previous.composeTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let previousStashedTabIDs = Set(previous.stashedTabs.map(\.tab.id))
            let currentIndicesByID = Dictionary(currentWorkspace.composeTabs.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            var nextIndicesByID: [UUID: Int] = [:]
            var sessionCarriers: [UUID: Set<Int>] = [:]
            func indexTabs() {
                nextIndicesByID.removeAll(keepingCapacity: true)
                sessionCarriers.removeAll(keepingCapacity: true)
                for (index, tab) in next.composeTabs.enumerated() {
                    if nextIndicesByID[tab.id] == nil { nextIndicesByID[tab.id] = index }
                    if let sessionID = tab.activeAgentSessionID {
                        sessionCarriers[sessionID, default: []].insert(index)
                    }
                }
            }
            indexTabs()
            var preservedTabsByID: [UUID: ComposeTabState] = [:]
            for claim in workspaceClaims {
                let tabID = claim.identity.tabID
                if let sessionID = claim.identity.sessionID {
                    for tabIndex in sessionCarriers[sessionID] ?? [] {
                        guard next.composeTabs[tabIndex].id != tabID else { continue }
                        next.composeTabs[tabIndex].activeAgentSessionID = nil
                        sessionCarriers[sessionID]?.remove(tabIndex)
                    }
                }
                if let index = nextIndicesByID[tabID] {
                    if let previousSessionID = next.composeTabs[index].activeAgentSessionID {
                        sessionCarriers[previousSessionID]?.remove(index)
                    }
                    var preserved = claim.tab
                    let canonical = next.composeTabs[index]
                    if let commit = claim.hostContextWrites?.matching(canonical),
                       commit.after.sessionID == claim.identity.sessionID,
                       preserved.activeAgentSessionID == claim.identity.sessionID
                    {
                        if let livePrompt = claim.presentedHostPrompt, preserved.promptText == commit.before.promptText {
                            preserved.promptText = livePrompt
                        }
                        preserved = commit.applying(to: preserved)
                        preserved.lastModified = max(preserved.lastModified, canonical.lastModified)
                        adoptedHostContextCommitIDs.insert(commit.id)
                        adoptedHostContextTabs[WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID)] = commit
                    }
                    if preserved.hasDefaultName, !canonical.hasDefaultName,
                       canonical.activeAgentSessionID == claim.identity.sessionID
                    {
                        preserved.name = canonical.name
                        preserved.lastModified = max(preserved.lastModified, canonical.lastModified)
                    }
                    preservedTabsByID[tabID] = preserved
                    next.composeTabs[index] = preserved
                    if let sessionID = preserved.activeAgentSessionID {
                        sessionCarriers[sessionID, default: []].insert(index)
                    }
                    if preserved.id != tabID { indexTabs() }
                } else if let localIndex = currentIndicesByID[tabID] {
                    next.composeTabs.insert(claim.tab, at: min(localIndex, next.composeTabs.count))
                    indexTabs()
                } else {
                    let index = next.composeTabs.count
                    next.composeTabs.append(claim.tab)
                    if nextIndicesByID[claim.tab.id] == nil { nextIndicesByID[claim.tab.id] = index }
                    if let sessionID = claim.tab.activeAgentSessionID {
                        sessionCarriers[sessionID, default: []].insert(index)
                    }
                }
            }

            guard next != previous else { continue }
            reconciled[projectedIndex] = next
            protectedWorkspaceIDs.insert(workspaceID)
            let changedClaims = workspaceClaims.filter { claim in
                let previousTab = previousTabsByID[claim.identity.tabID]
                let expectedTab = preservedTabsByID[claim.identity.tabID] ?? claim.tab
                return previousTab != expectedTab
                    || previousStashedTabIDs.contains(claim.identity.tabID)
            }
            protectedClaimCount += changedClaims.count
            if requiresRepairNotification(
                workspaceID: workspaceID,
                baseline: repairBaselines[workspaceID],
                repairedState: .tabs(ProjectionTabState(next))
            ) {
                newlyRequiredRepairWorkspaceIDs.insert(workspaceID)
                recordProjectionProtection(
                    claims: changedClaims,
                    previousTabs: previous.composeTabs,
                    reason: "stale_projection_reconciled",
                    recordEvent: recordEvent
                )
            }
        }

        return .init(
            workspaces: reconciled,
            protectedWorkspaceIDs: protectedWorkspaceIDs,
            protectedClaimCount: protectedClaimCount,
            newlyRequiredRepairWorkspaceIDs: newlyRequiredRepairWorkspaceIDs,
            adoptedHostContextCommitIDs: adoptedHostContextCommitIDs,
            adoptedHostContextTabs: adoptedHostContextTabs
        )
    }

    private func requiresRepairNotification(
        workspaceID: UUID,
        baseline: AgentSessionLifecycleAuthority.ProjectionRepairBaseline?,
        repairedState: RepairedProjectionState
    ) -> Bool {
        guard let baseline else { return true }
        guard var notification = repairNotificationsByWorkspaceID[workspaceID],
              notification.baseline == baseline
        else { return false }
        guard notification.lastNotifiedRepair != repairedState else { return false }
        notification.lastNotifiedRepair = repairedState
        repairNotificationsByWorkspaceID[workspaceID] = notification
        return true
    }

    private func recordProjectionProtection(
        claims: [AgentSessionLifecycleAuthority.ProtectionClaim],
        previousTabs: [ComposeTabState],
        reason: String,
        recordEvent: (AgentSessionLifecycleAuthority.Event) -> Void
    ) {
        for claim in claims.prefix(8) {
            let previousSessionID = previousTabs
                .first(where: { $0.id == claim.identity.tabID })?
                .activeAgentSessionID
            recordEvent(.init(
                caller: .domainProjection,
                intent: .applyProjection,
                phase: .projectionReconciliation,
                decision: .protected,
                identity: claim.identity,
                previousSessionID: previousSessionID,
                currentSessionID: claim.identity.sessionID,
                isPinned: claim.isPinned,
                isLive: claim.isLive,
                isActive: claim.isActive,
                isProtected: true,
                workspaceSaveResult: "pending_recovery",
                reason: reason
            ))
        }
    }
}
