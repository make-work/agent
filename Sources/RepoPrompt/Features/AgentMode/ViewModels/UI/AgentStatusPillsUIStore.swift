import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptShared

// MARK: - Immutable Cross-Actor Value Snapshots (W25-6)

struct AgentW25TranscriptSessionFacts {
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier
    let activeAgentSessionID: UUID?
    let persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    let bindingTransitionGeneration: UInt64
    let restorationBindingToken: AgentSessionRestorationBindingToken?
    let hasLoadedPersistedState: Bool
    let bindingTransitionInProgress: Bool
    let sourceItemsRevision: Int
    let isItemsEmpty: Bool
    let isArchivedBlocksEmpty: Bool
    let archivedTranscriptSnapshot: AgentArchivedTranscriptSnapshot
    let qualifiedRestorationReadiness: AgentSessionRestorationReadiness
    let localConversationOrigin: AgentTabSession.LocalConversationOrigin?
    let hasSentFirstMessage: Bool
    let isComposerStartPending: Bool
    let runState: AgentSessionRunState
    let hasBindingBlockingInteraction: Bool
    let displayMaskRevision: UInt64
    let hiddenSourceIDs: Set<UUID>
    let terminalCommitInProgress: Bool
    let shouldDeferQuietDisplayForTerminalCommit: Bool
    let archivedTranscriptSnapshotRevision: UInt64
    let quietDisplayCacheInvalidationRevision: UInt64
    let transcriptAutoFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState
    let restorationRecoveryNotice: AgentSessionRestorationRecoveryNotice?
}

struct AgentW25DebugBindingsSummary {
    let itemsCount: Int
    let workingRowsCount: Int
    let visibleRowsCount: Int
    let archivedHidden: Bool
    let hasPendingApproval: Bool
    let liveBashCount: Int
    let runtimeFootersCount: Int
    let sourceTailDebug: String
    let workingRowTailDebug: String
    let workingBlockTailDebug: String
}

struct AgentW25SessionBindingsSnapshot {
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier
    let isInstalledInScope: Bool
    let canSynchronizeDerivedTranscript: Bool
    let canSynchronizeDerivedTranscriptUnloaded: Bool
    let persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    let bindingTransitionGeneration: UInt64
    let authoritativeHydratedBinding: AgentPersistentSessionBindingIdentity?
    let authoritativeHydratedBindingTransitionGeneration: UInt64?
    let hasLoadedPersistedState: Bool
    let bindingTransitionInProgress: Bool
    let sourceItemsRevision: Int
    let assistantDeltaFlushGeneration: UInt64
    let transcriptPresentation: AgentTranscriptPresentationSnapshot
    let transcriptCanonicalVisibleRowCount: Int
    let followArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState
    let bashLiveExecutionByTranscriptItemID: [UUID: AgentModeViewModel.BashLiveExecutionState]
    let runtimeFootersByItemID: [UUID: AgentMessageRuntimeFooter]
    let runState: AgentSessionRunState
    let uiWaitingPrompt: String?
    let runningStatusText: String?
    let activeAgentRunStartedAt: Date?
    let uiPendingAskUser: AgentAskUserPendingState?
    let uiPendingUserInputRequest: AgentRequestUserInputRequest?
    let uiPendingApproval: AgentApprovalRequest?
    let uiPendingPermissionsRequest: AgentPermissionsRequest?
    let uiPendingMCPElicitationRequest: AgentMCPElicitationRequest?
    let uiPendingApplyEditsReview: PendingApplyEditsReview?
    let uiPendingWorktreeMergeReview: PendingWorktreeMergeReview?
    let runID: UUID?
    let latestUserSequenceIndex: Int?
    let autoEditEnabled: Bool
    let permissionProfile: AgentProviderPermissionProfile
    let isMCPControlled: Bool
    let usesSubagentPolicy: Bool
    let claudeEffortLevel: ClaudeCodeEffortLevel?
    let codexContextUsage: AgentContextUsage?
    let contextUsageSnapshot: ContextUsageSnapshot?
    let pendingFileAttachments: [AgentFileAttachment]
    let pendingTaggedFileAttachments: [AgentTaggedFileAttachment]
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let selectedReasoningEffortRaw: String?
    let selectedWorkflow: AgentWorkflowDefinition?
    let transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot
    let claudeWakePressure: ClaudeWakeContextPressure.Presentation?
    let statusPillsSnapshot: AgentStatusPillsSessionSnapshot
    let transcriptFacts: AgentW25TranscriptSessionFacts
    let draftReplacementSequence: UInt64
    let restorationRecord: AgentSessionPresentationRecord?
    let debugSummary: AgentW25DebugBindingsSummary?
}

struct AgentW25ScopedRefreshResult {
    let tabID: UUID
    let bashLiveExecutionByItemID: [UUID: AgentModeViewModel.BashLiveExecutionState]?
    let codexContextUsage: AgentContextUsage?
    let contextUsageSnapshot: ContextUsageSnapshot?
    let includesRuntimeMetrics: Bool
    let includesTranscriptRuntime: Bool
    let bindingsSnapshot: AgentW25SessionBindingsSnapshot
}

struct AgentW25HydratedBindingResult {
    let tabID: UUID
    let hydratedPersistentBinding: AgentPersistentSessionBindingIdentity?
    let hydratedBindingTransitionGeneration: UInt64?
}

struct AgentW25ClaudeReconnectOutcome {
    let recoveredFailure: Bool
    let tabID: UUID
    let bindingsSnapshot: AgentW25SessionBindingsSnapshot?
}

struct AgentW25PersistedLoadResult {
    enum Outcome {
        case settled(exit: AgentPersistedLoadExit, missingOrigin: AgentMissingPayloadOrigin?, shouldApplyBindings: Bool)
        case earlyExitUnreplaced
        case ignored
    }

    let outcome: Outcome
    let bindingsSnapshot: AgentW25SessionBindingsSnapshot?
}

enum AgentW25PreparedVisitOutcome {
    case noPreparedRuntime
    case claimRejected
    case released
    case queuedForRetry
}

enum AgentW25RouteExistingSessionCheck {
    case finishWorkspaceLink(ready: Bool)
    case ensureExistingReady
    case blockedByActiveRun
    case proceedToRebind
}

struct AgentW25RouteTransitionBeginResult {
    enum Status {
        case flushSaveFailed
        case started(
            previousReadiness: AgentSessionRestorationReadiness?,
            transitionGeneration: UInt64,
            transitionToken: AgentPersistentBindingTransitionToken,
            membership: AgentSessionRuntimeStore.MembershipIdentity?,
            hasPendingQuestionUI: Bool,
            isCompressedHistoryRevealed: Bool,
            initialPerformanceSnapshot: AgentTranscriptPerformanceSnapshot
        )
    }

    let status: Status
}

struct AgentW25RouteHydrationCommitResult {
    enum Status {
        case blockedByPreparedRuntime
        case failed
        case committed(attempt: AgentPersistedLoadAttempt, finishWorkspaceLinkReady: Bool)
    }

    let status: Status
    let bindingsSnapshot: AgentW25SessionBindingsSnapshot?
}

struct AgentExecutionLocationProps: Equatable {
    let tabID: UUID
    let selection: AgentModeViewModel.InitialStartLocation
    let indicator: AgentWorktreeIndicator?
    let isInitialSelection: Bool
    let isEnabled: Bool
    let isOperationInProgress: Bool
    let requiresActiveRunConfirmation: Bool
    let disabledReason: String?
}

struct AgentKeepAlivePillProps: Equatable {
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    let enabled: Bool
    let requiresOversight: Bool
    let intervalSeconds: Int
}

/// Immutable value snapshot of live session state consumed by status pills, keep-alive,
/// Codex context window, and execution-location projections. Ready for `AgentSessionDirectory`.
struct AgentStatusPillsSessionSnapshot: Equatable {
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?
    let persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    let selectedWorkflow: AgentWorkflowDefinition?
    let selectedAgent: AgentProviderKind
    let runState: AgentSessionRunState
    let autoEditEnabled: Bool
    let hasLoadedPersistedState: Bool
    let operationAdmissionFailureMessage: String?
    let codexContextWindowSelection: CodexContextWindowPreferences.Selection?
    let permitsBoundOperationAndSave: Bool
    let periodicIdleWakeEnabled: Bool
    let periodicIdleWakeRequiresOversight: Bool
    let periodicIdleWakeIntervalSeconds: Int
    let isPreparingInitialWorktree: Bool
    let pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation
    let executionLocationFailure: String?
    let defersProviderLockUntilSend: Bool
    let hasPendingHandoffPayload: Bool
    let hasSentFirstMessage: Bool
    let hasWorktreeBindings: Bool
    let isChangingExecutionLocation: Bool
    let isMCPControlledOrOriginated: Bool
    let parentSessionID: UUID?
    let hasEmptyIdleExecutionLocation: Bool

    init(
        tabID: UUID,
        sessionIdentity: ObjectIdentifier,
        activeAgentSessionID: UUID? = nil,
        activeRunID: UUID? = nil,
        persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity? = nil,
        selectedWorkflow: AgentWorkflowDefinition? = nil,
        selectedAgent: AgentProviderKind = .claudeCode,
        runState: AgentSessionRunState = .idle,
        autoEditEnabled: Bool = false,
        hasLoadedPersistedState: Bool = false,
        operationAdmissionFailureMessage: String? = nil,
        codexContextWindowSelection: CodexContextWindowPreferences.Selection? = nil,
        permitsBoundOperationAndSave: Bool = false,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeRequiresOversight: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = 0,
        isPreparingInitialWorktree: Bool = false,
        pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation = .local,
        executionLocationFailure: String? = nil,
        defersProviderLockUntilSend: Bool = false,
        hasPendingHandoffPayload: Bool = false,
        hasSentFirstMessage: Bool = false,
        hasWorktreeBindings: Bool = false,
        isChangingExecutionLocation: Bool = false,
        isMCPControlledOrOriginated: Bool = false,
        parentSessionID: UUID? = nil,
        hasEmptyIdleExecutionLocation: Bool = true
    ) {
        self.tabID = tabID
        self.sessionIdentity = sessionIdentity
        self.activeAgentSessionID = activeAgentSessionID
        self.activeRunID = activeRunID
        self.persistentSessionBindingIdentity = persistentSessionBindingIdentity
        self.selectedWorkflow = selectedWorkflow
        self.selectedAgent = selectedAgent
        self.runState = runState
        self.autoEditEnabled = autoEditEnabled
        self.hasLoadedPersistedState = hasLoadedPersistedState
        self.operationAdmissionFailureMessage = operationAdmissionFailureMessage
        self.codexContextWindowSelection = codexContextWindowSelection
        self.permitsBoundOperationAndSave = permitsBoundOperationAndSave
        self.periodicIdleWakeEnabled = periodicIdleWakeEnabled
        self.periodicIdleWakeRequiresOversight = periodicIdleWakeRequiresOversight
        self.periodicIdleWakeIntervalSeconds = periodicIdleWakeIntervalSeconds
        self.isPreparingInitialWorktree = isPreparingInitialWorktree
        self.pendingInitialStartLocation = pendingInitialStartLocation
        self.executionLocationFailure = executionLocationFailure
        self.defersProviderLockUntilSend = defersProviderLockUntilSend
        self.hasPendingHandoffPayload = hasPendingHandoffPayload
        self.hasSentFirstMessage = hasSentFirstMessage
        self.hasWorktreeBindings = hasWorktreeBindings
        self.isChangingExecutionLocation = isChangingExecutionLocation
        self.isMCPControlledOrOriginated = isMCPControlledOrOriginated
        self.parentSessionID = parentSessionID
        self.hasEmptyIdleExecutionLocation = hasEmptyIdleExecutionLocation
    }

    init(directoryEntry entry: AgentSessionDirectory.Entry, sessionIdentity: ObjectIdentifier) {
        self.init(
            tabID: entry.tabID,
            sessionIdentity: sessionIdentity,
            activeAgentSessionID: entry.sessionID,
            selectedAgent: entry.selectedAgent ?? .claudeCode,
            runState: entry.runState,
            hasLoadedPersistedState: entry.hasLoadedPersistedState,
            permitsBoundOperationAndSave: entry.isUniqueLiveWriter && entry.hasLoadedPersistedState && !entry.isRetiring,
            hasSentFirstMessage: entry.hasConversationContent,
            hasWorktreeBindings: !entry.worktreeBindingSummaries.isEmpty,
            isMCPControlledOrOriginated: entry.isMCPControlled,
            parentSessionID: entry.parentSessionID,
            hasEmptyIdleExecutionLocation: !entry.hasConversationContent
                && entry.worktreeBindingSummaries.isEmpty
                && !entry.runState.isActive
        )
    }
}

struct AgentCodexWindowProps: Equatable {
    let sessionIdentity: ObjectIdentifier
    let binding: AgentPersistentSessionBindingIdentity?
    let selection: CodexContextWindowPreferences.Selection?
    let isBusy: Bool

    init?(snapshot: AgentStatusPillsSessionSnapshot) {
        guard snapshot.selectedAgent == .codexExec, snapshot.hasLoadedPersistedState,
              snapshot.operationAdmissionFailureMessage == nil else { return nil }
        sessionIdentity = snapshot.sessionIdentity
        binding = snapshot.persistentSessionBindingIdentity
        selection = snapshot.codexContextWindowSelection
        isBusy = snapshot.runState.isActive
    }
}

struct AgentStatusPillsSnapshot: Equatable {
    let currentTabID: UUID?
    let selectedWorkflow: AgentWorkflowDefinition?
    let stagedSlashCommand: AgentStagedSlashCommandProps?
    let selectedAgent: AgentProviderKind
    let runState: AgentSessionRunState
    let autoEditEnabled: Bool
    let interviewFirst: Bool
    let executionLocation: AgentExecutionLocationProps?
    let activeAgentSessionID: UUID?
    let activeRunID: UUID?
    /// Cross-window oversight projection for the tab currently on screen.
    ///
    /// It lives in this snapshot so the pill row never has to observe the full view model; the link
    /// bridge owns the values and republishes them from authority change events.
    let monitor: AgentMonitorPillProps
    var codexWindow: AgentCodexWindowProps?
    var keepAlive: AgentKeepAlivePillProps?

    static let empty = AgentStatusPillsSnapshot(
        currentTabID: nil,
        selectedWorkflow: nil,
        stagedSlashCommand: nil,
        selectedAgent: .claudeCode,
        runState: .idle,
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        interviewFirst: false,
        executionLocation: nil,
        activeAgentSessionID: nil,
        activeRunID: nil,
        monitor: .empty
    )
}

@MainActor
final class AgentStatusPillsUIStore: ObservableObject {
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    var screenUpdates = AgentWindowScreenUpdates()
    /// Declared here so that `@Published` doesn't redraw by itself; its own publishers stay immediate.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    @Published private(set) var snapshot: AgentStatusPillsSnapshot
    @Published private(set) var revision: UInt64 = 0

    // MARK: - Main-Actor Value Caches (W25-6)

    private var cachedSessionSnapshotsByTabID: [UUID: AgentStatusPillsSessionSnapshot] = [:]
    private var cachedBindingsSnapshotsByTabID: [UUID: AgentW25SessionBindingsSnapshot] = [:]
    private var cachedTranscriptFactsByTabID: [UUID: AgentW25TranscriptSessionFacts] = [:]
    private var cachedQuietDisplayByTabID: [UUID: AgentQuietTranscriptDisplayCache] = [:]
    private var cachedQuietArchiveDisplayByTabID: [UUID: AgentQuietTranscriptDisplayCache.Archive] = [:]
    private var cachedRestorationRecordsByTabID: [UUID: AgentSessionPresentationRecord] = [:]
    private var cachedWakePressureByTabID: [UUID: ClaudeWakeContextPressure.Presentation] = [:]
    private var cachedDraftReplacementSequenceByTabID: [UUID: UInt64] = [:]
    private var cachedScopeIDByHostObjectID: [ObjectIdentifier: UUID] = [:]
    private var cachedWorkspaceActivationByHostObjectID: [ObjectIdentifier: (hasActivation: Bool, workspaceID: UUID?)] = [:]
    private var cachedAwaitingAdoptionHostObjectIDs: Set<ObjectIdentifier> = []
    private var cachedActivePersistedLoadTabIDs: Set<UUID> = []
    private var cachedUnwindingAttemptTabIDs: Set<UUID> = []

    init(snapshot: AgentStatusPillsSnapshot = .empty) {
        self.snapshot = snapshot
    }

    func cacheBindingsSnapshot(_ snapshot: AgentW25SessionBindingsSnapshot) {
        let tabID = snapshot.tabID
        cachedBindingsSnapshotsByTabID[tabID] = snapshot
        cachedSessionSnapshotsByTabID[tabID] = snapshot.statusPillsSnapshot
        cachedTranscriptFactsByTabID[tabID] = snapshot.transcriptFacts
        cachedDraftReplacementSequenceByTabID[tabID] = snapshot.draftReplacementSequence
        cachedWakePressureByTabID[tabID] = snapshot.claudeWakePressure
        if let record = snapshot.restorationRecord {
            cachedRestorationRecordsByTabID[tabID] = record
        } else {
            cachedRestorationRecordsByTabID.removeValue(forKey: tabID)
        }
    }

    func cachedBindingsSnapshot(for tabID: UUID) -> AgentW25SessionBindingsSnapshot? {
        cachedBindingsSnapshotsByTabID[tabID]
    }

    func cacheSessionSnapshot(_ snapshot: AgentStatusPillsSessionSnapshot, for tabID: UUID) {
        cachedSessionSnapshotsByTabID[tabID] = snapshot
    }

    func cachedSessionSnapshot(for tabID: UUID) -> AgentStatusPillsSessionSnapshot? {
        cachedSessionSnapshotsByTabID[tabID]
    }

    func cacheTranscriptFacts(_ facts: AgentW25TranscriptSessionFacts, for tabID: UUID) {
        cachedTranscriptFactsByTabID[tabID] = facts
    }

    func cachedTranscriptFacts(for tabID: UUID) -> AgentW25TranscriptSessionFacts? {
        cachedTranscriptFactsByTabID[tabID]
    }

    func cachedQuietDisplay(for tabID: UUID) -> AgentQuietTranscriptDisplayCache? {
        guard let cached = cachedQuietDisplayByTabID[tabID] else { return nil }
        if let mirror = cached.validationSession?.liveProjectionMirror(),
           mirror.quietDisplayCacheInvalidationRevision != cached.key.cacheInvalidationRevision
        {
            cachedQuietDisplayByTabID.removeValue(forKey: tabID)
            return nil
        }
        return cached
    }

    func setCachedQuietDisplay(_ cache: AgentQuietTranscriptDisplayCache?, for tabID: UUID) {
        cachedQuietDisplayByTabID[tabID] = cache
    }

    func cachedQuietArchiveDisplay(for tabID: UUID) -> AgentQuietTranscriptDisplayCache.Archive? {
        cachedQuietArchiveDisplayByTabID[tabID]
    }

    func setCachedQuietArchiveDisplay(_ archive: AgentQuietTranscriptDisplayCache.Archive?, for tabID: UUID) {
        cachedQuietArchiveDisplayByTabID[tabID] = archive
    }

    func cachedRestorationRecord(for tabID: UUID) -> AgentSessionPresentationRecord? {
        cachedRestorationRecordsByTabID[tabID]
    }

    func cacheRestorationRecord(_ record: AgentSessionPresentationRecord?, for tabID: UUID) {
        cachedRestorationRecordsByTabID[tabID] = record
    }

    func cachedWakePressure(for tabID: UUID) -> ClaudeWakeContextPressure.Presentation? {
        cachedWakePressureByTabID[tabID]
    }

    func cacheWakePressure(_ presentation: ClaudeWakeContextPressure.Presentation?, for tabID: UUID) {
        cachedWakePressureByTabID[tabID] = presentation
    }

    func cachedDraftReplacementSequence(for tabID: UUID) -> UInt64 {
        cachedDraftReplacementSequenceByTabID[tabID] ?? 0
    }

    func cacheDraftReplacementSequence(_ sequence: UInt64, for tabID: UUID) {
        cachedDraftReplacementSequenceByTabID[tabID] = sequence
    }

    func cachedScopeID(forHost hostID: ObjectIdentifier) -> UUID? {
        cachedScopeIDByHostObjectID[hostID]
    }

    func cacheScopeID(_ scopeID: UUID, forHost hostID: ObjectIdentifier) {
        cachedScopeIDByHostObjectID[hostID] = scopeID
    }

    func cachedWorkspaceActivation(forHost hostID: ObjectIdentifier) -> (hasActivation: Bool, workspaceID: UUID?)? {
        cachedWorkspaceActivationByHostObjectID[hostID]
    }

    func cacheWorkspaceActivation(hasActivation: Bool, workspaceID: UUID?, forHost hostID: ObjectIdentifier) {
        cachedWorkspaceActivationByHostObjectID[hostID] = (hasActivation, workspaceID)
    }

    func isHostAwaitingAdoption(_ hostID: ObjectIdentifier) -> Bool {
        cachedAwaitingAdoptionHostObjectIDs.contains(hostID)
    }

    func setHostAwaitingAdoption(_ pending: Bool, forHost hostID: ObjectIdentifier) {
        if pending {
            cachedAwaitingAdoptionHostObjectIDs.insert(hostID)
        } else {
            cachedAwaitingAdoptionHostObjectIDs.remove(hostID)
        }
    }

    func isPersistedLoadActive(for tabID: UUID) -> Bool {
        cachedActivePersistedLoadTabIDs.contains(tabID)
    }

    func setPersistedLoadActive(_ active: Bool, for tabID: UUID) {
        if active {
            cachedActivePersistedLoadTabIDs.insert(tabID)
        } else {
            cachedActivePersistedLoadTabIDs.remove(tabID)
        }
    }

    func isAttemptProducerUnwinding(for tabID: UUID) -> Bool {
        cachedUnwindingAttemptTabIDs.contains(tabID)
    }

    func setAttemptProducerUnwinding(_ unwinding: Bool, for tabID: UUID) {
        if unwinding {
            cachedUnwindingAttemptTabIDs.insert(tabID)
        } else {
            cachedUnwindingAttemptTabIDs.remove(tabID)
        }
    }

    func clearTabCaches() {
        cachedSessionSnapshotsByTabID.removeAll()
        cachedBindingsSnapshotsByTabID.removeAll()
        cachedTranscriptFactsByTabID.removeAll()
        cachedQuietDisplayByTabID.removeAll()
        cachedQuietArchiveDisplayByTabID.removeAll()
        cachedRestorationRecordsByTabID.removeAll()
        cachedWakePressureByTabID.removeAll()
        cachedDraftReplacementSequenceByTabID.removeAll()
        cachedActivePersistedLoadTabIDs.removeAll()
        cachedUnwindingAttemptTabIDs.removeAll()
    }

    func clearTabCaches(for tabID: UUID, ownedBy previous: W25TabSessionSnapshot? = nil) {
        /// Pills and transcript bindings arrive independently, sometimes before tab metadata.
        func owns(_ snapshot: AgentStatusPillsSessionSnapshot?) -> Bool {
            guard let previous, let snapshot else { return true }
            return snapshot.sessionIdentity == previous.sessionObjectID
                && snapshot.persistentSessionBindingIdentity == previous.persistentBinding
        }
        if owns(cachedSessionSnapshotsByTabID[tabID]) {
            cachedSessionSnapshotsByTabID.removeValue(forKey: tabID)
        }
        guard owns(cachedBindingsSnapshotsByTabID[tabID]?.statusPillsSnapshot) else { return }
        cachedBindingsSnapshotsByTabID.removeValue(forKey: tabID)
        cachedTranscriptFactsByTabID.removeValue(forKey: tabID)
        cachedQuietDisplayByTabID.removeValue(forKey: tabID)
        cachedQuietArchiveDisplayByTabID.removeValue(forKey: tabID)
        cachedRestorationRecordsByTabID.removeValue(forKey: tabID)
        cachedWakePressureByTabID.removeValue(forKey: tabID)
        cachedDraftReplacementSequenceByTabID.removeValue(forKey: tabID)
        cachedActivePersistedLoadTabIDs.remove(tabID)
        cachedUnwindingAttemptTabIDs.remove(tabID)
    }

    func update(_ nextSnapshot: AgentStatusPillsSnapshot) {
        guard snapshot != nextSnapshot else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("statusPills", published: false)
            #endif
            return
        }
        screenUpdates.redraw(objectWillChange)
        snapshot = nextSnapshot
        revision &+= 1
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                "statusPills",
                published: true,
                details: [
                    "revision": String(revision),
                    "runState": String(describing: snapshot.runState),
                    "tabID": perfRecorder.shortID(snapshot.currentTabID)
                ]
            )
        #endif
    }
}
