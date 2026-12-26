import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptPersistence

// W4 `@AgentSessionActor` flip file: keep `@MainActor` today for `b80/wave2.5-base` compatibility.
// When W4 flips `@MainActor` -> `@AgentSessionActor` here, every helper executes directly on the
// session actor and returns `Sendable` values to `@MainActor` UI/ViewModel callers.

@AgentSessionActor
extension AgentRunMCPToolService {
    struct RunReadAccess: Sendable {
        let waitCursor: @AgentSessionActor @Sendable (UUID) async -> AgentRunSessionStore.WaitCursor?
        let snapshot: @AgentSessionActor @Sendable (UUID) async -> AgentRunMCPSnapshot
        let unavailable: @AgentSessionActor @Sendable (UUID) async -> AgentRunMCPSnapshot?
    }

    static func startExpirySnapshot(
        sessionID: UUID, live: AgentRunMCPSnapshot?, ownerSession: AgentTabSession?
    ) -> AgentRunMCPSnapshot {
        guard let live else { return .expired(sessionID: sessionID) }
        if let session = ownerSession, let epoch = session.mcpControlContext?.currentEpoch {
            let ownership = session.runState.isActive
                ? session.activeRunOwnership
                : session.lastTerminalCommitRevision?.ownership
            // Preparation alone leaves prior-run IDs/text visible; only this turn's attempt owns them.
            if ownership?.turnEpoch == epoch, live.runID != nil || !live.isStartupPendingForMCPWait {
                return live
            }
        }
        return AgentRunMCPSnapshot(
            sessionID: live.sessionID, runID: nil, tabID: live.tabID, sessionName: live.sessionName,
            agentRaw: live.agentRaw, agentDisplayName: live.agentDisplayName, modelRaw: live.modelRaw,
            reasoningEffortRaw: live.reasoningEffortRaw, modelParameterSelections: live.modelParameterSelections,
            status: .running, statusText: AgentRunMCPSnapshot.startupPendingStatusText,
            latestAssistantPreview: live.latestAssistantPreview,
            latestAssistantPreviewTotalCharacters: live.latestAssistantPreviewTotalCharacters,
            interaction: live.interaction, hookGate: live.hookGate,
            transcriptItemCount: live.transcriptItemCount, updatedAt: live.updatedAt,
            parentSessionID: live.parentSessionID, failureReason: live.failureReason,
            worktreeBindings: live.worktreeBindings, activeWorktreeMerges: live.activeWorktreeMerges,
            worktreeBindingState: live.worktreeBindingState, parentIsWorktreeBound: live.parentIsWorktreeBound
        )
    }

    func unavailableControlReadSnapshot(
        sessionID: UUID, runtime: AgentSessionMCPRuntime, registration: AgentRunSessionStore.Registration? = nil
    ) -> AgentRunMCPSnapshot? {
        guard case .unavailable = runtime.controlRead(sessionID: sessionID, registration: registration) else { return nil }
        return AgentRunMCPSnapshot(
            sessionID: sessionID, tabID: nil, sessionName: nil, agentRaw: nil,
            agentDisplayName: nil, modelRaw: nil, reasoningEffortRaw: nil,
            status: .running, statusText: "Control read identity is ambiguous. Retry agent_run.wait after the binding is settled.",
            latestAssistantPreview: nil, interaction: nil, transcriptItemCount: 0,
            updatedAt: Date(), parentSessionID: nil, failureReason: nil,
            worktreeBindings: [], activeWorktreeMerges: [], worktreeBindingState: .unknown
        )
    }
}

/// Async session-actor bridge used by `@MainActor` `Infrastructure/MCP/*` views, view models, and
/// window-backed tool services to query or fence session runtime state without touching
/// `AgentTabSession` or runtime stores synchronously on the main actor.
@AgentSessionActor
enum AgentSessionMCPBridge {
    // MARK: - MCPServerViewModel / AskUser / OverseerWorkspaceOpen

    static func sessionRunIdentity(
        _ session: AgentTabSession
    ) async -> (activeAgentSessionID: UUID?, runID: UUID?, attemptID: UUID?) {
        (session.activeAgentSessionID, session.runID, session.activeRunOwnership?.attemptID)
    }

    static func observerEndpoint(
        scope: AgentSessionRuntimeStore.Scope,
        tabID: UUID
    ) async -> DomainAgentSessionLinkEndpointIdentity? {
        scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID)
    }

    static func hasActiveOutboundLink(
        scope: AgentSessionRuntimeStore.Scope,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Bool {
        await scope.linkExecution?.agentSessionLinkHasActiveOutboundLink(endpoint) ?? false
    }

    static func captureWaitInput(
        scope: AgentSessionRuntimeStore.Scope,
        tabID: UUID
    ) async -> DomainAgentSessionLinkWaitInput? {
        guard let endpoint = scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID) else { return nil }
        return AgentSessionLinkRuntimeBridge.shared.captureWaitInput(for: endpoint)
    }

    static func captureSelfCallOrigin(
        scope: AgentSessionRuntimeStore.Scope,
        tabID: UUID,
        runID: UUID,
        expectedSessionID: UUID?,
        expectedWorkspaceID: UUID?
    ) async -> AgentSelfMCPCallOrigin? {
        guard let runtime = scope.linkExecution,
              let session = runtime.sessions[tabID],
              session.runID == runID,
              let ownership = session.activeRunOwnership,
              let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: tabID)
        else { return nil }
        if let expectedSessionID, endpoint.sessionID != expectedSessionID { return nil }
        if let expectedWorkspaceID, endpoint.workspaceID != expectedWorkspaceID { return nil }
        return .init(endpoint: endpoint, runID: runID, runAttemptID: ownership.attemptID)
    }

    static func executeSessionLink(
        toolName: String,
        captureRequestMetadata: @escaping () async -> MCPRequestMetadata,
        // Stays @MainActor at W4 — reads physical WindowState.
        requireTargetWindow: @escaping @MainActor () throws -> WindowState,
        resolveObserverEndpoint: @escaping AgentSessionTargetOperationGuard.ObserverEndpointResolver,
        withHeartbeat: @escaping (
            _ connectionID: UUID?,
            _ tool: String,
            _ stage: String,
            _ message: String,
            _ operation: @escaping AgentRunMCPToolService.HeartbeatOperation
        ) async throws -> Value,
        resolveModelObserverEndpoint: @escaping (MCPRequestMetadata) async -> DomainAgentSessionLinkEndpointIdentity?,
        captureMessageOrigin: @escaping @AgentSessionActor () -> AgentSessionLinkMCPToolService.MessageOrigin?,
        args: [String: Value]
    ) async throws -> Value {
        try await AgentSessionLinkMCPToolService(
            toolName: toolName,
            captureRequestMetadata: captureRequestMetadata,
            requireTargetWindow: requireTargetWindow,
            resolveObserverEndpoint: resolveObserverEndpoint,
            withHeartbeat: withHeartbeat,
            resolveModelObserverEndpoint: resolveModelObserverEndpoint,
            captureMessageOrigin: captureMessageOrigin
        ).execute(args: args)
    }

    static func isCommandCurrent(_ command: AgentSessionRuntimeStore.Command) async -> Bool {
        command.isCurrent
    }

    static func overseerWorkspaceOpenSessionState(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        requireFullAccess: Bool
    ) async -> (fullAccess: Bool, hasBootstrap: Bool) {
        let fullAccess = OverseerAuthorizationEngine.current.mayOpenWorkspaceWithoutApproval
        let hasBootstrap = AgentSessionLinkRuntimeBridge.shared.overseerBootstrapState(for: endpoint) != nil
        return (requireFullAccess ? fullAccess : true, hasBootstrap)
    }

    static func mayOpenWorkspaceWithoutApproval() async -> Bool {
        OverseerAuthorizationEngine.current.mayOpenWorkspaceWithoutApproval
    }

    // MARK: - Shared Runtime & Delegation Helpers

    static func readMCPRuntime(
        sessionID: UUID,
        localScope: AgentSessionRuntimeStore.Scope
    ) -> AgentSessionMCPRuntime {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID) {
        case let .unique(writer):
            if writer.scope === localScope || writer.hasDetachedCanonicalHost {
                return writer.scope.mcp
            }
            return localScope.mcp
        case .conflicting, .unavailable:
            return localScope.mcp
        }
    }

    static func delegationSpawnAdmit(
        creatorSessionID: UUID?,
        target: DelegationSpawnTarget = .newSession
    ) async throws -> DelegationSpawnAdmission.Admission? {
        try DelegationSpawnAdmission.admitOrThrow(creatorSessionID: creatorSessionID, target: target)
    }

    static func delegationSpawnFinish(_ admission: DelegationSpawnAdmission.Admission?) async {
        DelegationSpawnAdmission.finish(admission)
    }

    static func permitsAgentDeletingUnoriginatedSessions(
        caller: DomainAgentSessionCallerIdentity
    ) async -> Bool {
        OverseerAuthorizationEngine.current.permitsAgentDeletingUnoriginatedSessions(caller: caller)
    }

    static func authorizesAgentCleanup(
        caller: DomainAgentSessionCallerIdentity,
        targetSessionID: UUID
    ) async -> Bool {
        OverseerAuthorizationEngine.current.authorizesAgentCleanup(
            caller: caller,
            targetSessionID: targetSessionID
        )
    }

    static func childListingGuidance(workspaceID: UUID) async -> String {
        OverseerAuthorizationEngine.current.childListingGuidance(workspaceID: workspaceID)
    }

    static func detachedCanonicalWriter(
        sessionID: UUID,
        localScope: AgentSessionRuntimeStore.Scope
    ) async -> (writer: AgentSessionRuntimeStore.Writer, host: AgentSessionRuntimeHost)? {
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID),
              writer.scope !== localScope,
              writer.hasDetachedCanonicalHost,
              let host = writer.scope.executableHost
        else { return nil }
        return (writer, host)
    }

    // MARK: - AgentExploreMCPToolService

    static func exploreCallerControlContext(
        session: AgentTabSession
    ) async -> (sessionID: UUID, taskLabelKind: AgentModelCatalog.TaskLabelKind?)? {
        guard let controlContext = session.mcpControlContext else { return nil }
        return (controlContext.sessionID, controlContext.taskLabelKind)
    }

    static func validateExploreChildSessions(
        sessionIDs: [UUID],
        callerSessionID: UUID,
        localSessionsByID: [UUID: AgentTabSession],
        localScope: AgentSessionRuntimeStore.Scope
    ) async throws {
        for sessionID in sessionIDs {
            let liveSession: AgentTabSession? = if let local = localSessionsByID[sessionID] {
                local
            } else if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID),
                      writer.scope !== localScope,
                      writer.hasDetachedCanonicalHost
            {
                writer.session
            } else {
                nil
            }
            guard let liveSession else {
                throw MCPError.invalidParams(
                    "Session '\(sessionID.uuidString)' is not a live explore child of the current agent session."
                )
            }
            guard liveSession.parentSessionID == callerSessionID,
                  liveSession.mcpControlContext?.taskLabelKind == .explore
            else {
                throw MCPError.invalidParams(
                    "Session '\(sessionID.uuidString)' is not an explore child of the current agent session."
                )
            }
        }
    }

    static func refreshedExploreSnapshots(
        sessionIDs: [UUID],
        localScope: AgentSessionRuntimeStore.Scope
    ) async -> [AgentRunMCPSnapshot] {
        var snapshots: [AgentRunMCPSnapshot] = []
        snapshots.reserveCapacity(sessionIDs.count)
        for sessionID in sessionIDs {
            let runtime = readMCPRuntime(sessionID: sessionID, localScope: localScope)
            if let registration = runtime.registration(sessionID: sessionID),
               let liveSnapshot = runtime.mcpSnapshot(registration: registration)
            {
                snapshots.append(liveSnapshot)
            } else if let registration = runtime.registration(sessionID: sessionID),
                      let storedSnapshot = await AgentRunSessionStore.snapshot(for: registration)
            {
                snapshots.append(storedSnapshot)
            } else {
                snapshots.append(.expired(sessionID: sessionID))
            }
        }
        return snapshots
    }

    // MARK: - AgentRunMCPToolService

    static func startExpirySnapshotAsync(
        sessionID: UUID,
        localScope: AgentSessionRuntimeStore.Scope
    ) async -> AgentRunMCPSnapshot {
        let runtime = readMCPRuntime(sessionID: sessionID, localScope: localScope)
        return AgentRunMCPToolService.startExpirySnapshot(
            sessionID: sessionID,
            live: runtime.mcpSnapshot(sessionID: sessionID),
            ownerSession: runtime.controlledWriter(sessionID: sessionID)?.session
        )
    }

    static func sessionActiveAndParentIDs(
        _ session: AgentTabSession
    ) async -> (activeSessionID: UUID?, parentSessionID: UUID?) {
        (session.activeAgentSessionID, session.parentSessionID)
    }

    static func mcpRuntimeAdoptionCheck(
        sessionID: UUID,
        localScope: AgentSessionRuntimeStore.Scope
    ) async -> (registration: AgentRunSessionStore.Registration?, hasLiveSnapshot: Bool, isControlReadUnavailable: Bool) {
        let runtime = readMCPRuntime(sessionID: sessionID, localScope: localScope)
        let registration = runtime.registration(sessionID: sessionID)
        let hasLiveSnapshot = registration.flatMap { runtime.mcpSnapshot(registration: $0) } != nil
        let isUnavailable: Bool = if case .unavailable = runtime.controlRead(sessionID: sessionID) {
            true
        } else {
            false
        }
        return (registration, hasLiveSnapshot, isUnavailable)
    }

    static func mcpRuntimeRegistration(
        sessionID: UUID,
        runtime: AgentSessionMCPRuntime
    ) async -> AgentRunSessionStore.Registration? {
        runtime.registration(sessionID: sessionID)
    }

    static func mcpRuntimeLiveSnapshot(
        registration: AgentRunSessionStore.Registration,
        runtime: AgentSessionMCPRuntime
    ) async -> AgentRunMCPSnapshot? {
        runtime.mcpSnapshot(registration: registration)
    }

    static func unavailableControlReadSnapshotAsync(
        sessionID: UUID,
        runtime: AgentSessionMCPRuntime,
        registration: AgentRunSessionStore.Registration? = nil
    ) async -> AgentRunMCPSnapshot? {
        guard case .unavailable = runtime.controlRead(sessionID: sessionID, registration: registration) else {
            return nil
        }
        return AgentRunMCPSnapshot(
            sessionID: sessionID, tabID: nil, sessionName: nil, agentRaw: nil,
            agentDisplayName: nil, modelRaw: nil, reasoningEffortRaw: nil,
            status: .running,
            statusText: "Control read identity is ambiguous. Retry agent_run.wait after the binding is settled.",
            latestAssistantPreview: nil, interaction: nil, transcriptItemCount: 0,
            updatedAt: Date(), parentSessionID: nil, failureReason: nil,
            worktreeBindings: [], activeWorktreeMerges: [], worktreeBindingState: .unknown
        )
    }

    static func currentSnapshotAsync(
        sessionID: UUID,
        registration suppliedRegistration: AgentRunSessionStore.Registration? = nil,
        localScope: AgentSessionRuntimeStore.Scope,
        providedSnapshot: (@Sendable () async -> AgentRunMCPSnapshot?)? = nil
    ) async -> AgentRunMCPSnapshot {
        let runtime = readMCPRuntime(sessionID: sessionID, localScope: localScope)
        return await currentSnapshotAsync(
            sessionID: sessionID,
            registration: suppliedRegistration,
            runtime: runtime,
            providedSnapshot: providedSnapshot
        )
    }

    static func currentSnapshotAsync(
        sessionID: UUID,
        registration suppliedRegistration: AgentRunSessionStore.Registration? = nil,
        runtime: AgentSessionMCPRuntime,
        providedSnapshot: (@Sendable () async -> AgentRunMCPSnapshot?)? = nil
    ) async -> AgentRunMCPSnapshot {
        let registration = suppliedRegistration ?? runtime.registration(sessionID: sessionID)
        let storedSnapshot: AgentRunMCPSnapshot? = if let registration {
            await AgentRunSessionStore.snapshot(for: registration)
        } else {
            nil
        }
        if let storedSnapshot, storedSnapshot.status.isTerminal {
            return storedSnapshot
        }
        if let providedSnapshot = await providedSnapshot?() {
            return providedSnapshot
        }
        guard let registration else {
            return await unavailableControlReadSnapshotAsync(sessionID: sessionID, runtime: runtime)
                ?? AgentRunMCPToolService.agentRunExpiredSnapshot(sessionID: sessionID)
        }
        if let liveSnapshot = runtime.mcpSnapshot(registration: registration) {
            return liveSnapshot
        }
        if let storedSnapshot {
            return storedSnapshot
        }
        return AgentRunMCPToolService.agentRunExpiredSnapshot(sessionID: sessionID)
    }

    static func isMCPResidentAppOwned(writer: AgentSessionRuntimeStore.Writer) async -> Bool {
        AgentSessionMCPRuntime.isMCPResidentAppOwned(writer.session)
    }

    static func sessionRunStateIsActive(_ session: AgentTabSession) async -> Bool {
        session.runState.isActive
    }

    static func setFollowUpRunPending(
        scope: AgentSessionRuntimeStore.Scope,
        sessionID: UUID,
        _ pending: Bool
    ) async {
        scope.mcp.setFollowUpRunPending(sessionID: sessionID, pending)
    }

    static func controlledWriter(
        scope: AgentSessionRuntimeStore.Scope,
        sessionID: UUID
    ) async -> AgentSessionRuntimeStore.Writer? {
        scope.mcp.controlledWriter(sessionID: sessionID)
    }

    static func controlledSession(
        scope: AgentSessionRuntimeStore.Scope,
        sessionID: UUID
    ) async -> AgentTabSession? {
        scope.mcp.controlledWriter(sessionID: sessionID)?.session
    }

    static func sessionActiveIDAndRunning(
        _ session: AgentTabSession
    ) async -> (activeAgentSessionID: UUID?, isActive: Bool) {
        (session.activeAgentSessionID, session.runState.isActive)
    }

    static func reactivatedSteerSessionIdentity(
        scope: AgentSessionRuntimeStore.Scope,
        sessionID: UUID
    ) async -> (session: AgentTabSession, contextSessionID: UUID, activationID: UUID, registration: AgentRunSessionStore.Registration)? {
        guard let session = scope.mcp.controlledWriter(sessionID: sessionID)?.session,
              let context = session.mcpControlContext,
              context.sessionID == sessionID
        else { return nil }
        return (session, context.sessionID, context.activationID, context.registration)
    }

    static func requireCancellationCurrent(_ target: AgentRunCapturedCancellation) async throws {
        try target.requireCurrent()
    }

    static func makeWindowCancellation(
        sessionID: UUID,
        session: AgentTabSession,
        localScope: AgentSessionRuntimeStore.Scope,
        targetWindowID: Int,
        targetWindowIdentity: ObjectIdentifier,
        workspaceID: UUID,
        caller: DomainAgentSessionCallerIdentity
    ) async -> AgentRunCapturedCancellation? {
        guard let executor = localScope.linkExecution else { return nil }
        let runtime = localScope.mcp
        let localWriter: AgentSessionRuntimeStore.Writer? =
            if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID),
               writer.scope === localScope, writer.session === session
            {
                writer
            } else {
                nil
            }
        return AgentRunCapturedCancellation(
            sessionID: sessionID,
            session: session,
            runtime: runtime,
            executor: executor,
            requireOrigin: {
                let inventory = MCPRoutingInventory.shared.snapshot
                let stillLocal: Bool = {
                    guard !inventory.isTerminating,
                          let window = inventory.window(withID: targetWindowID),
                          !window.isClosing,
                          window.windowIdentity == targetWindowIdentity,
                          window.workspaceID == workspaceID,
                          case let .unique(writer) = localScope.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
                          writer.scope === localScope,
                          writer.session === session
                    else { return false }
                    return true
                }()
                let retainedDetached = localWriter.map {
                    !inventory.isTerminating
                        && $0.hasDetachedCanonicalHost
                        && $0.session === session
                } ?? false
                guard stillLocal || retainedDetached else {
                    throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
                }
                try AgentSessionTargetOperationGuard.require(
                    operation: .runCancel,
                    caller: caller,
                    provenance: session.hasLoadedPersistedState
                        ? .known(targetSessionID: sessionID, parentSessionID: session.parentSessionID)
                        : .unknown(targetSessionID: sessionID),
                    reference: sessionID.uuidString
                )
            }
        )
    }

    static func makeDetachedCancellation(
        sessionID: UUID,
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        caller: DomainAgentSessionCallerIdentity
    ) async -> AgentRunCapturedCancellation? {
        guard let executor = writer.scope.linkExecution else { return nil }
        return AgentRunCapturedCancellation(
            sessionID: sessionID,
            session: writer.session,
            runtime: writer.scope.mcp,
            executor: executor,
            requireOrigin: {
                let inventory = MCPRoutingInventory.shared.snapshot
                guard !inventory.isTerminating,
                      writer.hasDetachedCanonicalHost,
                      writer.scope.executableHost === host
                else {
                    throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
                }
                try AgentSessionTargetOperationGuard.require(
                    operation: .runCancel,
                    caller: caller,
                    provenance: writer.session.hasLoadedPersistedState
                        ? .known(targetSessionID: sessionID, parentSessionID: writer.session.parentSessionID)
                        : .unknown(targetSessionID: sessionID),
                    reference: sessionID.uuidString
                )
            }
        )
    }

    nonisolated static func makeWindowReadAccess(
        localScope: AgentSessionRuntimeStore.Scope,
        readSnapshot: @escaping @Sendable (UUID) async -> AgentRunMCPSnapshot
    ) -> AgentRunMCPToolService.RunReadAccess {
        AgentRunMCPToolService.RunReadAccess(
            waitCursor: { sessionID in
                await AgentSessionActor.run {
                    readMCPRuntime(sessionID: sessionID, localScope: localScope).waitCursor(sessionID: sessionID)
                }
            },
            snapshot: { sessionID in
                await readSnapshot(sessionID)
            },
            unavailable: { sessionID in
                await AgentSessionActor.run {
                    let runtime = readMCPRuntime(sessionID: sessionID, localScope: localScope)
                    guard case .unavailable = runtime.controlRead(sessionID: sessionID) else { return nil }
                    return AgentRunMCPSnapshot(
                        sessionID: sessionID, tabID: nil, sessionName: nil, agentRaw: nil,
                        agentDisplayName: nil, modelRaw: nil, reasoningEffortRaw: nil,
                        status: .running,
                        statusText: "Control read identity is ambiguous. Retry agent_run.wait after the binding is settled.",
                        latestAssistantPreview: nil, interaction: nil, transcriptItemCount: 0,
                        updatedAt: Date(), parentSessionID: nil, failureReason: nil,
                        worktreeBindings: [], activeWorktreeMerges: [], worktreeBindingState: .unknown
                    )
                }
            }
        )
    }

    // MARK: - AgentManageMCPToolService

    struct LiveSessionSummarySnapshot: Sendable {
        let activeSessionID: UUID?
        let tabID: UUID
        let lastActivityAt: Date
        let itemCount: Int
        let agentRaw: String
        let modelRaw: String
        let stateRaw: String
        let hasLoadedPersistedState: Bool
        let parentSessionID: UUID?
        let isMCPOriginated: Bool
        let modelParameterSelections: [ACPModelParameterSelection]
    }

    static func liveSessionSummarySnapshot(_ session: AgentTabSession) async -> LiveSessionSummarySnapshot {
        LiveSessionSummarySnapshot(
            activeSessionID: session.activeAgentSessionID,
            tabID: session.tabID,
            lastActivityAt: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            parentSessionID: session.parentSessionID,
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        )
    }

    static func listSessionsLiveOverlay(
        localSessions: [AgentTabSession],
        tabNamesByTabID: [UUID: String],
        localScope: AgentSessionRuntimeStore.Scope,
        workspaceID: UUID,
        existingEntries: [UUID: [String: Value]],
        includeChildListingGuidance: Bool
    ) async -> (entries: [UUID: [String: Value]], childListingGuidance: String?) {
        var entriesByID = existingEntries
        for session in localSessions {
            guard let activeSessionID = session.activeAgentSessionID else { continue }
            let tabName = tabNamesByTabID[session.tabID]
            entriesByID[activeSessionID] = AgentManageSessionSummary.object(
                sessionID: activeSessionID,
                name: tabName ?? "Agent Session",
                lastModified: session.lastActivityAt,
                itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
                agentRaw: session.selectedAgent.rawValue,
                modelRaw: session.selectedModelRaw,
                stateRaw: session.runState.rawValue,
                isLive: true,
                // A loading carrier has no provenance yet. Do not erase the persisted immutable
                // spawn parent with its default nil. A completed load remains authoritative, even nil.
                parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID
                    : entriesByID[activeSessionID]?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                isMCPOriginated: session.isMCPOriginated,
                modelParameterSelections: session.acpModelParameterSelections
            )
        }
        for host in AgentSessionRuntimeStore.shared.retainedExecutionHosts {
            guard host.scope !== localScope,
                  host.route.identity.kind == .independent,
                  !host.route.isClosing,
                  !host.scope.isRetiring,
                  let activation = host.workspaceActivation,
                  activation.isCurrent,
                  activation.key.owner.workspaceID == workspaceID,
                  activation.owns(scope: host.scope, route: host.route),
                  !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { continue }
            for session in host.scope.sessions.values {
                guard let activeSessionID = session.activeAgentSessionID,
                      entriesByID[activeSessionID]?["is_live"]?.boolValue != true,
                      case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                          workspaceID: workspaceID, sessionID: activeSessionID
                      ),
                      writer.scope === host.scope,
                      writer.session === session
                else { continue }
                let savedParentID = entriesByID[activeSessionID]?["parent_session_id"]?
                    .stringValue.flatMap(UUID.init(uuidString:))
                entriesByID[activeSessionID] = AgentManageMCPToolService.summary(writer, savedParentID: savedParentID)
            }
        }
        let guidance = includeChildListingGuidance
            ? OverseerAuthorizationEngine.current.childListingGuidance(workspaceID: workspaceID)
            : nil
        return (entriesByID, guidance)
    }

    static func detachedCanonicalSummaryEntries(
        workspaceID: UUID,
        excludingLocalScope localScope: AgentSessionRuntimeStore.Scope,
        existingEntries: [UUID: [String: Value]]
    ) async -> [UUID: [String: Value]] {
        var overlays: [UUID: [String: Value]] = [:]
        for host in AgentSessionRuntimeStore.shared.retainedExecutionHosts {
            guard host.scope !== localScope,
                  host.route.identity.kind == .independent,
                  !host.route.isClosing,
                  !host.scope.isRetiring,
                  let activation = host.workspaceActivation,
                  activation.isCurrent,
                  activation.key.owner.workspaceID == workspaceID,
                  activation.owns(scope: host.scope, route: host.route),
                  !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { continue }
            for session in host.scope.sessions.values {
                guard let activeSessionID = session.activeAgentSessionID,
                      existingEntries[activeSessionID]?["is_live"]?.boolValue != true,
                      overlays[activeSessionID] == nil,
                      case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                          workspaceID: workspaceID, sessionID: activeSessionID
                      ),
                      writer.scope === host.scope,
                      writer.session === session
                else { continue }
                let savedParentID = existingEntries[activeSessionID]?["parent_session_id"]?
                    .stringValue.flatMap(UUID.init(uuidString:))
                overlays[activeSessionID] = AgentManageMCPToolService.summary(writer, savedParentID: savedParentID)
            }
        }
        return overlays
    }

    static func sessionSummaryObject(
        _ session: AgentTabSession,
        id: UUID?,
        name: String
    ) async -> [String: Value] {
        AgentManageMCPToolService.summary(
            session,
            id: id ?? session.activeAgentSessionID,
            name: name,
            parentSessionID: session.parentSessionID
        )
    }

    static func sessionResumePrecheck(
        _ session: AgentTabSession?,
        sessionID: UUID
    ) async -> (hadMatchingMCPControl: Bool, transitionToken: AgentPersistentBindingTransitionToken?) {
        guard let session else { return (false, nil) }
        return (
            session.mcpControlContext?.sessionID == sessionID,
            session.persistentBindingTransitionToken()
        )
    }

    static func sessionResumeHydratedInfo(
        _ session: AgentTabSession
    ) async -> (isActive: Bool, selectedAgentRaw: String, selectedModelRaw: String) {
        (session.runState.isActive, session.selectedAgent.rawValue, session.selectedModelRaw)
    }

    static func sessionResumeCatchState(
        _ session: AgentTabSession?,
        expectedToken: AgentPersistentBindingTransitionToken?
    ) async -> (isActiveOrChanged: Bool, hasControlContext: Bool) {
        guard let session else { return (false, false) }
        let isActiveOrChanged = session.runState.isActive || session.persistentBindingTransitionToken() != expectedToken
        return (isActiveOrChanged, session.mcpControlContext != nil)
    }

    static func stopDetachedSession(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost
    ) async -> Value? {
        guard writer.hasDetachedCanonicalHost,
              writer.scope.executableHost === host,
              let command = try? writer.admitCommand().get(),
              let session = writer.scope.mcp.settledSession(for: command.writer)
        else { return nil }
        return await AgentManageMCPToolService.stop(writer, session: session)
    }

    static func sessionStopState(_ session: AgentTabSession) async -> (wasActive: Bool, tabID: UUID) {
        (session.runState.isActive, session.tabID)
    }

    static func stopReplyAsync(
        _ session: AgentTabSession,
        id: UUID,
        name: String,
        wasActive: Bool
    ) async -> Value {
        AgentManageMCPToolService.stopReply(session, id: id, name: name, wasActive: wasActive)
    }

    static func requireInactiveCleanupTargetSession(
        sessionID: UUID,
        workspaceID: UUID,
        localScope: AgentSessionRuntimeStore.Scope,
        openTabSession: AgentTabSession?,
        localLiveSession: AgentTabSession?
    ) async throws {
        if let openTabSession, openTabSession.activeAgentSessionID != sessionID {
            throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "target_binding_changed")
        }
        let canonicalWriter: AgentSessionRuntimeStore.Writer?
        do { canonicalWriter = try AgentManageMCPToolService.cleanupWriter(sessionID, workspaceID: workspaceID) }
        catch { throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "target_state_unresolved") }
        if let canonicalWriter {
            if canonicalWriter.scope !== localScope {
                let active = AgentManageMCPToolService.writerBlocksCleanup(canonicalWriter)
                    || canonicalWriter.scope.mcp.mcpSnapshot(for: canonicalWriter.session).map { !$0.status.isTerminal } == true
                    || canonicalWriter.session.runState.isActive
                    || canonicalWriter.session.mcpFollowUpRunPending
                    || canonicalWriter.session.pendingSupersedingTurnCompletions > 0
                throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: active ? "skipped_active" : "target_state_unresolved")
            }
            if AgentManageMCPToolService.writerBlocksCleanup(canonicalWriter) {
                throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "skipped_active")
            }
        }
        if let localLiveSession {
            let active = localScope.mcp.mcpSnapshot(for: localLiveSession).map { !$0.status.isTerminal }
                ?? (
                    localLiveSession.runState.isActive
                        || localLiveSession.mcpFollowUpRunPending
                        || localLiveSession.pendingSupersedingTurnCompletions > 0
                )
            guard !active else { throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "skipped_active") }
        }
    }

    struct CleanupLiveCandidateInfo: Sendable {
        let isLocalLive: Bool
        let tabID: UUID?
        let canonicalDisplayName: String?
        let isMCPOriginated: Bool
        let runStateRaw: String
        let isEffectivelyActive: Bool
    }

    static func cleanupLiveCandidateInfo(
        sessionID: UUID,
        workspaceID: UUID,
        localScope: AgentSessionRuntimeStore.Scope,
        localLiveSession: AgentTabSession?
    ) async throws -> CleanupLiveCandidateInfo? {
        if let localLiveSession {
            let snapshotStatus = localScope.mcp.mcpSnapshot(for: localLiveSession)?.status
            let isEffectivelyActive = snapshotStatus.map { !$0.isTerminal }
                ?? (
                    localLiveSession.runState.isActive
                        || localLiveSession.mcpFollowUpRunPending
                        || localLiveSession.pendingSupersedingTurnCompletions > 0
                )
            return CleanupLiveCandidateInfo(
                isLocalLive: true,
                tabID: localLiveSession.tabID,
                canonicalDisplayName: nil,
                isMCPOriginated: localLiveSession.isMCPOriginated,
                runStateRaw: localLiveSession.runState.rawValue,
                isEffectivelyActive: isEffectivelyActive
            )
        }
        if let canonicalWriter = try AgentManageMCPToolService.cleanupWriter(sessionID, workspaceID: workspaceID) {
            let liveSession = canonicalWriter.session
            let snapshotStatus = canonicalWriter.scope.mcp.mcpSnapshot(for: liveSession)?.status
            let runActive = await AgentManageMCPToolService.cleanupRunIsActive(sessionID: sessionID)
            let isEffectivelyActive = runActive
                || AgentManageMCPToolService.writerBlocksCleanup(canonicalWriter)
                || (
                    snapshotStatus.map { !$0.isTerminal }
                        ?? (
                            liveSession.runState.isActive
                                || liveSession.mcpFollowUpRunPending
                                || liveSession.pendingSupersedingTurnCompletions > 0
                        )
                )
            return CleanupLiveCandidateInfo(
                isLocalLive: false,
                tabID: nil,
                canonicalDisplayName: AgentMCPCanonicalSessionResolver.displayName(for: canonicalWriter),
                isMCPOriginated: liveSession.isMCPOriginated,
                runStateRaw: liveSession.runState.rawValue,
                isEffectivelyActive: isEffectivelyActive
            )
        }
        return nil
    }

    static func cleanupWriterIsLoaded(sessionID: UUID, workspaceID: UUID) async throws -> Bool {
        try AgentManageMCPToolService.cleanupWriter(sessionID, workspaceID: workspaceID)?.session.hasLoadedPersistedState == true
    }

    static func sessionActiveAgentSessionID(_ session: AgentTabSession?) async -> UUID? {
        session?.activeAgentSessionID
    }

    enum TranscriptWriterResolution: Sendable {
        case none
        case local(writer: AgentSessionRuntimeStore.Writer, identity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID, session: AgentTabSession)
        case detached(writer: AgentSessionRuntimeStore.Writer, identity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID, session: AgentTabSession, displayName: String)
        case ambiguous
        case unavailable
    }

    static func resolveTranscriptWriter(
        sessionID: UUID,
        workspaceID: UUID,
        localScope: AgentSessionRuntimeStore.Scope,
        localSession: AgentTabSession?
    ) async -> TranscriptWriterResolution {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID) {
        case let .unique(current):
            if current.scope === localScope {
                guard current.session === localSession, current.identity.workspaceID == workspaceID else {
                    return .ambiguous
                }
                return .local(writer: current, identity: current.identity, tabID: current.session.tabID, session: current.session)
            }
            if current.hasDetachedCanonicalHost {
                guard localSession == nil else { return .ambiguous }
                let displayName = AgentMCPCanonicalSessionResolver.displayName(for: current)
                return .detached(
                    writer: current,
                    identity: current.identity,
                    tabID: current.session.tabID,
                    session: current.session,
                    displayName: displayName
                )
            }
            return .unavailable
        case .unavailable(.absent):
            guard localSession == nil else { return .ambiguous }
            return .none
        case .conflicting, .unavailable:
            return .unavailable
        }
    }

    struct LiveTranscriptExportData: Sendable {
        let parentSessionID: UUID?
        let transcript: AgentTranscript
        let tabID: UUID
        let selectedAgent: AgentProviderKind
        let selectedModelRaw: String
    }

    static func extractLiveTranscript(
        writer: AgentSessionRuntimeStore.Writer
    ) async throws -> LiveTranscriptExportData {
        let session = writer.session
        guard session.permitsBoundOperationAndSave else {
            throw MCPError.invalidParams(
                session.restorationAdmissionFailureMessage ?? "The session transcript is unavailable."
            )
        }
        writer.scope.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        return LiveTranscriptExportData(
            parentSessionID: session.parentSessionID,
            transcript: session.transcript,
            tabID: session.tabID,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw
        )
    }

    // MARK: - Subagent Cleanup Session Helpers

    static func isOracleIdleForDeletion(_ sessionID: UUID) async -> Bool {
        OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(sessionID)
    }

    static func captureCarrierCensus(
        windows: [WindowState],
        sessionIDs: Set<UUID>
    ) async -> AgentSessionCarrierResolver.Snapshot {
        AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: sessionIDs)
    }

    static func cleanupWriterSnapshot(
        _ id: UUID,
        workspaceID: UUID
    ) async throws -> (identity: AgentSessionRuntimeStore.WriterIdentity?, blocksCleanup: Bool) {
        let writer = try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID)
        return (writer?.identity, AgentManageMCPToolService.writerBlocksCleanup(writer))
    }

    struct SubagentCallerAnchor: Sendable {
        let windowID: Int
        let windowIdentity: ObjectIdentifier
        let workspaceID: UUID
        let workspaceName: String
        let registeredDocumentURL: URL?
        let customStoragePath: URL?
        let isEphemeral: Bool
        let sourceTabID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let scope: AgentSessionRuntimeStore.Scope
    }

    static func callerSessionBindingIsCurrent(_ anchor: SubagentCallerAnchor) -> Bool {
        let inventory = MCPRoutingInventory.shared.snapshot
        guard !inventory.isTerminating,
              let window = inventory.window(withID: anchor.windowID),
              !window.isClosing,
              window.windowIdentity == anchor.windowIdentity,
              let current = window.activeWorkspace,
              current.id == anchor.workspaceID,
              current.name == anchor.workspaceName,
              current.registeredDocumentURL == anchor.registeredDocumentURL,
              current.customStoragePath == anchor.customStoragePath,
              current.isEphemeral == anchor.isEphemeral
        else { return false }
        return anchor.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: anchor.sourceTabID) == anchor.endpoint
    }

    static func callerSessionBindingIsCurrentAsync(_ anchor: SubagentCallerAnchor) async -> Bool {
        callerSessionBindingIsCurrent(anchor)
    }

    static func sessionLocallyActive(
        _ id: UUID,
        workspaceID: UUID
    ) -> Bool {
        !OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(id)
            || AgentManageMCPToolService.writerBlocksCleanup(
                try? AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID)
            )
    }

    static func liveSessionProof(
        targets: Set<UUID>,
        workspaceID: UUID,
        frozenWriters: [UUID: AgentSessionRuntimeStore.WriterIdentity],
        frozenCarriers: [UUID: AgentManageMCPToolService.OwnedSubagentCarrier]
    ) -> Bool {
        let inventory = MCPRoutingInventory.shared.snapshot
        guard !inventory.isTerminating else { return false }
        let liveWindows = inventory.windows.filter { !$0.isClosing }
        for id in targets {
            do {
                let writer = try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID)
                guard writer?.identity == frozenWriters[id],
                      !AgentManageMCPToolService.writerBlocksCleanup(writer)
                else { return false }
                let expected = frozenCarriers[id]
                var matches: [(windowID: Int, workspaceID: UUID, tabID: UUID, stashID: UUID?)] = []
                for window in liveWindows {
                    for workspace in window.workspaces {
                        for tab in workspace.composeTabs where tab.activeAgentSessionID == id {
                            matches.append((window.windowID, workspace.id, tab.id, nil))
                        }
                        for stashed in workspace.stashedTabs where stashed.tab.activeAgentSessionID == id {
                            matches.append((window.windowID, workspace.id, stashed.tab.id, stashed.id))
                        }
                    }
                }
                if let expected {
                    guard matches.count == 1,
                          let match = matches.first,
                          match.windowID == expected.windowID,
                          match.workspaceID == workspaceID,
                          match.tabID == expected.tabID,
                          match.stashID == expected.stashID
                    else { return false }
                } else if !matches.isEmpty {
                    return false
                }
            } catch {
                return false
            }
        }
        return true
    }

    enum SubagentArchiveValidationResult: Sendable {
        case authorized
        case refused
        case becameActive(UUID)
    }

    static func deleteOwnedSubagents(
        _ eligible: [UUID],
        ownerID: UUID,
        workspace: WorkspaceModel,
        deadline: ContinuousClock.Instant,
        anchor: SubagentCallerAnchor,
        frozenWriters: [UUID: AgentSessionRuntimeStore.WriterIdentity],
        frozenCarriers: [UUID: AgentManageMCPToolService.OwnedSubagentCarrier],
        // Stays @MainActor at W4 — checks main-actor tab/window work and physical carriers.
        canUnlink: @escaping @MainActor @Sendable (UUID) async throws -> Bool
    ) async throws -> AgentSessionDataService.OwnedSubagentDeletionResult {
        let workspaceID = workspace.id
        return try await AgentSessionDataService.shared.deleteOwnedSubagents(
            eligible,
            ownerID: ownerID,
            workspace: workspace,
            deadline: deadline,
            commitIsCurrent: { id in
                if try AgentManageMCPToolService.cleanupWriter(id, workspaceID: workspaceID)?.session.holdsUnsentInput == true
                    || frozenCarriers[id].map({ AgentUnsentTextStore.shared.hasRecordedInput(for: $0.tabID, in: workspaceID) }) == true
                    || sessionLocallyActive(id, workspaceID: workspaceID)
                {
                    throw AgentSessionDataService.OwnedSubagentBecameActive()
                }
                return callerSessionBindingIsCurrent(anchor)
                    && liveSessionProof(
                        targets: [id],
                        workspaceID: workspaceID,
                        frozenWriters: frozenWriters,
                        frozenCarriers: frozenCarriers
                    )
            },
            canUnlink: { id in try await canUnlink(id) }
        )
    }

    static func archiveOwnedSubagentsGroup(
        _ group: Set<UUID>,
        in carrierWindow: WindowState,
        workspaceID: UUID,
        deadline: ContinuousClock.Instant,
        anchor: SubagentCallerAnchor,
        frozenWriters: [UUID: AgentSessionRuntimeStore.WriterIdentity],
        frozenCarriers: [UUID: AgentManageMCPToolService.OwnedSubagentCarrier],
        // Stays @MainActor at W4 — checks main-actor tab/window work and physical carriers.
        validateBeforeRequiredSave: @escaping @MainActor @Sendable () async -> SubagentArchiveValidationResult
    ) async -> (outcome: AgentSessionArchiveOutcome, becameActive: Set<UUID>) {
        let clock = ContinuousClock()
        let organizer = OpenWindowsAgentSessionOrganizer()
        var becameActive = Set<UUID>()
        let outcome = await organizer.archiveOwnedSubagents(
            group,
            in: carrierWindow,
            workspaceID: workspaceID,
            validateBeforeRequiredSave: {
                switch await validateBeforeRequiredSave() {
                case .authorized:
                    return true
                case .refused:
                    return false
                case let .becameActive(id):
                    becameActive.insert(id)
                    return false
                }
            },
            isAuthorized: {
                guard clock.now < deadline, !Task.isCancelled, callerSessionBindingIsCurrent(anchor) else {
                    return false
                }
                becameActive.formUnion(group.filter { sessionLocallyActive($0, workspaceID: workspaceID) })
                return becameActive.isEmpty
                    && group.allSatisfy { !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: $0) }
                    && liveSessionProof(
                        targets: group,
                        workspaceID: workspaceID,
                        frozenWriters: frozenWriters,
                        frozenCarriers: frozenCarriers
                    )
            }
        )
        return (outcome, becameActive)
    }
}
