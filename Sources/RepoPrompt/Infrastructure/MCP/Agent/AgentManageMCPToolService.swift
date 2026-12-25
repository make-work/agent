import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore

@MainActor
struct AgentManageMCPToolService {
    typealias RequestMetadata = MCPRequestMetadata

    static let maxCleanupSessionIDs = 256

    #if DEBUG
        @TaskLocal static var beforeArchiveHeaderReadForTesting: (@MainActor @Sendable (UUID) async throws -> Void)?
    #endif

    struct CleanupDependencies {
        let loadPersistedMetadata: @MainActor (_ sessionID: UUID, _ workspace: WorkspaceModel) async throws -> AgentSessionMeta?
        let loadPersistedSession: @MainActor (_ sessionID: UUID, _ workspace: WorkspaceModel) async throws -> AgentSession?
        let deleteOpenSession: @MainActor (
            _ viewModel: AgentModeViewModel,
            _ tabID: UUID,
            _ workspace: WorkspaceModel
        ) async throws -> ProviderConversationCleanupOutcome?
        let deletePersistedSession: @MainActor (_ sessionID: UUID, _ workspace: WorkspaceModel) async throws -> Void
        let finalizePersistedReferences: @MainActor (
            _ viewModel: AgentModeViewModel,
            _ sessionID: UUID,
            _ workspaceID: UUID
        ) async -> Int
        let checkCancellation: @MainActor () throws -> Void

        static let live = CleanupDependencies(
            loadPersistedMetadata: { sessionID, workspace in
                try await AgentSessionDataService.shared
                    .metadataRecordForSessionID(sessionID, for: workspace)?
                    .agentSessionMeta()
            },
            loadPersistedSession: { sessionID, workspace in
                try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            },
            deleteOpenSession: { viewModel, tabID, workspace in
                try await viewModel.deleteSession(tabID: tabID, workspace: workspace)
            },
            deletePersistedSession: { sessionID, workspace in
                try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
            },
            finalizePersistedReferences: { viewModel, sessionID, workspaceID in
                let result = await viewModel.finalizeDeletedAgentSessionReferences(
                    sessionID: sessionID,
                    workspaceID: workspaceID,
                    knownTabIDs: [],
                    reason: "agent_manage.cleanup_sessions"
                )
                return result.affectedTabIDs.count
            },
            checkCancellation: {
                try Task.checkCancellation()
            }
        )
    }

    let toolName: String
    let perfRecorder: any AgentModePerfRecording
    let captureRequestMetadata: () async -> MCPRequestMetadata
    let requireTargetWindow: () throws -> WindowState
    let resolveSpawnSourceTabID: (_ metadata: MCPRequestMetadata) async -> UUID?
    let resolveSpawnParentSessionID: (_ metadata: MCPRequestMetadata, _ targetWindow: WindowState) async -> UUID?
    let bindCurrentRequestToTab: (_ tabID: UUID, _ metadata: MCPRequestMetadata) async throws -> Void
    let restrictDiscoveryToRoleLabels: @MainActor (_ workspaceID: UUID?) -> Bool
    let cleanupDependencies: CleanupDependencies
    /// One-shot demand-scoped OpenCode observation source for explicit model-parameter
    /// resolution. Defaults to the live polling service; tests inject a scripted provider via the
    /// initializer to capture the resolved workspace directly (no live ACP process, no mutable
    /// global).
    let openCodeOneShotObservationProvider: AgentMCPModelParameterSupport.OneShotObservationProvider
    #if DEBUG
        var test_resumeSetupBoundary: (@MainActor (_ afterActivation: Bool) async -> Void)?
        var testAfterTargetResolution: ((AgentModeViewModel.MCPSessionTarget) async -> Void)?
        var testAfterListMetadata: (@MainActor () async -> Void)?
    #endif

    init(
        toolName: String,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        captureRequestMetadata: @escaping () async -> MCPRequestMetadata,
        requireTargetWindow: @escaping () throws -> WindowState,
        resolveSpawnSourceTabID: @escaping (_ metadata: MCPRequestMetadata) async -> UUID?,
        resolveSpawnParentSessionID: @escaping (_ metadata: MCPRequestMetadata, _ targetWindow: WindowState) async -> UUID?,
        bindCurrentRequestToTab: @escaping (_ tabID: UUID, _ metadata: MCPRequestMetadata) async throws -> Void,
        restrictDiscoveryToRoleLabels: @escaping @MainActor (_ workspaceID: UUID?) -> Bool = { workspaceID in
            GlobalSettingsStore.shared.effectiveAgentModelsProfile(workspaceID: workspaceID).restrictMCPAgentDiscoveryToRoleLabels
        },
        cleanupDependencies: CleanupDependencies = .live,
        openCodeOneShotObservationProvider: @escaping AgentMCPModelParameterSupport.OneShotObservationProvider = AgentMCPModelParameterSupport.liveOneShotObservationProvider
    ) {
        self.toolName = toolName
        self.perfRecorder = perfRecorder
        self.captureRequestMetadata = captureRequestMetadata
        self.requireTargetWindow = requireTargetWindow
        self.resolveSpawnSourceTabID = resolveSpawnSourceTabID
        self.resolveSpawnParentSessionID = resolveSpawnParentSessionID
        self.bindCurrentRequestToTab = bindCurrentRequestToTab
        self.restrictDiscoveryToRoleLabels = restrictDiscoveryToRoleLabels
        self.cleanupDependencies = cleanupDependencies
        self.openCodeOneShotObservationProvider = openCodeOneShotObservationProvider
    }

    struct HandoffSessionInfo {
        let sessionID: UUID
        let parentSessionID: UUID?
        let name: String
        let transcript: AgentTranscript
        let sourceTabID: UUID?
        let sourceTabName: String
        let sourceAgentName: String
        let sourceModelName: String
        let isLive: Bool
    }

    struct CleanupSessionCandidate {
        let sessionID: UUID
        let name: String
        let tabID: UUID?
        let isLive: Bool
        let isMCPOriginated: Bool
        let runStateRaw: String?
        let isEffectivelyActive: Bool
    }

    /// Common execution-time gate for every target-bearing `agent_manage` operation.
    ///
    /// Non-Agent administrative callers retain their existing explicitly routed authority; an
    /// Agent-origin caller may only reach a session it directly spawned. An oversight grant is never a
    /// valid basis here.
    func operationCaller(
        metadata: MCPRequestMetadata,
        targetWindow: WindowState
    ) async -> DomainAgentSessionCallerIdentity {
        await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata,
            targetWindow: targetWindow,
            resolveSpawnParentSessionID: resolveSpawnParentSessionID
        )
    }

    /// Authorizes one caller-supplied session reference **before** any target-side work happens.
    ///
    /// Resolution here is deliberately minimal. `agent_manage` references are canonical UUIDs, so the
    /// canonical session ID is simply the parsed reference, and provenance comes from already-loaded
    /// live state, the workspace session index, or the persisted *metadata* record. None of those
    /// hydrates a session or reads a transcript, so a caller that is about to be denied never causes
    /// the target to load and never sees a target-specific error.
    ///
    /// A non-UUID reference is denied with the identical wording, keeping malformed, nonexistent, and
    /// unauthorized references indistinguishable.
    func authorizeSessionReference(
        operation: DomainAgentSessionTargetOperation,
        reference: String,
        metadata: MCPRequestMetadata,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        workspace: WorkspaceModel
    ) async throws {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sessionID = UUID(uuidString: trimmed) else {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: operation,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: reference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
    }

    func execute(args: [String: Value]) async throws -> Value {
        let op = normalizedString(args["op"])?.lowercased() ?? "list_sessions"
        switch op {
        case "list_agents":
            return try await executeListAgents(args: args)
        case "list_sessions":
            return try await executeListSessions(args: args)
        case "get_log":
            return try await executeGetLog(args: args)
        case "extract_handoff", "handoff":
            return try await executeExtractHandoff(args: args)
        case "create_session":
            return try await executeCreateSession(args: args)
        case "resume_session":
            return try await executeResumeSession(args: args)
        case "list_workflows":
            return Self.listWorkflows(AgentWorkflowStore.shared.allWorkflows, disabledToolNames: ToolAvailabilityStore.shared.effectiveDisabledTools)
        case "stop_session":
            return try await executeStopSession(args: args)
        case "cleanup_sessions":
            return try await executeCleanupSessions(args: args)
        case "cleanup_subagents":
            return try await executeCleanupSubagents(args: args, dispatchedAt: ContinuousClock().now)
        case "list_pinned_sessions":
            return try await executeListPinnedSessions()
        case "set_session_pin":
            return try await executeSetSessionPin(args: args)
        case "reorder_pinned_sessions":
            return try await executeReorderPinnedSessions(args: args)
        default:
            throw Self.unsupported(op)
        }
    }

    struct OwnedSubagentCarrier: Equatable {
        let windowID: Int
        let tabID: UUID
        let stashID: UUID?
        let lifecycle: AgentSessionLifecycleAuthority.Identity?
    }

    static func cleanupRunIsActive(sessionID: UUID) async -> Bool {
        guard let registration = await AgentRunSessionStore.currentRegistration(for: sessionID) else { return false }
        guard let snapshot = await AgentRunSessionStore.snapshot(for: registration) else { return true }
        return !snapshot.status.isTerminal || snapshot.interaction != nil
    }

    static func writerBlocksCleanup(_ writer: AgentSessionRuntimeStore.Writer?) -> Bool {
        guard let writer else { return false }
        // A dedicated or detached-retained host still owns its control and workspace resources after its run ends.
        // The window cleanup path cannot settle that owner; wait for its normal drain or handoff.
        return hasUnfinishedWork(writer)
            || writer.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == writer.identity.sessionID
            || AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer)
    }

    static func hasUnfinishedWork(_ writer: AgentSessionRuntimeStore.Writer) -> Bool {
        writer.session.blocksOwnedSubagentCleanup
            || writer.session.selfCompactState.blocksOverseerDelivery
            || writer.scope.linkExecution?.hasPendingSelfCompactEffects(for: writer.session) == true
    }

    static func cleanupTabHasActiveWork(_ carrier: OwnedSubagentCarrier?, windows: [WindowState]) -> Bool {
        guard let carrier, let window = windows.first(where: { $0.windowID == carrier.windowID }) else { return false }
        return window.contextBuilderAgentViewModel.hasActiveWork(forTabID: carrier.tabID)
            || window.oracleViewModel.hasActiveWork(forTabID: carrier.tabID)
    }

    static func cleanupLocallyActive(
        _ id: UUID, workspaceID: UUID, carrier: OwnedSubagentCarrier?, windows: [WindowState]
    ) -> Bool {
        !OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(id)
            || writerBlocksCleanup(try? cleanupWriter(id, workspaceID: workspaceID))
            || cleanupTabHasActiveWork(carrier, windows: windows)
    }

    static func cleanupWriter(
        _ id: UUID, workspaceID: UUID
    ) throws -> AgentSessionRuntimeStore.Writer? {
        let store = AgentSessionRuntimeStore.shared
        guard !store.hasRetiringWriter(sessionID: id) else { throw AgentSessionDestructiveCommitRefused() }
        switch store.resolveWriter(workspaceID: workspaceID, sessionID: id) {
        case let .unique(writer): return writer
        case .unavailable(.absent): return nil
        case .conflicting, .unavailable: throw AgentSessionDestructiveCommitRefused()
        }
    }

    static func beginCleanup(_ id: UUID, in workspace: WorkspaceModel, saved: AgentSession?, origin: AgentSessionDeletionOrigin) async throws -> AgentSessionDeletionRegistry.AttemptToken {
        let tabs = (workspace.composeTabs + workspace.stashedTabs.map(\.tab)).filter { $0.activeAgentSessionID == id }.map(\.id)
        for tab in tabs {
            if try await hasSavedInput(tab, in: workspace) { throw CleanupAuthorityFailure(subreason: "unsent_input") }
        }
        // Checking the composer and detaching it via deletionStatus share a single main-actor turn.
        let session = try cleanupWriter(id, workspaceID: workspace.id)?.session
        guard session?.holdsUnsentInput != true,
              session?.hasLoadedPersistedState == true || saved?.pendingComposerQueueRecovery?.isEmpty != false,
              !tabs.contains(where: { AgentUnsentTextStore.shared.hasRecordedInput(for: $0, in: workspace.id) })
        else { throw CleanupAuthorityFailure(subreason: "unsent_input") }
        return try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: id, origin: origin)
    }

    private static func hasSavedInput(_ tabID: UUID, in workspace: WorkspaceModel) async throws -> Bool {
        try await AgentUnsentTextStore.shared.hasInput(for: tabID, in: workspace.id) {
            workspace.isEphemeral ? nil : WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
        }
    }

    static func cleanupCarrier(
        _ id: UUID, in census: AgentSessionCarrierResolver.Snapshot, workspaceID: UUID
    ) throws -> OwnedSubagentCarrier? {
        guard !census.ambiguousSessionIDs.contains(id), !census.replicatedSessionIDs.contains(id),
              !census.placementConflictSessionIDs.contains(id),
              census.affectedWorkspaceIDs(for: id).allSatisfy({ $0 == workspaceID })
        else { throw AgentSessionDestructiveCommitRefused() }
        guard let location = census.uniqueLocations[id] else { return nil }
        guard location.workspaceID == workspaceID, location.tab.activeAgentSessionID == id else {
            throw AgentSessionDestructiveCommitRefused()
        }
        return OwnedSubagentCarrier(
            windowID: location.window.windowID, tabID: location.tab.id, stashID: location.stashedTabID,
            lifecycle: location.window.agentModeViewModel.agentSessionLifecycleIdentity(tabID: location.tab.id, expectedSessionID: id)
        )
    }

    func executeCleanupSubagents(args: [String: Value], dispatchedAt: ContinuousClock.Instant) async throws -> Value {
        let (action, limit) = try Self.cleanupSubagentsRequest(args)
        let clock = ContinuousClock()
        let deadline = dispatchedAt.advanced(by: .seconds(20))
        let metadata = await captureRequestMetadata()
        let window = try requireTargetWindow()
        guard case let .agentSession(ownerID) = await operationCaller(metadata: metadata, targetWindow: window),
              let sourceTabID = await resolveSpawnSourceTabID(metadata),
              let workspace = window.workspaceManager.activeWorkspace, !window.isClosing,
              let endpoint = window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID),
              endpoint.sessionID == ownerID, endpoint.workspaceID == workspace.id
        else { throw Self.needsAgentSession }
        let workspaceID = workspace.id
        let data = AgentSessionDataService.shared
        let ids = try await data.ownedSubagentCensus(ownerID: ownerID, workspace: workspace, checkBudget: {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw MCPError.internalError("cleanup_subagents census did not complete before the deadline.") }
        })
        let visibleWindows = WindowStatesManager.shared.allWindows.filter { !$0.isClosing }
        let census = AgentSessionCarrierResolver.capture(windows: visibleWindows, sessionIDs: Set(ids))
        var carriers: [UUID: OwnedSubagentCarrier] = [:]
        var writers: [UUID: AgentSessionRuntimeStore.WriterIdentity] = [:]
        var actionable: [UUID] = []
        var refused = Set<UUID>()
        var active = 0
        var stashed = 0
        var noTab = 0
        for id in ids {
            try Task.checkCancellation()
            guard clock.now < deadline else {
                throw MCPError.internalError("cleanup_subagents census did not complete before the deadline.")
            }
            let registered = await Self.cleanupRunIsActive(sessionID: id)
            try Task.checkCancellation()
            if registered || !OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(id) {
                active += 1
                continue
            }
            do {
                let writer = try Self.cleanupWriter(id, workspaceID: workspaceID)
                if Self.writerBlocksCleanup(writer) {
                    active += 1
                    continue
                }
                let carrier = try Self.cleanupCarrier(id, in: census, workspaceID: workspaceID)
                if Self.cleanupTabHasActiveWork(carrier, windows: visibleWindows) {
                    active += 1
                    continue
                }
                carriers[id] = carrier
                writers[id] = writer?.identity
                if action == "archive", carrier == nil { noTab += 1 }
                else if action == "archive", carrier?.stashID != nil { stashed += 1 }
                else { actionable.append(id) }
            } catch {
                refused.insert(id)
                actionable.append(id)
            }
        }
        let frozenCarriers = carriers
        let frozenWriters = writers
        let callerBindingIsCurrent: @MainActor @Sendable () -> Bool = {
            guard !window.isClosing, let current = window.workspaceManager.activeWorkspace,
                  current.id == workspaceID, current.name == workspace.name,
                  current.registeredDocumentURL == workspace.registeredDocumentURL,
                  current.customStoragePath == workspace.customStoragePath, current.isEphemeral == workspace.isEphemeral
            else { return false }
            return window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID) == endpoint
        }
        let authority: @MainActor @Sendable () async -> Bool = {
            guard !Task.isCancelled, clock.now < deadline,
                  callerBindingIsCurrent(),
                  await resolveSpawnSourceTabID(metadata) == sourceTabID,
                  case let .agentSession(current) = await operationCaller(metadata: metadata, targetWindow: window), current == ownerID
            else { return false }
            return callerBindingIsCurrent() && clock.now < deadline
        }
        let liveProof: @MainActor @Sendable (Set<UUID>) -> Bool = { targets in
            let windows = WindowStatesManager.shared.allWindows.filter { !$0.isClosing }
            let current = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: targets)
            for id in targets {
                do {
                    let writer = try Self.cleanupWriter(id, workspaceID: workspaceID)
                    guard writer?.identity == frozenWriters[id], !Self.writerBlocksCleanup(writer),
                          try Self.cleanupCarrier(id, in: current, workspaceID: workspaceID) == frozenCarriers[id]
                    else { return false }
                } catch { return false }
            }
            return true
        }
        let proposed = Array(actionable.prefix(limit))
        let eligible = Array(proposed.prefix { !refused.contains($0) })
        var failed = Set<UUID>()
        var deleted = 0
        var archived = 0
        var attempted = 0
        var stoppedEarly = clock.now >= deadline || Task.isCancelled
        if !stoppedEarly, action == "delete" {
            // Keep the admitted physical owners even if unlink's commit observer closes one.
            let runtimeOwners = WindowStatesManager.shared.allWindows
            let physicalOwners = Set(visibleWindows.map(ObjectIdentifier.init))
            let workspaceFileURL = workspace.isEphemeral ? nil : window.workspaceManager.workspaceFileURL(for: workspace)
            let result = try await data.deleteOwnedSubagents(
                eligible, ownerID: ownerID, workspace: workspace, deadline: deadline,
                commitIsCurrent: { id in
                    if try Self.cleanupWriter(id, workspaceID: workspaceID)?.session.holdsUnsentInput == true
                        || frozenCarriers[id].map({ AgentUnsentTextStore.shared.hasRecordedInput(for: $0.tabID, in: workspaceID) }) == true
                        || Self.cleanupLocallyActive(id, workspaceID: workspaceID, carrier: frozenCarriers[id], windows: visibleWindows) {
                        throw AgentSessionDataService.OwnedSubagentBecameActive()
                    }
                    return callerBindingIsCurrent() && liveProof([id])
                },
                canUnlink: { id in
                    if let tab = frozenCarriers[id], try await Self.hasSavedInput(tab.tabID, in: workspace) {
                        throw AgentSessionDataService.OwnedSubagentBecameActive()
                    }
                    if await Self.cleanupRunIsActive(sessionID: id) { throw AgentSessionDataService.OwnedSubagentBecameActive() }
                    return await authority()
                }
            )
            let committed = Set(result.deleted)
            deleted = committed.count
            active += result.skippedActive
            attempted = deleted + result.skippedActive
            if let id = result.failedSessionID { failed.insert(id)
                attempted += 1
            }
            stoppedEarly = result.stoppedEarly
            if result.indexWriteFailed { failed.formUnion(committed) }
            if !committed.isEmpty {
                let expectedTabIDs = frozenCarriers.mapValues(\.tabID)
                let connectionID = metadata.connectionID
                let deletedIDs = result.deleted
                // An unlink is irreversible. Finish its settlement independently of request
                // cancellation and recover the exact carrier in the canonical journal if needed.
                let unsettled = await Task { @MainActor in
                    var referenceFailures = committed
                    var runtimeFailures = Set<UUID>()
                    let requiredByWindow = Dictionary(grouping: committed) {
                        frozenCarriers[$0]?.windowID ?? window.windowID
                    }.mapValues(Set.init)
                    var seen = Set<ObjectIdentifier>()
                    for owner in runtimeOwners where seen.insert(ObjectIdentifier(owner.agentModeViewModel)).inserted {
                        let required = requiredByWindow[owner.windowID] ?? []
                        let verifyWorkspace = physicalOwners.contains(ObjectIdentifier(owner)) && !owner.isClosing
                        let unsettled = await owner.agentModeViewModel.finalizeOwnedSubagentDeletions(
                            committed, workspaceID: workspaceID, workspaceReferenceIDs: verifyWorkspace ? required : [],
                            expectedTabIDs: expectedTabIDs
                        )
                        runtimeFailures.formUnion(unsettled.runtime)
                        if verifyWorkspace, !owner.isClosing, WindowStatesManager.shared.allWindows.contains(where: { $0 === owner }) {
                            referenceFailures.subtract(required.subtracting(unsettled.references))
                        }
                    }
                    if let workspaceFileURL, let authority = window.workspaceManager.domainWorkspaceAuthorityClient, !referenceFailures.isEmpty {
                        referenceFailures = await WorkspaceManagerViewModel.settleDeletedAgentSessionReferencesInCanonicalWorkspace(
                            referenceFailures, expectedTabIDs: expectedTabIDs, workspaceID: workspaceID,
                            fileURL: workspaceFileURL, connectionID: connectionID, authority: authority
                        )
                    }
                    // Registration is process-owned; the view models own local bindings.
                    for id in deletedIDs {
                        if let registration = await AgentRunSessionStore.currentRegistration(for: id) {
                            await AgentRunSessionStore.cleanup(registration: registration)
                        }
                    }
                    return runtimeFailures.union(referenceFailures)
                }.value
                failed.formUnion(unsettled)
            }
        } else if !stoppedEarly {
            var verified: [UUID] = []
            var deferredHeaderFailure: UUID?
            for id in eligible {
                guard clock.now < deadline, !Task.isCancelled else { stoppedEarly = true
                    break
                }
                do {
                    #if DEBUG
                        try await Self.beforeArchiveHeaderReadForTesting?(id)
                    #endif
                    let header = try await data.ownedSubagentHeader(sessionID: id, ownerID: ownerID, workspace: workspace)
                    try Task.checkCancellation()
                    guard clock.now < deadline, header != nil else { throw AgentSessionDestructiveCommitRefused() }
                    verified.append(id)
                } catch {
                    if error is CancellationError || clock.now >= deadline || Task.isCancelled {
                        stoppedEarly = true
                    } else {
                        // Charge a read refusal only if the verified prefix settles first.
                        deferredHeaderFailure = id
                    }
                    break
                }
            }
            let organizer = OpenWindowsAgentSessionOrganizer()
            // The first UUID in each group determines order; one stash/save per carrier.
            let groups = Dictionary(grouping: verified, by: { frozenCarriers[$0]?.windowID })
            var admittedWindows = Set<Int>()
            archiveWindows: for first in verified where !stoppedEarly {
                guard let windowID = frozenCarriers[first]?.windowID, admittedWindows.insert(windowID).inserted else { continue }
                guard await authority() else {
                    stoppedEarly = clock.now >= deadline || Task.isCancelled
                    if !stoppedEarly { failed.insert(first)
                        attempted += 1
                    }
                    break
                }
                guard let carrier = frozenCarriers[first], let carrierWindow = visibleWindows.first(where: { $0.windowID == carrier.windowID }) else {
                    failed.insert(first)
                    attempted += 1
                    break
                }
                var pending = Set(groups[windowID] ?? [])
                while !pending.isEmpty {
                    let group = pending
                    var becameActive = Set<UUID>()
                    let outcome = await organizer.archiveOwnedSubagents(
                        group, in: carrierWindow, workspaceID: workspaceID,
                        validateBeforeRequiredSave: {
                            for id in group {
                                guard clock.now < deadline, !Task.isCancelled else { return false }
                                if await Self.cleanupRunIsActive(sessionID: id) {
                                    becameActive.insert(id)
                                    return false
                                }
                                guard await (try? data.ownedSubagentHeader(sessionID: id, ownerID: ownerID, workspace: workspace)) != nil
                                else { return false }
                            }
                            return await authority()
                        },
                        isAuthorized: {
                            guard clock.now < deadline, !Task.isCancelled, callerBindingIsCurrent() else { return false }
                            becameActive.formUnion(group.filter {
                                Self.cleanupLocallyActive($0, workspaceID: workspaceID, carrier: frozenCarriers[$0], windows: visibleWindows)
                            })
                            return becameActive.isEmpty
                                && group.allSatisfy { !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: $0) }
                                && liveProof(group)
                        }
                    )
                    if outcome.archived.isEmpty, outcome.failures.isEmpty {
                        if clock.now >= deadline || Task.isCancelled {
                            stoppedEarly = true
                            break archiveWindows
                        }
                        // No stash committed. Remove the busy rows and retry only their idle peers.
                        if !becameActive.isEmpty {
                            active += becameActive.count
                            attempted += becameActive.count
                            pending.subtract(becameActive)
                            continue
                        }
                    }
                    archived += outcome.archived.count
                    attempted += group.count
                    let unresolved = group.subtracting(outcome.archived)
                    failed.formUnion(unresolved)
                    if !unresolved.isEmpty { break archiveWindows }
                    break
                }
            }
            if let id = deferredHeaderFailure, failed.isEmpty, attempted == verified.count {
                if clock.now >= deadline || Task.isCancelled {
                    stoppedEarly = true
                } else if !stoppedEarly {
                    failed.insert(id)
                    attempted += 1
                }
            }
        }
        if !stoppedEarly, failed.isEmpty, attempted == eligible.count, let id = proposed.dropFirst(eligible.count).first {
            if clock.now >= deadline || Task.isCancelled {
                stoppedEarly = true
            } else {
                failed.insert(id)
                attempted += 1
            }
        }
        var receipt: [String: Value] = [
            "deleted_count": .int(deleted), "archived_count": .int(archived), "skipped_active_count": .int(active),
            "already_archived_count": .int(stashed), "no_tab_count": .int(noTab), "failed_count": .int(failed.count),
            "remaining_count": .int(actionable.count - attempted)
        ]
        if stoppedEarly { receipt["stopped_early"] = .bool(true) }
        return .object(receipt)
    }

    func executeListAgents(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        let availability = targetWindow.apiSettingsViewModel.agentModeAvailabilityContext
        let workspaceID = targetWindow.workspaceManager.activeWorkspace?.id
        let openCodeWorkspacePath = targetWindow.workspaceManager.activeWorkspace?.repoPaths.first
        let rolesOnly = try Self.parseBool(args["roles_only"], name: "roles_only", defaultValue: false)
        return try await Self.listAgents(
            availability: availability, workspaceID: workspaceID, openCodeWorkspacePath: openCodeWorkspacePath,
            rolesOnly: rolesOnly, restrictedDiscovery: restrictDiscoveryToRoleLabels(workspaceID),
            openCodeOneShotObservationProvider: openCodeOneShotObservationProvider
        )
    }

    static func listAgents(
        availability: AgentModelCatalog.AvailabilityContext, workspaceID: UUID?, openCodeWorkspacePath: String?,
        rolesOnly: Bool, restrictedDiscovery: Bool,
        openCodeOneShotObservationProvider: @escaping AgentMCPModelParameterSupport.OneShotObservationProvider = AgentMCPModelParameterSupport.liveOneShotObservationProvider
    ) async throws -> Value {
        let omitAgentCatalog = rolesOnly || restrictedDiscovery
        // Demand-scoped OpenCode enrichment is expensive: each uncached entry can drive a
        // serialized disposable-controller probe. Restrict OpenCode enrichment to the
        // advertised current/default model and dedupe canonical models so one enumeration
        // performs at most one probe. Cursor is synchronous and cheap.
        var probedOpenCodeCanonicals = Set<String>()
        let openCodeCurrentModelRaw: String? = await OpenCodeACPModelPollingService.shared
            .latestSnapshot()?.models.currentModelRaw
        let openCodeEnrichmentTargetRaw = openCodeCurrentModelRaw
            ?? AgentModelCatalog.discoveryAgents(availability: availability)
            .first(where: { $0.agent.acpProviderID == .openCode })?.defaults.modelRaw
        /// Returns whether an OpenCode enumeration for `agent`/`modelRaw` should acquire
        /// metadata now: deduped per canonical model, and targeted at the advertised
        /// current/default model only so list_agents never starts N serialized controllers.
        func shouldEnrichOpenCodeModel(agent: AgentProviderKind, modelRaw: String) -> Bool {
            guard agent.acpProviderID == .openCode else { return true }
            let canonical = ACPModelParameterIdentity.canonicalBaseModelRaw(modelRaw, providerID: .openCode)
            guard !probedOpenCodeCanonicals.contains(canonical) else { return false }
            guard let openCodeEnrichmentTargetRaw,
                  ACPModelParameterIdentity.canonicalBaseModelRaw(openCodeEnrichmentTargetRaw, providerID: .openCode) == canonical
            else { return false }
            probedOpenCodeCanonicals.insert(canonical)
            return true
        }
        var agents: [Value] = []
        for entry in omitAgentCatalog ? [] : AgentModelCatalog.discoveryAgents(availability: availability) {
            // Flatten all models — each start target becomes its own entry.
            //
            // Role-label mappings (explore/engineer/pair/design) are the sole
            // responsibility of the top-level `task_labels` array. Per-agent
            // model entries intentionally omit suitability/role-like tags to
            // prevent clients from inferring role mappings from explicit
            // compound model_id targets.
            var modelObjects: [Value] = []
            for model in entry.models {
                if model.hasMultipleTargets {
                    for target in model.startTargets {
                        var obj: [String: Value] = [
                            "model_id": .string(target.selectionID.rawValue),
                            "name": .string(target.name)
                        ]
                        if let effort = target.reasoningEffort {
                            obj["reasoning_effort"] = .string(effort.rawValue)
                        }
                        if entry.agent.acpProviderID != nil,
                           shouldEnrichOpenCodeModel(agent: entry.agent, modelRaw: target.modelRaw)
                        {
                            // Discovery failure is already reduced to empty inside
                            // `definitions`; a throwing `try await` here preserves the
                            // cancellation the support layer now correctly rethrows.
                            let parameters = try await AgentMCPModelParameterSupport.definitionValues(
                                agent: entry.agent,
                                modelRaw: target.modelRaw,
                                workspacePath: openCodeWorkspacePath,
                                oneShot: openCodeOneShotObservationProvider
                            )
                            if !parameters.isEmpty {
                                obj["model_parameters"] = .array(parameters)
                            }
                        }
                        modelObjects.append(.object(obj))
                    }
                } else {
                    var obj: [String: Value] = [
                        "name": .string(model.name)
                    ]
                    if let modelID = model.modelID {
                        obj["model_id"] = .string(modelID)
                    }
                    if entry.agent.acpProviderID != nil,
                       shouldEnrichOpenCodeModel(agent: entry.agent, modelRaw: model.id)
                    {
                        let parameters = try await AgentMCPModelParameterSupport.definitionValues(
                            agent: entry.agent,
                            modelRaw: model.id,
                            workspacePath: openCodeWorkspacePath,
                            oneShot: openCodeOneShotObservationProvider
                        )
                        if !parameters.isEmpty {
                            obj["model_parameters"] = .array(parameters)
                        }
                    }
                    modelObjects.append(.object(obj))
                }
            }

            var agentObj: [String: Value] = [
                "name": .string(entry.agent.displayName),
                "available": .bool(entry.available),
                "capabilities": .array(entry.capabilities.map(Value.string)),
                "models": .array(modelObjects)
            ]
            if let selID = entry.defaults.selectionID {
                agentObj["default_model_id"] = .string(selID.rawValue)
            }
            agents.append(.object(agentObj))
        }
        // Build task labels with effective workspace/global role defaults. These remain
        // visible even when restricted discovery hides the extra per-agent
        // catalog, because callers need to understand which concrete model each
        // role label resolves to.
        let taskLabelEntries = MCPAgentRoleDefaultsService.resolutions(availability: availability, workspaceID: workspaceID).map { res -> Value in
            let recommendedID = AgentModelSelectionID(
                agentRaw: res.recommended.agent.rawValue,
                modelRaw: res.recommended.modelRaw
            )
            let object: [String: Value] = [
                "label": .string(res.roleLabel),
                "description": .string(res.roleDescription),
                "model_id": .string(res.selectionID.rawValue),
                "name": .string(res.effectiveDisplayName),
                "recommended_model_id": .string(recommendedID.rawValue),
                "recommended_name": .string(res.recommendedDisplayName),
                "has_custom_override": .bool(res.hasCustomOverride),
                "override_unavailable": .bool(res.overrideUnavailable)
            ]
            return .object(object)
        }

        var result: [String: Value] = [
            "task_labels": .array(taskLabelEntries)
        ]
        if !omitAgentCatalog {
            result["agents"] = .array(agents)
        }
        return .object(result)
    }

    func executeListSessions(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.list_sessions.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        let caller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        let discoveryScope = DomainAgentSessionOperationAuthorizer.discoveryScope(for: caller)
        if discoveryScope == .none {
            return .object([
                "sessions": .array([]),
                "scope": .string("unresolved_caller"),
                "note": .string("Caller routing is unresolved; no sessions can be listed. This does not mean the workspace is empty.")
            ])
        }
        let indexStore = agentModeVM.sessionIndexStore
        let owner = indexStore.sessionIndexOwner
        let latestOwner = indexStore.latestSessionIndexOwner
        func checkOwner() throws {
            guard !targetWindow.isClosing, try requireTargetWindow() === targetWindow,
                  targetWindow.workspaceManager.activeWorkspace?.id == workspace.id,
                  indexStore.sessionIndexOwner == owner, indexStore.latestSessionIndexOwner == latestOwner
            else {
                throw MCPError.invalidParams("Session discovery context changed while reading; retry the request.")
            }
        }
        try checkOwner()
        let limit = max(1, args["limit"]?.intValue ?? 100)

        let persisted = try await AgentSessionDataService.shared.listAgentSessionsMeta(for: workspace)
        #if DEBUG
            await testAfterListMetadata?()
        #endif
        try Task.checkCancellation()
        let currentCaller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        try checkOwner()
        guard currentCaller == caller else {
            throw MCPError.invalidParams("Session discovery caller changed while reading; retry the request.")
        }
        // Everything below is synchronous: captured metadata cannot be mixed with another
        // activation's live/index rows or disclosed after the requesting caller changed.
        var entriesByID: [UUID: [String: Value]] = [:]
        for meta in persisted {
            entriesByID[meta.id] = Self.summary(meta)
        }

        for entry in agentModeVM.sessionIndex.values {
            entriesByID[entry.id] = AgentManageSessionSummary.object(
                sessionID: entry.id,
                name: entry.name,
                lastModified: entry.savedAt,
                itemCount: entry.itemCount,
                agentRaw: entry.agentKindRaw,
                modelRaw: entry.agentModelRaw,
                stateRaw: entry.lastRunStateRaw,
                isLive: agentModeVM.sessions[entry.tabID] != nil,
                parentSessionID: entry.parentSessionID ?? entriesByID[entry.id]?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                isMCPOriginated: entry.isMCPOriginated,
                modelParameterSelections: entry.acpModelParameterSelections
            )
        }

        for session in agentModeVM.sessions.values {
            guard let activeSessionID = session.activeAgentSessionID else { continue }
            let tabName = targetWindow.workspaceManager.composeTab(with: session.tabID)?.name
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

        // Overlay live sessions owned by detached-retained canonical hosts for this workspace.
        for host in AgentSessionRuntimeStore.shared.retainedExecutionHosts {
            guard host.scope !== agentModeVM.runtimeSessionStore,
                  host.route.identity.kind == .independent,
                  !host.route.isClosing,
                  !host.scope.isRetiring,
                  let activation = host.workspaceActivation,
                  activation.isCurrent,
                  activation.key.owner.workspaceID == workspace.id,
                  activation.owns(scope: host.scope, route: host.route),
                  !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { continue }
            for session in host.scope.sessions.values {
                guard let activeSessionID = session.activeAgentSessionID,
                      entriesByID[activeSessionID]?["is_live"]?.boolValue != true,
                      case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                          workspaceID: workspace.id, sessionID: activeSessionID
                      ),
                      writer.scope === host.scope,
                      writer.session === session
                else { continue }
                entriesByID[activeSessionID] = Self.summary(
                    writer, savedParentID: entriesByID[activeSessionID]?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
                )
            }
        }

        // Agent-origin discovery is filtered to the caller's direct children so an unrelated sibling
        // cannot be enumerated before a target operation is attempted. An Agent Mode run whose
        // routing did not resolve exactly sees nothing rather than everything.
        let scoped: [[String: Value]] = switch discoveryScope {
        case .unrestricted:
            Array(entriesByID.values)
        case let .directChildren(parentID):
            entriesByID.values.filter { object in
                object["parent_session_id"]?.stringValue == parentID.uuidString
            }
        case .none:
            []
        }

        let filtered = Self.matching(scoped, args: args)

        var result: [String: Value] = [
            "sessions": .array(Array(filtered.prefix(limit)).map(Value.object))
        ]
        switch discoveryScope {
        case .unrestricted:
            break // Preserve the external administrative result shape.
        case .directChildren:
            result["scope"] = .string("spawned_by_caller")
            result["workspace_id"] = .string(workspace.id.uuidString)
            result["returned_count"] = .int(min(filtered.count, limit))
            result["matching_child_count"] = .int(filtered.count)
            result["truncated"] = .bool(filtered.count > limit)
            result["note"] = .string(
                "These are matching direct child sessions only, not a workspace inventory; zero children does not mean this workspace is empty. "
                    + OverseerAuthorizationEngine.current.childListingGuidance(workspaceID: workspace.id)
                    + "Tool discovery grants no authority."
            )
        case .none:
            result["scope"] = .string("unresolved_caller")
            result["note"] = .string("Caller routing is unresolved; no sessions can be listed. This does not mean the workspace is empty.")
        }
        return AgentInspectionPresence.project(.object(result))
    }

    /// Sidebar pin state is workspace-wide UI state, not a child-session control capability.
    /// A model-run connection cannot mutate or enumerate another user's pinned rows.
    func requireAdministrativePinCaller(targetWindow: WindowState) async throws {
        let metadata = await captureRequestMetadata()
        guard await operationCaller(metadata: metadata, targetWindow: targetWindow) == .administrativePrincipal else {
            throw MCPError.invalidParams("Session pin management requires an external administrative MCP connection.")
        }
    }

    private func pinnedChats(in tabs: [ComposeTabState], of targetWindow: WindowState) -> [PinnedChat] {
        Self.pinnedChats(targetWindow.agentModeViewModel.sidebarSessions(for: tabs))
    }

    func executeListPinnedSessions() async throws -> Value {
        let targetWindow = try requireTargetWindow()
        try await requireAdministrativePinCaller(targetWindow: targetWindow)
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.list_pinned_sessions.")
        }
        return Self.pinnedReply(
            pinnedChats(in: workspace.composeTabs, of: targetWindow), in: workspace.id, tabs: workspace.composeTabs
        )
    }

    func executeSetSessionPin(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        try await requireAdministrativePinCaller(targetWindow: targetWindow)
        let reference = try requireNonEmptyString(args["session_id"], name: "session_id")
        guard let sessionID = UUID(uuidString: reference),
              let workspace = targetWindow.workspaceManager.activeWorkspace,
              let row = targetWindow.agentModeViewModel.sidebarSessions(for: workspace.composeTabs)
              .first(where: { $0.sessionID == sessionID })
        else {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }
        guard let requested = args["pinned"] else {
            throw MCPError.invalidParams("pinned is required.")
        }
        let pinned = try Self.parseBool(requested, name: "pinned", defaultValue: false)
        let report = targetWindow.promptManager.setComposeTabsPinned(
            pinned,
            for: [row.tabID],
            isMutationContextCurrent: { targetWindow.workspaceManager.activeWorkspaceID == workspace.id }
        )
        guard !report.contextRejected else {
            throw MCPError.invalidParams("The active workspace or session changed before pinning.")
        }
        return .object([
            "session_id": .string(sessionID.uuidString),
            "pinned": .bool(pinned),
            "changed": .bool(!report.updatedTabIDs.isEmpty)
        ])
    }

    /// Full-list compare-and-swap prevents a second MCP writer from silently displacing pins.
    /// All validation and the workspace mutation run on the MainActor without suspension.
    func executeReorderPinnedSessions(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        try await requireAdministrativePinCaller(targetWindow: targetWindow)
        let request = try PinOrderRequest(args)
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.reorder_pinned_sessions.")
        }
        let orderedTabIDs = try request.tabs(in: workspace.composeTabs) { pinnedChats(in: $0, of: targetWindow) }
        guard targetWindow.promptManager.setPinnedComposeTabOrder(orderedTabIDs, workspaceID: workspace.id) else {
            throw MCPError.invalidParams("The active workspace or pinned sessions changed before reordering.")
        }
        return request.reply(workspace.id)
    }

    func executeGetLog(args: [String: Value]) async throws -> Value {
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.get_log.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        // Authorize *before* touching the target. `resolveTranscript` hydrates a live session or
        // loads its full persisted transcript, so running it first performs target-side work — and
        // surfaces target-specific errors — on behalf of a caller that may be about to be denied.
        try await authorizeSessionReference(
            operation: .manageGetLog,
            reference: sessionReference,
            metadata: metadata,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        let chat = try await resolveTranscript(
            reference: sessionReference,
            workspace: workspace,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM
        )
        return Self.logReply(chat, args: args)
    }

    func executeExtractHandoff(args: [String: Value]) async throws -> Value {
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.extract_handoff.")
        }

        let request = try HandoffRequest(args)
        let agentModeVM = targetWindow.agentModeViewModel
        // Authorize *before* touching the target, for the same reason as `get_log`:
        // `resolveTranscript` hydrates a live session or loads its full persisted transcript.
        try await authorizeSessionReference(
            operation: .manageExtractHandoff,
            reference: sessionReference,
            metadata: metadata,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        let chat = try await resolveTranscript(
            reference: sessionReference,
            workspace: workspace,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM
        )
        return try await Self.handoffReply(chat, request) { @MainActor sourceTabID in
            guard agentModeVM.currentTabID == sourceTabID else {
                throw MCPError.invalidParams("include_file_contents requires the live source session's tab to be the active tab so the current file selection can be snapshotted reliably.")
            }
            return await agentModeVM.buildCurrentTabHandoffFileContentsBlock(tokenCap: 60000)
        }
    }
}
