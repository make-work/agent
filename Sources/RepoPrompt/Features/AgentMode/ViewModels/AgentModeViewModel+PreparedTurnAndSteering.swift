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
    // MARK: - Managed cross-session steer

    var runtimeInputEnvironmentSource: @MainActor () -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        runtimeHost.w25RuntimeInputEnvironmentSource(hadWorkspaceOwner: workspaceManager != nil) { [weak manager = workspaceManager] in
            manager.map { ($0.activeWorkspaceID, true) } ?? (nil, false)
        }
    }

    func managedInputEnvironment() -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        runtimeInputEnvironmentSource()
    }

    /// The provider route a managed cross-session steer would take right now, following
    /// `submitPreparedUserTurn`'s own branch order, or `nil` when no managed route exists.
    ///
    /// It lives beside submission because classification happens before the attributed row exists.
    /// An idle target uses the durable send transaction. ACP's serialized queue carries managed
    /// context through flush and follow-up, and only local draft text can return to the composer.
    func agentSessionLinkManagedSteerRoute(for session: TabSession) -> AgentSessionLinkManagedSteerRoute? {
        runtimeHost.w25ManagedSteerRoute(for: session)
    }

    /// Appends one attributed managed-steer row and hands its framed text to the provider route,
    /// synchronously, exactly as a local composer submission would — minus every piece of composer
    /// state. The caller has already won the authority fence and classified `route` in this same
    /// main-actor pass; the provider-level outcome arrives on `turn.sink`.
    ///
    /// - Returns: `false` when the submission path refused before appending anything.
    @discardableResult
    func submitAgentSessionLinkManagedSteer(
        tabID: UUID,
        session: TabSession,
        displayText: String,
        turn: AgentSessionLinkManagedTurn,
        route: AgentSessionLinkManagedSteerRoute
    ) -> Bool {
        submitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText,
            turn: AgentNoncomposerTurn(managed: turn), route: route
        )
    }

    /// App-authored scope decisions use ordinary noncomposer submission, never the user's draft,
    /// attachments, workflow, or interview preference. Busy sessions retain the notice at its owner.
    func submitDelegationDecision(
        _ batch: AgentDelegationDecisionBatch, tabID: UUID, expectedSessionID: UUID, stopFence: AgentRunStartStopFence,
        resuming persisted: AgentSessionLinkSendDelivery? = nil
    ) async -> DelegationDecisionDeliveryOutcome {
        await runtimeHost.w25SubmitDelegationDecision(
            batch, tabID: tabID, expectedSessionID: expectedSessionID, fence: .init(stopFence),
            persistedItemID: persisted?.targetItemID, acceptedAt: persisted?.acceptedAt,
            isTerminating: WindowStatesManager.shared.isTerminating, bridge: w25PreparedTurnBridge
        ) { [weak self] in
            await self?.w25IsDelegationWindowCurrent() == true
        }
    }

    private func w25IsDelegationWindowCurrent() -> Bool {
        !WindowStatesManager.shared.isTerminating
            && WindowStatesManager.shared.allWindows.contains { $0.windowID == self.windowID && !$0.isClosing && $0.agentModeViewModel === self }
    }

    static func delegationDecisionOutcome(_ outcome: AgentSessionLinkSendTransactionOutcome) -> DelegationDecisionDeliveryOutcome {
        AgentSessionRuntimeHost.w25DelegationDecisionOutcome(outcome)
    }

    /// Shares prepared submission and provider settlement without borrowing link authority.
    @discardableResult
    func submitNoncomposerSteer(
        tabID: UUID,
        session: TabSession,
        displayText: String,
        turn: AgentNoncomposerTurn,
        route: AgentSessionLinkManagedSteerRoute,
        workflow: AgentWorkflowDefinition? = nil,
        originatingCommand: AgentSessionRuntimeStore.Command? = nil,
        routeIsCurrent: (@MainActor () -> Bool)? = nil
    ) -> Bool {
        runtimeHost.w25SubmitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText, turn: turn, route: route, workflow: workflow,
            environment: routeIsCurrent.map { managedInputEnvironment().requiring($0) } ?? managedInputEnvironment(),
            originatingCommand: originatingCommand
        )
    }

    static func agentSessionLinkManagedSteerOutcome(
        for state: CodexSteerAckTracker.TerminalState
    ) -> AgentSessionLinkManagedSteerOutcome {
        AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcome(for: state)
    }

    /// Non-mutating ordinary text composition, shared by submission and destination preview.
    func composeOrdinaryUserTurnText(
        _ text: String, computerUseArmed: Bool, includesInterview: Bool, workflow: AgentWorkflowDefinition?,
        includeBuiltInCleanupGuidance: Bool
    ) -> String {
        runtimeHost.w25ComposeOrdinaryUserTurnText(
            text, computerUseArmed: computerUseArmed, includesInterview: includesInterview, workflow: workflow,
            includeBuiltInCleanupGuidance: includeBuiltInCleanupGuidance
        )
    }

    var w25PreparedTurnBridge: AgentSessionRuntimeHost.W25PreparedTurnBridge {
        let host = runtimeHost
        _ = persistenceRuntime
        let beforeAdmission: (@Sendable (TabSession) async -> Void)?
        let afterTaggedPreparation: (@Sendable (TabSession) async -> Void)?
        let afterAttachmentRestartStop: (@Sendable () async -> Void)?
        let attachmentRestartFinished: (@Sendable () async -> Void)?
        #if DEBUG
            beforeAdmission = { [weak self] in await self?.w25BeforeProviderSwitchScheduledAdmission($0) }
            afterTaggedPreparation = { [weak self] in await self?.w25AfterExplicitTaggedFilePreparation($0) }
            afterAttachmentRestartStop = { [weak self] in await self?.w25AfterClaudeAttachmentSelfCancel() }
            attachmentRestartFinished = { [weak self] in await self?.w25ClaudeAttachmentRestartFinished() }
        #else
            beforeAdmission = nil
            afterTaggedPreparation = nil
            afterAttachmentRestartStop = nil
            attachmentRestartFinished = nil
        #endif
        return .init(
            includeCleanupGuidance: GlobalSettingsStore.sharedSessionSettings().showBuiltInWorkflowCleanupGuidance,
            staleMessage: Self.staleComposerSubmitTargetMessage,
            workspaceID: { [weak self] in self?.workspaceManager?.activeWorkspaceID },
            presenterIsCurrent: { [weak self] in await self?.w25PresenterIsCurrent(host) == true },
            liveWorkspaceID: { [weak self] in await self?.w25LiveWorkspaceID() },
            publishWorkflowAsync: { [weak self] tabID, workflow in
                await self?.w25PublishWorkflowIfCurrent(tabID: tabID, workflow: workflow, host: host)
            },
            interviewFirst: { [weak self] in self?.interviewFirst == true },
            clearInterviewFirst: { [weak self] in self?.interviewFirst = false },
            publishWorkflow: { [weak self] tabID, workflow in
                self?.w25PublishWorkflowIfCurrent(tabID: tabID, workflow: workflow, host: host)
            },
            autoSelect: { [weak self] in self?.autoSelectTaggedFilesForTurn(tabID: $0, text: $1, taggedFileAttachments: $2) },
            makeTarget: { [weak self] in self?.makeComposerSubmitTarget(tabID: $0, session: $1) },
            claim: { [self] in claimComposerSubmitAttempt($0, requireActiveTabOwnership: false) },
            recordResult: { [weak self] in self?.recordManualComposerResult($0, claim: $1) },
            providerInput: { [self] in providerInputRuntime },
            workspacePaths: { [weak self] in await self?.currentWorkspacePaths() ?? [] },
            workspaceSource: { [weak self] in await self?.providerWorkspaceSource(tabID: $0, session: $1) },
            hasMCPServer: { [weak self] in await self?.w25HasMCPServer() == true },
            wakeControlledWaiters: { [weak self] in
                self?.wakeCurrentMCPWaitersForSteeringRequestFireAndForget(
                    for: $0, steeringMessage: $1, source: "manual-active-submit-controlled-session", scope: $2
                )
            },
            legacyEndpoint: { [weak self] tabID, sessionID in
                await self?.w25LegacyEndpoint(tabID: tabID, sessionID: sessionID)
            },
            start: { [weak self] tabID, text, files, tags, codex, workflow, options, preparation in
                await self?.startAgentRun(
                    tabID: tabID, initialMessage: text, attachments: files, taggedFileAttachments: tags, codexFallbackContext: codex,
                    appliedWorkflow: workflow, directStartOptions: options, providerSwitchPreparation: preparation
                )
            },
            cancelForRestart: { [weak self] in await self?.cancelAgentRun(tabID: $0, origin: .internalLifecycle) },
            beforeAdmission: beforeAdmission, afterTaggedPreparation: afterTaggedPreparation,
            afterAttachmentRestartStop: afterAttachmentRestartStop, attachmentRestartFinished: attachmentRestartFinished,
            initializeLegacyRunService: { [weak self] in
                #if DEBUG
                    if let self, canonicalWorkspaceHostPreparation == nil, runtimeHost.workspaceActivation == nil { _ = runService }
                #endif
            },
            codexLog: { Self.logCodexDebug($0) }, steeringLog: { Self.steeringDebugLog($0) }
        )
    }

    private func w25PresenterIsCurrent(_ host: AgentSessionRuntimeHost) -> Bool { runtimeHost === host }
    private func w25LiveWorkspaceID() -> UUID? { workspaceManager?.activeWorkspaceID }
    private func w25HasMCPServer() -> Bool { mcpServer != nil }

    private func w25PublishWorkflowIfCurrent(tabID: UUID, workflow: AgentWorkflowDefinition?, host: AgentSessionRuntimeHost) {
        guard runtimeHost === host, currentTabID == tabID else { return }
        selectedWorkflow = workflow
    }

    private func w25LegacyEndpoint(tabID: UUID, sessionID: UUID) -> AgentSessionRuntimeHost.W25EndpointIdentity? {
        agentSessionLifecycleIdentity(tabID: tabID, expectedSessionID: sessionID)?
            .monitorEndpoint(windowID: windowID).map(AgentSessionRuntimeHost.W25EndpointIdentity.init)
    }

    #if DEBUG
        private func w25BeforeProviderSwitchScheduledAdmission(_ session: TabSession) async {
            await test_beforeProviderSwitchScheduledAdmission?(session)
        }

        private func w25AfterExplicitTaggedFilePreparation(_ session: TabSession) async {
            await test_afterExplicitTaggedFilePreparation?(session)
        }

        private func w25AfterClaudeAttachmentSelfCancel() async {
            await test_afterClaudeAttachmentSelfCancel?()
        }

        private func w25ClaudeAttachmentRestartFinished() {
            test_claudeAttachmentRestartFinished?()
        }
    #endif

    @discardableResult
    func submitPreparedUserTurn(
        tabID: UUID,
        session: TabSession,
        trimmedText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        restorationSelectedWorkflow: AgentWorkflowDefinition? = nil,
        restorationSelectedWorkflowMutationGeneration: UInt64? = nil,
        managedTurn: AgentNoncomposerTurn? = nil,
        delegationDecisionBatch: AgentDelegationDecisionBatch? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation? = nil,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil,
        preparedTaggedInput: String? = nil,
        consumesComposerState: Bool = true,
        rowID: UUID? = nil,
        mayStillSend: (@MainActor () -> Bool)? = nil,
        scheduledProviderSwitchSubmission: ((Task<UserTurnSubmissionResult, Never>) -> Void)? = nil,
        waitingInstructionReceipt: ((AgentSessionLinkManagedSteerSink) -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        runtimeHost.w25SubmitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend, taggedFilesToSend: taggedFilesToSend, activeWorkflow: activeWorkflow,
            nativePreparedTurn: nativePreparedTurn, codexAttemptID: codexAttemptID, rawDraftText: rawDraftText,
            composerOrigin: composerOrigin, restorationSelectedWorkflow: restorationSelectedWorkflow, restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            managedTurn: managedTurn, delegationDecisionBatch: delegationDecisionBatch, stopFence: stopFence,
            isLocalComposerInput: isLocalComposerInput, remoteInterviewFirst: remoteInterviewFirst, providerSwitchPreparation: providerSwitchPreparation,
            providerSwitchClaim: providerSwitchClaim, preparedTaggedInput: preparedTaggedInput, consumesComposerState: consumesComposerState,
            rowID: rowID, mayStillSend: mayStillSend, scheduledProviderSwitchSubmission: scheduledProviderSwitchSubmission,
            waitingInstructionReceipt: waitingInstructionReceipt,
            bridge: w25PreparedTurnBridge
        )
    }

    func activeProviderSteeringRoute(
        for session: TabSession,
        attachments: [AgentFileAttachment] = []
    ) -> ActiveProviderSteeringRoute? {
        runtimeHost.w25ActiveProviderSteeringRoute(for: session, attachments: attachments)
    }

    typealias NativeControlProgressRestoreState = AgentSessionComposerSubmitRuntime.NativeControlProgressRestoreState

    func appendOptimisticGoalObjectiveUserBubbleIfNeeded(
        action: CodexAgentModeCoordinator.GoalSlashAction?, session: TabSession, workflow: AgentWorkflowDefinition?,
        composerOrigin: AgentUserInputOrigin? = nil
    ) {
        runtimeHost.w25AppendOptimisticGoalObjectiveUserBubbleIfNeeded(action: action, session: session, workflow: workflow, composerOrigin: composerOrigin)
    }

    func beginNativeSlashControlProgressIfNeeded(
        command: CodexAgentModeCoordinator.NativeSlashCommand, action: CodexAgentModeCoordinator.GoalSlashAction?, session: TabSession
    ) -> NativeControlProgressRestoreState? {
        runtimeHost.w25BeginNativeSlashControlProgressIfNeeded(command: command, action: action, session: session, bridge: w25UserTurnBridge)
    }

    func submitNativeSlashCommandAfterHydration(
        tabID: UUID, invocation: ResolvedNativeSlashCommand, selectedWorkflowForGoal: AgentWorkflowDefinition?,
        progressRestoreState: NativeControlProgressRestoreState?
    ) async -> CodexAgentModeCoordinator.NativeSlashCommandExecutionResult? {
        await submitNativeSlashCommandAfterHydration(
            tabID: tabID, invocation: invocation, selectedWorkflowForGoal: selectedWorkflowForGoal,
            progressRestoreState: progressRestoreState, inputIsCurrent: { true }
        )
    }

    func submitNativeSlashCommandAfterHydration(
        tabID: UUID, invocation: ResolvedNativeSlashCommand, selectedWorkflowForGoal: AgentWorkflowDefinition?,
        progressRestoreState: NativeControlProgressRestoreState?, inputIsCurrent: @escaping @MainActor () -> Bool
    ) async -> CodexAgentModeCoordinator.NativeSlashCommandExecutionResult? {
        await runtimeHost.w25SubmitNativeSlashCommandAfterHydration(
            tabID: tabID, invocation: invocation, selectedWorkflowForGoal: selectedWorkflowForGoal,
            progressRestoreState: progressRestoreState, inputIsCurrent: { @MainActor in inputIsCurrent() }, bridge: w25UserTurnBridge
        )
    }

    func resolvedNativeSlashCommand(
        in text: String, session: TabSession, destination: AgentProviderKind? = nil
    ) -> ResolvedNativeSlashCommand? {
        runtimeHost.w25ResolvedNativeSlashCommand(in: text, session: session, destination: destination)
    }

    func composeProviderSwitchPreviewDraft(_ composition: ProviderSwitchComposition, destination: AgentProviderKind, session: TabSession) -> String {
        runtimeHost.w25ComposeProviderSwitchPreviewDraft(composition, destination: destination, session: session)
    }

    func prepareNativeSlashPreparedUserTurn(_ invocation: ResolvedNativeSlashCommand) -> NativeSlashPreparedUserTurn {
        runtimeHost.w25PrepareNativeSlashPreparedUserTurn(invocation)
    }

    func validateNativeSlashCommandUsage(
        _ invocation: ResolvedNativeSlashCommand, session: TabSession, attachments: [AgentFileAttachment],
        taggedFiles: [AgentTaggedFileAttachment], activeWorkflow: AgentWorkflowDefinition?,
        deferComputerUseRuntimeCheckUntilArming: Bool = false
    ) -> UserTurnSubmissionResult? {
        runtimeHost.w25ValidateNativeSlashCommandUsage(
            invocation, session: session, attachments: attachments, taggedFiles: taggedFiles, activeWorkflow: activeWorkflow,
            deferComputerUseRuntimeCheckUntilArming: deferComputerUseRuntimeCheckUntilArming
        )
    }

    func validateSlashSkillUsage(
        in text: String, activeWorkflow: AgentWorkflowDefinition?, agentKind: AgentProviderKind
    ) -> UserTurnSubmissionResult? {
        runtimeHost.w25SlashSkillUsageFailure(in: text, activeWorkflow: activeWorkflow, agentKind: agentKind, input: providerInputRuntime)
            .map { .blocked(message: $0) }
    }

    #if DEBUG
        static func test_mcpActiveInstructionDeliverySignalTiming(
            selectedAgent: AgentProviderKind,
            hasNativeSteeringRoute: Bool
        ) -> MCPActiveInstructionDeliverySignalTiming {
            if hasNativeSteeringRoute {
                return .afterProviderSend
            }
            return selectedAgent == .codexExec
                ? .afterProviderSend
                : .afterOptimisticSubmit
        }
    #endif

    static let attachmentPathNoteHeader = AgentSessionProviderInputRuntime.attachmentPathNoteHeader

    private func autoSelectTaggedFilesForTurn(
        tabID: UUID,
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) {
        guard Self.shouldAttemptTaggedFileAutoSelection(
            text: text,
            taggedFileAttachments: taggedFileAttachments
        ) else {
            return
        }

        Task { [weak self] in
            await self?.promoteSelectionPathsToFullContext(
                tabID: tabID,
                rawPaths: Self.taggedSelectionRawPaths(text: text, taggedFileAttachments: taggedFileAttachments)
            )
        }
    }

    private static func taggedSelectionRawPaths(
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) -> [String] {
        var rawPaths: [String] = []
        rawPaths.reserveCapacity(AgentSessionProviderInputRuntime.extractTaggedPaths(from: text).count + taggedFileAttachments.count)
        rawPaths.append(contentsOf: AgentSessionProviderInputRuntime.extractTaggedPaths(from: text))
        rawPaths.append(contentsOf: taggedFileAttachments.map(\.relativePath))
        return rawPaths
    }

    func promoteSelectionPathsToFullContext(
        tabID: UUID,
        rawPaths: [String]
    ) async {
        guard !rawPaths.isEmpty,
              let promptManager,
              let workspaceManager
        else {
            return
        }

        let store = promptManager.workspaceFileContextStore
        let lookupContext = await agentWorkspaceLookupContext(tabID: tabID, session: session(for: tabID, createIfNeeded: false))
        let resolvedPaths = await resolvedWorkspaceTaggedSelectionPaths(
            rawPaths: rawPaths,
            store: store,
            lookupContext: lookupContext
        )
        guard !resolvedPaths.isEmpty else { return }

        if promptManager.activeComposeTabID == tabID {
            workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        guard var tab = workspaceManager.composeTab(with: tabID) else { return }
        let updatedSelection = Self.selectionByPromotingPathsToFullSelection(
            tab.selection,
            paths: resolvedPaths,
            lookupContext: lookupContext
        )
        guard updatedSelection != tab.selection else { return }
        tab.selection = updatedSelection
        workspaceManager.updateComposeTabStoredOnly(tab)
    }

    static func shouldAttemptTaggedFileAutoSelection(
        text: String,
        taggedFileAttachments: [AgentTaggedFileAttachment]
    ) -> Bool {
        !taggedFileAttachments.isEmpty || !AgentSessionProviderInputRuntime.extractTaggedPaths(from: text).isEmpty
    }

    private func resolvedWorkspaceTaggedSelectionPaths(
        rawPaths: [String],
        store: WorkspaceFileContextStore,
        lookupContext: WorkspaceLookupContext
    ) async -> [String] {
        var normalizedPaths: [String] = []
        normalizedPaths.reserveCapacity(rawPaths.count)
        var seenInputs = Set<String>()
        for rawPath in rawPaths {
            let normalizedPath = AgentSessionProviderInputRuntime.unescapeTaggedPath(rawPath)
            guard !normalizedPath.isEmpty, seenInputs.insert(normalizedPath).inserted else { continue }
            normalizedPaths.append(normalizedPath)
        }
        guard !normalizedPaths.isEmpty else { return [] }

        let translatedPaths = normalizedPaths.map { lookupContext.translateInputPath($0) }
        let requests = translatedPaths.map {
            WorkspacePathLookupRequest(userPath: $0, profile: .mcpRead, rootScope: lookupContext.rootScope)
        }
        let lookupResults = await store.lookupPaths(requests)
        var resolvedPaths: [String] = []
        resolvedPaths.reserveCapacity(normalizedPaths.count)
        var seenResolved = Set<String>()
        for translatedPath in translatedPaths {
            guard let file = lookupResults[translatedPath]?.file else { continue }
            let physicalPath = file.standardizedFullPath
            guard seenResolved.insert(physicalPath).inserted else { continue }
            resolvedPaths.append(lookupContext.displayPath(forPhysicalPath: physicalPath, display: .full))
        }
        return resolvedPaths
    }

    nonisolated static func selectionByPromotingPathsToFullSelection(
        _ selection: StoredSelection,
        paths: [String],
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) -> StoredSelection {
        let logicalSelection = lookupContext.logicalizeSelection(selection)
        let promotedPaths = StoredSelectionPathNormalization.standardizedPaths(paths)
        guard !promotedPaths.isEmpty else { return logicalSelection == selection ? selection : logicalSelection }

        let existingPaths = StoredSelectionPathNormalization.standardizedPaths(logicalSelection.selectedPaths)
        let existingSlices = StoredSelectionPathNormalization.standardizedSlices(logicalSelection.slices)
        let promotedKeys = Set(promotedPaths.map { physicalizedSelectionKey($0, lookupContext: lookupContext) })

        var mergedPaths = existingPaths
        var seen = Set(existingPaths.map { physicalizedSelectionKey($0, lookupContext: lookupContext) })
        for path in promotedPaths where seen.insert(physicalizedSelectionKey(path, lookupContext: lookupContext)).inserted {
            mergedPaths.append(path)
        }

        let filteredSlices = existingSlices.filter {
            !promotedKeys.contains(physicalizedSelectionKey($0.key, lookupContext: lookupContext))
        }

        let normalizedSelection = StoredSelection(
            selectedPaths: existingPaths,
            manualCodemapPaths: logicalSelection.manualCodemapPaths,
            slices: existingSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
        let updatedSelection = StoredSelection(
            selectedPaths: mergedPaths,
            manualCodemapPaths: logicalSelection.manualCodemapPaths.filter {
                !promotedKeys.contains(physicalizedSelectionKey($0, lookupContext: lookupContext))
            },
            slices: filteredSlices,
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
        return updatedSelection == normalizedSelection && logicalSelection == selection ? selection : updatedSelection
    }

    private nonisolated static func physicalizedSelectionKey(
        _ path: String,
        lookupContext: WorkspaceLookupContext
    ) -> String {
        let translated = lookupContext.translateInputPath(path)
        let expanded = (translated as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return StandardizedPath.absolute(expanded)
        }
        return StandardizedPath.relative(expanded)
    }

    /// - Parameter ignoresPendingHandoff: when `true`, a staged handoff payload is neither prepended
    ///   nor marked staged. Used only by direct starts that must not spend the target's next local
    ///   send; every ordinary caller keeps the default.
    func augmentUserMessageForProviderSend(
        _ text: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        agent: AgentProviderKind? = nil,
        session: TabSession? = nil,
        ignoresPendingHandoff: Bool = false,
        skipsSlashExpansion: Bool = false,
        onTaggedFileFailures: ([AgentSessionProviderInputRuntime.ExplicitFileFailure]) -> Void = { _ in },
        shouldPublishCatalog: @escaping @MainActor () -> Bool = { true }
    ) async -> String {
        let result = await runtimeHost.w25AugmentUserMessageForProviderSend(
            text, attachments: attachments, taggedFileAttachments: taggedFileAttachments, agent: agent,
            session: session, activeTabID: currentTabID, fallbackAgent: selectedAgent, workspacePaths: currentWorkspacePaths(),
            ignoresPendingHandoff: ignoresPendingHandoff, skipsSlashExpansion: skipsSlashExpansion,
            shouldPublishCatalog: { [weak self] in await self?.w25EvalPredicate(shouldPublishCatalog) == true },
            bridge: w25PreparedTurnBridge
        )
        if result.shouldDeliverFailures, shouldPublishCatalog() { onTaggedFileFailures(result.failures) }
        return result.text
    }

    private func w25EvalPredicate(_ predicate: () -> Bool) -> Bool { predicate() }

    var providerInputRuntime: AgentSessionProviderInputRuntime {
        runtimeHost.w25ProviderInputRuntime {
            runtimeSessionStore.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
        }
    }

    var handoffRuntime: AgentSessionHandoffRuntime {
        _ = persistenceRuntime
        return runtimeHost.w25HandoffRuntime()
    }

    /// The host supplies workspace context; exact-incarnation staging and consumption belong
    /// to the runtime. Capture before the context read, not after its suspension.
    private func prepareResumeRecoveryHandoff(for session: TabSession, command: AgentSessionRuntimeStore.Command? = nil) async -> AgentSessionHandoffRuntime.RecoveryResult {
        let host = runtimeHost
        let tabID = await host.w25ComposerSourceTabIDCommand(session)
        guard runtimeHost === host else { return .refused }
        return await host.w25PrepareResumeRecoveryHandoff(
            for: session, environment: managedInputEnvironment(), command: command,
            sourceTitle: normalizedSessionTitle(workspaceManager?.composeTabName(with: tabID))
        )
    }

    func stageClaudeResumeRecoveryHandoffIfNeeded(for session: TabSession) async -> Bool {
        await prepareResumeRecoveryHandoff(for: session).permitsFreshSession
    }
}
