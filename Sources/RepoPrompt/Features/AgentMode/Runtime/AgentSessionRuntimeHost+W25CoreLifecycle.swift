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
    var suppressesAgentSessionPersistence: Bool = false
    var bypassesSuppressionForTesting: Bool = false
    var isRestoringState: Bool = false
    var currentTabID: UUID?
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
}

/// Initial/refreshed host-level metadata mirrored onto `@MainActor`.
struct W25HostBootstrapSnapshot {
    let directory: AgentSessionDirectory
    let scopeID: UUID
    let routeID: Int
    let skillCatalog: AgentSkillCatalog
    let hasWorkspaceActivation: Bool
    let isRetiring: Bool
    let isPreservable: Bool
    let providerSwitchMutation: AgentSessionHandoffRuntime.ProviderSwitchMutation?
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

struct W25HostPresentationCallbacks {
    let onSessionsChanged: @Sendable ([UUID: W25TabSessionSnapshot]) async -> Void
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
}

// MARK: - AgentSessionRuntimeHost W25 Core & Lifecycle Extension

extension AgentSessionRuntimeHost {
    // MARK: - Runtime-Actor State Storage Box

    /// Runtime-actor delegate for `AgentModeWorkspaceSwitchCleanupProvider`, keeping discarded-session
    /// MCP teardown off the main actor.
    final class W25WorkspaceSwitchCleanupDelegate: WorkspaceSwitchSessionProviderDelegate {
        private weak var host: AgentSessionRuntimeHost?
        private let approvalStore: ApplyEditsApprovalStore

        init(host: AgentSessionRuntimeHost, approvalStore: ApplyEditsApprovalStore) {
            self.host = host
            self.approvalStore = approvalStore
        }

        func teardownMCPControlForDiscardedSession(
            _ session: AgentTabSession,
            cleanupSessionStore: Bool,
            publishChanges _: Bool,
            deactivateLiveControlContext: Bool
        ) async {
            guard let host else { return }
            host.codexCoordinator.handleMCPControlReset(
                for: session,
                reason: "Codex queued follow-up was cancelled because MCP control was torn down."
            )
            let context = AgentSessionComposerSubmitRuntime.detachMCPControlState(for: session) {}
            if let context {
                if deactivateLiveControlContext {
                    await host.scope.mcp.deactivateControlContext(
                        session: session,
                        expectedContext: context,
                        approvalStore: approvalStore,
                        cleanupRegistration: cleanupSessionStore,
                        publishChanges: true
                    )
                } else if cleanupSessionStore {
                    await AgentRunSessionStore.cleanup(registration: context.registration)
                }
            }
        }

        func cleanupMCPRunRoutingForDiscardedSession(
            boundSessionID _: UUID?,
            liveSession _: AgentTabSession,
            explicitRunID _: UUID?,
            reason _: String
        ) async {
            // All routes are independent; originating controllers and bootstrap rollback own cleanup receipts.
        }
    }

    /// Per-host auxiliary state owned exclusively on the runtime actor (avoids adding stored
    /// properties to `AgentSessionRuntimeHost.swift`).
    @MainActor
    final class W25RuntimeHostAuxState {
        var workspaceInputs = W25HostWorkspaceInputs()
        var skillCatalog: AgentSkillCatalog?
        var lifecycleAuthority = AgentSessionLifecycleAuthority()
        var presentationCallbacks: W25HostPresentationCallbacks?
        var workspaceSwitchDelegate: W25WorkspaceSwitchCleanupDelegate?
        var writerRunStateCancellable: AnyCancellable?
        var oracleAvailabilityCancellable: AnyCancellable?
        var draftAttachmentIntakeHolds: [UUID: AnyCancellable] = [:]
        var persistedSaver: (@Sendable (AgentSession, WorkspaceModel) async throws -> URL)?
        var testBeforeACPToolIdleWait: (@Sendable () async throws -> Void)?
    }

    @MainActor
    private enum W25RuntimeHostAuxRegistry {
        private final class WeakBox {
            weak var host: AgentSessionRuntimeHost?
            let state: W25RuntimeHostAuxState

            init(host: AgentSessionRuntimeHost, state: W25RuntimeHostAuxState) {
                self.host = host
                self.state = state
            }
        }

        private static var boxes: [ObjectIdentifier: WeakBox] = [:]

        static func state(for host: AgentSessionRuntimeHost) -> W25RuntimeHostAuxState {
            let key = ObjectIdentifier(host)
            if let existing = boxes[key], existing.host === host {
                return existing.state
            }
            boxes = boxes.filter { $0.value.host != nil }
            let state = W25RuntimeHostAuxState()
            boxes[key] = WeakBox(host: host, state: state)
            return state
        }

        static func remove(for host: AgentSessionRuntimeHost) {
            boxes.removeValue(forKey: ObjectIdentifier(host))
        }
    }

    var w25Aux: W25RuntimeHostAuxState {
        W25RuntimeHostAuxRegistry.state(for: self)
    }

    // MARK: - Snapshots & Identity

    func w25_sessionDirectoryAndScopeID() async -> (directory: AgentSessionDirectory, scopeID: UUID) {
        (scope.store.directory, scope.id)
    }

    func w25_bootstrapSnapshot() async -> W25HostBootstrapSnapshot {
        w25_makeBootstrapSnapshot()
    }

    func w25_activeSessionID(forTabID tabID: UUID) async -> UUID? {
        scope.sessions[tabID]?.activeAgentSessionID
    }

    func w25_tabSessionSnapshot(forTabID tabID: UUID) async -> W25TabSessionSnapshot? {
        scope.sessions[tabID].map(w25_makeTabSessionSnapshot)
    }

    func w25_allTabSessionSnapshots() async -> [UUID: W25TabSessionSnapshot] {
        w25_makeAllTabSessionSnapshots()
    }

    func w25_boundSessionIDs(forValidTabIDs validTabIDs: Set<UUID>) async -> [UUID: UUID?] {
        var result: [UUID: UUID?] = [:]
        for session in scope.sessions.values where validTabIDs.contains(session.tabID) {
            result[session.tabID] = session.activeAgentSessionID
        }
        return result
    }

    func w25_updateWorkspaceInputs(_ inputs: W25HostWorkspaceInputs) async {
        w25Aux.workspaceInputs = inputs
        scope.attachments.clearsConsumedFiles = inputs.clearConsumedAttachmentsAfterProviderConsumption
        scope.attachments.limits = inputs.sessionAttachmentLimits
        scope.mcp.activeWorkspaceProvisionalClaims = inputs.provisionalClaims
        scope.mcp.snapshotMetadata = .init(
            sessionNamesByTabID: inputs.tabNamesByID,
            sessionNamesBySessionID: inputs.sessionNamesBySessionID,
            parentWorktreeBoundBySessionID: scope.mcp.snapshotMetadata.parentWorktreeBoundBySessionID
        )
    }

    func w25_setPendingTabDrafts(_ drafts: [UUID: AgentQueuedDraft]) async {
        scope.drafts.pendingTabDrafts = drafts
    }

    func w25_setDraftRestorationLedger(_ ledger: AgentComposerDraftRestorationLedger) async {
        scope.drafts.ledger = ledger
    }

    func w25_setMonitorPillProps(_ props: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps]) async {
        scope.presentation.monitorPropsByEndpoint = props
    }

    func w25_setLinkPromptInventory(_ inventory: [UUID: AgentSessionLinkPublishedPromptInventory]) async {
        scope.linkExecution?.agentSessionLinkPromptInventoryBySessionID = inventory
    }

    func w25_setLinkRunCatalogProjection(
        _ projection: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRunCatalogProjection]
    ) async {
        scope.linkExecution?.agentSessionLinkRunCatalogProjectionByEndpoint = projection
    }

    func w25_setLinkPromptInventoryHolds(
        _ holds: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventoryHold]
    ) async {
        scope.linkExecution?.agentSessionLinkPromptInventoryHoldsByEndpoint = holds
    }

    func w25_setLinkNextPromptInventoryHoldToken(_ token: UInt64) async {
        scope.linkExecution?.agentSessionLinkNextPromptInventoryHoldToken = token
    }

    func w25_setLinkPassiveNotices(_ notices: [UUID: AgentSessionLinkPassiveStatusNotices.Snapshot]) async {
        scope.linkExecution?.agentSessionLinkPassiveNoticesBySessionID = notices
    }

    func w25_setLinkPeriodicObserverIsLive(
        _ isLive: @escaping @Sendable (DomainAgentSessionLinkEndpointIdentity) -> Bool
    ) async {
        scope.linkExecution?.agentSessionLinkPeriodicObserverIsLive = isLive
    }

    func w25_setPersistenceSaver(
        _ saver: @escaping @Sendable (AgentSession, any AgentSessionWorkspaceTarget, Int) async throws -> URL
    ) async {
        scope.persistence.saver = { session, workspace, count in
            try await saver(session, workspace, count)
        }
    }

    func w25_startFollowUpRun(
        tabID: UUID,
        instruction: AgentTabSession.PendingInstruction,
        workspacePaths: [String],
        startLegacyLaunch: @escaping @Sendable (UUID, String, [AgentFileAttachment], [AgentTaggedFileAttachment], AgentDirectRunStartOptions) async -> Void
    ) async {
        guard let session = scope.sessions[tabID] else { return }
        let launch = AgentSessionRunContinuationRuntime.Launch { targetSession, pendingInstruction, _ in
            await startLegacyLaunch(
                targetSession.tabID,
                pendingInstruction.providerText,
                pendingInstruction.followUpAttachments,
                pendingInstruction.followUpTags,
                pendingInstruction.followUpOptions
            )
        }
        await scope.continuation.startFollowUp(session: session, instruction: instruction, launch: launch)
    }

    func w25_beginDraftAttachmentIntake(tabID: UUID) async {
        _ = scope.sessions[tabID]?.beginDraftAttachmentIntake()
    }

    func w25_beginDraftAttachmentIntakeHold(tabID: UUID, token: UUID) async {
        guard let hold = scope.sessions[tabID]?.beginDraftAttachmentIntake() else { return }
        w25Aux.draftAttachmentIntakeHolds[token] = hold
    }

    func w25_endDraftAttachmentIntakeHold(token: UUID) async {
        w25Aux.draftAttachmentIntakeHolds.removeValue(forKey: token)?.cancel()
    }

    func w25_ensureCodexNativeSession(tabID: UUID) async {
        guard let session = scope.sessions[tabID] else { return }
        await codexCoordinator.ensureCodexNativeSession(session: session)
    }

    func w25_checkRebindPreconditions(
        targetTabID: UUID,
        requestedSessionID: UUID,
        sourceTabID: UUID?,
        expectedTransition: AgentPersistentBindingTransitionToken?,
        approvalStore: ApplyEditsApprovalStore
    ) async throws -> (
        alreadyBound: AgentPersistentSessionBindingIdentity?,
        targetCurrentSessionID: UUID?,
        targetToken: AgentPersistentBindingTransitionToken,
        sourceToken: AgentPersistentBindingTransitionToken?,
        sourceReadiness: AgentSessionRestorationReadiness?
    ) {
        guard let targetSession = scope.sessions[targetTabID],
              let targetMembership = scope.membership(of: targetSession),
              targetMembership.permitsBindingPreparation
        else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        if targetSession.activeAgentSessionID == requestedSessionID,
           let binding = targetSession.persistentSessionBindingIdentity
        {
            return (
                binding,
                targetSession.activeAgentSessionID,
                targetSession.persistentBindingTransitionToken(),
                nil,
                nil
            )
        }
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        guard await interactions.awaitOracleBackgroundDrain(for: targetSession) else {
            throw AgentModeViewModel.PersistentBindingMutationError.blockedByOwnership
        }
        guard targetMembership.permitsBindingPreparation else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        let sourceSession = sourceTabID.flatMap { scope.sessions[$0] }
        let sourceMembership = sourceSession.flatMap { scope.membership(of: $0) }
        guard sourceSession == nil || sourceMembership?.permitsBindingPreparation == true else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        if let sourceSession, sourceSession !== targetSession {
            guard await interactions.awaitOracleBackgroundDrain(for: sourceSession) else {
                throw AgentModeViewModel.PersistentBindingMutationError.blockedByOwnership
            }
            guard targetMembership.permitsBindingPreparation,
                  sourceMembership?.permitsBindingPreparation == true
            else {
                throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
            }
        }
        let targetCurrentSessionID = targetSession.activeAgentSessionID
        let targetToken: AgentPersistentBindingTransitionToken
        if let expectedTransition {
            guard targetSession.bindingTransitionInProgress, expectedTransition.matches(targetSession) else {
                throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
            }
            targetToken = expectedTransition
        } else {
            guard !targetSession.bindingTransitionInProgress else {
                throw AgentModeViewModel.PersistentBindingMutationError.blockedByOwnership
            }
            _ = targetSession.beginPersistentBindingTransition()
            targetToken = targetSession.persistentBindingTransitionToken()
        }
        var sourceToken: AgentPersistentBindingTransitionToken?
        var sourceReadiness: AgentSessionRestorationReadiness?
        if let sourceSession, sourceSession !== targetSession {
            guard !sourceSession.bindingTransitionInProgress else {
                targetSession.finishPersistentBindingTransition(generation: targetToken.transitionGeneration)
                throw AgentModeViewModel.PersistentBindingMutationError.blockedByOwnership
            }
            if sourceSession.permitsBoundOperationAndSave {
                sourceReadiness = sourceSession.qualifiedRestorationReadiness
            }
            _ = sourceSession.beginPersistentBindingTransition()
            sourceToken = sourceSession.persistentBindingTransitionToken()
        }
        return (nil, targetCurrentSessionID, targetToken, sourceToken, sourceReadiness)
    }

    func w25_hasSynchronousOwnership(tabID: UUID) async -> Bool {
        guard let session = scope.sessions[tabID] else { return false }
        return session.activeRunOwnership != nil
            || session.runState.isActive
            || session.mcpControlContext != nil
            || session.hasBindingBlockingInteraction
    }

    func w25_finishRebindTransitions(
        targetTabID: UUID,
        targetTransitionGeneration: UInt64,
        sourceTabID: UUID?,
        sourceToken: AgentPersistentBindingTransitionToken?,
        sourceReadiness: AgentSessionRestorationReadiness?,
        sourceWorkspaceBindingMatches: Bool
    ) async {
        scope.sessions[targetTabID]?.finishPersistentBindingTransition(generation: targetTransitionGeneration)
        if let sourceTabID, let sourceToken, let sourceSession = scope.sessions[sourceTabID] {
            sourceSession.finishPersistentBindingTransition(generation: sourceToken.transitionGeneration)
            if let sourceReadiness, sourceReadiness.isAuthoritative,
               sourceToken.matches(sourceSession),
               sourceSession.restorationReadiness == .unbound,
               sourceWorkspaceBindingMatches
            {
                if case let .authoritative(_, reason) = sourceReadiness {
                    sourceSession.recordRestorationAuthoritative(reason)
                }
            }
        }
    }

    func w25_markTabNeedsPersistedReload(tabID: UUID) async {
        scope.sessions[tabID]?.hasLoadedPersistedState = false
    }

    func w25_captureHydrationLoadStart(
        tabID: UUID,
        admittedAttempt: AgentPersistedLoadAttempt?,
        expectedRecordMatchesLoading: Bool
    ) async -> (
        shouldSkip: Bool,
        existingTask: Task<Void, Never>?,
        startRevision: Int,
        hydrationToken: AgentPersistedHydrationCommitToken?,
        captureSucceeded: Bool,
        isRetiring: Bool
    ) {
        guard let session = scope.sessions[tabID] else {
            return (true, nil, 0, nil, false, scope.isRetiring)
        }
        if case .creating = session.qualifiedRestorationReadiness {
            return (true, nil, 0, nil, false, scope.isRetiring)
        }
        if session.hasLoadedPersistedState {
            return (true, nil, 0, nil, false, scope.isRetiring)
        }
        if let existingTask = session.persistedLoadTask {
            return (false, existingTask, 0, nil, false, scope.isRetiring)
        }
        if admittedAttempt == nil, session.qualifiedRestorationReadiness.isInterrupted {
            return (true, nil, 0, nil, false, scope.isRetiring)
        }
        if let admittedAttempt {
            guard expectedRecordMatchesLoading, let commitToken = admittedAttempt.commitToken else {
                return (true, nil, 0, nil, false, scope.isRetiring)
            }
            let captured = AgentSessionHydrationRuntime.Attempt.capture(
                session, in: scope, transition: commitToken.transition
            )
            return (false, nil, admittedAttempt.sourceItemsRevision, commitToken, captured != nil, scope.isRetiring)
        }
        let startRevision = session.sourceItemsRevision
        let hydrationToken = session.persistentSessionBindingIdentity.map {
            AgentPersistedHydrationCommitToken(
                transition: session.persistentBindingTransitionToken(),
                requestedSessionID: $0.sessionID
            )
        }
        if let hydrationToken {
            let captured = AgentSessionHydrationRuntime.Attempt.capture(
                session, in: scope, transition: hydrationToken.transition
            )
            return (false, nil, startRevision, hydrationToken, captured != nil, scope.isRetiring)
        }
        return (false, nil, startRevision, nil, true, scope.isRetiring)
    }

    func w25_beginPersistedLoadTask(
        tabID: UUID,
        loadOperationID: UUID,
        task: Task<Void, Never>
    ) async {
        guard let session = scope.sessions[tabID] else { return }
        session.activePersistedLoadID = loadOperationID
        session.persistedLoadTask = task
    }

    func w25_finishPersistedLoadTask(
        tabID: UUID,
        loadOperationID: UUID,
        task: Task<Void, Never>
    ) async {
        guard let session = scope.sessions[tabID] else { return }
        if session.activePersistedLoadID == loadOperationID {
            session.activePersistedLoadID = nil
        }
        if session.persistedLoadTask == task {
            session.persistedLoadTask = nil
        }
    }

    func w25_captureHydrationAttempt(
        tabID: UUID,
        transition: AgentPersistentBindingTransitionToken
    ) async -> AgentSessionHydrationRuntime.Attempt? {
        guard let session = scope.sessions[tabID] else { return nil }
        return AgentSessionHydrationRuntime.Attempt.capture(session, in: scope, transition: transition)
    }

    func w25_updateSessionAttachmentLimits(_ limits: AgentSessionAttachmentStore.Limits) async {
        w25Aux.workspaceInputs.sessionAttachmentLimits = limits
        scope.attachments.limits = limits
    }

    func w25_setSkillCatalog(_ catalog: AgentSkillCatalog?) async {
        w25Aux.skillCatalog = catalog
    }

    func w25_resolvedSkillCatalog() -> AgentSkillCatalog {
        if let existing = w25Aux.skillCatalog { return existing }
        let catalog = AgentSkillCatalog(sharing: AppDomainRuntimeComposition.shared.skillCatalogEntries)
        w25Aux.skillCatalog = catalog
        return catalog
    }

    func w25_makeBootstrapSnapshot() -> W25HostBootstrapSnapshot {
        let isPreservable = route.identity.kind == .independent
            && !scope.isRetiring
            && workspaceActivation?.owns(scope: scope, route: route) == true
        return W25HostBootstrapSnapshot(
            directory: scope.store.directory,
            scopeID: scope.id,
            routeID: routeID,
            skillCatalog: w25_resolvedSkillCatalog(),
            hasWorkspaceActivation: workspaceActivation != nil,
            isRetiring: scope.isRetiring,
            isPreservable: isPreservable,
            providerSwitchMutation: scope.handoff.providerSwitchMutation,
            saveInFlightSessionIDs: scope.saveQueue.inFlightSessionIDs,
            tabSnapshots: w25_makeAllTabSessionSnapshots()
        )
    }

    func w25_makeAllTabSessionSnapshots() -> [UUID: W25TabSessionSnapshot] {
        var snapshots: [UUID: W25TabSessionSnapshot] = [:]
        snapshots.reserveCapacity(scope.sessions.count)
        for (tabID, session) in scope.sessions {
            snapshots[tabID] = w25_makeTabSessionSnapshot(session)
        }
        return snapshots
    }

    func w25_makeTabSessionSnapshot(_ session: AgentTabSession) -> W25TabSessionSnapshot {
        let readiness = session.qualifiedRestorationReadiness
        let hasPendingInteraction = session.hasPendingQuestionUI
            || session.pendingApproval != nil
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || session.pendingApplyEditsReview != nil
            || session.pendingUserInputRequest != nil
            || session.waitingPrompt != nil
            || session.instructionContinuation != nil
            || session.pendingWorktreeMergeReview != nil
        return W25TabSessionSnapshot(
            tabID: session.tabID,
            sessionObjectID: ObjectIdentifier(session),
            activeAgentSessionID: session.activeAgentSessionID,
            persistentBinding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            isUnsentForegroundComposer: session.isUnsentForegroundComposer,
            isDirty: session.isDirty,
            isProviderSelectionLocked: session.isProviderSelectionLocked,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            runState: session.runState,
            hasActiveRunOwnership: session.activeRunOwnership != nil,
            isMCPControlled: session.mcpControlContext != nil,
            hasBindingBlockingInteraction: session.hasBindingBlockingInteraction,
            hasPendingInteraction: hasPendingInteraction,
            hasPersistedLoadTask: session.persistedLoadTask != nil,
            parentSessionID: session.parentSessionID,
            worktreeBindings: session.worktreeBindings,
            worktreeMergeOperations: session.worktreeMergeOperations,
            pendingWorktreeMergeReview: scope.worktrees.pendingWorktreeMergeReview(forTabID: session.tabID),
            activeWorktreeMergeConflict: scope.worktrees.activeWorktreeMergeConflictOperation(forTabID: session.tabID),
            runtimeFooters: session.agentMessageRuntimeFootersByItemID,
            hasPendingHandoffProviderSwitch: session.pendingHandoff.providerSwitchDelivery != nil,
            isWorktreeBindingTransitionInProgress: session.worktreeBindingTransitionInProgress,
            isCreating: readiness.isCreating,
            isInterrupted: readiness.isInterrupted,
            terminalFailure: readiness.terminalFailure,
            operationAdmissionFailureMessage: session.operationAdmissionFailureMessage,
            restorationRecoveryNotice: session.restorationRecoveryNotice,
            pendingUserTurnState: AgentModeViewModel.PendingUserTurnState(
                workflow: session.selectedWorkflow,
                attachments: session.pendingFileAttachments,
                taggedFileAttachments: session.pendingTaggedFileAttachments,
                initialStartLocation: session.pendingInitialStartLocation
            ),
            draftText: session.draftText,
            hasUnshownDraftText: scope.drafts.hasUnshownText(for: session.tabID),
            isCodexComputerUseArmed: session.isCodexComputerUseArmed,
            codexComputerUseArmingRequestID: session.codexComputerUseArmingRequestID,
            sourceItemsRevision: session.sourceItemsRevision,
            persistenceMutationGeneration: session.persistenceMutationGeneration,
            saveRequestGeneration: session.saveRequestGeneration
        )
    }

    func w25_notifySessionsChanged() {
        guard let callback = w25Aux.presentationCallbacks?.onSessionsChanged else { return }
        let snapshots = w25_makeAllTabSessionSnapshots()
        Task { await callback(snapshots) }
    }

    // MARK: - Host Composition Bootstrap

    func w25_installSessionSync(_ session: AgentTabSession) -> W25TabSessionSnapshot {
        scope.installSession(session)
        scope.drafts.takeUnsentText(for: session)
        return w25_makeTabSessionSnapshot(session)
    }

    func w25_removeSessionSync(tabID: UUID) {
        scope.removeSession(tabID: tabID)
    }

    func w25_clearAllSessionsSync() {
        scope.removeAllSessions()
    }

    func w25_tabSessionSnapshotSync(forTabID tabID: UUID) -> W25TabSessionSnapshot? {
        scope.sessions[tabID].map(w25_makeTabSessionSnapshot)
    }

    func w25_installInitialComposition(
        windowID: Int,
        inputs: W25HostWorkspaceInputs,
        skillCatalog: AgentSkillCatalog?,
        usesSharedSkillCatalog: Bool = true,
        applyEditsApprovalStore: ApplyEditsApprovalStore,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink,
        perfRecorder: any AgentModePerfRecording,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler,
        connectionPolicyInstaller: @escaping AgentRunExecutionContracts.ConnectionPolicyInstaller,
        shouldManageCodexTooling: Bool,
        useBootstrapPlaceholderLinks: Bool,
        callbacks: W25HostPresentationCallbacks,
        runRouteBindings: MCPRunRouteBindings?,
        staleSubmitMessage: String,
        startLegacyRun: (@Sendable (UUID, String, [AgentFileAttachment], AgentDirectRunStartOptions) async -> CodexAgentModeCoordinator.NativeSendOutcome?)?
    ) async -> W25HostBootstrapSnapshot {
        w25_installInitialCompositionSync(
            windowID: windowID,
            inputs: inputs,
            skillCatalog: skillCatalog,
            usesSharedSkillCatalog: usesSharedSkillCatalog,
            applyEditsApprovalStore: applyEditsApprovalStore,
            catalogDiagnosticsSink: catalogDiagnosticsSink,
            perfRecorder: perfRecorder,
            mcpServerEnabler: mcpServerEnabler,
            connectionPolicyInstaller: connectionPolicyInstaller,
            shouldManageCodexTooling: shouldManageCodexTooling,
            useBootstrapPlaceholderLinks: useBootstrapPlaceholderLinks,
            callbacks: callbacks,
            runRouteBindings: runRouteBindings,
            staleSubmitMessage: staleSubmitMessage,
            startLegacyRun: startLegacyRun
        )
    }

    /// Synchronous entry point mirroring `w25_installInitialComposition` for pre-W4 init compatibility.
    func w25_installInitialCompositionSync(
        windowID: Int,
        inputs: W25HostWorkspaceInputs,
        skillCatalog: AgentSkillCatalog?,
        usesSharedSkillCatalog: Bool = true,
        applyEditsApprovalStore: ApplyEditsApprovalStore,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink,
        perfRecorder: any AgentModePerfRecording,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler,
        connectionPolicyInstaller: @escaping AgentRunExecutionContracts.ConnectionPolicyInstaller,
        shouldManageCodexTooling: Bool,
        useBootstrapPlaceholderLinks: Bool,
        callbacks: W25HostPresentationCallbacks,
        runRouteBindings: MCPRunRouteBindings?,
        staleSubmitMessage: String,
        startLegacyRun: (@Sendable (UUID, String, [AgentFileAttachment], AgentDirectRunStartOptions) async -> CodexAgentModeCoordinator.NativeSendOutcome?)?
    ) -> W25HostBootstrapSnapshot {
        let aux = w25Aux
        aux.workspaceInputs = inputs
        aux.presentationCallbacks = callbacks
        if aux.workspaceSwitchDelegate == nil {
            let delegate = W25WorkspaceSwitchCleanupDelegate(host: self, approvalStore: applyEditsApprovalStore)
            aux.workspaceSwitchDelegate = delegate
            workspaceSwitchCleanup.delegate = delegate
        }
        if let skillCatalog {
            aux.skillCatalog = skillCatalog
        } else if aux.skillCatalog == nil {
            aux.skillCatalog = usesSharedSkillCatalog
                ? AgentSkillCatalog(sharing: AppDomainRuntimeComposition.shared.skillCatalogEntries)
                : AgentSkillCatalog()
        }

        w25_installPersistenceAndAttachmentComposition(perfRecorder: perfRecorder)
        w25_installWorktreeComposition()
        w25_installMCPRuntimeComposition(windowID: windowID, runRouteBindings: runRouteBindings)
        if let onPrepareForkDestination = callbacks.onPrepareForkDestination {
            scope.administration.prepareForkDestination = { [weak self] request in
                guard let self,
                      scope.sessions[request.source.tabID] === request.source,
                      request.isStillAuthorized()
                else { throw SessionAdminHostError.sessionUnavailable }
                let source = request.source
                let checkAuthorized = request.isStillAuthorized
                let isStillAuthorized: @Sendable () async -> Bool = {
                    await checkAuthorized()
                }
                return try await onPrepareForkDestination(
                    request.workspaceID,
                    source.tabID,
                    request.cutoff,
                    source.selectedAgent,
                    source.selectedModelRaw,
                    source.persistedReasoningEffortRaw,
                    isStillAuthorized
                )
            }
        }

        let resolvedCatalog = w25_resolvedSkillCatalog()
        let providerInput = scope.providerInput(skillCatalog: resolvedCatalog, perfRecorder: perfRecorder)

        if scope.linkExecution == nil {
            if useBootstrapPlaceholderLinks {
                let runtime = scope.makeLinkExecution(routeID: windowID, commands: .init(
                    isAvailable: { false },
                    modelAvailability: { [weak aux] in aux?.workspaceInputs.agentAvailability },
                    workspaceID: { _ in nil },
                    input: providerInput,
                    workspacePaths: { [] },
                    inputWorkspace: { _, _ in nil },
                    initialThreadInput: { _, _ in nil },
                    modelDisplayName: { [weak aux] session in
                        let key = "\(session.selectedAgent.rawValue)|\(session.selectedModelRaw)"
                        return aux?.workspaceInputs.modelDisplayNamesByKey[key] ?? session.selectedModelRaw
                    },
                    start: { _, _, _, _, outcome, _ in
                        outcome?.recordStartFailure(message: staleSubmitMessage)
                        return .preDispatchRejected(message: staleSubmitMessage)
                    },
                    managedInputEnvironment: { _ in nil }
                ), diagnostics: catalogDiagnosticsSink)
                scope.worktrees.terminalContinuationLauncher = { _, _, _, outcome in
                    outcome.recordStartFailure(message: staleSubmitMessage)
                }
                runtime.perfRecorder = perfRecorder
            } else {
                let runtime = scope.makeLinkExecution(routeID: windowID, commands: .init(
                    isAvailable: { [weak self] in self != nil },
                    modelAvailability: { [weak aux] in aux?.workspaceInputs.agentAvailability },
                    workspaceID: { [weak self, weak aux] session in
                        guard let self, scope.sessions[session.tabID] === session else { return nil }
                        return aux?.workspaceInputs.activeWorkspaceID
                    },
                    input: providerInput,
                    workspacePaths: { [weak aux] in aux?.workspaceInputs.workspacePaths ?? [] },
                    inputWorkspace: { [weak aux] session, _ in
                        guard let store = aux?.workspaceInputs.workspaceFileContextStore else { return nil }
                        let source: AgentWorkspaceLookupContextSource? = session.worktreeBindingTransitionInProgress ? nil : .init(
                            activeAgentSessionID: session.activeAgentSessionID,
                            worktreeBindings: session.worktreeBindings
                        )
                        return .init(store: store, lookupSource: source)
                    },
                    initialThreadInput: { _, _ in nil },
                    modelDisplayName: { [weak aux] session in
                        let key = "\(session.selectedAgent.rawValue)|\(session.selectedModelRaw)"
                        return aux?.workspaceInputs.modelDisplayNamesByKey[key] ?? session.selectedModelRaw
                    },
                    start: { [weak self] command, text, attachments, options, outcome, _ in
                        let session = command.writer.session
                        guard let self, command.writer.scope === scope,
                              command.isCurrent, scope.sessions[session.tabID] === session
                        else { return nil }
                        if let startLegacyRun {
                            return await startLegacyRun(session.tabID, text, attachments, options)
                        }
                        outcome?.recordStartFailure(message: staleSubmitMessage)
                        return .preDispatchRejected(message: staleSubmitMessage)
                    },
                    managedInputEnvironment: { [weak self, weak aux] _ in
                        guard let self, let aux else { return nil }
                        return .init(
                            workspaceID: aux.workspaceInputs.activeWorkspaceID,
                            resourcesAreCurrent: { [weak self] in self != nil },
                            settings: modelRouterSettingsStore,
                            tools: route.toolExecutionRuntime
                        )
                    }
                ), diagnostics: catalogDiagnosticsSink)
                runtime.codexCoordinator = codexCoordinator
                runtime.activeMCPToolProbe = { [tools = route.toolExecutionRuntime] runID in
                    tools.hasActiveToolExecutions(runID: runID)
                }
                scope.worktrees.terminalContinuationLauncher = { [weak self] command, message, options, outcome in
                    guard let self, command.isCurrent, command.writer.scope === scope else {
                        outcome.recordStartFailure(message: "The legacy execution host is unavailable.")
                        return
                    }
                    if let startLegacyRun {
                        _ = await startLegacyRun(command.writer.session.tabID, message, [], options)
                    } else {
                        outcome.recordStartFailure(message: "The legacy execution host is unavailable.")
                    }
                }
                runtime.perfRecorder = perfRecorder
                installCodexRuntime(
                    codexCoordinator,
                    routeID: windowID,
                    approvalStore: applyEditsApprovalStore,
                    links: runtime,
                    mcpServerEnabler: mcpServerEnabler
                )
                claudeCoordinator.installHostCapabilities(
                    makeClaudeCapabilities(
                        links: runtime,
                        inputEnvironmentForSession: { [weak self, weak aux] _ in
                            guard let self else {
                                return .init(
                                    workspaceID: nil,
                                    resourcesAreCurrent: { false },
                                    settings: .shared,
                                    tools: MCPToolExecutionRuntime()
                                )
                            }
                            return .init(
                                workspaceID: aux?.workspaceInputs.activeWorkspaceID,
                                resourcesAreCurrent: { [weak self] in self != nil },
                                settings: modelRouterSettingsStore,
                                tools: route.toolExecutionRuntime
                            )
                        },
                        sessionTitle: { [weak aux] session in
                            AgentSessionRestoreSupport.normalizedSessionTitle(aux?.workspaceInputs.tabNamesByID[session.tabID])
                        }
                    ),
                    providerBindingService: providerBindingService
                )
            }
        }

        if !useBootstrapPlaceholderLinks, scope.execution == nil, workspaceActivation == nil, scope.linkExecution != nil {
            _ = w25_makeAndInstallExecution(
                applyEditsApprovalStore: applyEditsApprovalStore,
                mcpServerEnabler: mcpServerEnabler,
                connectionPolicyInstaller: connectionPolicyInstaller,
                expectedPIDPolicyArmer: nil,
                shouldManageCodexTooling: shouldManageCodexTooling,
                perfRecorder: perfRecorder,
                replaceExisting: false
            )
        }

        aux.writerRunStateCancellable = scope.store.writerRunStateChanges.sink { changedIDs in
            Task { await callbacks.onSidebarWritersChanged(changedIDs) }
        }
        aux.oracleAvailabilityCancellable = OracleBackgroundInvocationRegistry.shared.availabilityChanges.sink { owner in
            Task { await callbacks.onOracleAvailabilityChanged(owner) }
        }

        return w25_makeBootstrapSnapshot()
    }

    private func w25_installWorktreeComposition() {
        let aux = w25Aux
        let runtime = scope.worktrees
        runtime.captureResources = { [weak aux] command in
            guard let aux,
                  aux.workspaceInputs.activeWorkspaceID == command.identity.workspaceID
            else { return nil }
            let store = aux.workspaceInputs.workspaceFileContextStore
            let paths = aux.workspaceInputs.declaredRepoPaths
            let storageDirectory = aux.workspaceInputs.storageDirectory
            let fallback = aux.workspaceInputs.fallbackWorkspacePath
            return .init(
                store: store,
                fallbackWorkspacePath: fallback,
                declaredRepoPaths: paths,
                storageDirectory: storageDirectory,
                awaitRootReadiness: { [weak aux] in
                    guard aux?.workspaceInputs.activeWorkspaceID == command.identity.workspaceID else {
                        throw AgentSessionWorktreeRuntime.TransitionError.stale
                    }
                },
                isCurrent: { [weak aux] in
                    guard let aux else { return false }
                    return aux.workspaceInputs.activeWorkspaceID == command.identity.workspaceID
                        && aux.workspaceInputs.declaredRepoPaths == paths
                        && aux.workspaceInputs.storageDirectory == storageDirectory
                        && aux.workspaceInputs.workspaceFileContextStore === store
                        && aux.workspaceInputs.fallbackWorkspacePath == fallback
                }
            )
        }
        runtime.presentation = .init(
            gateChanged: { [weak aux] tabID in
                await aux?.presentationCallbacks?.onWorktreeGateChanged(tabID)
            },
            location: { [weak aux] tabID in
                await aux?.presentationCallbacks?.onWorktreeLocationRequested(tabID)
            },
            bindingsChanged: { [weak aux] change, previous in
                await aux?.presentationCallbacks?.onWorktreeBindingsChanged(change, previous)
            },
            recoveryChanged: { [weak aux] in
                await aux?.presentationCallbacks?.onWorktreeRecoveryChanged()
            }
        )
    }

    private func w25_installMCPRuntimeComposition(
        windowID: Int,
        runRouteBindings: MCPRunRouteBindings?
    ) {
        let runtime = scope.mcp
        if workspaceActivation != nil { return }
        if let runRouteBindings {
            runtime.installRunRoute(id: windowID, bindings: runRouteBindings)
        }
        let aux = w25Aux
        if runtime.workspaceHasProvisionalClaim == nil {
            runtime.workspaceHasProvisionalClaim = { [weak aux] workspaceID, sessionID in
                aux?.workspaceInputs.provisionalClaims.contains(.init(workspaceID: workspaceID, sessionID: sessionID)) == true
            }
        }
        if runtime.metadata == nil {
            runtime.metadata = .init(
                sessionName: { [weak aux] session, sessionID in
                    aux?.workspaceInputs.tabNamesByID[session.tabID]
                        ?? aux?.workspaceInputs.sessionNamesBySessionID[sessionID]
                },
                parentIsWorktreeBound: { [weak self] sessionID in
                    guard let self else { return nil }
                    switch scope.resolveWriter(sessionID: sessionID) {
                    case let .unique(writer):
                        return writer.session.hasLoadedPersistedState ? !writer.session.worktreeBindings.isEmpty : nil
                    case .unavailable, .conflicting:
                        return nil
                    }
                }
            )
            runtime.codexCoordinator = codexCoordinator
            runtime.claudeCoordinator = claudeCoordinator
        }
    }

    private func w25_installPersistenceAndAttachmentComposition(
        perfRecorder: any AgentModePerfRecording
    ) {
        let aux = w25Aux
        let persistence = scope.persistence
        if persistence.composition == nil {
            persistence.perfRecorder = perfRecorder
            persistence.composition = .init(
                workspace: { [weak aux] in aux?.workspaceInputs.activeWorkspace },
                workspaceWithID: { [weak aux] id in aux?.workspaceInputs.workspacesByID[id] },
                displayName: { [weak aux] tabID in
                    AgentSessionRestoreSupport.normalizedSessionTitle(aux?.workspaceInputs.tabNamesByID[tabID])
                },
                isSuppressed: { [weak aux] in aux?.workspaceInputs.suppressesAgentSessionPersistence ?? false },
                bypassesSuppression: { [weak aux] in aux?.workspaceInputs.bypassesSuppressionForTesting ?? false },
                isPreparedSavedHost: { false },
                creationIsCurrent: { handle in
                    handle.session.creationHandleIsCurrent(handle)
                },
                admitBinding: { [weak self, weak aux] session in
                    guard let self else { return nil }
                    if let existing = session.activeAgentSessionID {
                        return .init(sessionID: existing, creation: nil)
                    }
                    guard let workspaceID = aux?.workspaceInputs.activeWorkspaceID else { return nil }
                    let claim = AgentSessionCreationClaim(workspaceID: workspaceID)
                    _ = session.beginPersistentBindingTransition()
                    session.installPersistentSessionBinding(.init(
                        tabID: session.tabID,
                        sessionID: claim.sessionID,
                        workspaceID: workspaceID
                    ))
                    let handle = session.acceptFreshCreation(claim, workspaceID: workspaceID)
                    return .init(sessionID: claim.sessionID, creation: handle)
                },
                isRestoringConfiguration: { [weak aux] in aux?.workspaceInputs.isRestoringState ?? false }
            )
            persistence.presentation = .init(
                currentTabID: { [weak aux] in aux?.workspaceInputs.currentTabID },
                isActivelyPresenting: { [weak aux] session in
                    aux?.workspaceInputs.currentTabID == session.tabID
                },
                didRefreshDerivedState: { [weak aux] session in
                    let tabID = session.tabID
                    Task { await aux?.presentationCallbacks?.onDerivedStateRefreshed(tabID) }
                },
                requestRefresh: { [weak aux] session in
                    let tabID = session.tabID
                    Task { await aux?.presentationCallbacks?.onRequestUIRefresh(tabID, false) }
                },
                didCommit: { [weak aux] session, receipt, count in
                    let tabID = session.tabID
                    Task { await aux?.presentationCallbacks?.onPersistenceCommit(tabID, receipt, count) }
                }
            )
        }

        let attachments = scope.attachments
        if attachments.configuration == nil {
            attachments.clearsConsumedFiles = aux.workspaceInputs.clearConsumedAttachmentsAfterProviderConsumption
            attachments.limits = aux.workspaceInputs.sessionAttachmentLimits
            let resolveLocation: (AgentTabSession) -> AgentSessionAttachmentLocation? = { [weak aux] session in
                guard let aux, let directory = aux.workspaceInputs.attachmentWorkspaceDirectory else { return nil }
                if let override = aux.workspaceInputs.attachmentRootOverride {
                    return .init(workspaceDirectory: directory, retainedRoot: override.standardizedFileURL)
                }
                let workspace: WorkspaceModel?
                if let boundWorkspaceID = session.persistentSessionBindingIdentity?.workspaceID {
                    guard let bound = aux.workspaceInputs.workspacesByID[boundWorkspaceID] else {
                        return .init(workspaceDirectory: directory, retainedRoot: nil)
                    }
                    workspace = bound
                } else {
                    workspace = aux.workspaceInputs.activeWorkspace
                }
                let retainedRoot: URL? = if aux.workspaceInputs.suppressesAgentSessionPersistence {
                    nil
                } else if let workspace {
                    WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
                        .directory
                        .appendingPathComponent("AgentSessions", isDirectory: true)
                        .appendingPathComponent("attachments", isDirectory: true)
                } else {
                    nil
                }
                return .init(
                    workspaceDirectory: directory,
                    retainedRoot: retainedRoot,
                    sessionLocation: workspace.map {
                        WorkspaceSessionLocation($0, root: AgentSessionDataService.defaultWorkspaceRootURL())
                    }
                )
            }
            attachments.configuration = .init(
                location: resolveLocation,
                locationIsCurrent: { captured, session in
                    guard let current = resolveLocation(session) else { return false }
                    return current.retainedRoot == captured.retainedRoot
                }
            )
            attachments.invalidatePreviews = { paths in
                guard !paths.isEmpty else { return }
                AttachmentTilePreviewCache.shared.retainedImages.invalidate(paths: paths)
            }
        }
    }

    @discardableResult
    private func w25_makeAndInstallExecution(
        applyEditsApprovalStore: ApplyEditsApprovalStore,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler,
        connectionPolicyInstaller: @escaping AgentRunExecutionContracts.ConnectionPolicyInstaller,
        expectedPIDPolicyArmer: ((MCPBootstrapLeaseSpec) async -> Bool)?,
        shouldManageCodexTooling: Bool,
        perfRecorder: any AgentModePerfRecording,
        replaceExisting: Bool
    ) -> AgentModeRunService {
        let aux = w25Aux
        let publication = scope.mcp
        let interactions = scope.interactions(routeID: routeID, approvalStore: applyEditsApprovalStore)
        interactions.observer = codexCoordinator
        interactions.installClaudeCancellationCommands(claudeCoordinator)
        let dependencies = AgentModeRunService.Dependencies(
            windowID: routeID,
            connectionPolicyInstaller: connectionPolicyInstaller,
            expectedPIDPolicyArmer: expectedPIDPolicyArmer ?? { spec in
                guard spec.requiresExpectedAgentPID, let clientName = spec.clientName else {
                    return !spec.requiresExpectedAgentPID
                }
                return await ServerNetworkManager.shared.requireExpectedAgentPIDForPendingPolicy(
                    for: clientName,
                    runID: spec.runID,
                    windowID: spec.windowID
                )
            },
            mcpServerEnabler: mcpServerEnabler,
            codexCoordinator: codexCoordinator,
            claudeCoordinator: claudeCoordinator,
            shouldManageCodexTooling: shouldManageCodexTooling,
            providerRuntimePermissionResolver: { [providerBindingService] agent, profile in
                providerBindingService.runtimePermission(for: agent, profile: profile)
            },
            bindPendingOracleReviewContext: { tabID, runID in
                publication.mcpBindPendingAgentRunOracleReviewContext(tabID: tabID, runID: runID)
            },
            cancelMCPToolsForRun: { [runToolCanceller] runID, reason in
                _ = runToolCanceller(runID, reason)
            },
            awaitNoActiveMCPTools: { [weak aux, tools = route.toolExecutionRuntime] runID in
                #if DEBUG
                    if let hook = aux?.testBeforeACPToolIdleWait {
                        try await hook()
                        return
                    }
                #endif
                try await tools.awaitNoActiveToolExecutions(runID: runID)
            },
            activeAgentRunWaitQuery: { [tools = route.toolExecutionRuntime] runID in
                tools.hasActiveChildAgentRunWaits(runID: runID)
            },
            childAgentRunWaitDrainTimeoutSeconds: AgentSessionRuntimeHost.childAgentRunWaitDrainTimeoutSeconds
        )
        let execution = makeExecution(
            dependencies: dependencies,
            inputEnvironmentForSession: { [weak self, weak aux] _ in
                guard let self else {
                    return .init(
                        workspaceID: nil,
                        resourcesAreCurrent: { false },
                        settings: .shared,
                        tools: MCPToolExecutionRuntime()
                    )
                }
                return .init(
                    workspaceID: aux?.workspaceInputs.activeWorkspaceID,
                    resourcesAreCurrent: { [weak self] in self != nil },
                    settings: modelRouterSettingsStore,
                    tools: route.toolExecutionRuntime
                )
            },
            sessionTitle: { [weak aux] session in
                AgentSessionRestoreSupport.normalizedSessionTitle(aux?.workspaceInputs.tabNamesByID[session.tabID])
            },
            prepareLaunch: { nil },
            perfRecorder: perfRecorder
        )
        #if DEBUG
            if replaceExisting {
                scope.test_replaceExecution(execution)
                return execution
            }
        #endif
        if scope.execution == nil {
            scope.installExecution(execution)
        }
        return scope.execution ?? execution
    }

    // MARK: - Core Selection, Model & Effort Mutations

    func w25_clearQuietTranscriptDisplayCache(tabID: UUID) async {
        scope.sessions[tabID]?.quietTranscriptDisplayCache = nil
    }

    func w25_applySelectedAgentChange(
        tabID: UUID,
        selectedAgent: AgentProviderKind
    ) async -> W25SelectionChangeResult {
        guard let session = scope.sessions[tabID] else {
            return .init(
                applied: false,
                revertLockedMessage: nil,
                selectedAgent: selectedAgent,
                selectedModelRaw: "",
                selectedReasoningEffortRaw: nil,
                snapshot: nil
            )
        }
        if !session.permitsMCPProviderSelection(selectedAgent) {
            let message: String = if session.selectedAgent.usesClaudeNativeRuntime {
                "Fork (⑂) or start a new chat to switch away from Claude."
            } else {
                "Fork (⑂) or start a new chat to switch from \(session.selectedAgent.displayName)."
            }
            return .init(
                applied: false,
                revertLockedMessage: message,
                selectedAgent: session.selectedAgent,
                selectedModelRaw: session.selectedModelRaw,
                selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
                snapshot: w25_makeTabSessionSnapshot(session)
            )
        }
        let previousAgent = session.selectedAgent
        if previousAgent != selectedAgent {
            codexCoordinator.handleProviderSwitch(from: previousAgent, to: selectedAgent, session: session)
            claudeCoordinator.handleProviderIdentityTransitionSync(
                session: session,
                from: previousAgent,
                to: selectedAgent
            )
        }
        session.selectedAgent = selectedAgent
        codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
        scope.persistence.scheduleSave(for: session.tabID)
        return .init(
            applied: true,
            revertLockedMessage: nil,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            snapshot: w25_makeTabSessionSnapshot(session)
        )
    }

    func w25_applySelectedModelChange(
        tabID: UUID,
        selectedModelRaw: String
    ) async -> W25SelectionChangeResult {
        guard let session = scope.sessions[tabID] else {
            return .init(
                applied: false,
                revertLockedMessage: nil,
                selectedAgent: .codexExec,
                selectedModelRaw: selectedModelRaw,
                selectedReasoningEffortRaw: nil,
                snapshot: nil
            )
        }
        if session.pendingHandoff.providerSwitchDelivery != nil, selectedModelRaw != session.selectedModelRaw {
            return .init(
                applied: false,
                revertLockedMessage: nil,
                selectedAgent: session.selectedAgent,
                selectedModelRaw: session.selectedModelRaw,
                selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
                snapshot: w25_makeTabSessionSnapshot(session)
            )
        }
        session.selectedModelRaw = selectedModelRaw
        codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
        scope.persistence.scheduleSave(for: session.tabID)
        claudeCoordinator.scheduleApplyCurrentClaudeModelAndEffortIfPossible(
            for: session,
            reason: "modelPicker"
        )
        return .init(
            applied: true,
            revertLockedMessage: nil,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            snapshot: w25_makeTabSessionSnapshot(session)
        )
    }

    func w25_applySelectedReasoningEffortChange(
        tabID: UUID,
        selectedReasoningEffortRaw: String?
    ) async -> W25SelectionChangeResult {
        guard let session = scope.sessions[tabID] else {
            return .init(
                applied: false,
                revertLockedMessage: nil,
                selectedAgent: .codexExec,
                selectedModelRaw: "",
                selectedReasoningEffortRaw: selectedReasoningEffortRaw,
                snapshot: nil
            )
        }
        session.selectedReasoningEffortRaw = selectedReasoningEffortRaw
        codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
        if session.selectedAgent == .codexExec,
           let effort = CodexReasoningEffort.parse(session.selectedReasoningEffortRaw)
        {
            CodexAgentToolPreferences.setLastUsedReasoningEffort(
                effort,
                forModelRaw: session.selectedModelRaw
            )
            codexCoordinator.recordLastUsedReasoningEffort(effort, forModelRaw: session.selectedModelRaw)
        }
        scope.persistence.scheduleSave(for: session.tabID)
        return .init(
            applied: true,
            revertLockedMessage: nil,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            snapshot: w25_makeTabSessionSnapshot(session)
        )
    }

    // MARK: - Lifecycle, Observers, Computer Use, Window Close & Managed Logout

    func w25_recordLifecycleEvent(_ event: AgentSessionLifecycleAuthority.Event) async {
        w25Aux.lifecycleAuthority.record(event)
    }

    func w25_settleHostContextCommits(_ commitIDs: Set<UUID>) async {
        guard !commitIDs.isEmpty else { return }
        workspaceActivation?.settleHostContextCommits(commitIDs)
    }

    func w25_markSkillCatalogDirty(folder: String, reason: String) async {
        w25_resolvedSkillCatalog().markDirty(folder: folder, reason: reason)
    }

    func w25_toggleComputerUse(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier
    ) async -> W25ComputerUseToggleResult {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else { return .init(action: .ignored) }
        if session.isCodexComputerUseArmed {
            await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
            return .init(action: .revoked)
        }
        return .init(action: .needsArming)
    }

    func w25_appendErrorToSessionIfCurrent(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        message: String
    ) async {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else { return }
        session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
    }

    func w25_prepareComputerUseArming(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        expectedAttachment: AgentSessionPresentationRuntime.Attachment?
    ) async -> W25ComputerUseArmingPrepResult {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else {
            return .init(outcome: .ineligible(CodexComputerUseWorkflow.ineligibleMessage))
        }
        if session.isCodexComputerUseArmed {
            return .init(outcome: .alreadyArmed)
        }
        guard session.codexComputerUseArmingRequestID == nil, !session.runState.isActive else {
            return .init(outcome: .busy("Wait for the current Codex operation to finish before enabling Computer Use."))
        }
        guard let expectedAttachment,
              scope.presentation.admissionAttachment(for: session) == expectedAttachment
        else {
            return .init(outcome: .ineligible(CodexComputerUseWorkflow.ineligibleMessage))
        }
        let requestID = UUID()
        let binding = session.persistentSessionBindingIdentity
        let generation = session.bindingTransitionGeneration
        let bindingToken = session.currentRestorationBindingToken
        session.codexComputerUseArmingRequestID = requestID
        let runtimeMessage = await codexCoordinator.computerUseRuntimeRequirementMessage()
        let isEnabled = CodexComputerUseWorkflow.isEnabled
        return .init(outcome: .ready(
            requestID: requestID,
            binding: binding,
            transitionGeneration: generation,
            bindingToken: bindingToken,
            runtimeRequirementMessage: runtimeMessage,
            isComputerUseSettingEnabled: isEnabled
        ))
    }

    func w25_verifyComputerUseArmingOrigin(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        expectedAttachment: AgentSessionPresentationRuntime.Attachment,
        requestID: UUID,
        expectedBinding: AgentPersistentSessionBindingIdentity?,
        expectedGeneration: UInt64,
        isAwaitingWorkspaceAdoption: Bool
    ) async -> (isCurrent: Bool, operationAdmissionFailureMessage: String?) {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity,
              scope.presentation.admissionAttachment(for: session) == expectedAttachment,
              !scope.isRetiring,
              workspaceActivation == nil || !isAwaitingWorkspaceAdoption,
              session.codexComputerUseArmingRequestID == requestID,
              session.persistentSessionBindingIdentity == expectedBinding,
              session.bindingTransitionGeneration == expectedGeneration
        else { return (false, nil) }
        return (true, session.operationAdmissionFailureMessage)
    }

    func w25_armCodexComputerUse(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        expectedAttachment: AgentSessionPresentationRuntime.Attachment,
        requestID: UUID,
        armedBindingToken: AgentSessionRestorationBindingToken?,
        isAwaitingWorkspaceAdoption: Bool,
        presenterStillCurrent: @escaping @Sendable () async -> Bool
    ) async -> String? {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else { return CodexComputerUseWorkflow.ineligibleMessage }
        let presenterOK = await presenterStillCurrent()
        func canCommitActivation() -> Bool {
            !Task.isCancelled
                && !scope.isRetiring
                && (workspaceActivation == nil || !isAwaitingWorkspaceAdoption)
                && scope.sessions[tabID] === session
                && scope.presentation.admissionAttachment(for: session) == expectedAttachment
                && session.codexComputerUseArmingRequestID == requestID
                && session.currentRestorationBindingToken == armedBindingToken
                && session.operationAdmissionFailureMessage == nil
        }
        guard presenterOK, canCommitActivation() else {
            return CodexComputerUseWorkflow.ineligibleMessage
        }
        do {
            try await codexCoordinator.armCodexComputerUse(
                session: session,
                requestID: requestID,
                requestIsCurrent: canCommitActivation
            )
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func w25_clearComputerUseArmingRequest(tabID: UUID, requestID: UUID) async {
        guard let session = scope.sessions[tabID],
              session.codexComputerUseArmingRequestID == requestID
        else { return }
        session.codexComputerUseArmingRequestID = nil
    }

    func w25_installPendingUserTurnState(
        _ pendingState: AgentModeViewModel.PendingUserTurnState,
        tabID: UUID
    ) async {
        guard let destinationSession = scope.sessions[tabID] else { return }
        destinationSession.selectedWorkflow = pendingState.workflow
        destinationSession.pendingFileAttachments = pendingState.attachments
        destinationSession.pendingTaggedFileAttachments = pendingState.taggedFileAttachments
        destinationSession.pendingInitialStartLocation = pendingState.initialStartLocation
    }

    func w25_clearPendingUserTurnState(tabID: UUID) async {
        guard let session = scope.sessions[tabID] else { return }
        session.selectedWorkflow = nil
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
        session.pendingInitialStartLocation = .local
    }

    func w25_reconcileCustomWorkflows(
        _ customWorkflows: [AgentWorkflowDefinition],
        currentTabID: UUID?
    ) async -> W25WorkflowReconcileResult {
        var updatedCurrent: AgentWorkflowDefinition?
        var didUpdateAny = false
        for (tabID, session) in scope.sessions {
            guard let existing = session.selectedWorkflow else { continue }
            let reconciled: AgentWorkflowDefinition
            if let customID = existing.customID,
               let match = customWorkflows.first(where: { $0.customID == customID })
            {
                reconciled = match
            } else {
                reconciled = existing
            }
            guard reconciled != existing else { continue }
            session.selectedWorkflow = reconciled
            didUpdateAny = true
            if tabID == currentTabID {
                updatedCurrent = reconciled
            }
            scope.persistence.scheduleSave(for: tabID)
        }
        return .init(updatedCurrentTabWorkflow: updatedCurrent, didUpdateAny: didUpdateAny)
    }

    func w25_stopLegacyCoordinatorsIfNoActivation() async {
        guard workspaceActivation == nil else { return }
        codexCoordinator.stop()
        claudeCoordinator.stop()
    }

    func w25_retainHostForWindowDetach() async -> Bool {
        guard route.identity.kind == .independent,
              !scope.isRetiring,
              workspaceActivation?.owns(scope: scope, route: route) == true
        else { return false }
        scope.retainExecutableHost()
        lastPresentedAt = Date()
        return true
    }

    func w25_retireEmptyHostIfIdle() async {
        guard scope.sessions.isEmpty, !scope.isRetiring, !scope.hasPendingHostEffects else { return }
        beginRetirement().startIfNeeded()
    }

    func w25_teardownMCPControlSyncAndAsync(
        for session: AgentTabSession,
        approvalStore: ApplyEditsApprovalStore,
        cleanupSessionStore: Bool = true,
        publishChanges: Bool = true
    ) async {
        codexCoordinator.handleMCPControlReset(
            for: session,
            reason: "Codex queued follow-up was cancelled because MCP control was torn down."
        )
        let mcpContext = AgentSessionComposerSubmitRuntime.detachMCPControlState(for: session) {}
        if let mcpContext {
            await scope.mcp.deactivateControlContext(
                session: session,
                expectedContext: mcpContext,
                approvalStore: approvalStore,
                cleanupRegistration: cleanupSessionStore,
                publishChanges: publishChanges
            )
        }
    }

    func w25_beginAndDrainWindowCloseRetirement(
        windowID _: Int,
        approvalStore: ApplyEditsApprovalStore,
        cancelRun: @escaping @Sendable (UUID) async -> Void,
        releaseWorktree: @escaping @Sendable (UUID?) async -> Void
    ) async {
        let canonicalDrain = workspaceActivation == nil ? nil : beginAuthorizedRetirement()
        if canonicalDrain == nil {
            scope.beginRetirement()
        }
        scope.installedInteractions?.closeOracleBackgroundAdmission()
        workspaceSwitchCleanup.cancelAllBackgroundCleanup()

        if let canonicalDrain {
            _ = await canonicalDrain.wait(until: .now.advanced(by: .seconds(2)))
        } else {
            let tabIDs = Array(scope.sessions.keys)
            for tabID in tabIDs {
                await w25_prepareSessionForWindowClose(
                    tabID: tabID,
                    approvalStore: approvalStore,
                    cancelRun: cancelRun,
                    releaseWorktree: releaseWorktree
                )
            }
            codexCoordinator.stop()
            claudeCoordinator.stop()
            await scope.continuation.drainPendingStarts()
            await scope.installedInteractions?.drainPendingEffects()
            await scope.linkExecution?.drainPendingSendEffects()
            await scope.linkExecution?.drainPendingStopEffects()
        }
        scope.removeDetachedNotificationSink()
        w25Aux.writerRunStateCancellable = nil
        w25Aux.oracleAvailabilityCancellable = nil
    }

    func w25_prepareSessionForWindowClose(
        tabID: UUID,
        approvalStore: ApplyEditsApprovalStore,
        cancelRun: @escaping @Sendable (UUID) async -> Void,
        releaseWorktree: @escaping @Sendable (UUID?) async -> Void
    ) async {
        guard let session = scope.sessions[tabID] else { return }
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        if let drain = interactions.closeOracleBackground(for: session),
           !OracleBackgroundInvocationRegistry.shared.isShuttingDown
        {
            await drain.value
        }
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
        session.cancelEphemeralRuntimeState()
        interactions.cancelPendingQuestion(for: session)
        interactions.cancelPendingApproval(for: session)
        await interactions.teardownApprovalSync(for: session, cleanupScope: true)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        await w25_teardownMCPControlSyncAndAsync(for: session, approvalStore: approvalStore)
        if session.runState.isActive {
            await cancelRun(tabID)
        }
        await session.teardownACPControllerIfPresent()
        await session.disposeProviderIfPresent()
        await codexCoordinator.shutdownCodexSession(session)
        await claudeCoordinator.shutdownClaudeSession(session)
        await releaseWorktree(session.activeAgentSessionID)
    }

    func w25_stopCodexSessionsForManagedLogout(
        approvalStore: ApplyEditsApprovalStore,
        cancelRun: @escaping @Sendable (UUID) async -> Void
    ) async {
        codexCoordinator.stopRuntimeTasksForManagedLogout()
        let codexSessions = scope.sessions.values.filter { session in
            session.selectedAgent == .codexExec
                || session.codexController != nil
                || session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                || session.codexRolloutPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        for session in codexSessions {
            let tabID = session.tabID
            if session.selectedAgent == .codexExec {
                session.cancelEphemeralRuntimeState()
                interactions.cancelPendingQuestion(for: session)
                interactions.cancelPendingApproval(for: session)
                await interactions.teardownApprovalSync(for: session, cleanupScope: true)
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                await w25_teardownMCPControlSyncAndAsync(for: session, approvalStore: approvalStore)
                if session.runState.isActive {
                    await cancelRun(tabID)
                }
                await session.disposeProviderIfPresent()
                await codexCoordinator.shutdownCodexSession(session)
            } else {
                await codexCoordinator.shutdownCodexSession(
                    session,
                    preserveNonCodexRunState: true
                )
            }
            scope.persistence.scheduleSave(for: tabID)
        }
    }

    func w25_waitForAttachmentRetention() async {
        await scope.attachments.waitForRetention()
    }
}
