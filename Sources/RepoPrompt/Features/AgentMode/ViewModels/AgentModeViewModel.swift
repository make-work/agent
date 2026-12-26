import Combine
import Foundation
import MCP
import os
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

// MARK: - Agent Mode View Model

/// View model for Agent mode - manages per-tab agent chat sessions with long-running agent interactions
@MainActor
final class AgentModeViewModel: ObservableObject, CodexManagedSessionShutdownParticipant {
    nonisolated static func steeringDebugLog(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard UserDefaults.standard.bool(forKey: "enableSteeringDebugLogging") else { return }
            print(message())
        #endif
    }

    nonisolated static func logCodexDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard UserDefaults.standard.bool(forKey: "enableCodexDebugLogging") else { return }
            print(message())
        #endif
    }

    static let slashSkillSuggestionLimit = 6

    typealias CodexControllerFactory = (
        _ runID: UUID,
        _ tabID: UUID,
        _ windowID: Int,
        _ workspacePaths: CodexRuntimeWorkspacePaths,
        _ permissionProfile: AgentPermissionProfile,
        _ taskLabelKind: AgentModelCatalog.TaskLabelKind?
    ) -> any CodexSessionControlling
    typealias CodexControllerFactoryWithComputerUse = CodexAgentModeCoordinator.CodexControllerFactory
    // Source compatibility for presentation composition; runtime contracts own the types.
    typealias HeadlessProviderFactory = AgentRunExecutionContracts.HeadlessProviderFactory
    typealias ACPProviderFactory = AgentRunExecutionContracts.ACPProviderFactory
    typealias ACPControllerFactory = AgentRunExecutionContracts.ACPControllerFactory
    typealias ConnectionPolicyInstaller = AgentRunExecutionContracts.ConnectionPolicyInstaller
    typealias MCPServerEnabler = AgentRunExecutionContracts.MCPServerEnabler
    typealias MCPRunRoutingCleaner = AgentSessionRuntimeHost.RunRoutingCleaner
    typealias MCPRunToolCanceller = AgentSessionRuntimeHost.RunToolCanceller
    typealias ProviderConversationCleaner = ProviderConversationCleanupRegistry.Cleaner
    typealias PersistedProviderConversationCleaner = ProviderConversationCleaner
    typealias CodexActiveToolQuery = CodexAgentModeCoordinator.ActiveToolQuery
    typealias CodexAgentRunWaitQuery = CodexAgentModeCoordinator.ActiveAgentRunWaitQuery
    typealias CodexAgentRunWaitDrain = AgentSessionRuntimeHost.CodexAgentRunWaitDrain

    // MARK: - Published Session Proxies

    @Published var activeTranscriptPresentation: AgentTranscriptPresentationSnapshot = .empty {
        didSet {
            // Hydration/performance can change without a revision, including during batched sync.
            if let tabID = activeTranscriptPresentation.tabID {
                ui.statusPills.setCachedQuietDisplay(nil, for: tabID)
            }
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    @Published var activeTranscriptFollowBindingState: ActiveTranscriptFollowBindingState = .init() {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    @Published var activeSessionLoadInProgressTabID: UUID? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    @Published var activeBashLiveExecutionByItemID: [UUID: BashLiveExecutionState] = [:] {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncTranscriptUIState()
        }
    }

    func syncTranscriptUIState() {
        if prepareQuietTranscriptDisplay() { ui.transcript.update(makeTranscriptUISnapshot()) }
        // The same publication point reports the initial selected restoration to the sidebar join and
        // propagates owner-pending transitions to the sidebar projection (§5.3/§5.5).
        synchronizeSidebarRestoreSelectedSide()
        let isOwnerPending = isSidebarOwnerPending
        if isOwnerPending != lastPublishedSidebarOwnerPending {
            lastPublishedSidebarOwnerPending = isOwnerPending
            syncSidebarUIState(refresh: true, reason: .restoreProjection)
        }
    }

    private(set) var sessionActivationGeneration: Int = 0
    var workspaceSwitchInFlight = false

    func advanceSessionActivationGeneration() -> Int {
        sessionActivationGeneration &+= 1
        return sessionActivationGeneration
    }

    /// Working-thread rows for the active tab. This is the bounded equilibrium view.
    var items: [AgentChatItem] {
        activeTranscriptPresentation.workingRows
    }

    /// Currently visible rendered transcript rows for the active tab.
    var transcriptItems: [AgentChatItem] {
        activeTranscriptPresentation.visibleRows
    }

    /// Structured render blocks for the active tab.
    var visibleTranscriptBlocks: [AgentTranscriptRenderBlock] {
        activeTranscriptPresentation.visibleBlocks
    }

    var workingTranscriptBlocks: [AgentTranscriptRenderBlock] {
        activeTranscriptPresentation.workingBlocks
    }

    var activeArchivedHistoryState: AgentArchivedHistoryState {
        activeTranscriptPresentation.archivedHistoryState
    }

    var activeCompressedHistoryRevealed: Bool {
        activeTranscriptPresentation.isCompressedHistoryRevealed
    }

    var activeTranscriptRowAnchorIndex: [UUID: AgentTranscriptAnchor] {
        activeTranscriptPresentation.rowAnchorIndex
    }

    var activeTranscriptAnchorBlockIndex: [AgentTranscriptAnchor: String] {
        activeTranscriptPresentation.anchorBlockIndex
    }

    var activeTranscriptPresentationRevision: Int {
        activeTranscriptPresentation.revision
    }

    var activeTranscriptPerformanceSnapshot: AgentTranscriptPerformanceSnapshot {
        activeTranscriptPresentation.performanceSnapshot
    }

    var activeSessionBindingsAreHydrated: Bool {
        isActiveTranscriptPresentationHydrated(for: currentTabID)
    }

    /// Whether transcript rendering is currently hiding older compacted turns behind the archive reveal.
    var isTranscriptWindowCappedWhileActive: Bool {
        activeTranscriptPresentation.isWindowCappedWhileActive
    }

    /// Run state for the active tab
    var runState: AgentSessionRunState = .idle {
        didSet {
            guard runState != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
            if !runState.isActive {
                syncRuntimeMetricsUIState()
            }
            syncSidebarUIState(refresh: true, reason: .runState)
        }
    }

    var runningStatusText: String? {
        didSet {
            guard runningStatusText != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var activeAgentRunStartedAt: Date? {
        didSet {
            guard activeAgentRunStartedAt != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    /// Whether agent is actively producing output in the active tab
    var isAgentBusy: Bool {
        runState == .running
    }

    /// Whether agent is waiting for the next user instruction
    var isWaitingForInstruction: Bool {
        runState == .waitingForUser
    }

    /// Prompt shown while waiting
    var waitingPrompt: String? {
        didSet {
            guard waitingPrompt != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    /// Pending structured ask_user interaction from the agent
    var pendingAskUser: AgentAskUserPendingState? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingApproval: AgentApprovalRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingPermissionsRequest: AgentPermissionsRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingMCPElicitationRequest: AgentMCPElicitationRequest? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingApplyEditsReview: PendingApplyEditsReview? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var pendingWorktreeMergeReview: PendingWorktreeMergeReview? {
        didSet {
            guard !isActiveUISyncSuppressed else { return }
            syncRunInteractionUIState()
        }
    }

    var autoEditEnabled: Bool = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
    var activePermissionChromeState: ActivePermissionChromeState = .userConfigured
    var activeProviderControlsBinding: AgentProviderControlsBinding?

    /// Context usage for the active tab
    var contextUsage: AgentContextUsage? {
        didSet {
            guard contextUsage != oldValue else { return }
            guard !isActiveUISyncSuppressed else { return }
            syncRuntimeMetricsUIState()
        }
    }

    var contextUsageSnapshot: ContextUsageSnapshot?
    @Published var pendingFileAttachments: [AgentFileAttachment] = []
    @Published var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    @Published var draftRestorationEvent: DraftRestorationEvent? = nil
    @Published var codexDynamicModels: [CodexAppServerClient.RemoteModel] = []
    /// Pre-computed collapsed Codex model options. Rebuilt whenever `codexDynamicModels`
    /// changes so the expensive collapse/regex work never runs on the SwiftUI render path.
    var cachedCollapsedCodexOptions: [AgentModelOption] = []
    @Published var acpDynamicModelRevision: Int = 0
    @Published var availableAgents: [AgentProviderKind] = AgentModelCatalog.selectableAgents(availability: .none)

    /// Selected workflow for the active tab
    var selectedWorkflow: AgentWorkflowDefinition?

    /// When true, the first message in a new chat will ask the agent to interview
    /// the user with 2–3 clarifying questions before starting work.
    var interviewFirst: Bool = false {
        didSet {
            guard interviewFirst != oldValue else { return }
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
    }

    nonisolated static let lastUsedAgentKey = "agentMode.lastUsedAgent"
    nonisolated static let lastUsedModelsByAgentKey = "agentMode.lastUsedModelsByAgent"

    @Published var providerSwitchPreview: ProviderSwitchPreview?
    var providerSwitchMutation: AgentSessionHandoffRuntime.ProviderSwitchMutation? {
        w25_cachedProviderSwitchMutation
    }

    @Published var providerSwitchBackgroundOutcome: ProviderSwitchBackgroundOutcome?
    #if DEBUG
        var test_providerSwitchRetirement: (@AgentSessionActor (TabSession) async -> Void)?
        var test_beforeExactStashWorktreeRelease: (@MainActor (UUID) async -> Void)?
        var test_providerSwitchSkillCatalog: AgentSkillCatalog {
            skillCatalog
        }

        var test_providerSwitchIdleProbe: (@AgentSessionActor (TabSession) async throws -> Void)?
        var test_providerSwitchDeadlineGates: [ProviderSwitchDeadline: @Sendable () async -> Void] = [:]
        var test_providerSwitchGeneration: (@AgentSessionActor (TabSession, UUID, String) async -> Void)?
        var test_providerSwitchGenerationStart: (@AgentSessionActor (TabSession, String, AgentRunStartOutcomeRecorder) async -> Void)?
        var test_providerSwitchGenerationRebuildDidFinish: W25MainAction?
        var test_providerSwitchBeforeSave: (@AgentSessionActor (TabSession) -> Void)?
        var test_providerSwitchStart: (@AgentSessionActor (TabSession, String, String) async -> Void)?
        var test_beforeProviderSwitchScheduledAdmission: W25SessionRetirementOverride?
        var test_afterExplicitTaggedFilePreparation: W25SessionRetirementOverride?
        var test_beforeProviderSwitchPreviewRefresh: W25SessionRetirementOverride?
        var test_providerSwitchForceStop: (@AgentSessionActor (TabSession) async -> Void)?
        var test_providerSwitchStopDeadlineSeconds: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds
    #endif

    /// Selected agent kind
    @Published var selectedAgent: AgentProviderKind = .claudeCode {
        didSet {
            guard selectedAgent != oldValue, !isRestoringState else { return }
            if let tabID = currentTabID,
               let snapshot = w25_tabSessionSnapshotsByTabID[tabID],
               !w25_canSelectAgent(selectedAgent, snapshot: snapshot)
            {
                isRestoringState = true
                selectedAgent = snapshot.selectedAgent
                selectedModelRaw = snapshot.selectedModelRaw
                selectedReasoningEffortRaw = snapshot.selectedReasoningEffortRaw
                isRestoringState = false
                return
            }
            if usesProductionAgentDefaultsAndModelPolling {
                UserDefaults.standard.set(selectedAgent.rawValue, forKey: Self.lastUsedAgentKey)
            }
            if !isModelRawValid(selectedModelRaw, for: selectedAgent) {
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
            }
            let targetAgent = selectedAgent
            let targetModelRaw = selectedModelRaw
            if let tabID = currentTabID {
                Task { [weak self] in
                    guard let self else { return }
                    let result = await runtimeHost.w25_applySelectedAgentChange(
                        tabID: tabID,
                        selectedAgent: targetAgent
                    )
                    if let snapshot = result.snapshot {
                        w25_applyTabSessionSnapshot(snapshot)
                    }
                    guard currentTabID == tabID else { return }
                    if !result.applied, result.snapshot != nil {
                        isRestoringState = true
                        selectedAgent = result.selectedAgent
                        selectedModelRaw = result.selectedModelRaw
                        selectedReasoningEffortRaw = result.selectedReasoningEffortRaw
                        isRestoringState = false
                        syncAllActiveUIState()
                    } else if result.applied, targetModelRaw != result.selectedModelRaw {
                        let modelResult = await runtimeHost.w25_applySelectedModelChange(
                            tabID: tabID,
                            selectedModelRaw: targetModelRaw
                        )
                        if let snapshot = modelResult.snapshot {
                            w25_applyTabSessionSnapshot(snapshot)
                        }
                    }
                }
            }
            persistLastUsedModelIfNeeded(agent: selectedAgent, modelRaw: selectedModelRaw)
            updateDynamicModelPolling()
            syncAllActiveUIState()
        }
    }

    /// Selected model
    @Published var selectedModelRaw: String = AgentModel.defaultModel.rawValue {
        didSet {
            guard selectedModelRaw != oldValue, !isRestoringState else { return }
            if let tabID = currentTabID,
               let snapshot = w25_tabSessionSnapshotsByTabID[tabID],
               !w25_canSelectModel(selectedModelRaw, snapshot: snapshot)
            {
                isRestoringState = true
                selectedModelRaw = snapshot.selectedModelRaw
                isRestoringState = false
                syncComposerUIState()
                syncRuntimeMetricsUIState()
                syncRunInteractionUIState()
                return
            }
            if !isModelRawValid(selectedModelRaw, for: selectedAgent) {
                isRestoringState = true
                selectedModelRaw = defaultModelRaw(for: selectedAgent)
                isRestoringState = false
            }
            // Persist last-used model for this agent so it survives app reboot
            persistLastUsedModelIfNeeded(agent: selectedAgent, modelRaw: selectedModelRaw)
            let targetModelRaw = selectedModelRaw
            if let tabID = currentTabID {
                Task { [weak self] in
                    guard let self else { return }
                    let result = await runtimeHost.w25_applySelectedModelChange(
                        tabID: tabID,
                        selectedModelRaw: targetModelRaw
                    )
                    if let snapshot = result.snapshot {
                        w25_applyTabSessionSnapshot(snapshot)
                    }
                    guard currentTabID == tabID else { return }
                    if !result.applied, result.snapshot != nil {
                        isRestoringState = true
                        selectedModelRaw = result.selectedModelRaw
                        isRestoringState = false
                        syncComposerUIState()
                        syncRuntimeMetricsUIState()
                        syncRunInteractionUIState()
                    }
                }
            }
            syncComposerUIState()
            ui.statusPills.update(makeStatusPillsSnapshot())
            syncRuntimeMetricsUIState()
            syncRunInteractionUIState()
        }
    }

    @Published var selectedReasoningEffortRaw: String? = nil {
        didSet {
            guard selectedReasoningEffortRaw != oldValue, !isRestoringState else { return }
            defer {
                syncComposerUIState()
                ui.statusPills.update(makeStatusPillsSnapshot())
                syncRunInteractionUIState()
            }
            guard let tabID = currentTabID else { return }
            let targetEffortRaw = selectedReasoningEffortRaw
            Task { [weak self] in
                guard let self else { return }
                let result = await runtimeHost.w25_applySelectedReasoningEffortChange(
                    tabID: tabID,
                    selectedReasoningEffortRaw: targetEffortRaw
                )
                if let snapshot = result.snapshot {
                    w25_applyTabSessionSnapshot(snapshot)
                }
            }
        }
    }

    var selectedModel: AgentModel {
        get { AgentModel.resolvedModel(forRaw: selectedModelRaw, agentKind: selectedAgent) ?? .defaultModel }
        set { selectedModelRaw = newValue.rawValue }
    }

    var selectedModelDisplayName: String {
        inputBarModelDisplayName(rawModel: selectedModelRaw, agentKind: selectedAgent)
    }

    var selectedReasoningEffortDisplayName: String {
        CodexReasoningEffort.parse(selectedReasoningEffortRaw)?.displayName
            ?? CodexReasoningEffort.medium.displayName
    }

    var isProviderPickerLockedForCurrentTab: Bool {
        isProviderPickerLocked(tabID: currentTabID)
    }

    func isProviderPickerLocked(tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return w25_tabSessionSnapshotsByTabID[tabID]?.isProviderSelectionLocked ?? false
    }

    func canSelectAgentInCurrentChat(_ candidate: AgentProviderKind) -> Bool {
        guard let tabID = currentTabID,
              let snapshot = w25_tabSessionSnapshotsByTabID[tabID]
        else { return true }
        return w25_canSelectAgent(candidate, snapshot: snapshot)
    }

    var lockedAgentSelectionMessage: String? {
        lockedAgentSelectionMessage(tabID: currentTabID)
    }

    func lockedAgentSelectionMessage(tabID: UUID?) -> String? {
        guard let tabID,
              let snapshot = w25_tabSessionSnapshotsByTabID[tabID]
        else { return nil }
        return lockedAgentSelectionMessage(snapshot: snapshot)
    }

    private func lockedAgentSelectionMessage(snapshot: W25TabSessionSnapshot) -> String? {
        guard snapshot.isProviderSelectionLocked else { return nil }
        if snapshot.selectedAgent.usesClaudeNativeRuntime {
            return "Fork (⑂) or start a new chat to switch agent kinds."
        }
        return "Fork (⑂) or start a new chat to switch from \(snapshot.selectedAgent.displayName)."
    }

    func w25_canSelectModel(_ rawModel: String, snapshot: W25TabSessionSnapshot) -> Bool {
        !snapshot.hasPendingHandoffProviderSwitch || rawModel == snapshot.selectedModelRaw
    }

    func w25_canSelectAgent(_ candidate: AgentProviderKind, snapshot: W25TabSessionSnapshot) -> Bool {
        if snapshot.hasPendingHandoffProviderSwitch { return candidate == snapshot.selectedAgent }
        return !snapshot.isProviderSelectionLocked
            || candidate == snapshot.selectedAgent
            || (snapshot.selectedAgent.usesClaudeNativeRuntime && candidate.usesClaudeNativeRuntime)
    }

    func canSelectModel(_ rawModel: String, for session: TabSession) -> Bool {
        guard let tabID = w25_tabID(for: session),
              let snapshot = w25_tabSessionSnapshotsByTabID[tabID]
        else { return true }
        return w25_canSelectModel(rawModel, snapshot: snapshot)
    }

    func canSelectAgent(_ candidate: AgentProviderKind, for session: TabSession) -> Bool {
        guard let tabID = w25_tabID(for: session),
              let snapshot = w25_tabSessionSnapshotsByTabID[tabID]
        else { return true }
        return w25_canSelectAgent(candidate, snapshot: snapshot)
    }

    // MARK: - Session Management

    typealias SessionIndexOwner = AgentWorkspaceSessionIndexStore.SessionIndexOwner

    struct SessionIndexRefreshToken: Equatable {
        let owner: SessionIndexOwner
        let generation: UInt64
    }

    typealias SidebarPrioritizedIndexBuilder = @Sendable (
        AgentSessionSidebarBuildRequest
    ) async throws -> AgentSessionSidebarBuildResult
    typealias SidebarIndexStreamBuilder = @Sendable (
        AgentSessionSidebarBuildRequest,
        Int
    ) async -> AsyncThrowingStream<AgentSessionSidebarBuildBatch, Error>

    let workspaceHostBinding: WorkspaceHostBinding
    var runtimeHost: AgentSessionRuntimeHost {
        workspaceHostBinding.host
    }

    nonisolated var w25_currentRuntimeHost: AgentSessionRuntimeHost {
        workspaceHostBinding.currentHost
    }

    nonisolated var w25_currentRuntimeScope: AgentSessionRuntimeStore.Scope {
        workspaceHostBinding.currentHost.scope
    }

    /// Only installed by composition with a fully registered independent executable route.
    typealias CanonicalWorkspaceHostPreparation = @MainActor (
        WorkspaceModel, SessionIndexOwner, AgentWorkspaceSessionIndexStore
    ) async throws -> AgentSessionRuntimeHost
    var canonicalWorkspaceHostPreparation: CanonicalWorkspaceHostPreparation?

    var runtimeSessionStore: AgentSessionRuntimeStore.Scope {
        runtimeHost.scope
    }

    /// Read-only main-actor directory of live session metadata; never used for command admission.
    var sessionDirectory: AgentSessionDirectory {
        w25_sessionDirectory
    }

    /// Process-wide unsent composer text store (`nonisolated`, safe to access on `@MainActor`).
    var unsentTextStore: AgentUnsentTextStore {
        .shared
    }

    func presentsRuntimeScope(_ scope: AgentSessionRuntimeStore.Scope) -> Bool {
        runtimeSessionStore === scope
    }

    var runPresentationAttachments: [ObjectIdentifier: AgentSessionPresentationRuntime.Attachment] = [:]
    var sessions: [UUID: TabSession] {
        w25_cachedSessionsByTabID
    }

    func applyRuntimeSessionMutation(removing shouldClearDisclosure: ((UUID) -> Bool)? = nil, keepsOversight: Bool = false, publishWillChange: Bool = true, syncAttachments: Bool = true, _ mutate: () -> Void) {
        let previous = sessions
        // Preserve @Published's will-change ordering without a second stored dictionary.
        if publishWillChange {
            objectWillChange.send()
        }
        mutate()
        // Reset the presentation for the requested removal even while its writer drains.
        if let shouldClearDisclosure {
            for tabID in previous.keys where shouldClearDisclosure(tabID) {
                ui.transcript.clearDisclosureChoices(for: tabID)
            }
        }
        for (tabID, oldSession) in previous where sessions[tabID] !== oldSession {
            clearRestorationRecoveryObserver(on: oldSession)
            if sessions[tabID] == nil {
                ui.transcript.updateRestorationRecoveryNotice(nil, for: tabID)
            }
        }
        for (tabID, newSession) in sessions where previous[tabID] !== newSession {
            installRestorationRecoveryObserver(on: newSession)
        }
        if syncAttachments {
            synchronizeRunPresentationAttachments(previous: previous)
        }
        rebuildAgentSessionLinkSubagentCensus(reconcileLiveObservers: true)
        syncSidebarUIState(refresh: true, reason: .sessionList)
        // One eager revocation hook covering every live-session removal path (tab close, stash,
        // delete, MCP control teardown) instead of five separate call sites that could drift.
        if keepsOversight {
            Task { [runtimeHost] in
                await runtimeHost.w25_noteLinkCandidateReadinessChanged()
            }
            agentSessionLinkPruneProjections()
        } else {
            notifyAgentSessionLinkBindingsChanged(previous: previous)
        }
        syncAttentionNotificationObservers()
    }

    func installRuntimeSessionAsync(_ session: TabSession) async {
        let host = runtimeHost
        let previous = w25_cachedSessionsByTabID
        let snapshot = await host.w25_installSessionSync(session)
        guard runtimeHost === host else { return }
        applyRuntimeSessionMutation(syncAttachments: false) {
            w25_cachedSessionsByTabID[snapshot.tabID] = session
            w25_tabIDBySessionObjectID[ObjectIdentifier(session)] = snapshot.tabID
            w25_applyTabSessionSnapshot(snapshot)
        }
        await synchronizeRunPresentationAttachmentsAsync(previous: previous)
    }

    func removeRuntimeSession(tabID: UUID) {
        let host = runtimeHost
        let scopeID = w25_runtimeScopeID ?? host.scope.id
        if let removed = w25_cachedSessionsByTabID[tabID] {
            host.scope.markPendingRemoval(removed)
        }
        host.w25_removeCachedTabSync(tabID: tabID)
        ui.transcript.clearObservedRestorationRecoveryNotice(for: tabID)
        Task { [weak host] in
            await host?.w25_removeSession(tabID: tabID)
        }
        applyRuntimeSessionMutation(removing: { $0 == tabID }) {
            if let prev = w25_tabSessionSnapshotsByTabID[tabID], let sessionID = prev.activeAgentSessionID {
                if Self.w25_liveWorktreeBindingsBySessionID[sessionID]?.scopeID == scopeID {
                    Self.w25_liveWorktreeBindingsBySessionID.removeValue(forKey: sessionID)
                }
            }
            if let removed = w25_cachedSessionsByTabID.removeValue(forKey: tabID) {
                w25_tabIDBySessionObjectID.removeValue(forKey: ObjectIdentifier(removed))
            }
            w25_tabSessionSnapshotsByTabID.removeValue(forKey: tabID)
            w25_pendingWorktreeMergeReviewByTabID.removeValue(forKey: tabID)
            w25_activeWorktreeMergeConflictByTabID.removeValue(forKey: tabID)
            w25_pendingUserTurnStateByTabID.removeValue(forKey: tabID)
        }
    }

    func clearRuntimeSessions() {
        let host = runtimeHost
        let scopeID = w25_runtimeScopeID ?? host.scope.id
        for removed in w25_cachedSessionsByTabID.values {
            host.scope.markPendingRemoval(removed)
        }
        host.w25_clearCachedTabsSync()
        ui.transcript.clearAllObservedRestorationRecoveryNotices()
        Task { [weak host] in
            await host?.w25_clearAllSessions()
        }
        applyRuntimeSessionMutation(removing: { _ in true }) {
            Self.w25_removeLiveWorktreeBindings(forScopeID: scopeID)
            w25_cachedSessionsByTabID.removeAll()
            w25_tabIDBySessionObjectID.removeAll()
            w25_tabSessionSnapshotsByTabID.removeAll()
            w25_pendingWorktreeMergeReviewByTabID.removeAll()
            w25_activeWorktreeMergeConflictByTabID.removeAll()
            w25_pendingUserTurnStateByTabID.removeAll()
        }
    }

    func w25_clearSessionMirrorsOnly() {
        applyRuntimeSessionMutation(removing: { _ in true }) {
            let scopeID = w25_runtimeScopeID ?? runtimeHost.scope.id
            Self.w25_removeLiveWorktreeBindings(forScopeID: scopeID)
            w25_cachedSessionsByTabID.removeAll()
            w25_tabIDBySessionObjectID.removeAll()
            w25_tabSessionSnapshotsByTabID.removeAll()
            w25_pendingWorktreeMergeReviewByTabID.removeAll()
            w25_activeWorktreeMergeConflictByTabID.removeAll()
            w25_pendingUserTurnStateByTabID.removeAll()
        }
    }

    func w25_removeSessionMirrorOnly(tabID: UUID) {
        applyRuntimeSessionMutation(removing: { $0 == tabID }) {
            if let prev = w25_tabSessionSnapshotsByTabID[tabID], let sessionID = prev.activeAgentSessionID {
                let scopeID = w25_runtimeScopeID ?? runtimeHost.scope.id
                if Self.w25_liveWorktreeBindingsBySessionID[sessionID]?.scopeID == scopeID {
                    Self.w25_liveWorktreeBindingsBySessionID.removeValue(forKey: sessionID)
                }
            }
            if let removed = w25_cachedSessionsByTabID.removeValue(forKey: tabID) {
                w25_tabIDBySessionObjectID.removeValue(forKey: ObjectIdentifier(removed))
            }
            w25_tabSessionSnapshotsByTabID.removeValue(forKey: tabID)
            w25_pendingWorktreeMergeReviewByTabID.removeValue(forKey: tabID)
            w25_activeWorktreeMergeConflictByTabID.removeValue(forKey: tabID)
            w25_pendingUserTurnStateByTabID.removeValue(forKey: tabID)
        }
    }

    func detachUnavailableRuntimeSession(tabID: UUID) {
        applyRuntimeSessionMutation(removing: { $0 == tabID }, keepsOversight: true, publishWillChange: false) {
            if let removed = w25_cachedSessionsByTabID.removeValue(forKey: tabID) {
                w25_tabIDBySessionObjectID.removeValue(forKey: ObjectIdentifier(removed))
            }
            w25_tabSessionSnapshotsByTabID.removeValue(forKey: tabID)
            w25_pendingWorktreeMergeReviewByTabID.removeValue(forKey: tabID)
            w25_activeWorktreeMergeConflictByTabID.removeValue(forKey: tabID)
            w25_pendingUserTurnStateByTabID.removeValue(forKey: tabID)
        }
    }

    /// Passive board census, rebuilt once when a source changes rather than once per target.
    var agentSessionLinkSubagentCensus = AgentSessionLinkSubagentCensus(persisted: [], index: [], live: [])
    var agentSessionLinkCensusWorkspaceID: UUID?
    var agentSessionLinkPersistedSubagentMeta: [AgentSessionMeta] = []
    var agentSessionLinkPersistedSubagentWorkspaceID: UUID?
    var agentSessionLinkSubagentRefreshGeneration: UInt64 = 0
    var agentSessionLinkChildRunSubscriptions: [UUID: AnyCancellable] = [:]

    /// Cache-first durable child metadata for the lane-board census: the in-memory metadata index, or
    /// one index-file read on a cold cache. Never backfills or reconciles; `nil` means unavailable.
    /// Replaceable in tests.
    var agentSessionLinkPersistedSubagentMetaLoader: @MainActor (WorkspaceModel) async -> [AgentSessionMeta]? = { workspace in
        guard let result = try? await AgentSessionDataService.shared.fastMetadataRecordsIfAvailable(for: workspace)
        else { return nil }
        return result.records.map { $0.agentSessionMeta() }
    }

    let agentSessionLinkSubagentCensusChanged = PassthroughSubject<Set<UUID>, Never>()

    var provisionalParentSessionIDBySessionID: [UUID: UUID] = [:]

    /// Session index entries for the active workspace. Owned by
    /// `sessionIndexStore`; this projection keeps existing call sites working.
    var sessionIndex: [UUID: AgentSessionIndexEntry] {
        sessionIndexStore.sessionIndex
    }

    /// Cached last-user-message timestamps for tabs (used for list ordering before sessions load)
    var sessionListSortDates: [UUID: Date] {
        sessionIndexStore.sessionListSortDates
    }

    var sessionListCacheReady: Bool {
        sessionIndexStore.sessionListCacheReady
    }

    /// Current session-index owner. Owned by `sessionIndexStore`.
    var sessionIndexOwner: SessionIndexOwner? {
        sessionIndexStore.sessionIndexOwner
    }

    /// Sidebar restoration baseline. Owned by `sessionIndexStore`.
    var sidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        sessionIndexStore.sidebarRestoreBaseline
    }

    static let sessionSidebarPageSize = 15
    static let sessionSidebarArchivedPageSize = 20
    @Published var sessionSidebarSearchText: String = "" {
        didSet {
            guard sessionSidebarSearchText != oldValue else { return }
            guard sessionSidebarVisibleSessionCount != Self.sessionSidebarPageSize else {
                syncSidebarUIState()
                return
            }
            sessionSidebarVisibleSessionCount = Self.sessionSidebarPageSize
        }
    }

    @Published var sessionSidebarVisibleSessionCount: Int = AgentModeViewModel.sessionSidebarPageSize {
        didSet {
            guard sessionSidebarVisibleSessionCount != oldValue else { return }
            syncSidebarUIState()
        }
    }

    @Published var sessionSidebarArchivedVisibleSessionCount: Int = AgentModeViewModel.sessionSidebarArchivedPageSize {
        didSet {
            guard sessionSidebarArchivedVisibleSessionCount != oldValue else { return }
            syncSidebarUIState()
        }
    }

    /// Set only while publishing the synchronous cleanup batch; never held across an await.
    var batchingOwnedSubagentSidebarFlags = false

    /// Set of tab IDs with active agent runs
    @Published var tabsWithActiveAgentRun: Set<UUID> = [] {
        didSet {
            if !batchingOwnedSubagentSidebarFlags { syncSidebarUIState(refresh: true, reason: .runState) }
        }
    }

    /// Set of tab IDs currently under MCP control. Published so sidebar/composer
    /// views can reactively show MCP indicators without observing individual TabSession fields.
    @Published var mcpControlledTabIDs: Set<UUID> = [] {
        didSet {
            if !batchingOwnedSubagentSidebarFlags {
                syncSidebarUIState(refresh: true, reason: .mcpControl)
                syncComposerUIState()
            }
        }
    }

    lazy var ui = AgentModeUIFacades(perfRecorder: perfRecorder)

    struct W25PresentationWindowSnapshot: Sendable {
        var runtimeHostObjectID: ObjectIdentifier?
        var workspaceOwnerWorkspaceID: UUID?
        var workspaceOwnerIsCurrent: Bool = false
        var hasPreparedForWindowClose: Bool = false
        var hasDetachedClosingPresentation: Bool = false
        var currentTabID: UUID?
        var allowsHeadlessActiveTranscriptBindingPublication: Bool = false
        var activeTranscriptPresentationTabID: UUID?
        var fallbackWorkspacePath: String?
        var activeWorkspaceID: UUID?
        var activeWorkspaceRepoPaths: [String]?
        var contextStoreObjectID: ObjectIdentifier?
        var isAwaitingWorkspaceAdoption: Bool = false
        var tabDisplayNamesByID: [UUID: String] = [:]
    }

    nonisolated let w25_presentationWindowState = OSAllocatedUnfairLock(initialState: W25PresentationWindowSnapshot())

    func w25_syncPresentationWindowState() {
        var displayNames: [UUID: String] = [:]
        if let tabs = workspaceManager?.activeWorkspace?.composeTabs {
            for tab in tabs {
                displayNames[tab.id] = codexThreadDisplayName(for: tab.id)
            }
        }
        if let currentTabID, displayNames[currentTabID] == nil {
            displayNames[currentTabID] = codexThreadDisplayName(for: currentTabID)
        }
        let snapshot = W25PresentationWindowSnapshot(
            runtimeHostObjectID: ObjectIdentifier(runtimeHost),
            workspaceOwnerWorkspaceID: sessionIndexStore.sessionIndexOwner?.workspaceID,
            workspaceOwnerIsCurrent: sessionIndexStore.sessionIndexOwner.map { sessionIndexStore.isOwnerCurrent($0) } ?? false,
            hasPreparedForWindowClose: hasPreparedForWindowClose,
            hasDetachedClosingPresentation: hasDetachedClosingPresentation,
            currentTabID: currentTabID,
            allowsHeadlessActiveTranscriptBindingPublication: allowsHeadlessActiveTranscriptBindingPublication,
            activeTranscriptPresentationTabID: activeTranscriptPresentation.tabID,
            fallbackWorkspacePath: workspacePathProvider(),
            activeWorkspaceID: workspaceManager?.activeWorkspaceID,
            activeWorkspaceRepoPaths: workspaceManager?.activeWorkspace?.repoPaths,
            contextStoreObjectID: promptManager.map { ObjectIdentifier($0.workspaceFileContextStore) },
            isAwaitingWorkspaceAdoption: isAwaitingWorkspaceAdoption,
            tabDisplayNamesByID: displayNames
        )
        w25_presentationWindowState.withLock { $0 = snapshot }
    }

    private var w25_isSyncingMonitorPillPropsFromHost = false
    var monitorPillPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] = [:] {
        didSet {
            guard !w25_isSyncingMonitorPillPropsFromHost else { return }
            let next = monitorPillPropsByEndpoint
            Task { [runtimeHost] in
                await runtimeHost.w25_setMonitorPillProps(next)
            }
        }
    }

    func w25_applyMonitorPillPropsFromHost(_ props: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps]) {
        guard monitorPillPropsByEndpoint != props else { return }
        w25_isSyncingMonitorPillPropsFromHost = true
        defer { w25_isSyncingMonitorPillPropsFromHost = false }
        monitorPillPropsByEndpoint = props
    }

    /// In-memory palette-slot assignments for overseer sessions, reconciled inside the
    /// projection mutation boundary so a row re-rendered by the oversight-change notification
    /// always reads a settled map. Stores slots only; roles stay live via the projections.
    let agentOversightColourAllocator = AgentOversightColourAllocator()

    var sidebarCreatorDisplayNames: [UUID: String] = [:]

    /// Latest process-wide durable-oversight level, broadcast by the bridge.
    ///
    /// Stored per window rather than read on demand so a link-free tab — which never receives an
    /// authority projection — still repaints when the store finishes loading, becomes blocked, or
    /// quarantines its file. Written only by `AgentModeViewModel+SessionLinks`.
    var agentSessionLinkPersistencePresentation = AgentSessionOversightPersistencePresentation.noDurableLayer

    /// Monotonic level counter for this window's binding discovery.
    ///
    /// A new level begins at the start of every current workspace activation and is marked complete
    /// only by that same activation, once this window's compose-tab bindings are installed. It exists
    /// so automatic oversight restoration can tell "this window has not described its bindings yet"
    /// apart from "this window described them and the session is genuinely absent" — without
    /// hydrating a single lazy tab.
    ///
    /// Written only by `AgentModeViewModel+SessionLinks`.
    var agentSessionLinkDiscoveryGeneration: UInt64 = 0
    /// Workspace the current level belongs to. `nil` is a real level: a window registered with no
    /// workspace still has to settle, or restoration would wait on it forever.
    var agentSessionLinkDiscoveryWorkspaceID: UUID?
    /// Highest level this window has proven complete. A stale activation's late completion is
    /// discarded rather than allowed to settle a successor's level.
    var agentSessionLinkDiscoveryCompletedGeneration: UInt64?

    /// Latest authoritative outbound link inventory per endpoint session, published by the same
    /// bridge pass that rebuilds `monitorPillPropsByEndpoint`.
    ///
    /// Read synchronously by the provider dispatch adapters, which cannot afford an actor hop while a
    /// user turn is already committed. Membership is authoritative for *what the prompt says*; every
    /// actual tool call is still authorized live against the domain authority.
    ///
    /// Each entry carries the exact incarnation it was published to, so a rebound tab reusing the
    /// same session UUID is refused the previous incarnation's inventory rather than inheriting it.
    var agentSessionLinkPromptInventoryBySessionID: [UUID: AgentSessionLinkPublishedPromptInventory] = [:] {
        didSet {
            let next = agentSessionLinkPromptInventoryBySessionID
            Task { [runtimeHost] in
                await runtimeHost.w25_setLinkPromptInventory(next)
            }
        }
    }

    /// Latest server-observed MCP catalog projection for each exact observer incarnation.
    var agentSessionLinkRunCatalogProjectionByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRunCatalogProjection] {
        get {
            runtimeHost.w25SnapshotCache.withLock { $0.linkRunCatalogProjectionByEndpoint }
        }
        set {
            runtimeHost.w25SnapshotCache.withLock { $0.linkRunCatalogProjectionByEndpoint = newValue }
            Task { [runtimeHost] in
                await runtimeHost.w25_setLinkRunCatalogProjection(newValue)
            }
        }
    }

    #if DEBUG
        /// W0 observes the actual scheduled idle dispatch and refuses before any provider work.
        var test_beforeRoutineIdleFollowUpStart: ((TabSession, UUID) -> Bool)?

        var test_afterClaudeAttachmentSelfCancel: (@MainActor () async -> Void)?
        var test_claudeAttachmentRestartFinished: W25MainAction?
        var test_afterProviderInputAugmentation: (@MainActor () async -> Void)? {
            didSet {
                let bridged: (@Sendable () async -> Void)? = test_afterProviderInputAugmentation.map { fn in
                    { await fn() }
                }
                runtimeHost.w25_testSetAfterProviderInputAugmentationSync(bridged)
                Task { [runtimeHost] in
                    await runtimeHost.w25_testSetAfterProviderInputAugmentation(bridged)
                }
            }
        }

        var test_beforeACPToolIdleWait: (@MainActor () async throws -> Void)? {
            didSet {
                let hook = test_beforeACPToolIdleWait
                Task { [runtimeHost] in
                    await runtimeHost.w25_testSetBeforeACPToolIdleWait(
                        hook.map { fn in { try await fn() } }
                    )
                }
            }
        }

        var test_beforeScheduledACPFollowUpStart: (@MainActor () async -> Void)? {
            didSet {
                let hook = test_beforeScheduledACPFollowUpStart
                Task { [runtimeHost] in
                    await runtimeHost.w25_testSetBeforeScheduledACPFollowUpStart(
                        hook.map { fn in { await fn() } }
                    )
                }
            }
        }

        var test_didFinishScheduledACPFollowUpStart: W25MainAction? {
            didSet {
                let hook = test_didFinishScheduledACPFollowUpStart
                Task { [runtimeHost] in
                    await runtimeHost.w25_testSetDidFinishScheduledACPFollowUpStart(
                        hook.map { fn in { await fn() } }
                    )
                }
            }
        }

        /// Replaces only the provider start of a self worktree relocation's continuation turn.
        var test_selfWorktreeRelocationContinuationStarter: (@MainActor (TabSession, String) async -> Void)?

        /// Test-only live-authority seam for prompt readiness orchestration.
        var test_agentSessionLinkHasActiveOutboundLink: ((DomainAgentSessionLinkEndpointIdentity) async -> Bool)?

        /// Test-only exact route-token seam for synthetic catalog publications.
        var test_agentSessionLinkAuthoritativeRunCatalogRouteToken: ((UUID, Int, UUID) async -> AgentSessionLinkRunCatalogRouteToken?)?

        /// Test-only bounded route-token wait seam (run, window, tab, timeout seconds); mirrors the
        /// immediate seam above for `ProviderInputRouteWait`. Must honor the timeout. When only the
        /// immediate seam is installed, waits re-check it until it yields a token or time runs out.
        var test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken: ((UUID, Int, UUID, TimeInterval) async -> AgentSessionLinkRunCatalogRouteToken?)?

        /// Test-only synchronous route fence for synthetic Codex catalog projections.
        var test_agentSessionLinkCurrentRunCatalogRouteToken: ((AgentSessionLinkRunCatalogRouteToken, UUID) -> Bool)?

        /// Test-only suspension point after async route qualification and before Codex's final route fence.
        var test_agentSessionLinkAfterProviderInputRouteReadiness: (() async -> Void)?

        /// Supplies an optional frozen claim component for real native-adapter release tests.
        var test_agentSessionLinkLocalInputDecoration: ((AgentSessionLinkPromptRenderResult) -> AgentSessionLinkLocalInputDecoration?)?

        /// Gates only the Read proof, retaining the production claim and synchronous handoff owners.
        var test_agentSessionLinkLocalInputReadProof: ((AgentSessionLinkLocalInputDecoration) async -> Bool)?

        /// Routes isolated native fixtures to their real authority; final Manage fences remain production-owned.
        var test_agentSessionLinkManagedMetadataProof: ((DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]?)?
    #endif

    /// Endpoints whose prompt inventory is fenced while one or more membership writes that will change
    /// it are in flight.
    ///
    /// Held here rather than in the caller performing the write, because the fence has to be visible
    /// to *every* publisher: the bridge's ordinary projection refresh publishes an inventory it read
    /// from the authority before the fence went up, and a fence that is only a local variable in the
    /// writing function cannot stop it.
    var agentSessionLinkPromptInventoryHoldsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventoryHold] = [:] {
        didSet {
            let next = agentSessionLinkPromptInventoryHoldsByEndpoint
            Task { [runtimeHost] in
                await runtimeHost.w25_setLinkPromptInventoryHolds(next)
            }
        }
    }

    /// Monotonic, never reset: it only has to distinguish the concurrent participants in one
    /// endpoint's fence, so no writer can settle another's participation or lower a fence others are
    /// still relying on.
    var agentSessionLinkNextPromptInventoryHoldToken: UInt64 = 0 {
        didSet {
            let next = agentSessionLinkNextPromptInventoryHoldToken
            Task { [runtimeHost] in
                await runtimeHost.w25_setLinkNextPromptInventoryHoldToken(next)
            }
        }
    }

    /// Latest passive status-notice queue per endpoint session, published by the same bridge pass
    /// that rebuilds `agentSessionLinkPromptInventoryBySessionID`.
    ///
    /// Cached beside the inventory rather than inside it: membership is authority state that decides
    /// what the agent may be told, while this is observer-local delivery state that is joined to the
    /// inventory at dispatch only while their link-set revisions still match.
    ///
    /// Each snapshot carries the exact incarnation it was reduced for, so a rebound tab reusing the
    /// same session UUID is refused the previous incarnation's queue rather than inheriting it.
    var agentSessionLinkPassiveNoticesBySessionID: [UUID: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:] {
        didSet {
            let next = agentSessionLinkPassiveNoticesBySessionID
            Task { [runtimeHost] in
                await runtimeHost.w25_setLinkPassiveNotices(next)
            }
        }
    }

    /// Host liveness is read synchronously at every periodic admission/fence; injectable for clock tests.
    var agentSessionLinkPeriodicObserverIsLive: (DomainAgentSessionLinkEndpointIdentity) -> Bool = { _ in false }

    // MARK: - Dependencies

    let windowID: Int
    weak var promptManager: PromptViewModel?
    let workspaceFileContextStore: WorkspaceFileContextStore?
    weak var workspaceManager: WorkspaceManagerViewModel?
    weak var mcpServer: MCPServerViewModel?

    /// Narrow read-only drain probe for the self-compaction terminal worker.
    func agentSelfCompactHasActiveMCPTools(runID: UUID) -> Bool {
        mcpServer?.hasActiveToolExecutions(runID: runID) ?? false
    }

    let dataService = AgentSessionDataService.shared
    var sidebarPrioritizedIndexBuilder: SidebarPrioritizedIndexBuilder = { request in
        try await AgentSessionDataService.shared.buildPrioritizedSidebarIndex(request)
    }

    var sidebarIndexStreamBuilder: SidebarIndexStreamBuilder = { request, batchSize in
        await AgentSessionDataService.shared.buildSidebarIndexStream(request, batchSize: batchSize)
    }

    let workflowStore = AgentWorkflowStore.shared
    let attachmentStore = AgentAttachmentStore()
    let attachmentWorkspaceDirectoryProvider: () -> URL?
    /// App composition owns launch policy; file protection is derived from live runtime scopes.
    let attachmentPersistenceIsSuppressed: () -> Bool
    /// Overrides `<workspace>/AgentSessions/attachments` (tests); `nil` uses the active workspace.
    var sessionAttachmentsRootOverride: (() -> URL?)?
    var sessionAttachmentLimits: AgentSessionAttachmentStore.Limits = .standard {
        didSet {
            let next = sessionAttachmentLimits
            Task { [runtimeHost] in
                await runtimeHost.w25_updateSessionAttachmentLimits(next)
            }
        }
    }

    /// Attachment roots already swept this process (`AgentModeViewModel+DraftsAttachments`).
    static var sweptSessionAttachmentRoots: Set<String> = []
    /// Delay before the startup sweep runs, so it never competes with workspace restore.
    var sessionAttachmentSweepDelayNanoseconds: UInt64 = 20_000_000_000
    /// The most recently scheduled sweep; its value is `nil` when the view model went away first.
    var sessionAttachmentSweepTask: Task<AgentSessionAttachmentStore.SweepResult?, Never>?
    let workspacePathProvider: () -> String?
    /// Source of demand-scoped OpenCode model-parameter observations for the composer. Defaults
    /// to the shared polling service; the DEBUG test init can inject a scripted provider so
    /// picker tests never touch a live ACP process.
    let openCodeModelParameterStreamProvider: (String?, String) async -> AsyncStream<OpenCodeACPModelParameterSnapshot>
    var w25_injectedSkillCatalog: AgentSkillCatalog?
    var w25_cachedSkillCatalog: AgentSkillCatalog?
    var skillCatalog: AgentSkillCatalog {
        if let catalog = w25_cachedSkillCatalog ?? w25_injectedSkillCatalog {
            return catalog
        }
        preconditionFailure("Skill catalog must be initialized via runtime host bootstrap.")
    }
    let connectionPolicyInstaller: ConnectionPolicyInstaller
    let mcpServerEnabler: MCPServerEnabler
    var mcpRunToolCanceller: MCPRunToolCanceller {
        runtimeHost.runToolCanceller
    }

    var providerConversationCleanupRegistry: ProviderConversationCleanupRegistry
    var codexCoordinator: CodexAgentModeCoordinator {
        runtimeHost.codexCoordinator
    }

    let catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    let perfRecorder: any AgentModePerfRecording
    var claudeCoordinator: ClaudeAgentModeCoordinator {
        runtimeHost.claudeCoordinator
    }

    var providerBindingService: AgentModeProviderBindingService {
        runtimeHost.providerBindingService
    }

    let shouldManageCodexTooling: Bool
    let usesProductionAgentDefaultsAndModelPolling: Bool
    let clearConsumedAttachmentsAfterProviderConsumption: Bool
    let applyEditsApprovalStore: ApplyEditsApprovalStore
    let sessionLifecycleAuthority = AgentSessionLifecycleAuthority()
    var modelRouterSettingsStore: GlobalSettingsStore = .shared

    var isRestoringState = false {
        didSet {
            if isRestoringState != oldValue {
                w25_pushWorkspaceInputs()
            }
        }
    }
    var isActiveUISyncSuppressed: Bool {
        w25_activeUISyncSuppressionDepth > 0 || AgentSessionPresentationRuntime.isMainActorUISyncSuppressed
    }

    func w25_withActiveUISyncSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        w25_activeUISyncSuppressionDepth += 1
        defer { w25_activeUISyncSuppressionDepth -= 1 }
        return try body()
    }

    /// Last `AgentSessionRunState` the sidebar attention system observed for
    /// each tab. Used to detect *transitions* (not steady-state) so we only
    /// raise an unseen badge when the run state actually moves into a
    /// user-relevant terminal/waiting state in the background. Seeding on
    /// first observation prevents persisted restored sessions from showing
    /// spurious attention badges on launch. Ephemeral, per VM instance.
    var sidebarForeignWriters: [UUID: AgentSessionRuntimeStore.WriterRunState] = [:]
    var sidebarObservedRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    var pendingTabIDForLoad: UUID?
    var pendingUIRefreshScopesByTabID: [UUID: Set<UIRefreshScope>] = [:]
    var pendingAssistantPresentationByTabID: [UUID: AssistantPresentationRequest] = [:]
    var uiRefreshTask: Task<Void, Never>?
    var visibleTabSnapshotFetchTask: Task<Void, Never>?
    var visibleTabSnapshotFetchNeedsRerun = false
    #if DEBUG
        var test_visibleTabSnapshotFetchCount = 0
        var test_visibleTabSnapshotInFlightCount = 0
        var test_visibleTabSnapshotMaxInFlightCount = 0
        var test_beforeVisibleTabSnapshotFetchCommit: (@Sendable () async -> Void)?
    #endif
    var codexModelsSubscriptionTask: Task<Void, Never>?
    var openCodeModelsSubscriptionTask: Task<Void, Never>?
    /// Latest demand-scoped OpenCode model-parameter observation for the composer's current
    /// target. Owned by the view model (not the polling actor); accepted deliveries are gated
    /// on a captured tab/workspace/model target plus a monotonic generation so a stale stream
    /// can never overwrite a newer target's state.
    var openCodeModelParameterObservation: OpenCodeACPModelParameterSnapshot?
    var openCodeModelParameterObservationTask: Task<Void, Never>?
    var openCodeModelParameterObservationTarget: (tabID: UUID, key: OpenCodeACPModelParameterKey)?
    var openCodeModelParameterObservationGeneration: UInt64 = 0
    var cursorModelsSubscriptionTask: Task<Void, Never>?
    var grokBuildModelsSubscriptionTask: Task<Void, Never>?
    var antigravityModelsSubscriptionTask: Task<Void, Never>?
    var skillCatalogDeltaObservationTask: Task<Void, Never>?
    var skillCatalogRefreshDebounceTask: Task<Void, Never>?
    let sessionIndexStore: AgentWorkspaceSessionIndexStore

    var sessionListCacheTask: Task<Void, Never>?
    var sessionListCacheGeneration: UInt64 = 0
    var activeSessionIndexRefreshToken: SessionIndexRefreshToken?
    var activeSessionIndexRefreshWorkspace: WorkspaceModel?
    var activeSessionIndexRefreshValidTabIDs: Set<UUID> = []
    var activeSessionIndexRefreshBoundSessionIDByTabID: [UUID: UUID] = [:]
    var activeSessionIndexRefreshBaselineEntries: [UUID: AgentSessionIndexEntry] = [:]
    var activeSessionIndexRefreshPrioritizedEntries: [UUID: AgentSessionIndexEntry] = [:]
    var activeSessionIndexRefreshFullEntries: [UUID: AgentSessionIndexEntry] = [:]
    var activeSessionIndexRefreshHasPublishedFullBatch = false
    typealias AgentSessionPersistenceFailure = RepoPromptAgentRuntime.AgentSessionPersistenceFailure

    typealias AgentSessionSaver = @MainActor (
        _ session: AgentSession,
        _ workspace: any AgentSessionWorkspaceTarget,
        _ canonicalItemCount: Int
    ) async throws -> URL
    typealias AgentSessionsDeleter = @MainActor (_ tabID: UUID, _ workspace: WorkspaceModel) async throws -> Void
    typealias AgentSessionsBatchDeleter = @MainActor (
        _ tabIDs: Set<UUID>,
        _ workspace: WorkspaceModel
    ) async -> [UUID: Error]
    typealias AgentSessionDeleter = @MainActor (
        _ sessionID: UUID,
        _ workspace: WorkspaceModel
    ) async throws -> Void
    var saveInFlightSessionIDs: Set<UUID> {
        w25_saveInFlightSessionIDs
    }

    var workspaceSaveFlushTasks: [UUID: Task<Void, Never>] = [:]
    var w25_customPersistenceSaverOverride: (@Sendable (AgentSession, any AgentSessionWorkspaceTarget, Int) async throws -> URL)?
    #if DEBUG
        private(set) var bypassesAgentSessionPersistenceSuppressionForTesting = false {
            didSet {
                if bypassesAgentSessionPersistenceSuppressionForTesting != oldValue {
                    runtimeHost.w25_setBypassesPersistenceSuppressionOverrideSync(bypassesAgentSessionPersistenceSuppressionForTesting)
                    w25_pushWorkspaceInputs()
                }
            }
        }
    #else
        let bypassesAgentSessionPersistenceSuppressionForTesting = false
    #endif
    private(set) var agentSessionSaver: AgentSessionSaver = { session, workspace, canonicalItemCount in
        try await AgentSessionDataService.shared.saveAgentSession(
            session,
            for: AgentSessionWorkspaceDescriptor(workspace),
            preparation: .alreadyCanonicalTranscript,
            trustedCanonicalItemCount: canonicalItemCount
        )
    } {
        didSet {
            let saver = agentSessionSaver
            let bridged: @Sendable (AgentSession, any AgentSessionWorkspaceTarget, Int) async throws -> URL = { session, workspace, count in
                try await saver(session, workspace, count)
            }
            w25_customPersistenceSaverOverride = bridged
            runtimeHost.w25_setPersistenceSaverOverrideSync(bridged)
            Task { [runtimeHost] in
                await runtimeHost.w25_installLockBackedPersistenceSaverIfNeeded()
            }
        }
    }

    #if DEBUG
        func test_setAgentSessionSaver(_ saver: @escaping AgentSessionSaver) {
            bypassesAgentSessionPersistenceSuppressionForTesting = true
            agentSessionSaver = saver
        }
    #endif

    var agentSessionsBatchDeleter: AgentSessionsBatchDeleter = { tabIDs, workspace in
        await AgentSessionDataService.shared.deleteAgentSessions(forComposeTabIDs: tabIDs, for: workspace)
    }

    var agentSessionLinkInheritanceHandler: @MainActor (
        DomainAgentSessionLinkEndpointIdentity,
        DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSessionLinkForkInheritanceSummary = { parent, child in
        await AgentSessionLinkRuntimeBridge.shared.inheritActiveOutboundTargets(
            from: parent,
            to: child
        )
    }

    var agentSessionDeleter: AgentSessionDeleter = { sessionID, workspace in
        try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
    }

    enum NormalizedMCPSessionSelector {
        case exact(tabID: UUID, sessionID: UUID)
        case session(UUID)
        case tab(tabID: UUID, sessionID: UUID?, creation: AgentSessionCreationClaim?)
        case fresh(AgentSessionCreationClaim)

        var intendedSessionID: UUID? {
            switch self {
            case let .exact(_, sessionID), let .session(sessionID):
                sessionID
            case let .fresh(creation):
                creation.sessionID
            case let .tab(_, sessionID, _):
                sessionID
            }
        }
    }

    struct PendingMCPSessionTargetDiscard {
        let target: MCPSessionTarget
        let provisionalIndexEntry: AgentSessionIndexEntry?
        var worktreeOwnershipToken: WorkspaceSessionWorktreeOwnershipToken?
        var attempt: (id: UUID, task: Task<MCPSessionTargetDiscardResult, Never>)?
        var automaticRetryStarted = false
    }

    struct ProvisionalRuntimeTargetIdentity {
        let sessionObjectIdentifier: ObjectIdentifier
        let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity
    }

    typealias MCPSessionTargetDiscardAuthority = AgentModeMCPSessionTargetDiscardAuthority

    /// The registry, rather than an MCP request stack, owns recovery after durable admission.
    /// One outcome-driven retry handles transient settlement without polling; later explicit
    /// discard attempts can resume a responsibility that remains nonterminal.
    var pendingMCPSessionTargetDiscards: [UUID: PendingMCPSessionTargetDiscard] = [:]
    /// A newer same-session target cannot become provider-visible until cleanup holding an older
    /// authority has crossed every suspension point where it could still mutate session state.
    var mcpSessionTargetDiscardAuthorityBySessionID: [UUID: MCPSessionTargetDiscardAuthority] = [:]
    var retiringMCPSessionTargetDiscardSessionIDByRecoveryID: [UUID: UUID] = [:]
    var provisionalRuntimeTargetIdentityByRecoveryID: [UUID: ProvisionalRuntimeTargetIdentity] = [:]

    let sidebarAutoArchivePolicy = AgentModeSidebarAutoArchivePolicy()
    /// Last-published sidebar content fingerprint. Used by
    /// `syncSidebarUIState(refresh:reason:)` to skip duplicate forced refresh
    /// revisions when sidebar-visible content has not changed. Nil before the
    /// first forced refresh so the initial request always publishes.
    var lastSidebarContentFingerprint: AgentSessionSidebarContentFingerprint?
    /// Last owner-pending state propagated from the pane publication point to the sidebar.
    var lastPublishedSidebarOwnerPending = false
    var sidebarSessionRowsCache: (key: SidebarSessionRowsCacheKey, rows: [SidebarSession])?
    var agentChatsSidebarRowsCache: (key: SidebarSessionRowsCacheKey, rows: [SidebarSession])?
    var sidebarListProjectionCache: (key: SidebarListProjectionCacheKey, projection: SidebarListProjection)?
    /// Memoized normalized search fields, keyed by sidebar row id. Populated only
    /// while a sidebar search query is active and replaced by the current row set
    /// on each call, so it stays bounded by the visible sidebar.
    var sidebarSearchFieldsMemo: [UUID: (source: AgentSessionSearchFieldSource, fields: AgentSessionSearchFields)] = [:]
    var lastKnownWorkspaceSnapshot: WorkspaceModel?
    var sidebarRuntimeWorkspaceID: UUID? {
        lastKnownWorkspaceSnapshot?.id
    }

    var tabDraftText: [UUID: AgentQueuedDraft] = [:] {
        didSet {
            let next = tabDraftText
            Task { [runtimeHost] in
                await runtimeHost.w25_setPendingTabDrafts(next)
            }
        }
    }

    var draftRestorationLedger = AgentComposerDraftRestorationLedger() {
        didSet {
            let next = draftRestorationLedger
            Task { [runtimeHost] in
                await runtimeHost.w25_setDraftRestorationLedger(next)
            }
        }
    }

    var peerIndexObservation: AnyCancellable?
    var pendingPeerBindings: [UUID: AnyCancellable] = [:]
    var cancellables = Set<AnyCancellable>()
    // Derived UI availability; execution authority stays in the registry and live binding.
    var oracleBackgroundLiveEpochs: [OracleBackgroundInvocationRegistry.Owner: UUID] = [:]
    var oracleBackgroundRegistry: OracleBackgroundInvocationRegistry {
        OracleBackgroundInvocationRegistry.shared
    }

    let listeners = MainActorListenerRegistry()
    var w25_draftWriteTailTask: Task<Void, Never>?

    func w25_drainPendingDraftWrites() async {
        await w25_draftWriteTailTask?.value
        await runtimeHost.w25DrainPendingDraftOps()
    }

    var isAgentModeActive = false
    /// Set for a window that waits for its first show. Its open chat may have a wake due, which only starts once loaded.
    var loadsOpenChatBeforeFirstShow = false
    /// Observation state feeding `AgentNotificationCoordinator` (see `+AttentionNotifications`).
    let notificationAttention = AgentModeNotificationAttentionTracker()
    #if DEBUG
        var test_currentTabIDOverride: UUID?
        var test_activeWorkspaceIDForSessionIndexOverride: UUID?
        var test_suppressesAgentSessionPersistenceOverride: Bool?
        var test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = false
        private nonisolated let w25_debugBindingCountersLock = OSAllocatedUnfairLock(initialState: (builds: 0, claimRows: 0))

        var test_persistentBindingResolutionSnapshotBuildCount: Int {
            get { w25_debugBindingCountersLock.withLock(\.builds) }
            set { w25_debugBindingCountersLock.withLock { $0.builds = newValue } }
        }

        var test_persistentBindingClaimRowsVisited: Int {
            get { w25_debugBindingCountersLock.withLock(\.claimRows) }
            set { w25_debugBindingCountersLock.withLock { $0.claimRows = newValue } }
        }

        nonisolated func w25_recordDebugBindingResolutionBuild() {
            w25_debugBindingCountersLock.withLock { $0.builds &+= 1 }
        }

        nonisolated func w25_recordDebugBindingClaimRowVisits(_ count: Int) {
            guard count > 0 else { return }
            w25_debugBindingCountersLock.withLock { $0.claimRows += count }
        }
        var test_sidebarSessionRowsBuildCount = 0
        var test_sidebarListProjectionBuildCount = 0
        /// Counts rows whose normalized search fields were actually materialized.
        /// Stays at zero while the sidebar search box is empty.
        var test_sidebarSearchFieldsMaterializationCount = 0
        var test_afterDurableChildTabCreation: (@MainActor () async -> Void)?
        var test_afterExplicitTabSessionReady: (@MainActor () async -> Void)?
        var test_afterProvisionalExistingTabBindingInstalled: (@MainActor () async -> Void)?
        var test_afterDurableExplicitTabSessionBinding: (@MainActor () async -> Void)?
        var test_afterMCPControlActivation: W25SessionRetirementOverride?

        /// Passive: runs synchronously in the real switch listener right after it queues the existing
        /// `handleWorkspaceSwitch` task for `owner`.
        var test_afterWorkspaceSwitchAdoptionQueued: (@MainActor (SessionIndexOwner) -> Void)?
        /// Suspension before the real adoption's destructive slice, for ordered admission tests.
        var test_beforeWorkspaceSwitchAdoption: (@MainActor (SessionIndexOwner) async -> Void)?
        /// Passive: runs synchronously when that queued adoption task finishes, on every exit.
        var test_afterWorkspaceSwitchAdoptionCompleted: (@MainActor (SessionIndexOwner) -> Void)?
        var test_afterPreparingWorkspaceHost: (@MainActor (SessionIndexOwner) async -> Void)?
        var test_workspaceSwitchOversightBridge: AgentSessionLinkRuntimeBridge?
        /// Passive: runs synchronously when `onTabChanged`'s spawned activation task finishes, on every exit.
        var test_afterTabActivationContinuation: (@MainActor (UUID, Int) -> Void)?
        var test_beforeMCPSelectionCommit: (@MainActor () async -> Void)?
        var test_composeTabRemovalTeardownObserver: (@MainActor (UUID) async -> Void)?
        var test_beforeMCPSessionTargetDiscardAuthorityEstablishment: (@MainActor (UUID) async -> Void)?
        var test_afterMCPSessionTargetDiscardRetired: (@MainActor (UUID) async -> Void)?
        var test_afterMCPPersistedSessionResolution: (@MainActor (UUID) async -> Void)?
        var test_terminalPublicationOverride: ((
            AgentRunTerminalCommitRevision,
            AgentRunEpochTransitionKind?,
            TabSession
        ) async -> AgentRunTerminalPublicationResult)?
    #endif
    weak var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    /// Tabs a link is opening. Their saved chat must name the same tab before any of it is shown.
    var tabIDsOpeningFromLink: Set<UUID> = []
    var providerSwitchExactOwnerProbe: (@AgentSessionActor @Sendable (TabSession) -> Bool)?
    let windowCloseState = WindowCloseState()
    /// The restore service has already loaded and projected all metadata before
    /// it begins yielding preferred rows. Publishing those rows in fixed-size
    /// batches therefore adds no I/O overlap; it only forces the main actor to
    /// rebuild the complete sidebar once per batch. Yield all preferred rows in
    /// one bounded batch (at most one per persisted tab), after the separately
    /// prioritized active-tab result has restored first-paint responsiveness.
    static func sessionSidebarRestoreBatchSize(forPersistedTabCount count: Int) -> Int {
        AgentSessionSidebarRestorePolicy.batchSize(forPersistedTabCount: count)
    }

    nonisolated static let sessionSidebarRestoreRetryLimit = 1
    nonisolated static let transcriptVisibleItemLimit = 50
    private nonisolated static let detachedTranscriptVisibleItemBuffer = 5
    private nonisolated static let detachedTranscriptEvictionChunkSize = 5
    nonisolated static let staleComposerSubmitTargetMessage = AgentSessionComposerSubmitRuntime.staleTargetMessage

    #if DEBUG
        var test_afterRebindOwnershipChecks: (@MainActor () async -> Void)?
        var test_afterRebindWorktreeRelease: (@MainActor () async -> Void)?
        var test_beforeRestorationHydrationAdmission: (@MainActor () async -> Void)?
        var test_beforePersistedHydrationExecution: (@MainActor () async -> Void)?
        var test_restorationHydrationTaskDidFinish: W25MainAction?
        var test_afterMCPControlRegistration: (@MainActor (UUID) async -> Void)? {
            didSet {
                let bridged: (@Sendable (UUID) async -> Void)? = test_afterMCPControlRegistration.map { fn in
                    { id in await fn(id) }
                }
                runtimeHost.w25_testSetAfterMCPControlRegistrationSync(bridged)
                Task { [runtimeHost] in
                    await runtimeHost.w25_testSetAfterMCPControlRegistration(bridged)
                }
            }
        }

        var test_afterMCPControlSetupAwait: W25SessionRetirementOverride?

        /// Holds lane creation after provenance is installed and before configuration.
        var test_afterOversightLaneProvision: (@MainActor (UUID) async -> Void)?
        /// Runs after Handoff's async payload/tab work and before the captured source worktree
        /// bindings are revalidated and installed on the destination.
        var test_beforeHandoffDestinationWorktreeInstall: (@MainActor () async -> Void)?
        var test_afterFreshForegroundSessionCreation: (@MainActor (AgentSessionCreationHandle) async -> Void)?
        var test_afterConfiguredCreationAcknowledgement: (@MainActor (AgentSessionCreationHandle) async -> Void)? {
            didSet {
                let bridged: (@Sendable (AgentSessionCreationHandle) async -> Void)? = test_afterConfiguredCreationAcknowledgement.map { fn in
                    { handle in await fn(handle) }
                }
                runtimeHost.w25_testSetAfterConfiguredCreationAcknowledgementSync(bridged)
                Task { [runtimeHost] in
                    await runtimeHost.w25_testSetAfterConfiguredCreationAcknowledgement(bridged)
                }
            }
        }

        var test_persistHandoffCarrier: (@MainActor (AgentSessionCreationHandle) async -> Bool)?
        var test_afterHandoffDestinationCreation: W25SessionRetirementOverride?
        var test_afterHandoffChatClone: W25SessionRetirementOverride?
        var test_updateBindingsCallCount: Int = 0
        var test_syncComposerCallCount: Int = 0
        var test_stagedSlashCommandPropsCallCount: Int = 0
        var test_syncRuntimeMetricsCallCount: Int = 0
        var test_syncRunInteractionCallCount: Int = 0
        var test_statusPillsSnapshotBuildCount: Int = 0
        var test_workspaceManager: WorkspaceManagerViewModel? {
            workspaceManager
        }

        var test_dataService: AgentSessionDataService {
            dataService
        }

        var test_beforeSessionPersistenceDrainWait: W25MainAction?
    #endif

    // MARK: - Initialization

    weak var oracleViewModel: OracleViewModel?
    /// Monotonic uptime of the most recent `syncRuntimeMetricsUIState()` push, used to
    /// throttle 40Hz token-estimate UI churn during active streaming.
    var lastStreamingRuntimeMetricsSyncUptime: TimeInterval = 0

    init(
        windowID: Int,
        runtimeHost: AgentSessionRuntimeHost,
        promptManager: PromptViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        mcpServer: MCPServerViewModel,
        attachmentPersistenceIsSuppressed: @escaping () -> Bool,
        oracleViewModel: OracleViewModel? = nil,
        applyEditsApprovalStore: ApplyEditsApprovalStore = .shared,
        clearConsumedAttachmentsAfterProviderConsumption: Bool = true,
        skillCatalog: AgentSkillCatalog? = nil,
        modelRouterSettingsStore: GlobalSettingsStore = .shared,
        usesProductionAgentDefaultsAndModelPolling: Bool = true,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink = NoopAgentSessionLinkCatalogEventSink(),
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        canonicalWorkspaceHostPreparation: CanonicalWorkspaceHostPreparation? = nil
    ) {
        GlobalSettingsStore.ensureApplicationModelIdentityPolicyInstalled()
        self.windowID = windowID
        workspaceHostBinding = WorkspaceHostBinding(runtimeHost)
        self.canonicalWorkspaceHostPreparation = canonicalWorkspaceHostPreparation
        self.promptManager = promptManager
        workspaceFileContextStore = promptManager.workspaceFileContextStore
        self.workspaceManager = workspaceManager
        self.mcpServer = mcpServer
        self.attachmentPersistenceIsSuppressed = attachmentPersistenceIsSuppressed
        self.oracleViewModel = oracleViewModel
        self.applyEditsApprovalStore = applyEditsApprovalStore
        self.modelRouterSettingsStore = modelRouterSettingsStore
        self.catalogDiagnosticsSink = catalogDiagnosticsSink
        self.restorePerfRecorder = restorePerfRecorder
        self.perfRecorder = perfRecorder
        sessionIndexStore = AgentWorkspaceSessionIndexStore(perfRecorder: perfRecorder)
        w25_injectedSkillCatalog = skillCatalog
        w25_cachedSkillCatalog = skillCatalog
        let codexWorkspacePathProvider = { [weak workspaceManager] in
            workspaceManager?.activeWorkspace?.repoPaths.first
        }
        workspacePathProvider = codexWorkspacePathProvider
        openCodeModelParameterStreamProvider = { workspacePath, modelRaw in
            await OpenCodeACPModelPollingService.shared.subscribeModelParameters(
                workspacePath: workspacePath,
                modelRaw: modelRaw
            )
        }
        attachmentWorkspaceDirectoryProvider = { [weak workspaceManager] in
            guard let workspaceManager, workspaceManager.activeWorkspace != nil else {
                return nil
            }
            return FileManager.default.temporaryDirectory
        }
        connectionPolicyInstaller = AgentSessionRuntimeHost.defaultConnectionPolicyInstaller
        mcpServerEnabler = { [weak mcpServer] in
            guard let mcpServer else { return false }
            return await mcpServer.ensureServerReadyForAgentBootstrap()
        }
        providerConversationCleanupRegistry = ProviderConversationCleanupRegistry()
        shouldManageCodexTooling = true
        self.usesProductionAgentDefaultsAndModelPolling = usesProductionAgentDefaultsAndModelPolling
        self.clearConsumedAttachmentsAfterProviderConsumption = clearConsumedAttachmentsAfterProviderConsumption
        #if DEBUG
            let useBootstrapPlaceholder = canonicalWorkspaceHostPreparation != nil
        #else
            let useBootstrapPlaceholder = true
        #endif
        w25_initialBootstrapTask = Task { [weak self] in
            await self?.w25_bootstrapRuntimeHostComposition(
                useBootstrapPlaceholderLinks: useBootstrapPlaceholder,
                usesSharedSkillCatalog: true
            )
            self?.w25_initialBootstrapTask = nil
        }
        observeOverseerProjection()
        mcpServer.registerAgentWorktreeBindingsProvider { [weak self] sessionID, tabID in
            guard let self else { return .unavailable }
            return mcpWorktreeBindingState(sessionID: sessionID, tabID: tabID)
        }
        mcpServer.registerAgentWorktreeBindingsResolver { [weak self] sessionID, tabID in
            guard let self else { return .unavailable }
            return await resolveWorktreeBindingStateEnsuringOwnership(sessionID: sessionID, tabID: tabID)
        }

        refreshAvailableAgents()

        // Restore last-used agent and model so new sessions default to the user's previous choice.
        if usesProductionAgentDefaultsAndModelPolling {
            restoreLastUsedAgentSelectionIfNeeded()
        }

        setupObservers()
        ui.screenUpdates.shown
            .sink { [weak self] in self?.flushPendingUIRefresh() }
            .store(in: &cancellables)
        modelRouterSettingsStore.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await Task.yield()
                    self?.syncAllActiveUIState()
                }
            }
            .store(in: &cancellables)
        updateDynamicModelPolling(startCursorPolling: false)
        syncAllActiveUIState()
        scheduleInitialSkillCatalogRefresh()
        sessionIndexStore.delegate = self
    }

    #if DEBUG
        init(
            testWindowID: Int = 1,
            testWorkspacePath: String? = nil,
            testWorkspaceDirectory: URL? = nil,
            attachmentPersistenceIsSuppressed: @escaping () -> Bool = { false },
            applyEditsApprovalStore: ApplyEditsApprovalStore = .shared,
            clearConsumedAttachmentsAfterProviderConsumption: Bool = true,
            shouldManageCodexTooling: Bool = false,
            skillCatalog: AgentSkillCatalog? = nil,
            codexControllerFactory: @escaping CodexControllerFactory,
            codexControllerFactoryWithComputerUse: CodexControllerFactoryWithComputerUse? = nil,
            claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil,
            headlessProviderFactory: @escaping HeadlessProviderFactory = { agent, modelString in
                AgentRunProviderComposition.makeHeadlessProvider(agent: agent, modelString: modelString)
            },
            acpProviderFactory: @escaping ACPProviderFactory = { agent, modelString in
                try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: modelString)
            },
            acpControllerFactory: @escaping ACPControllerFactory = { provider, runRequest in
                try ACPAgentSessionController(provider: provider, runRequest: runRequest)
            },
            connectionPolicyInstaller: @escaping ConnectionPolicyInstaller = AgentSessionRuntimeHost.defaultConnectionPolicyInstaller,
            mcpRunRoutingCleaner: @escaping MCPRunRoutingCleaner = { cleanup, windowID, reason in
                await AgentSessionRuntimeHost.cleanRunRouting(
                    cleanup,
                    routeID: windowID,
                    reason: reason
                )
            },
            mcpRunToolCanceller: MCPRunToolCanceller? = nil,
            providerConversationCleanupRegistry: ProviderConversationCleanupRegistry = ProviderConversationCleanupRegistry(),
            mcpServerEnabler: @escaping MCPServerEnabler = { true },
            testMCPServer: MCPServerViewModel? = nil,
            testWorkspaceFileContextStore: WorkspaceFileContextStore? = nil,
            testPromptManager: PromptViewModel? = nil,
            testWorkspaceManager: WorkspaceManagerViewModel? = nil,
            testOracleViewModel: OracleViewModel? = nil,
            testCodexActiveToolQuery: CodexActiveToolQuery? = nil,
            testCodexManagedAuthRecovery: (any CodexManagedAuthRecovering)? = nil,
            testCodexHookApprovalSettingsProvider: (any CodexHookApprovalSettingsProviding)? = nil,
            testCodexComputerUseRuntimeUnavailableMessage: @escaping () -> String? = { nil },
            testCodexComputerUseRuntimePreflight: (() async -> String?)? = nil,
            testCodexComputerUseCompanionReady: @escaping () -> Bool = { CodexNativeSessionController.computerUseClientPath() != nil },
            testCodexComputerUseReservedEntryExists: @escaping () -> Bool = { CodexNativeSessionController.hasReservedComputerUseEntry(MCPIntegrationHelper.codexMCPServerEntries()) },
            testCodexCapabilitiesForLaunch: @escaping (_ isMCPRelated: Bool) -> CodexCapabilitySettings = { _ in .disabled },
            testCodexActiveAgentRunWaitQuery: CodexAgentRunWaitQuery? = nil,
            testCodexActiveAgentRunWaitDrain: CodexAgentRunWaitDrain? = nil,
            testCodexLeaseRoutingTimeoutMs: Int? = nil,
            testCodexRouteOwnerValidator: @escaping CodexAgentModeCoordinator.CodexRouteOwnerValidator = { _, _, _, _ in true },
            testCodexIdleShutdownDelayNanos: UInt64? = nil,
            testCodexStallWatchdogPollIntervalNanos: UInt64? = nil,
            testCodexStallWatchdogProbeThreshold: TimeInterval? = nil,
            testCodexStallWatchdogRecoveryThreshold: TimeInterval? = nil,
            testCodexStallWatchdogInactivityThreshold: TimeInterval? = nil,
            testCodexTransportClosedRecoveryGraceInterval: TimeInterval? = nil,
            testUsesProductionAgentDefaultsAndModelPolling: Bool = false,
            testOpenCodeModelParameterStreamProvider: ((String?, String) async -> AsyncStream<OpenCodeACPModelParameterSnapshot>)? = nil,
            testCatalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink = NoopAgentSessionLinkCatalogEventSink(),
            testRestorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            testPerfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            GlobalSettingsStore.ensureApplicationModelIdentityPolicyInstalled()
            windowID = testWindowID
            promptManager = testPromptManager
            workspaceFileContextStore = testWorkspaceFileContextStore ?? testPromptManager?.workspaceFileContextStore
            workspaceManager = testWorkspaceManager
            oracleViewModel = testOracleViewModel
            mcpServer = testMCPServer
            self.attachmentPersistenceIsSuppressed = attachmentPersistenceIsSuppressed
            self.applyEditsApprovalStore = applyEditsApprovalStore
            catalogDiagnosticsSink = testCatalogDiagnosticsSink
            restorePerfRecorder = testRestorePerfRecorder
            perfRecorder = testPerfRecorder
            w25_injectedSkillCatalog = skillCatalog
            w25_cachedSkillCatalog = skillCatalog
            attachmentWorkspaceDirectoryProvider = {
                if let testWorkspaceDirectory {
                    return testWorkspaceDirectory
                }
                return FileManager.default.temporaryDirectory
            }
            let codexWorkspacePathProvider = { testWorkspacePath }
            let (sessionWorkspacePathProvider, codexRuntimeWorkspacePathsProvider) =
                AgentSessionRuntimeHost.makeSessionWorkspaceProviders(fallbackWorkspacePath: codexWorkspacePathProvider)
            workspacePathProvider = codexWorkspacePathProvider
            openCodeModelParameterStreamProvider = testOpenCodeModelParameterStreamProvider ?? { workspacePath, modelRaw in
                await OpenCodeACPModelPollingService.shared.subscribeModelParameters(
                    workspacePath: workspacePath,
                    modelRaw: modelRaw
                )
            }
            let codexControllerFactory: CodexAgentModeCoordinator.CodexControllerFactory = codexControllerFactoryWithComputerUse
                ?? { runID, tabID, windowID, workspacePaths, permissionProfile, taskLabelKind, _, _, _ in
                    codexControllerFactory(runID, tabID, windowID, workspacePaths, permissionProfile, taskLabelKind)
                }
            self.connectionPolicyInstaller = connectionPolicyInstaller
            self.mcpServerEnabler = mcpServerEnabler
            self.providerConversationCleanupRegistry = providerConversationCleanupRegistry
            self.shouldManageCodexTooling = shouldManageCodexTooling
            usesProductionAgentDefaultsAndModelPolling = testUsesProductionAgentDefaultsAndModelPolling
            let legacyWatchdogThreshold = testCodexStallWatchdogInactivityThreshold
            let testWatchdogProbeThreshold = testCodexStallWatchdogProbeThreshold ?? legacyWatchdogThreshold ?? 0
            let testWatchdogRecoveryThreshold: TimeInterval = if let explicitRecoveryThreshold = testCodexStallWatchdogRecoveryThreshold {
                explicitRecoveryThreshold
            } else if testCodexStallWatchdogProbeThreshold == nil, let legacyWatchdogThreshold {
                legacyWatchdogThreshold * 2
            } else {
                max(testWatchdogProbeThreshold, legacyWatchdogThreshold ?? 0)
            }
            let codexCoordinator = CodexAgentModeCoordinator(
                windowID: testWindowID,
                runtimeWorkspacePathsProvider: codexRuntimeWorkspacePathsProvider,
                codexControllerFactory: codexControllerFactory,
                connectionPolicyInstaller: connectionPolicyInstaller,
                routeOwnerValidator: testCodexRouteOwnerValidator,
                shouldManageCodexTooling: shouldManageCodexTooling,
                codexCapabilitiesForLaunch: testCodexCapabilitiesForLaunch,
                computerUseRuntimeUnavailableMessage: testCodexComputerUseRuntimeUnavailableMessage,
                computerUseRuntimePreflight: testCodexComputerUseRuntimePreflight,
                computerUseCompanionReady: testCodexComputerUseCompanionReady,
                computerUseReservedEntryExists: testCodexComputerUseReservedEntryExists,
                authRecovery: testCodexManagedAuthRecovery ?? CodexManagedAuthRecoveryService.shared,
                codexHookApprovalSettings: testCodexHookApprovalSettingsProvider ?? GlobalSettingsStore.shared,
                activeToolQuery: testCodexActiveToolQuery
                    ?? { [tools = testMCPServer?.toolExecutionRuntime] runID in
                        tools?.hasActiveToolExecutions(runID: runID) ?? false
                    },
                activeAgentRunWaitQuery: testCodexActiveAgentRunWaitQuery
                    ?? { [tools = testMCPServer?.toolExecutionRuntime] runID in
                        tools?.hasActiveChildAgentRunWaits(runID: runID) ?? false
                    },
                leaseRoutingTimeoutMs: testCodexLeaseRoutingTimeoutMs ?? 10000,
                idleShutdownDelayNanos: testCodexIdleShutdownDelayNanos ?? 300_000_000_000,
                stallWatchdogPollIntervalNanos: testCodexStallWatchdogPollIntervalNanos ?? 5_000_000_000,
                stallWatchdogProbeThreshold: testWatchdogProbeThreshold,
                stallWatchdogRecoveryThreshold: testWatchdogRecoveryThreshold,
                transportClosedRecoveryGraceInterval: testCodexTransportClosedRecoveryGraceInterval ?? 1.5,
                catalogDiagnosticsSink: testCatalogDiagnosticsSink,
                perfRecorder: testPerfRecorder,
                initialLastUsedReasoningEffort: CodexAgentToolPreferences.lastUsedReasoningEffort(),
                initialLastUsedReasoningEffortsByModelSlug: CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug()
            )
            let claudeCoordinator = ClaudeAgentModeCoordinator(
                windowID: testWindowID,
                workspacePathProvider: sessionWorkspacePathProvider,
                claudeControllerFactory: claudeControllerFactory,
                toolEndedCount: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.toolEndedCount(runID: runID) ?? 0
                },
                hasActiveMCPTools: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.hasActiveToolExecutions(runID: runID) ?? false
                },
                hasActiveChildAgentRunWaits: { [tools = testMCPServer?.toolExecutionRuntime] runID in
                    tools?.hasActiveChildAgentRunWaits(runID: runID) ?? false
                }
            )
            let testRuntimeHost = AgentSessionRuntimeHost(
                route: testMCPServer?.routeResources ?? MCPHostRouteResources(identity: .independent(testWindowID), coordinator: nil),
                codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator,
                providerResources: .init(headless: headlessProviderFactory, acp: acpProviderFactory, controller: acpControllerFactory),
                runRoutingCleaner: mcpRunRoutingCleaner,
                runToolCanceller: mcpRunToolCanceller ?? { [tools = testMCPServer?.toolExecutionRuntime] runID, reason in
                    tools?.cancelActiveToolsForRun(runID: runID, reason: reason) ?? 0
                },
                activeAgentRunWaitDrain: testCodexActiveAgentRunWaitDrain,
                usesInjectedTestRouting: true
            )
            workspaceHostBinding = WorkspaceHostBinding(testRuntimeHost)
            sessionIndexStore = AgentWorkspaceSessionIndexStore(perfRecorder: perfRecorder)
            self.clearConsumedAttachmentsAfterProviderConsumption = clearConsumedAttachmentsAfterProviderConsumption
            w25_initialBootstrapTask = Task { [weak self] in
                await self?.w25_bootstrapRuntimeHostComposition(
                    useBootstrapPlaceholderLinks: false,
                    usesSharedSkillCatalog: false
                )
                self?.w25_initialBootstrapTask = nil
            }
            observeOverseerProjection()
            testMCPServer?.registerAgentWorktreeBindingsProvider { [weak self] sessionID, tabID in
                guard let self else { return .unavailable }
                return mcpWorktreeBindingState(sessionID: sessionID, tabID: tabID)
            }
            testMCPServer?.registerAgentWorktreeBindingsResolver { [weak self] sessionID, tabID in
                guard let self else { return .unavailable }
                return await resolveWorktreeBindingStateEnsuringOwnership(sessionID: sessionID, tabID: tabID)
            }
            refreshAvailableAgents()
            if usesProductionAgentDefaultsAndModelPolling {
                restoreLastUsedAgentSelectionIfNeeded()
                updateDynamicModelPolling(startCursorPolling: false)
            }
            ui.screenUpdates.shown
                .sink { [weak self] in self?.flushPendingUIRefresh() }
                .store(in: &cancellables)
            syncAllActiveUIState()
            scheduleInitialSkillCatalogRefresh()
            sessionIndexStore.delegate = self
        }
    #endif

    deinit {
        // `prepareForWindowClose()` is the primary cleanup path, called from
        // `WindowState` during window close. It removes listener tokens, drains
        // tool tracking, and stops coordinators on the MainActor.
        //
        // `deinit` is nonisolated and cannot safely hop to @MainActor to remove
        // listeners or stop coordinators — see `WindowState.deinit` for the same
        // constraint. A fire-and-forget `Task { @MainActor in ... }` here would
        // be non-deterministic (may not run during app termination) and is the
        // only view model in this codebase doing it. Listener/token cleanup
        // relies on `prepareForWindowClose()` having been called, matching the
        // convention used by `ContextBuilderAgentViewModel` (no deinit) and
        // `WindowState` (deinit skips MainActor work).
        cancellables.removeAll()
        w25_initialBootstrapTask?.cancel()
        uiRefreshTask?.cancel()
        visibleTabSnapshotFetchTask?.cancel()
        codexModelsSubscriptionTask?.cancel()
        openCodeModelsSubscriptionTask?.cancel()
        cursorModelsSubscriptionTask?.cancel()
        skillCatalogDeltaObservationTask?.cancel()
        skillCatalogRefreshDebounceTask?.cancel()
        sessionListCacheTask?.cancel()
        sessionListCacheGeneration &+= 1
    }

    // MARK: - Transcript restoration presentation (§4.1)

    let transcriptRestoration = AgentTranscriptRestorationStore()

    // MARK: - W25 Main-Actor Projections & Runtime Host Bridge

    var w25_sessionDirectory = AgentSessionDirectory()
    var w25_runtimeScopeID: UUID?
    var w25_hasCanonicalWorkspaceActivation = false
    var w25_isHostPreservable = false
    var w25_hostIsRetiring = false
    var w25_cachedProviderSwitchMutation: AgentSessionHandoffRuntime.ProviderSwitchMutation?
    var w25_saveInFlightSessionIDs: Set<UUID> = []
    var w25_activeUISyncSuppressionDepth: Int = 0
    var w25_tabSessionSnapshotsByTabID: [UUID: W25TabSessionSnapshot] = [:]
    var w25_tabIDBySessionObjectID: [ObjectIdentifier: UUID] = [:]
    var w25_cachedSessionsByTabID: [UUID: TabSession] = [:]
    var w25_pendingWorktreeMergeReviewByTabID: [UUID: PendingWorktreeMergeReview] = [:]
    var w25_activeWorktreeMergeConflictByTabID: [UUID: AgentSessionWorktreeMergeOperation] = [:]
    var w25_pendingUserTurnStateByTabID: [UUID: PendingUserTurnState] = [:]
    static var w25_pendingUserTurnStateByObjectID: [ObjectIdentifier: PendingUserTurnState] = [:]
    var w25_hostContextWritesByTabID: [UUID: AgentSessionLifecycleAuthority.HostContextWrites] = [:]
    let w25_lifecycleReconciler = MainActorLifecycleProjectionReconciler()
    var w25_outstandingProvisionalTargetsCache: [UUID: MCPSessionTarget] = [:]
    var w25_initialBootstrapTask: Task<Void, Never>?
    var w25_stressSerialTask: Task<Void, Never>?

    typealias W25SessionRetirementOverride = @MainActor (TabSession) async -> Void
    typealias W25WorktreeCommitAuthority = @AgentSessionActor (@AgentSessionActor () throws -> Void) throws -> Void
    typealias W25MainAction = @MainActor () -> Void
    typealias W25TokenRemover = @MainActor (UUID) -> Void
    #if DEBUG
        typealias W25StressAction = @MainActor (AgentModeViewModel) async -> Void
    #endif

    struct W25LiveWorktreeBindingCacheEntry {
        let scopeID: UUID
        let transitionInProgress: Bool
        let bindings: [AgentSessionWorktreeBinding]
        weak var workspaceFileContextStore: WorkspaceFileContextStore?
    }

    static var w25_liveWorktreeBindingsBySessionID: [UUID: W25LiveWorktreeBindingCacheEntry] = [:]

    static func w25_removeLiveWorktreeBindings(forScopeID scopeID: UUID) {
        w25_liveWorktreeBindingsBySessionID = w25_liveWorktreeBindingsBySessionID.filter {
            $0.value.scopeID != scopeID
        }
    }

    /// The presentation scope whose committed projection `activeTranscriptPresentation` currently
    /// holds; attached at each publish boundary, never re-derived from the selected session (§4.1).
    var activeTranscriptPresentationScope: AgentSessionPresentationScope?

    /// The most recent active workspace ID emission observed from the workspace manager.
    struct ActiveWorkspaceEmission {
        let workspaceID: UUID?
        /// Emitted while the manager was switching workspaces.
        let duringSwitch: Bool
        /// The workspace switch operation the ID was emitted inside, if any.
        let switchOperationID: UUID?
    }

    /// The workspace switch operation currently in flight, as last emitted by the manager.
    var activeSwitchOperationID: UUID?

    var emittedActiveWorkspace: ActiveWorkspaceEmission?

    /// The existing activation task spawned by `onTabChanged` that has not finished (observation only).
    var liveActivationContinuation: (tabID: UUID, generation: Int)?

    /// Owner minted by the real switch listener whose existing adoption task has not finished.
    var queuedWorkspaceSwitchOwner: SessionIndexOwner?

    let workspaceAdoptionState = WorkspaceAdoptionState()

    static let performingWorkspaceAdoptionFor = BoxedTaskLocal<ObjectIdentifier?>(nil)
    static let workspaceActivationLog = Logger(subsystem: "com.repoprompt.agents", category: "WorkspaceActivation")
    static let workspaceActivationFailureMessage = "Agent Mode could not start for this workspace. Retry to load Agent Mode."
}
