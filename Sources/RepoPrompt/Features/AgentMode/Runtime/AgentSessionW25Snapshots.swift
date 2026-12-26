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

// MARK: - W25 Cross-Actor Value Snapshots

/// Plain main-actor workspace/window facts pushed to the runtime host so runtime composition
/// closures never call synchronously back into `@MainActor` view models after the W4 actor flip.
struct W25HostWorkspaceInputs {
    var activeWorkspace: WorkspaceModel?
    var workspacesByID: [UUID: WorkspaceModel] = [:]
    var activeWorkspaceID: UUID?
    var workspacePaths: [String] = []
    var fallbackWorkspacePath: String?
    var declaredRepoPaths: [String] = []
    var storageDirectory: URL?
    var tabNamesByID: [UUID: String] = [:]
    var sessionNamesBySessionID: [UUID: String] = [:]
    var workspaceFileContextStore: WorkspaceFileContextStore?
    var agentAvailability: AgentModelCatalog.AvailabilityContext?
    var agentAvailabilityProvider: (@Sendable () -> AgentModelCatalog.AvailabilityContext?)?
    var liveCarrierSnapshotProvider: (@Sendable () -> WorkspaceManagerViewModel.W25CarrierWorkspaceSnapshot?)?
    var suppressesAgentSessionPersistence: Bool = false

    var liveAgentAvailability: AgentModelCatalog.AvailabilityContext? {
        agentAvailabilityProvider?() ?? agentAvailability
    }
    var bypassesSuppressionForTesting: Bool = false
    var isRestoringState: Bool = false
    var currentTabID: UUID?
    var currentTabProvider: (@Sendable () -> UUID?)?
    var presentedTabID: UUID? {
        if let currentTabProvider { return currentTabProvider() }
        return currentTabID
    }
    var provisionalClaims: Set<AgentSessionMCPRuntime.ProvisionalClaimKey> = []
    var attachmentWorkspaceDirectory: URL?
    var attachmentRootOverride: URL?
    var clearConsumedAttachmentsAfterProviderConsumption: Bool = true
    var sessionAttachmentLimits: AgentSessionAttachmentStore.Limits = .standard
    var modelDisplayNamesByKey: [String: String] = [:]
}

/// Plain value snapshot of a single live tab session for `@MainActor` UI projections.
struct W25TabSessionSnapshot: Equatable {
    let tabID: UUID
    let sessionObjectID: ObjectIdentifier
    let activeAgentSessionID: UUID?
    let persistentBinding: AgentPersistentSessionBindingIdentity?
    let bindingTransitionGeneration: UInt64
    let bindingTransitionInProgress: Bool
    let hasLoadedPersistedState: Bool
    let isUnsentForegroundComposer: Bool
    let isDirty: Bool
    let isProviderSelectionLocked: Bool
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let selectedReasoningEffortRaw: String?
    let runState: AgentSessionRunState
    let hasActiveRunOwnership: Bool
    let isMCPControlled: Bool
    let hasBindingBlockingInteraction: Bool
    let hasPendingInteraction: Bool
    let hasPersistedLoadTask: Bool
    let parentSessionID: UUID?
    var worktreeBindings: [AgentSessionWorktreeBinding]
    let worktreeMergeOperations: [AgentSessionWorktreeMergeOperation]
    let pendingWorktreeMergeReview: PendingWorktreeMergeReview?
    let activeWorktreeMergeConflict: AgentSessionWorktreeMergeOperation?
    let runtimeFooters: [UUID: AgentMessageRuntimeFooter]
    let hasPendingHandoffProviderSwitch: Bool
    let isWorktreeBindingTransitionInProgress: Bool
    let isCreating: Bool
    let isInterrupted: Bool
    let terminalFailure: AgentSessionRestorationReadiness.Failure?
    let operationAdmissionFailureMessage: String?
    let restorationRecoveryNotice: AgentSessionRestorationRecoveryNotice?
    let pendingUserTurnState: AgentModeViewModel.PendingUserTurnState
    let draftText: String
    let hasUnshownDraftText: Bool
    let isCodexComputerUseArmed: Bool
    let codexComputerUseArmingRequestID: UUID?
    let sourceItemsRevision: Int
    let persistenceMutationGeneration: UInt64
    let saveRequestGeneration: UInt64
    let isMCPOriginated: Bool
    let roleAllowsOutboundMonitoring: Bool
    let restorationReadiness: AgentSessionRestorationReadiness
    let createdByOverseerSessionID: UUID?
    let isLaneQuiescent: Bool
    let oversightLocationLabel: String?
    let observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
    let autoWakeOnUpdates: Bool
    let autoWakeTargetSessionIDs: Set<UUID>
    let routineWakeIntervalEnabled: Bool
    let routineWakeIntervalSeconds: Int
    let periodicIdleWakeEnabled: Bool
    let periodicIdleWakeIntervalSeconds: Int
    let overseerBootstrapState: AgentSessionOverseerBootstrapState?
    var codexComputerUseEnabled: Bool = false
    var activeRunID: UUID?
    var activeRunAttemptID: UUID?
    var latestUserSequenceIndex: Int?
    var reconnectCandidate: AgentSessionAdministrationRuntime.ReconnectCandidate?
    var isComposerSubmissionInFlight: Bool = false
    var composerSubmissionToken: UUID = UUID()
    var writerIdentity: AgentSessionRuntimeStore.WriterIdentity?
    var admittedRestoredWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?
    var composerSessionSnapshot: AgentComposerSessionSnapshot?
    var runCancelTarget: AgentRunCancelTarget?
    var activeAgentRunStartedAt: Date?
    var canMutateCursorComposerModel: Bool = false
    var canNormalizeProviderAvailability: Bool = true
    var canPresentAskUserInteraction: Bool = false
    var transcriptAnalyticsSnapshot: AgentTranscriptAnalyticsSnapshot?
    var oracleBackgroundOwner: OracleBackgroundInvocationRegistry.Owner?
    var lastTerminalCommitID: UUID?
    var acpModelParameterSelections: [ACPModelParameterSelection] = []
    var currentRestorationBindingToken: AgentSessionRestorationBindingToken?
    var activeComposerSubmitAttemptID: UUID?
    var blocksProviderOperations: Bool = false
    var hasDraftIntake: Bool = false
    var isUntouchedForNewSessionSwallow: Bool = false
    var workflowSessionPolicy: AgentWorkflowAvailability.SessionPolicy = .init()
    var unpublishedCarrierOwnerID: UUID?
    var unpublishedCarrierInstalled: Bool?
    var creationWorkspaceID: UUID?
    var creationOwnerID: UUID?
    var creationConfigurationStamp: Data?
    var allowsRememberedApprovalDecision: Bool = false
    var isPreparingInitialWorktree: Bool = false
    var isChangingExecutionLocation: Bool = false
    var restorationAdmissionFailureMessage: String?
}

struct W25ProviderSwitchTabCache {
    let tabID: UUID
    let sessionObjectID: ObjectIdentifier
    let binding: AgentSessionRestorationBindingToken?
    let selectedAgentDisplayName: String
    let hasPendingDelivery: Bool
    let isUnconfirmed: Bool
    let claudeOverflow: AgentSessionHandoffRuntime.ClaudeOverflowBannerProjection
    let bannerActionTarget: AgentSessionHandoffRuntime.ProviderSwitchBannerActionTarget?
    let defaultTransitionAdmission: AgentSessionHandoffRuntime.ProviderSwitchAdmission
    let resolvingTransitionAdmission: AgentSessionHandoffRuntime.ProviderSwitchAdmission
    let defaultTransitionAdmissionOwningClaim: AgentSessionHandoffRuntime.ProviderSwitchAdmission
    let resolvingTransitionAdmissionOwningClaim: AgentSessionHandoffRuntime.ProviderSwitchAdmission
    let isExactProviderSwitchOwner: Bool
    let sessionSnapshot: AgentSessionHandoffRuntime.ProviderSwitchSessionSnapshot
    let instructionsForCurrentAgent: [String]
    let provenanceForCurrentAgent: [String]
    let instructionsForPreviewDestination: [String]?
    let previewDestinationForInstructions: AgentProviderKind?
    let stopFence: AgentRunStartStopFence
    let sourceItemsRevision: Int
    let draftMutationGeneration: UInt64
}

struct W25TabInteractionSnapshot {
    let pendingAskUser: AgentAskUserPendingState?
    let pendingUserInputRequest: AgentRequestUserInputRequest?
    let pendingApproval: AgentApprovalRequest?
    let pendingCodexHookReview: AgentCodexHookReviewRequest?
    let pendingPermissionsRequest: AgentPermissionsRequest?
    let pendingMCPElicitationRequest: AgentMCPElicitationRequest?
    let pendingApplyEditsReview: PendingApplyEditsReview?
}

struct W25HostSnapshotCache {
    let presentationDispatcher = AgentSessionRuntimeHost.W25MainPresentationDispatcher()
    var tabSnapshots: [UUID: W25TabSessionSnapshot] = [:]
    var sessionsByTabID: [UUID: AgentTabSession] = [:]
    var tabInteractions: [UUID: W25TabInteractionSnapshot] = [:]
    var rawToolResultPayloads: [UUID: [UUID: String]] = [:]
    var provisionalTargetsByRecoveryID: [UUID: AgentModeViewModel.MCPSessionTarget] = [:]
    var provisionalClaimStateByRecoveryID: [UUID: AgentProvisionalAdmissionClaim.State] = [:]
    var unsettledProvisionalSessionIDs: Set<UUID> = []
    var providerSwitchByTabID: [UUID: W25ProviderSwitchTabCache] = [:]
    var linkRunCatalogProjectionByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRunCatalogProjection] = [:]
    var passiveNoticesBySessionID: [UUID: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:]
    var pendingUpdatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPendingUpdates] = [:]
    var optimisticDrafts: [UUID: AgentSessionDraftRuntime.DraftSnapshotPayload] = [:]
    var pendingDraftOps: [@AgentSessionActor @Sendable (AgentSessionRuntimeHost) -> Void] = []
    var isDraftDrainScheduled = false
    var drafts: AgentSessionDraftRuntime?
    var persistenceSaverOverride: (@Sendable (AgentSession, any AgentSessionWorkspaceTarget, Int) async throws -> URL)?
    var bypassesSuppressionOverride: Bool?
    var providerSwitchExactOwnerProbe: (@AgentSessionActor @Sendable (AgentTabSession) -> Bool)?
    var openProviderSwitchPreviewTarget: (tabID: UUID, destination: AgentProviderKind)?
    var providerSwitchMutation: AgentSessionHandoffRuntime.ProviderSwitchMutation?
    #if DEBUG
        var testAfterConfiguredCreationAcknowledgement: (@Sendable (AgentSessionCreationHandle) async -> Void)?
        var testAfterMCPControlRegistration: (@Sendable (UUID) async -> Void)?
        var testAfterProviderInputAugmentation: (@Sendable () async -> Void)?
        var testProviderSwitchStart: (@AgentSessionActor (AgentTabSession, String, String) async -> Void)?
    #endif
    var effectiveWorkflowRouteToolSupport: MCPRouteToolSupport = {
        #if DEBUG
            return .unrestricted
        #else
            return .none
        #endif
    }()
}

/// Initial/refreshed host-level metadata mirrored onto `@MainActor`.
struct W25HostBootstrapSnapshot {
    let directory: AgentSessionDirectory
    let scopeID: UUID
    let routeID: Int
    let skillCatalog: AgentSkillCatalog
    let workspaceActivation: AgentSessionHostWorkspaceActivation?
    let isRetiring: Bool
    let isPreservable: Bool
    let saveInFlightSessionIDs: Set<UUID>
    let tabSnapshots: [UUID: W25TabSessionSnapshot]
}

struct W25SelectionChangeResult: Equatable {
    let applied: Bool
    let revertLockedMessage: String?
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let selectedReasoningEffortRaw: String?
    let snapshot: W25TabSessionSnapshot?
}

struct W25ComputerUseToggleResult: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case ignored
        case revoked
        case needsArming
    }

    let action: Action
}

struct W25ComputerUseArmingPrepResult: Equatable {
    enum Outcome: Equatable {
        case ineligible(String)
        case alreadyArmed
        case busy(String)
        case ready(
            requestID: UUID,
            binding: AgentPersistentSessionBindingIdentity?,
            transitionGeneration: UInt64,
            bindingToken: AgentSessionRestorationBindingToken?,
            runtimeRequirementMessage: String?,
            isComputerUseSettingEnabled: Bool
        )
    }

    let outcome: Outcome
}

struct W25WorkflowReconcileResult: Equatable, Sendable {
    let updatedCurrentTabWorkflow: AgentWorkflowDefinition?
    let didUpdateAny: Bool
}

struct W25TabActivationResult {
    enum Action {
        case unavailable
        case ready(W25TabSessionSnapshot)
        case retainedCancelledDrift(W25TabSessionSnapshot)
        case needsDiskLoad(W25TabSessionSnapshot)
    }

    let action: Action
}

struct W25ReconnectNeeds: Equatable, Sendable {
    let needsCodexReconnect: Bool
    let needsClaudeReconnect: Bool
}

struct W25RunStartPrepResult: Equatable, Sendable {
    let needsDiskLoad: Bool
    let activeSessionID: UUID?
}

struct W25BindingInstallResult {
    let binding: AgentPersistentSessionBindingIdentity?
    let previousSessionID: UUID?
    let creationHandle: AgentSessionCreationHandle?
    let snapshot: W25TabSessionSnapshot?
}

struct W25WorkspaceExecutionDestination {
    enum Kind {
        case unowned
        case blocked
        case retained(writerIdentity: AgentSessionRuntimeStore.WriterIdentity, host: AgentSessionRuntimeHost)
    }

    let kind: Kind
}

struct W25WorkspaceSwitchTeardownResult {
    let boundSessionIDsToRelease: [UUID]
    let retryDraftsByTabID: [UUID: AgentQueuedDraft]
    let tabIDsRemoved: [UUID]
}

struct W25DepartingOriginSummary: Equatable, Sendable {
    let routeID: Int
    let departingWorkspaceID: UUID?
    let shouldPauseOversight: Bool
    let wasPreservable: Bool
}

enum W25SidebarDeleteResidentStatus: Equatable, Sendable {
    case absent
    case ordinary
    case missing
    case needsDiskCheck
    case refused(String)
}

enum W25SidebarDeleteLoadedStatus: Equatable, Sendable {
    case ordinary
    case missing
    case refused(String)
}

struct W25WorktreeBindingLookupResult: Equatable, Sendable {
    let state: AgentSessionWorktreeBindingState
    let isSharedLiveOwner: Bool
}

struct W25GitBranchSwitchResult: Equatable {
    let didUpdateBinding: Bool
    let didAppendNote: Bool
    let sessionID: UUID?
    let bindingSummaries: [AgentSessionWorktreeBindingSummary]
    let snapshot: W25TabSessionSnapshot?
}

struct W25StressStreamingFlushMetrics: Equatable, Sendable {
    let sourceItemsRevision: Int
    let flushGeneration: UInt64
    let request: AgentModeViewModel.AssistantPresentationRequest
    let canAdmitRuntime: Bool
}

struct W25RemovalPreflightClaim: Equatable {
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier?
    let activeAgentSessionID: UUID?
    let binding: AgentPersistentSessionBindingIdentity?
    let bindingTransitionGeneration: UInt64
    let sourceItemsRevision: Int
    let persistenceMutationGeneration: UInt64
    let saveRequestGeneration: UInt64
}

struct W25InitialThreadPresentationInput: Sendable {
    let selection: StoredSelection
    let promptText: String?
}

struct W25HostPresentationCallbacks {
    let onSessionsChanged: @Sendable ([UUID: W25TabSessionSnapshot]) async -> Void
    let onSessionChanged: @Sendable (UUID, W25TabSessionSnapshot?) async -> Void
    let onInitialThreadPresentationInput: @Sendable (UUID) async -> W25InitialThreadPresentationInput?
    let onRestorationNoticeChanged: @Sendable (UUID, AgentSessionRestorationRecoveryNotice?) async -> Void
    let onWorktreeGateChanged: @Sendable (UUID) async -> Void
    let onWorktreeLocationRequested: @Sendable (UUID) async -> AgentSessionWorktreeRuntime.OversightLocationSnapshot?
    let onWorktreeBindingsChanged: @Sendable (AgentSessionWorktreeRuntime.WorktreeBindingsChange, AgentSessionWorktreeRuntime.OversightLocationSnapshot?) async -> Void
    let onWorktreeRecoveryChanged: @Sendable () async -> Void
    let onPersistenceCommit: @Sendable (UUID, AgentSessionSaveRuntime.Receipt, Int) async -> Void
    let onRequestUIRefresh: @Sendable (UUID, Bool) async -> Void
    let onDerivedStateRefreshed: @Sendable (UUID) async -> Void
    let onOracleAvailabilityChanged: @Sendable (OracleBackgroundInvocationRegistry.Owner) async -> Void
    let onSidebarWritersChanged: @Sendable (Set<UUID>) async -> Void
    let onPrepareForkDestination: (@Sendable (
        _ workspaceID: UUID,
        _ sourceTabID: UUID,
        _ cutoff: UUID,
        _ destinationAgent: AgentProviderKind,
        _ destinationModelRaw: String,
        _ destinationReasoningEffortRaw: String?,
        _ isStillAuthorized: @escaping @Sendable () async -> Bool
    ) async throws -> AgentSessionAdministrationRuntime.ForkReceipt)?
    let onCaptureVisualWorkspace: (@Sendable (UUID) async -> AgentSessionRuntimeHost.W25VisualWorkspaceSnapshot?)?
    let onEnsureSessionBoundToTab: (@Sendable (AgentTabSession, AgentSessionRuntimeStore.Membership, UUID) async -> AgentSessionPersistenceRuntime.Admission?)?
}

// MARK: - Live Snapshot & Draft Mirror Queries

extension AgentSessionRuntimeHost {
    func w25_refreshSnapshotCaches(for tabIDs: Set<UUID>) {
        guard !tabIDs.isEmpty else { return }
        var updatedSnapshots: [UUID: W25TabSessionSnapshot] = [:]
        var updatedSessions: [UUID: AgentTabSession] = [:]
        var updatedInteractions: [UUID: W25TabInteractionSnapshot] = [:]
        var updatedPayloads: [UUID: [UUID: String]] = [:]
        var updatedProviderSwitches: [UUID: W25ProviderSwitchTabCache] = [:]
        var removedTabIDs: [UUID] = []
        updatedSnapshots.reserveCapacity(tabIDs.count)
        for tabID in tabIDs {
            if let session = scope.sessions[tabID] {
                updatedSnapshots[tabID] = w25_makeTabSessionSnapshot(session)
                updatedSessions[tabID] = session
                updatedInteractions[tabID] = w25_makeTabInteractionSnapshot(session)
                updatedPayloads[tabID] = session.ephemeralToolResultPayloadByItemID
                updatedProviderSwitches[tabID] = w25_makeProviderSwitchTabCache(session)
            } else {
                removedTabIDs.append(tabID)
            }
        }
        let immutableSnapshots = updatedSnapshots
        let immutableSessions = updatedSessions
        let immutableInteractions = updatedInteractions
        let immutablePayloads = updatedPayloads
        let immutableProviderSwitches = updatedProviderSwitches
        let immutableRemoved = removedTabIDs
        let routeToolSupport = effectiveWorkflowRouteToolSupport
        w25SnapshotCache.withLock { cache in
            for tabID in immutableRemoved {
                cache.tabSnapshots.removeValue(forKey: tabID)
                cache.sessionsByTabID.removeValue(forKey: tabID)
                cache.tabInteractions.removeValue(forKey: tabID)
                cache.rawToolResultPayloads.removeValue(forKey: tabID)
                cache.providerSwitchByTabID.removeValue(forKey: tabID)
            }
            for (tabID, snapshot) in immutableSnapshots {
                cache.tabSnapshots[tabID] = snapshot
                cache.sessionsByTabID[tabID] = immutableSessions[tabID]
                cache.tabInteractions[tabID] = immutableInteractions[tabID]
                cache.rawToolResultPayloads[tabID] = immutablePayloads[tabID]
                cache.providerSwitchByTabID[tabID] = immutableProviderSwitches[tabID]
            }
            cache.effectiveWorkflowRouteToolSupport = routeToolSupport
        }
    }

    func w25_notifySessionsChanged() {
        let snapshots = w25_refreshAllSnapshotCaches()
        guard let callback = w25Aux.presentationCallbacks?.onSessionsChanged else { return }
        Task { await callback(snapshots) }
    }

    @discardableResult
    func w25_notifySessionChanged(tabID: UUID) -> W25TabSessionSnapshot? {
        let snapshot: W25TabSessionSnapshot?
        if let session = scope.sessions[tabID] {
            let built = w25_makeTabSessionSnapshot(session)
            let interaction = w25_makeTabInteractionSnapshot(session)
            let payloads = session.ephemeralToolResultPayloadByItemID
            let providerSwitch = w25_makeProviderSwitchTabCache(session)
            let routeToolSupport = effectiveWorkflowRouteToolSupport
            w25SnapshotCache.withLock { cache in
                cache.tabSnapshots[tabID] = built
                cache.sessionsByTabID[tabID] = session
                cache.tabInteractions[tabID] = interaction
                cache.rawToolResultPayloads[tabID] = payloads
                cache.providerSwitchByTabID[tabID] = providerSwitch
                cache.effectiveWorkflowRouteToolSupport = routeToolSupport
            }
            snapshot = built
        } else {
            let routeToolSupport = effectiveWorkflowRouteToolSupport
            w25SnapshotCache.withLock { cache in
                cache.tabSnapshots.removeValue(forKey: tabID)
                cache.sessionsByTabID.removeValue(forKey: tabID)
                cache.tabInteractions.removeValue(forKey: tabID)
                cache.rawToolResultPayloads.removeValue(forKey: tabID)
                cache.providerSwitchByTabID.removeValue(forKey: tabID)
                cache.effectiveWorkflowRouteToolSupport = routeToolSupport
            }
            snapshot = nil
        }
        if let callback = w25Aux.presentationCallbacks?.onSessionChanged {
            Task { await callback(tabID, snapshot) }
        }
        return snapshot
    }

    func w25_captureLegacyInitialThreadInput(
        for session: AgentTabSession
    ) async -> AgentSessionProviderInputRuntime.InitialThreadInput? {
        guard scope.sessions[session.tabID] === session,
              let store = w25Aux.workspaceInputs.workspaceFileContextStore,
              let capture = w25Aux.presentationCallbacks?.onInitialThreadPresentationInput,
              let presentation = await capture(session.tabID),
              scope.sessions[session.tabID] === session
        else { return nil }
        let source: AgentWorkspaceLookupContextSource? = session.worktreeBindingTransitionInProgress ? nil : .init(
            activeAgentSessionID: session.activeAgentSessionID,
            worktreeBindings: session.worktreeBindings
        )
        let workspace = AgentSessionProviderInputRuntime.WorkspaceSource(store: store, lookupSource: source)
        return .init(workspace: workspace, selection: presentation.selection, promptText: presentation.promptText)
    }

    nonisolated func w25SetOptimisticDraft(_ draft: AgentSessionDraftRuntime.DraftSnapshotPayload, for tabID: UUID) {
        w25SnapshotCache.withLock { $0.optimisticDrafts[tabID] = draft }
    }

    nonisolated func w25ClearOptimisticDraft(ifMatching draft: AgentSessionDraftRuntime.DraftSnapshotPayload, for tabID: UUID) {
        w25SnapshotCache.withLock { cache in
            if cache.optimisticDrafts[tabID] == draft {
                cache.optimisticDrafts.removeValue(forKey: tabID)
            }
        }
    }

    nonisolated func w25CachedDraftState(
        for tabID: UUID, fallbackText: @autoclosure () -> String = ""
    ) -> AgentSessionDraftRuntime.CachedDraftState {
        let (state, optimistic) = w25SnapshotCache.withLock { cache in
            (cache.drafts?.cachedDraftState(for: tabID), cache.optimisticDrafts[tabID])
        }
        guard let state else {
            return AgentSessionDraftRuntime.CachedDraftState(
                snapshot: optimistic ?? .init(text: fallbackText(), restorationSequence: 0),
                composerTextVersion: 0,
                replacementSequence: 0,
                pendingAttachments: [],
                pendingTaggedFiles: []
            )
        }
        // Pending editor text includes only the returns that editor has seen.
        let snapshot: AgentSessionDraftRuntime.DraftSnapshotPayload
        if let optimistic, optimistic.restorationSequence >= state.replacementSequence {
            snapshot = optimistic
        } else if state.snapshot.restorationSequence == 0, state.snapshot.text.isEmpty {
            let fallback = fallbackText()
            guard !fallback.isEmpty else { return state }
            snapshot = .init(text: fallback, restorationSequence: 0)
        } else {
            return state
        }
        return AgentSessionDraftRuntime.CachedDraftState(
            snapshot: snapshot,
            composerTextVersion: state.composerTextVersion,
            replacementSequence: state.replacementSequence,
            pendingAttachments: state.pendingAttachments,
            pendingTaggedFiles: state.pendingTaggedFiles
        )
    }

    nonisolated func w25_liveSession(for tabID: UUID) -> AgentTabSession? {
        w25SnapshotCache.withLock { $0.sessionsByTabID[tabID] }
    }

    nonisolated func w25_liveSessionMirror(for tabID: UUID) -> AgentTabSession.LiveProjectionMirror? {
        w25_liveSession(for: tabID)?.liveProjectionMirror()
    }

    nonisolated func w25_cachedPassiveNotices(for sessionID: UUID) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        w25SnapshotCache.withLock { $0.passiveNoticesBySessionID[sessionID] }
    }

    nonisolated func w25_cachedPendingUpdates(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentMonitorPendingUpdates? {
        w25SnapshotCache.withLock { $0.pendingUpdatesByEndpoint[endpoint] }
    }

    nonisolated func w25_removeCachedTabSync(tabID: UUID) {
        w25SnapshotCache.withLock { cache in
            cache.tabSnapshots.removeValue(forKey: tabID)
            cache.sessionsByTabID.removeValue(forKey: tabID)
            cache.tabInteractions.removeValue(forKey: tabID)
            cache.rawToolResultPayloads.removeValue(forKey: tabID)
            cache.providerSwitchByTabID.removeValue(forKey: tabID)
        }
    }

    nonisolated func w25_clearCachedTabsSync() {
        w25SnapshotCache.withLock { cache in
            cache.tabSnapshots.removeAll()
            cache.sessionsByTabID.removeAll()
            cache.tabInteractions.removeAll()
            cache.rawToolResultPayloads.removeAll()
            cache.providerSwitchByTabID.removeAll()
        }
    }

    nonisolated func w25_liveTabSnapshot(
        for tabID: UUID,
        fallback: W25TabSessionSnapshot? = nil,
        explicitSession: AgentTabSession? = nil
    ) -> W25TabSessionSnapshot? {
        let (cached, cachedSession) = w25SnapshotCache.withLock { ($0.tabSnapshots[tabID], $0.sessionsByTabID[tabID]) }
        let session = explicitSession ?? cachedSession
        let base = cached ?? fallback
        guard let session, let mirror = session.liveProjectionMirror() else {
            return base
        }
        let sessionObjectID = ObjectIdentifier(session)
        let composerOverlay: AgentComposerSessionSnapshot? = base?.composerSessionSnapshot.map { c in
            AgentComposerSessionSnapshot(
                tabID: c.tabID,
                selectedAgent: mirror.selectedAgent,
                selectedModelRaw: mirror.selectedModelRaw,
                selectedReasoningEffortRaw: mirror.selectedReasoningEffortRaw,
                runState: mirror.runState,
                isMCPControlledOrOriginated: mirror.isMCPOriginated || mirror.isMCPControlled,
                imageAttachmentNotice: c.imageAttachmentNotice,
                pendingFileAttachments: c.pendingFileAttachments,
                pendingTaggedFileAttachments: c.pendingTaggedFileAttachments,
                permissionProfile: c.permissionProfile,
                parentSessionID: mirror.parentSessionID,
                autoEditEnabled: c.autoEditEnabled,
                draftText: mirror.draftText,
                hasSelectedWorkflow: c.hasSelectedWorkflow,
                acpModelParameterSelections: c.acpModelParameterSelections,
                bindingTransitionInProgress: mirror.bindingTransitionInProgress,
                isCodexComputerUseArmed: mirror.isCodexComputerUseArmed,
                isCodexComputerUseBusy: mirror.codexComputerUseArmingRequestID != nil || mirror.hasCodexComputerUseOwnershipHolds,
                hasComposerStartCancellation: mirror.hasComposerStartCancellation,
                operationAdmissionFailureMessage: mirror.operationAdmissionFailureMessage,
                isPreparingInitialWorktree: mirror.isPreparingInitialWorktree,
                isChangingExecutionLocation: mirror.isChangingExecutionLocation,
                isOwnedByCurrentViewModel: c.isOwnedByCurrentViewModel,
                claudeEffortLevel: c.claudeEffortLevel,
                canQueueWhileRunning: c.canQueueWhileRunning,
                returnMustWait: c.returnMustWait,
                queuedMessages: c.queuedMessages
            )
        }
        let matchingCachedEndpoint: DomainAgentSessionLinkEndpointIdentity? = {
            guard !mirror.bindingTransitionInProgress,
                  let cachedEndpoint = base?.observerEndpoint,
                  cachedEndpoint.tabID == tabID,
                  cachedEndpoint.sessionID == mirror.activeAgentSessionID,
                  cachedEndpoint.persistentBindingGeneration == mirror.persistentBinding?.generation,
                  cachedEndpoint.bindingTransitionGeneration == mirror.bindingTransitionGeneration
            else { return nil }
            return cachedEndpoint
        }()
        let bootstrapOverlay: AgentSessionOverseerBootstrapState? = {
            guard let cachedBootstrap = base?.overseerBootstrapState,
                  cachedBootstrap.sessionIdentity == sessionObjectID
            else { return nil }
            if let activation = mirror.overseerActivation, let ep = matchingCachedEndpoint, activation.endpoint != ep {
                return nil
            }
            return AgentSessionOverseerBootstrapState(
                sessionIdentity: sessionObjectID,
                provider: mirror.selectedAgent,
                activation: mirror.overseerActivation
            )
        }()
        var updated = W25TabSessionSnapshot(
            tabID: tabID,
            sessionObjectID: sessionObjectID,
            activeAgentSessionID: mirror.activeAgentSessionID,
            persistentBinding: mirror.persistentBinding,
            bindingTransitionGeneration: mirror.bindingTransitionGeneration,
            bindingTransitionInProgress: mirror.bindingTransitionInProgress,
            hasLoadedPersistedState: mirror.hasLoadedPersistedState,
            isUnsentForegroundComposer: base?.isUnsentForegroundComposer ?? false,
            isDirty: base?.isDirty ?? false,
            isProviderSelectionLocked: base?.isProviderSelectionLocked ?? false,
            selectedAgent: mirror.selectedAgent,
            selectedModelRaw: mirror.selectedModelRaw,
            selectedReasoningEffortRaw: mirror.selectedReasoningEffortRaw,
            runState: mirror.runState,
            hasActiveRunOwnership: base?.hasActiveRunOwnership ?? false,
            isMCPControlled: mirror.isMCPControlled,
            hasBindingBlockingInteraction: base?.hasBindingBlockingInteraction ?? false,
            hasPendingInteraction: base?.hasPendingInteraction ?? false,
            hasPersistedLoadTask: base?.hasPersistedLoadTask ?? false,
            parentSessionID: mirror.parentSessionID,
            worktreeBindings: mirror.worktreeBindings,
            worktreeMergeOperations: base?.worktreeMergeOperations ?? [],
            pendingWorktreeMergeReview: base?.pendingWorktreeMergeReview,
            activeWorktreeMergeConflict: base?.activeWorktreeMergeConflict,
            runtimeFooters: base?.runtimeFooters ?? [:],
            hasPendingHandoffProviderSwitch: base?.hasPendingHandoffProviderSwitch ?? false,
            isWorktreeBindingTransitionInProgress: base?.isWorktreeBindingTransitionInProgress ?? false,
            isCreating: mirror.restorationReadiness.isCreating,
            isInterrupted: mirror.restorationReadiness.isInterrupted,
            terminalFailure: mirror.restorationReadiness.terminalFailure,
            operationAdmissionFailureMessage: mirror.operationAdmissionFailureMessage,
            restorationRecoveryNotice: base?.restorationRecoveryNotice,
            pendingUserTurnState: base?.pendingUserTurnState ?? .init(workflow: nil, attachments: [], taggedFileAttachments: [], initialStartLocation: .local),
            draftText: mirror.draftText,
            hasUnshownDraftText: base?.hasUnshownDraftText ?? false,
            isCodexComputerUseArmed: mirror.isCodexComputerUseArmed,
            codexComputerUseArmingRequestID: mirror.codexComputerUseArmingRequestID,
            sourceItemsRevision: base?.sourceItemsRevision ?? 0,
            persistenceMutationGeneration: base?.persistenceMutationGeneration ?? 0,
            saveRequestGeneration: base?.saveRequestGeneration ?? 0,
            isMCPOriginated: mirror.isMCPOriginated,
            roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(
                taskLabelKind: mirror.mcpControlTaskLabelKind
            ),
            restorationReadiness: mirror.restorationReadiness,
            createdByOverseerSessionID: mirror.createdByOverseerSessionID,
            isLaneQuiescent: mirror.isLaneQuiescent,
            oversightLocationLabel: base?.oversightLocationLabel,
            observerEndpoint: matchingCachedEndpoint,
            autoWakeOnUpdates: mirror.autoWakeOnUpdates,
            autoWakeTargetSessionIDs: mirror.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: mirror.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: mirror.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: mirror.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: mirror.periodicIdleWakeIntervalSeconds,
            overseerBootstrapState: bootstrapOverlay
        )
        updated.codexComputerUseEnabled = mirror.codexComputerUseEnabled
        updated.isComposerSubmissionInFlight = mirror.isComposerSubmissionInFlight
        updated.composerSubmissionToken = mirror.composerSubmissionToken
        updated.restorationAdmissionFailureMessage = mirror.restorationAdmissionFailureMessage
        updated.writerIdentity = base?.writerIdentity
        if mirror.permitsBoundOperationAndSave,
           mirror.operationAdmissionFailureMessage == nil,
           let binding = mirror.persistentBinding,
           let writerIdentity = base?.writerIdentity,
           writerIdentity.workspaceID == binding.workspaceID,
           writerIdentity.restoration.bindingIdentity == binding,
           writerIdentity.restoration.bindingTransitionGeneration == mirror.bindingTransitionGeneration
        {
            updated.admittedRestoredWriterIdentity = writerIdentity
        } else if mirror.permitsBoundOperationAndSave,
                  mirror.operationAdmissionFailureMessage == nil,
                  let admitted = base?.admittedRestoredWriterIdentity,
                  admitted.restoration.bindingIdentity == mirror.persistentBinding,
                  admitted.restoration.bindingTransitionGeneration == mirror.bindingTransitionGeneration
        {
            updated.admittedRestoredWriterIdentity = admitted
        } else {
            updated.admittedRestoredWriterIdentity = nil
        }
        updated.currentRestorationBindingToken = mirror.persistentBinding.map {
            AgentSessionRestorationBindingToken(
                bindingIdentity: $0,
                bindingTransitionGeneration: mirror.bindingTransitionGeneration
            )
        }
        if let base {
            updated.activeRunID = base.activeRunID
            updated.activeRunAttemptID = base.activeRunAttemptID
            updated.latestUserSequenceIndex = base.latestUserSequenceIndex
            updated.reconnectCandidate = base.reconnectCandidate
            updated.composerSessionSnapshot = composerOverlay
            updated.runCancelTarget = base.runCancelTarget
            updated.activeAgentRunStartedAt = base.activeAgentRunStartedAt
            updated.canMutateCursorComposerModel = base.canMutateCursorComposerModel
            updated.canNormalizeProviderAvailability = base.canNormalizeProviderAvailability
            updated.canPresentAskUserInteraction = base.canPresentAskUserInteraction
            updated.transcriptAnalyticsSnapshot = base.transcriptAnalyticsSnapshot
            updated.oracleBackgroundOwner = base.oracleBackgroundOwner
            updated.lastTerminalCommitID = base.lastTerminalCommitID
            updated.acpModelParameterSelections = base.acpModelParameterSelections
            updated.activeComposerSubmitAttemptID = base.activeComposerSubmitAttemptID
            updated.blocksProviderOperations = mirror.blocksProviderOperations
            updated.hasDraftIntake = base.hasDraftIntake
            updated.isUntouchedForNewSessionSwallow = base.isUntouchedForNewSessionSwallow
            updated.workflowSessionPolicy = base.workflowSessionPolicy
            updated.unpublishedCarrierOwnerID = base.unpublishedCarrierOwnerID
            updated.unpublishedCarrierInstalled = base.unpublishedCarrierInstalled
            updated.creationWorkspaceID = base.creationWorkspaceID
            updated.creationOwnerID = base.creationOwnerID
            updated.creationConfigurationStamp = base.creationConfigurationStamp
            updated.allowsRememberedApprovalDecision = base.allowsRememberedApprovalDecision
            updated.isPreparingInitialWorktree = mirror.isPreparingInitialWorktree
            updated.isChangingExecutionLocation = mirror.isChangingExecutionLocation
        } else {
            updated.codexComputerUseEnabled = mirror.codexComputerUseEnabled
            updated.currentRestorationBindingToken = mirror.persistentBinding.map {
                AgentSessionRestorationBindingToken(
                    bindingIdentity: $0,
                    bindingTransitionGeneration: mirror.bindingTransitionGeneration
                )
            }
            updated.blocksProviderOperations = mirror.blocksProviderOperations
            updated.isPreparingInitialWorktree = mirror.isPreparingInitialWorktree
            updated.isChangingExecutionLocation = mirror.isChangingExecutionLocation
        }
        return updated
    }
}
