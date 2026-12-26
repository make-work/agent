import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore

/// Scope-owned provider-input composition and wake scheduling. Membership authority, passive
/// delivery, claim accounting and wake reservations retain their existing, disjoint owners.
/// Commands are required composition inputs, not optional presentation callbacks. The legacy
/// adapter still supplies run-start/placement admission until the independent host cutover.
@AgentSessionActor
final class AgentSessionLinkExecutionRuntime {
    typealias TabSession = AgentTabSession
    typealias AgentComposerSubmitClaim = AgentSessionComposerSubmitClaim
    typealias ProviderSwitchSendPreparation = AgentProviderSwitchSendPreparation
    typealias MainRead<Value> = @AgentSessionActor () -> Value
    typealias MainSessionRead<Value> = @AgentSessionActor (AgentTabSession) -> Value
    typealias MainAsyncVoid = @MainActor () async -> Void
    typealias SendCommitAuthorization = @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome

    struct Commands {
        /// Command-owner lifetime, not link consent or endpoint currency. During the legacy
        /// adapter phase this preserves the old all-or-nothing late-hook behavior after VM loss.
        /// A nonvisual host supplies its own lifetime independently of presentation.
        let isAvailable: MainRead<Bool>
        let modelAvailability: MainRead<AgentModelCatalog.AvailabilityContext?>
        let workspaceID: MainSessionRead<UUID?>
        let input: AgentSessionProviderInputRuntime
        let workspacePaths: MainRead<[String]>
        /// Nil command is reserved for the existing unbound local-draft recovery path.
        /// Canonical hosts require the supplied command and never elect a replacement writer.
        let inputWorkspace: @AgentSessionActor (AgentTabSession, AgentSessionRuntimeStore.Command?) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource?
        let initialThreadInput: @AgentSessionActor (AgentTabSession, AgentSessionRuntimeStore.Command?) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput?
        let modelDisplayName: MainSessionRead<String>
        let start: @AgentSessionActor (AgentSessionRuntimeStore.Command, String, [AgentFileAttachment], AgentDirectRunStartOptions, AgentRunStartOutcomeRecorder?, AgentProviderSwitchSendPreparation?) async -> CodexAgentModeCoordinator.NativeSendOutcome?
        /// Capture resource currency from the writer's own host at managed Steer admission.
        var managedInputEnvironment: MainSessionRead<ManagedInputEnvironment?> = { _ in nil }
        var workspaceCaptureOrder: AgentSessionProviderInputRuntime.WorkspaceCaptureOrder = .afterSkillExpansion
    }

    private(set) weak var scope: AgentSessionRuntimeStore.Scope?
    private nonisolated let w25ScopeMirrorBox: W25WeakScopeBox

    private final class W25WeakScopeBox: @unchecked Sendable {
        weak var scope: AgentSessionRuntimeStore.Scope?
        init(_ scope: AgentSessionRuntimeStore.Scope) { self.scope = scope }
    }

    nonisolated func w25LiveSessionMirror(forTabID tabID: UUID) -> AgentTabSession.LiveProjectionMirror? {
        w25ScopeMirrorBox.scope?.liveSessionMirror(forTabID: tabID)
    }
    struct PendingSendEffect {
        let sessionIdentity: ObjectIdentifier
        let task: Task<Void, Never>
    }

    /// Effect inventory only: request supersession closes dispatch admission, not originating IO.
    struct SelfCompactEffect {
        let session: AgentTabSession
        let requestID: UUID
        let task: Task<Void, Never>
    }

    var pendingSelfCompactEffects: [UUID: SelfCompactEffect] = [:]
    var pendingSendEffects: [UUID: PendingSendEffect] = [:]
    var pendingStopEffects: [UUID: PendingSendEffect] = [:]
    let routeID: Int
    let commands: Commands
    let catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink
    var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    weak var codexCoordinator: CodexAgentModeCoordinator?
    /// Required host-owned drain probe. Absence blocks terminal dispatch.
    var activeMCPToolProbe: (@AgentSessionActor (UUID) -> Bool)?

    private var automaticWakePauseObservation: AnyCancellable?
    private var automaticLinkTurnLimitObservation: AnyCancellable?

    init(scope: AgentSessionRuntimeStore.Scope, routeID: Int, commands: Commands, diagnostics: any AgentSessionLinkCatalogEventSink) {
        self.scope = scope
        w25ScopeMirrorBox = W25WeakScopeBox(scope)
        self.routeID = routeID
        self.commands = commands
        catalogDiagnosticsSink = diagnostics
        Task { [weak self] in
            let (pauseID, limitID) = await MainActor.run { () -> (UUID, UUID) in
                let pauseSub = GlobalSettingsStore.shared.automaticWakePauseChanges.sink { [weak self] paused in
                    Task { @AgentSessionActor [weak self] in
                        self?.agentSessionLinkAutomaticWakePauseDidChange(paused)
                    }
                }
                let limitSub = GlobalSettingsStore.shared.automaticLinkTurnLimitChanges.sink { [weak self] limit in
                    Task { @AgentSessionActor [weak self] in
                        guard let self else { return }
                        AgentSessionLinkTurnBudgetWiring.handleTurnBudgetLimitChanged(runtime: self, newLimit: limit)
                    }
                }
                return (W25MainActorCancellables.retain(pauseSub), W25MainActorCancellables.retain(limitSub))
            }
            guard let self else {
                W25MainActorCancellables.cancel(pauseID)
                W25MainActorCancellables.cancel(limitID)
                return
            }
            self.automaticWakePauseObservation = AnyCancellable { W25MainActorCancellables.cancel(pauseID) }
            self.automaticLinkTurnLimitObservation = AnyCancellable { W25MainActorCancellables.cancel(limitID) }
        }
    }

    var sessions: [UUID: AgentTabSession] {
        scope?.sessions ?? [:]
    }

    var agentSessionLinkPromptInventoryBySessionID: [UUID: AgentSessionLinkPublishedPromptInventory] = [:]
    var agentSessionLinkRunCatalogProjectionByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRunCatalogProjection] = [:] {
        didSet {
            let projection = agentSessionLinkRunCatalogProjectionByEndpoint
            scope?.executableHost?.w25SnapshotCache.withLock {
                $0.linkRunCatalogProjectionByEndpoint = projection
            }
        }
    }
    var agentSessionLinkPromptInventoryHoldsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventoryHold] = [:]
    var agentSessionLinkNextPromptInventoryHoldToken: UInt64 = 0
    var agentSessionLinkPassiveNoticesBySessionID: [UUID: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:] {
        didSet {
            let notices = agentSessionLinkPassiveNoticesBySessionID
            let changedSessionIDs = Set(oldValue.keys).union(notices.keys).filter { oldValue[$0] != notices[$0] }
            scope?.executableHost?.w25SnapshotCache.withLock { cache in
                cache.passiveNoticesBySessionID = notices
                if !changedSessionIDs.isEmpty {
                    cache.pendingUpdatesByEndpoint = cache.pendingUpdatesByEndpoint.filter { !changedSessionIDs.contains($0.key.sessionID) }
                }
            }
        }
    }
    let agentSessionLinkPromptClaimStore = AgentSessionLinkOutboundPromptClaimStore()
    private(set) var customOperatorPresenceOwner: MainRead<OperatorPresenceCoordinator?>?
    var operatorPresenceOwner: MainRead<OperatorPresenceCoordinator?> {
        get { customOperatorPresenceOwner ?? { nil } }
        set { customOperatorPresenceOwner = newValue }
    }

    /// Lock-backed off-main value reader for operator presence, avoiding main-actor hops when
    /// composing prompts. Tests that override `operatorPresenceOwner` take precedence over this reader.
    var operatorPresenceValue: @Sendable (UUID, UUID) -> OperatorPresenceState? = { sessionID, tabID in
        OperatorPresenceCoordinator.sharedPresenceState(for: sessionID, tabID: tabID)
    }

    var agentSessionLinkPeriodicObserverIsLive: (DomainAgentSessionLinkEndpointIdentity) -> Bool = {
        AgentSessionLinkRuntimeBridge.shared.isPeriodicWakeObserverLive(for: $0)
    }

    #if DEBUG
        /// Occupies the boundary between completed off-actor materialization and release.
        var test_afterSessionLinkTranscriptPageMaterialized: MainAsyncVoid?
        var test_endpointRead: MainRead<Void>?
        var test_selfCompactAfterSupport: MainAsyncVoid?
        var test_beforeRoutineIdleFollowUpStart: ((AgentTabSession, UUID) -> Bool)?
        var test_agentSessionLinkAfterProviderInputRouteReadiness: (() async -> Void)?
        var test_agentSessionLinkHasActiveOutboundLink: ((DomainAgentSessionLinkEndpointIdentity) async -> Bool)?
        var test_agentSessionLinkAuthoritativeRunCatalogRouteToken: ((UUID, Int, UUID) async -> AgentSessionLinkRunCatalogRouteToken?)?
        var test_agentSessionLinkAwaitAuthoritativeRunCatalogRouteToken: ((UUID, Int, UUID, TimeInterval) async -> AgentSessionLinkRunCatalogRouteToken?)?
        var test_agentSessionLinkCurrentRunCatalogRouteToken: ((AgentSessionLinkRunCatalogRouteToken, UUID) -> Bool)?
        var test_agentSessionLinkLocalInputDecoration: ((AgentSessionLinkPromptRenderResult) -> AgentSessionLinkLocalInputDecoration?)?
        var test_agentSessionLinkLocalInputReadProof: ((AgentSessionLinkLocalInputDecoration) async -> Bool)?
        var test_agentSessionLinkManagedMetadataProof: ((DomainAgentSessionLinkEndpointIdentity, [DomainAgentSessionManagedObservationRequirement]) async -> [DomainAgentSessionLinkCommitAuthorization]?)?
        var test_agentSessionLinkOverseerMessageProof: (@AgentSessionActor (AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) async -> DomainOverseerMessageWithdrawal?)?
        var test_agentSessionLinkMembershipProof: (@AgentSessionActor (DomainAgentSessionLinkEndpointIdentity, AgentSessionLinkOutboundPromptClaim.MembershipComponent) async -> DomainAgentSessionLinkMembershipProof?)?
    #endif

    func agentSessionLinkObserverEndpoint(tabID: UUID) -> DomainAgentSessionLinkEndpointIdentity? {
        #if DEBUG
            test_endpointRead?()
        #endif
        guard let scope, !scope.hasReleasedWriterClaims,
              let session = scope.sessions[tabID], let sessionID = session.activeAgentSessionID,
              case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
              writer.scope === scope, writer.session === session else { return nil }
        return DomainAgentSessionLinkEndpointIdentity(
            windowID: routeID, workspaceID: writer.identity.workspaceID,
            tabID: tabID, sessionID: sessionID,
            persistentBindingGeneration: writer.binding.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
    }

    func admit(_ candidate: AgentSessionLinkEndpointCandidate) -> AgentSessionRuntimeStore.Command? {
        admit(endpoint: candidate.domainEndpoint)
    }

    func admit(endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionRuntimeStore.Command? {
        guard let scope,
              case let .unique(writer) = scope.resolveWriter(
                  sessionID: endpoint.sessionID, expectedWorkspaceID: endpoint.workspaceID
              ), writer.scope === scope, writer.session.tabID == endpoint.tabID,
              agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              case let .success(command) = writer.admitCommand()
        else { return nil }
        return command
    }

    /// Re-verifies that `candidate` still names this runtime's exact live writer and session
    /// incarnation. Target commands call this before acting and after every suspension point.
    func verifyTargetIdentity(
        _ candidate: AgentSessionLinkEndpointCandidate,
        expectedSession: TabSession? = nil
    ) -> (command: AgentSessionRuntimeStore.Command, session: TabSession)? {
        guard let command = admit(candidate),
              let session = agentSessionLinkLiveSession(matching: candidate),
              command.writer.session === session,
              expectedSession == nil || session === expectedSession
        else { return nil }
        return (command, session)
    }

    func publishMonitorProjection(
        _ props: AgentMonitorPillProps, to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard let scope, props.endpoint == endpoint,
              agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = scope.sessions[endpoint.tabID],
              scope.presentation.storeMonitorProjection(props, for: endpoint)
        else { return }
        if let customOwner = customOperatorPresenceOwner {
            let coordinator = customOwner()
            Task { await MainActor.run { coordinator?.outboundLinksChanged(props, endpoint: endpoint) } }
        } else {
            Task { await MainActor.run { WindowStatesManager.shared.operatorPresenceIndex.outboundLinksChanged(props, endpoint: endpoint) } }
        }
        scope.presentation.oversightProjectionChanged(session)
    }

    func prepareForLinkActivation(_ endpoint: DomainAgentSessionLinkEndpointIdentity) async {
        guard admit(endpoint: endpoint) != nil else { return }
        await codexCoordinator?.awaitCodexComputerUseRetirement(for: endpoint.tabID)
    }

    func hasCurrentRunCatalogRouteTokenInCurrentMCPServer(_ token: AgentSessionLinkRunCatalogRouteToken, tabID: UUID) -> Bool {
        scope?.mcp.hasCurrentRunCatalogRouteToken(token, tabID: tabID) == true
    }

    func requestUIRefresh(tabID: UUID, urgent: Bool = false) {
        guard let scope, let session = scope.sessions[tabID] else { return }
        scope.presentation.makeRunHooks().requestUIRefresh(session, urgent)
    }

    func scheduleSave(for session: AgentTabSession) {
        scope?.persistence.scheduleSave(for: session)
    }

    func scheduleSave(for tabID: UUID) {
        guard let session = sessions[tabID] else { return }
        scheduleSave(for: session)
    }

    func agentSessionLinkClearWaitingOnAfterAcceptedTurn(_ session: AgentTabSession) {
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
    }

    func startAgentRun(command: AgentSessionRuntimeStore.Command, initialMessage: String, attachments: [AgentFileAttachment] = [], directStartOptions: AgentDirectRunStartOptions, startOutcome: AgentRunStartOutcomeRecorder? = nil, providerSwitchPreparation: AgentProviderSwitchSendPreparation?) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        precondition(command.writer.scope === scope, "Startup must use its originating link executor")
        do { try command.requireCurrent() }
        catch {
            let message = AgentRunExecutionContracts.providerStartupFailureMessage(for: error)
            startOutcome?.recordStartFailure(message: message)
            return .failed(message: message)
        }
        return await commands.start(command, initialMessage, attachments, directStartOptions, startOutcome, providerSwitchPreparation)
    }

    func claimEmptyComposer(sessionID: UUID, tabID: UUID, session: TabSession) -> AgentComposerSubmitClaim? {
        guard let target = makeComposerSubmitTarget(tabID: tabID, session: session),
              target.route == .existingAgentSession,
              target.expectedSourceAgentSessionID == sessionID else { return nil }
        // Cross-session input never owns or clears the local composer's draft.
        return claimComposerSubmitAttempt(AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
        ))
    }

    func makeComposerSubmitTarget(tabID: UUID?, session: AgentTabSession?) -> AgentComposerSubmitTarget? {
        guard let scope, let tabID, let session = session ?? scope.sessions[tabID],
              session.tabID == tabID, let command = try? scope.admit(session: session) else { return nil }
        return scope.submissions.programmaticTarget(command)
    }

    func claimComposerSubmitAttempt(_ attempt: AgentComposerSubmitAttempt) -> AgentComposerSubmitClaim? {
        guard let scope, attempt.target.route == .existingAgentSession,
              case let .claimed(claim) = scope.submissions.claim(attempt) else { return nil }
        return claim
    }

    func composerSubmitClaimIsCurrent(_ claim: AgentComposerSubmitClaim) -> Bool {
        scope === claim.scope && claim.scope.submissions.isCurrent(claim)
    }

    @discardableResult
    func releaseComposerSubmitClaim(_ claim: AgentComposerSubmitClaim) -> Bool {
        guard scope === claim.scope else { return false }
        return claim.scope.submissions.release(claim)
    }
}
