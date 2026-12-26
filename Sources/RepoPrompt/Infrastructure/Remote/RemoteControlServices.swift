import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol

// MARK: - Typed remote service boundary

/// A sanitized, immutable workspace record used by remote projections. The
/// adapter deliberately exposes only a repository-root summary, never a raw
/// filesystem path.
struct RemoteWorkspaceRecord: Equatable {
    let workspaceID: UUID
    let name: String
    let repositoryRootSummary: String?
    let isOpen: Bool
    let activeSessionIDs: [UUID]
    let lastActivityAt: Date?
    var supportsPresentationControl = false
}

struct RemoteSessionRecord: Equatable {
    let sessionID: UUID
    let workspaceID: UUID
    let composeTabID: UUID?
    let parentSessionID: UUID?
    let sessionName: String?
    let workflow: String?
    let workflowID: String?
    let runStartedAt: Date?
    let transcriptRevision: UInt64?
    let agent: String?
    let model: String?
    let reasoningEffort: String?
    let configurationControls: RemoteSessionConfigurationControls?
    let runState: RemoteRunState
    let lifecycleStage: String?
    let latestMeaningfulActivity: String?
    let pendingInteraction: RemoteInteractionSummary?
    let worktreeSummary: String?
    let mergeAttention: String?
    let failureSummary: String?
    let lastUpdatedAt: Date
    let isLive: Bool

    init(
        sessionID: UUID,
        workspaceID: UUID,
        composeTabID: UUID?,
        parentSessionID: UUID?,
        sessionName: String?,
        workflow: String?,
        agent: String?,
        model: String?,
        reasoningEffort: String?,
        runState: RemoteRunState,
        lifecycleStage: String?,
        latestMeaningfulActivity: String?,
        pendingInteraction: RemoteInteractionSummary?,
        worktreeSummary: String?,
        mergeAttention: String?,
        failureSummary: String?,
        lastUpdatedAt: Date,
        isLive: Bool,
        workflowID: String? = nil,
        runStartedAt: Date? = nil,
        transcriptRevision: UInt64? = nil,
        configurationControls: RemoteSessionConfigurationControls? = nil
    ) {
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.parentSessionID = parentSessionID
        self.sessionName = sessionName
        self.workflow = workflow
        self.workflowID = workflowID
        self.runStartedAt = runStartedAt
        self.transcriptRevision = transcriptRevision
        self.agent = agent
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.configurationControls = configurationControls
        self.runState = runState
        self.lifecycleStage = lifecycleStage
        self.latestMeaningfulActivity = latestMeaningfulActivity
        self.pendingInteraction = pendingInteraction
        self.worktreeSummary = worktreeSummary
        self.mergeAttention = mergeAttention
        self.failureSummary = failureSummary
        self.lastUpdatedAt = lastUpdatedAt
        self.isLive = isLive
    }
}

struct RemoteCatalogRecord: Equatable {
    let workflows: [RemoteWorkflowDescriptor]
    let agents: [RemoteAgentDescriptor]
    let metadata: RemoteCatalogMetadata?

    init(
        workflows: [RemoteWorkflowDescriptor],
        agents: [RemoteAgentDescriptor],
        metadata: RemoteCatalogMetadata? = nil
    ) {
        self.workflows = workflows
        self.agents = agents
        self.metadata = metadata
    }

    static let empty = Self(workflows: [], agents: [])
}

@MainActor
protocol WorkspaceCatalogService: AnyObject {
    func allSavedWorkspaces() async -> [RemoteWorkspaceRecord]
}

@MainActor
protocol WorkspaceActivationService: AnyObject {
    func activate(workspaceID: UUID) async -> Result<RemoteWorkspaceActivationResult, RemoteWorkspaceActivationError>
}

struct RemoteWorkspaceActivationResult: Equatable {
    let workspaceID: UUID
    let composeTabID: UUID?
    let windowID: Int?
    let reusedExistingWindow: Bool
}

enum RemoteWorkspaceActivationError: Error, Equatable {
    case invalidWorkspaceID
    case workspaceNotFound
    case activationBlocked(String)
}

@MainActor
protocol SessionQueryService: AnyObject {
    func remoteSessions() async -> [RemoteSessionRecord]
    func bootstrapRemoteSessions() async -> [RemoteSessionRecord]
}

extension SessionQueryService {
    func bootstrapRemoteSessions() async -> [RemoteSessionRecord] {
        let sessions = await remoteSessions()
        let parents = sessions.reduce(into: [UUID: UUID]()) { result, session in
            result[session.sessionID] = session.parentSessionID
        }
        let roots = Set(sessions.filter(\.isLive).map(\.sessionID))
        let related = RemoteBootstrapSessionGraph.relatedIDs(liveIDs: roots, parentByChild: parents)
        return sessions.filter { related.contains($0.sessionID) }
    }
}

@MainActor
protocol WorkflowCatalogService: AnyObject {
    func remoteCatalog() async -> RemoteCatalogRecord
}

@MainActor
protocol RemoteStateProjectionService: AnyObject {
    func snapshot() async -> RemoteSnapshot
}

/// The only production-facing composition point needed by the gateway. It
/// projects authoritative desktop services into the shared wire DTOs and keeps
/// all path/window/provider implementation details out of the protocol layer.
@MainActor
final class RemoteSnapshotBuilder {
    private let workspaceCatalog: any WorkspaceCatalogService
    private let sessionQuery: any SessionQueryService
    private let workflowCatalog: any WorkflowCatalogService

    init(
        workspaceCatalog: any WorkspaceCatalogService,
        sessionQuery: any SessionQueryService,
        workflowCatalog: any WorkflowCatalogService
    ) {
        self.workspaceCatalog = workspaceCatalog
        self.sessionQuery = sessionQuery
        self.workflowCatalog = workflowCatalog
    }

    func build(
        desktop: RemoteDesktopSummary,
        connection: RemoteConnectionSummary,
        authorization: RemoteAuthorizationState,
        eventCursor: UInt64 = 0,
        transcriptRevisionEpoch: UUID? = nil,
        bootstrap: Bool = false
    ) async -> RemoteSnapshot {
        let workspaces = await workspaceCatalog.allSavedWorkspaces()
            .map {
                RemoteWorkspaceSummary(
                    workspaceID: $0.workspaceID.uuidString,
                    name: $0.name,
                    repositoryRootSummary: $0.repositoryRootSummary,
                    isOpen: $0.isOpen,
                    activeSessionIDs: $0.activeSessionIDs,
                    lastActivityAt: $0.lastActivityAt,
                    supportsPresentationControl: $0.supportsPresentationControl
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let records = if bootstrap {
            await sessionQuery.bootstrapRemoteSessions()
        } else {
            await sessionQuery.remoteSessions()
        }
        let projectedIDs = Set(records.map(\.sessionID))
        let childIDsByParent = records.reduce(into: [UUID: [UUID]]()) { result, record in
            guard let parent = record.parentSessionID else { return }
            result[parent, default: []].append(record.sessionID)
        }
        let sessions = records.map {
            RemoteSessionSummary(
                sessionID: $0.sessionID,
                workspaceID: $0.workspaceID.uuidString,
                composeTabID: $0.composeTabID,
                parentSessionID: $0.parentSessionID.flatMap { parentID in
                    !bootstrap || projectedIDs.contains(parentID) ? parentID : nil
                },
                sessionName: $0.sessionName,
                workflow: $0.workflow,
                workflowID: $0.workflowID,
                runStartedAt: $0.runStartedAt,
                transcriptRevision: $0.transcriptRevision,
                agent: $0.agent,
                model: $0.model,
                reasoningEffort: $0.reasoningEffort,
                configurationControls: $0.configurationControls,
                runState: $0.runState,
                lifecycleStage: $0.lifecycleStage,
                latestMeaningfulActivity: $0.latestMeaningfulActivity,
                pendingInteraction: $0.pendingInteraction,
                childSessionIDs: childIDsByParent[$0.sessionID, default: []].sorted { $0.uuidString < $1.uuidString },
                worktreeSummary: $0.worktreeSummary,
                mergeAttention: $0.mergeAttention,
                failureSummary: $0.failureSummary,
                lastUpdatedAt: $0.lastUpdatedAt,
                isLive: $0.isLive
            )
        }
        .sorted { $0.lastUpdatedAt > $1.lastUpdatedAt }

        let attentionItems = sessions.compactMap { session -> RemoteAttentionItem? in
            guard let interaction = session.pendingInteraction else {
                switch session.runState {
                case .failed:
                    return RemoteAttentionItem(id: session.sessionID, kind: .failed, sessionID: session.sessionID, title: "Agent failed", sanitizedPreview: session.failureSummary)
                case .completed:
                    return RemoteAttentionItem(id: session.sessionID, kind: .completed, sessionID: session.sessionID, title: "Agent completed")
                default:
                    return nil
                }
            }
            let kind: RemoteAttentionKind = interaction.kind == .approval ? .approvalRequired : .agentNeedsInput
            return RemoteAttentionItem(
                id: UUID(uuidString: interaction.id) ?? session.sessionID,
                kind: kind,
                sessionID: session.sessionID,
                title: interaction.title ?? (kind == .approvalRequired ? "Approval required" : "Agent needs you"),
                sanitizedPreview: interaction.prompt
            )
        }

        let catalog = await workflowCatalog.remoteCatalog()
        return RemoteSnapshot(
            desktop: desktop,
            connection: connection,
            authorization: authorization,
            workspaces: workspaces,
            sessions: sessions,
            attentionItems: attentionItems,
            workflowCatalog: catalog.workflows,
            agentCatalog: catalog.agents,
            agentCatalogMetadata: catalog.metadata,
            eventCursor: eventCursor,
            transcriptRevisionEpoch: transcriptRevisionEpoch
        )
    }
}

// MARK: - Detached canonical host resolution for Remote surfaces

/// The runtime store proves the one writer. Agreeing windows only show its tab again, so they are
/// not a conflict. Contradicting claims are.
@MainActor
enum RemoteDetachedCanonicalHostResolver {
    struct ResolvedWriter {
        let writer: AgentSessionRuntimeStore.Writer
        let host: AgentSessionRuntimeHost
        let session: AgentTabSession
        let sessionID: UUID
        let workspaceID: UUID
        let tabID: UUID
        let parentSessionID: UUID?
        let lastActivityAt: Date
        let activeAgentRunStartedAt: Date?
        let ownerIdentity: ObjectIdentifier
        let resolvedDisplayName: String
        let modelAvailability: AgentModelCatalog.AvailabilityContext
        let oversightWorkspaceName: String?
        let oversightPrimaryRoot: String?
        let workspaceMetadataIsEphemeral: Bool
        let workspaceMetadataName: String?
        let workspaceMetadataPrimaryRoot: String?
        let workspaceMetadataLastUsed: Date?
        let workspaceMetadataSupportsPresentation: Bool
    }

    enum LookupResult {
        case found(ResolvedWriter)
        case conflicting
        case absent
    }

    static func activeWindows(from windows: [WindowState]?) -> [WindowState] {
        (windows ?? WindowStatesManager.shared.allWindows).filter { !$0.isClosing }
    }

    static func resolvedWriters(windows: [WindowState]? = nil) async -> [ResolvedWriter] {
        let candidates = await AgentSessionRuntimeStore.shared.w25ResolveDetachedWriters()
        guard !candidates.isEmpty else { return [] }
        let openWindows = activeWindows(from: windows)
        guard !openWindows.isEmpty else { return candidates }
        let census = await AgentSessionCarrierResolver.capture(
            windows: openWindows,
            sessionIDs: Set(candidates.map(\.sessionID))
        )
        return candidates.filter { candidate in
            !census.ambiguousSessionIDs.contains(candidate.sessionID)
                && census.affectedWorkspaceIDs(for: candidate.sessionID).allSatisfy { $0 == candidate.workspaceID }
        }
    }

    static func resolveWriter(
        sessionID: UUID,
        expectedWorkspaceID: UUID? = nil,
        windows: [WindowState]? = nil
    ) async -> LookupResult {
        switch await AgentSessionRuntimeStore.shared.w25ResolveDetachedWriter(
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID
        ) {
        case .conflicting:
            return .conflicting
        case .absent:
            return .absent
        case let .found(resolved):
            let openWindows = activeWindows(from: windows)
            if !openWindows.isEmpty {
                let census = await AgentSessionCarrierResolver.capture(
                    windows: openWindows,
                    sessionIDs: [sessionID]
                )
                guard !census.ambiguousSessionIDs.contains(sessionID),
                      census.affectedWorkspaceIDs(for: sessionID).allSatisfy({ $0 == resolved.workspaceID })
                else { return .conflicting }
            }
            return .found(resolved)
        }
    }

    static func hasDetachedHosts(windows: [WindowState]? = nil) async -> Bool {
        await !resolvedWriters(windows: windows).isEmpty
    }

    nonisolated static func displayName(for resolved: ResolvedWriter, fallback: String? = nil) -> String {
        let candidate = resolved.resolvedDisplayName
        if candidate != "Agent Session" {
            return candidate
        }
        if let fallback, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallback
        }
        return candidate
    }

    /// Includes raw mutations while the canonical transcript refresh is pending.
    /// The source items cover only the working suffix of a compacted transcript.
    static func currentLiveTranscriptState(
        for session: AgentTabSession
    ) async -> (transcript: AgentTranscript, mutationRevision: UInt64) {
        await AgentSessionRuntimeHost.w25CurrentLiveTranscriptState(for: session)
    }
}

// MARK: - Existing desktop state adapters

@MainActor
final class WorkspaceManagerRemoteCatalogService: WorkspaceCatalogService {
    private let windows: [WindowState]

    init(windows: [WindowState]) {
        self.windows = windows
    }

    func allSavedWorkspaces() async -> [RemoteWorkspaceRecord] {
        let nonClosingWindows = windows.filter { !$0.isClosing }
        let openWorkspaceIDs = Set(nonClosingWindows.compactMap(\.workspaceManager.activeWorkspaceID))
        var records: [UUID: RemoteWorkspaceRecord] = [:]
        for manager in nonClosingWindows.map(\.workspaceManager) {
            for workspace in manager.workspaces where !workspace.isEphemeral {
                let current = RemoteWorkspaceRecord(
                    workspaceID: workspace.id,
                    name: workspace.name,
                    repositoryRootSummary: workspace.repoPaths.first
                        .map { URL(fileURLWithPath: $0).lastPathComponent },
                    isOpen: openWorkspaceIDs.contains(workspace.id),
                    activeSessionIDs: workspace.composeTabs.compactMap(\.activeAgentSessionID),
                    lastActivityAt: workspace.lastUsed,
                    supportsPresentationControl: RemoteWorkspacePresentationController.supportsControl(for: workspace)
                )
                if let existing = records[workspace.id] {
                    records[workspace.id] = RemoteWorkspaceRecord(
                        workspaceID: existing.workspaceID,
                        name: existing.name,
                        repositoryRootSummary: existing.repositoryRootSummary ?? current.repositoryRootSummary,
                        isOpen: existing.isOpen || current.isOpen,
                        activeSessionIDs: Array(Set(existing.activeSessionIDs + current.activeSessionIDs))
                            .sorted { $0.uuidString < $1.uuidString },
                        lastActivityAt: max(existing.lastActivityAt ?? .distantPast, current.lastActivityAt ?? .distantPast),
                        supportsPresentationControl: existing.supportsPresentationControl && current.supportsPresentationControl
                    )
                } else {
                    records[workspace.id] = current
                }
            }
        }
        let detachedWriters = await RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: nonClosingWindows)
        let detachedByWorkspace = Dictionary(
            grouping: detachedWriters,
            by: \.workspaceID
        )
        for (workspaceID, writers) in detachedByWorkspace {
            guard let first = writers.first,
                  let metadataName = first.workspaceMetadataName,
                  !first.workspaceMetadataIsEphemeral
            else { continue }
            let detachedSessionIDs = writers.map(\.sessionID)
            let detachedActivity = writers
                .map { max($0.lastActivityAt, $0.activeAgentRunStartedAt ?? .distantPast) }
                .max()
            if let existing = records[workspaceID] {
                records[workspaceID] = RemoteWorkspaceRecord(
                    workspaceID: existing.workspaceID,
                    name: existing.name,
                    repositoryRootSummary: existing.repositoryRootSummary,
                    isOpen: existing.isOpen,
                    activeSessionIDs: Array(Set(existing.activeSessionIDs + detachedSessionIDs))
                        .sorted { $0.uuidString < $1.uuidString },
                    lastActivityAt: max(existing.lastActivityAt ?? .distantPast, detachedActivity ?? .distantPast),
                    supportsPresentationControl: existing.supportsPresentationControl
                )
            } else {
                let name = first.oversightWorkspaceName ?? metadataName
                let primaryRoot = first.oversightPrimaryRoot ?? first.workspaceMetadataPrimaryRoot
                let rootSummary = primaryRoot.map { URL(fileURLWithPath: $0).lastPathComponent }
                let supportsPresentation = !nonClosingWindows.isEmpty && first.workspaceMetadataSupportsPresentation
                records[workspaceID] = RemoteWorkspaceRecord(
                    workspaceID: workspaceID,
                    name: name,
                    repositoryRootSummary: rootSummary,
                    isOpen: false,
                    activeSessionIDs: detachedSessionIDs.sorted { $0.uuidString < $1.uuidString },
                    lastActivityAt: max(first.workspaceMetadataLastUsed ?? .distantPast, detachedActivity ?? .distantPast),
                    supportsPresentationControl: supportsPresentation
                )
            }
        }
        return Array(records.values)
    }
}

@MainActor
final class WorkspaceManagerRemoteActivationService: WorkspaceActivationService {
    private weak var manager: WorkspaceManagerViewModel?

    init(manager: WorkspaceManagerViewModel) {
        self.manager = manager
    }

    func activate(workspaceID: UUID) async -> Result<RemoteWorkspaceActivationResult, RemoteWorkspaceActivationError> {
        guard let manager, let workspace = manager.workspace(withID: workspaceID) else {
            return .failure(.workspaceNotFound)
        }

        let windows = manager.windowOpenCoordinator
        guard await windows?.beginWorkspaceOpen(workspaceID) != false else { return .failure(.activationBlocked("Opening was cancelled.")) }
        defer { windows?.workspaceNavigation.end(workspaceID) }
        let existingWindow = windows?.findWindowState(showing: workspaceID)
        if let existingWindow {
            guard existingWindow.isSettledShowingWorkspace(workspaceID) else { return .failure(.activationBlocked("Workspace is changing.")) }
        } else {
            let result = await manager.switchWorkspace(to: workspace, saveState: true, reason: "remote")
            guard result.didSwitch || manager.activeWorkspaceID == workspaceID else {
                return .failure(.activationBlocked(result.message ?? "Workspace activation was blocked."))
            }
        }
        let destination = existingWindow?.workspaceManager.activeWorkspace ?? workspace

        return .success(
            RemoteWorkspaceActivationResult(
                workspaceID: workspaceID,
                composeTabID: destination.activeComposeTabID ?? destination.composeTabs.first?.id,
                windowID: existingWindow?.windowID,
                reusedExistingWindow: existingWindow != nil
            )
        )
    }
}

/// Immutable value snapshot of live session state projected into `RemoteSessionRecord`.
/// Keeps Remote snapshot projection decoupled from live `AgentTabSession` references
/// and ready to read from `AgentSessionDirectory`.
struct RemoteLiveSessionSnapshot {
    let sessionID: UUID
    let tabID: UUID
    let workspaceID: UUID
    let ownerToken: RemoteTranscriptRevisionTracker.LiveOwnerToken
    let parentSessionID: UUID?
    let hasLoadedPersistedState: Bool
    let originWorkflowID: String?
    let originWorkflowDisplayName: String?
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let selectedReasoningEffortRaw: String?
    let selectedClaudeEffortRaw: String?
    let runState: AgentSessionRunState
    let runningStatusText: String?
    let waitingPrompt: String?
    let lastActivityAt: Date
    let activeAgentRunStartedAt: Date?
    let lastRunStartedAt: Date?
    let hasWorktreeBindings: Bool
    let hasActiveWorktreeMergeSummaries: Bool
    let pendingInteraction: RemoteInteractionSummary?
    let transcript: AgentTranscript
    let transcriptMutationRevision: UInt64
}

@MainActor
final class AgentModeRemoteSessionQueryService: SessionQueryService {
    private let contexts: [(agentMode: AgentModeViewModel, workspaceManager: WorkspaceManagerViewModel)]
    private let windows: [WindowState]?
    private let revisionTracker: RemoteTranscriptRevisionTracker?
    private let precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]?

    init(
        agentMode: AgentModeViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        windows: [WindowState]? = nil,
        revisionTracker: RemoteTranscriptRevisionTracker? = nil,
        precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) {
        contexts = [(agentMode, workspaceManager)]
        self.windows = windows
        self.revisionTracker = revisionTracker
        self.precomputedDiscoveryAgents = precomputedDiscoveryAgents
    }

    init(
        contexts: [(agentMode: AgentModeViewModel, workspaceManager: WorkspaceManagerViewModel)],
        windows: [WindowState]? = nil,
        revisionTracker: RemoteTranscriptRevisionTracker? = nil,
        precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) {
        self.contexts = contexts
        self.windows = windows
        self.revisionTracker = revisionTracker
        self.precomputedDiscoveryAgents = precomputedDiscoveryAgents
    }

    func remoteSessions() async -> [RemoteSessionRecord] {
        await remoteSessions(bootstrapIDs: nil)
    }

    func bootstrapRemoteSessions() async -> [RemoteSessionRecord] {
        let presentedLiveIDs = await AgentSessionRuntimeStore.shared.w25LiveSessionIDs(
            in: contexts.map(\.agentMode.runtimeSessionStore)
        )
        let detachedWriters = await RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        let liveIDs = presentedLiveIDs.union(detachedWriters.map(\.sessionID))
        guard !liveIDs.isEmpty else { return [] }
        var parents = contexts.reduce(into: [UUID: UUID]()) { result, context in
            for entry in context.agentMode.sessionIndex.values {
                if let parentID = entry.parentSessionID {
                    result[entry.id] = parentID
                }
            }
        }
        for detached in detachedWriters {
            if let parentID = detached.parentSessionID {
                parents[detached.sessionID] = parentID
            }
        }
        let related = RemoteBootstrapSessionGraph.relatedIDs(liveIDs: liveIDs, parentByChild: parents)
        return await remoteSessions(bootstrapIDs: related)
    }

    private func remoteSessions(bootstrapIDs: Set<UUID>?) async -> [RemoteSessionRecord] {
        var records: [UUID: RemoteSessionRecord] = [:]
        var sharedDiscoveryAgents = precomputedDiscoveryAgents
        var sharedDiscoveryLookups = sharedDiscoveryAgents.map(AgentModeViewModel.remoteDiscoveryModelLookups(from:))
        let sharedSourceAvailability = contexts.first?.agentMode.agentAvailabilityContext
        let sharedSourceAgents = contexts.first?.agentMode.availableAgents
        let sharedSourceCodexModels = contexts.first?.agentMode.codexDynamicModels
        for context in contexts {
            let workspaceID = context.agentMode.sessionIndexOwner?.workspaceID
                ?? context.workspaceManager.activeWorkspaceID
            guard let workspaceID else { continue }
            let index = context.agentMode.sessionIndex
            let entries = if let bootstrapIDs {
                index.values.filter { bootstrapIDs.contains($0.id) }
            } else {
                Array(index.values)
            }
            guard !entries.isEmpty else { continue }
            let expectedByTabID = Dictionary(
                entries.map { ($0.tabID, $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
            let liveSnapshotsByTabID = await context.agentMode.runtimeHost.w25RemoteLiveSessionSnapshots(
                workspaceID: workspaceID,
                expectedSessionIDsByTabID: expectedByTabID
            )
            let canReuseShared = context.agentMode.agentAvailabilityContext == sharedSourceAvailability
                && context.agentMode.availableAgents == sharedSourceAgents
                && context.agentMode.codexDynamicModels == sharedSourceCodexModels
            let discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
            let discoveryLookups: [AgentProviderKind: AgentModeViewModel.RemoteDiscoveryModelLookup]
            if canReuseShared, let existingAgents = sharedDiscoveryAgents, let existingLookups = sharedDiscoveryLookups {
                discoveryAgents = existingAgents
                discoveryLookups = existingLookups
            } else {
                let builtAgents = context.agentMode.remoteDiscoveryAgents()
                let builtLookups = AgentModeViewModel.remoteDiscoveryModelLookups(from: builtAgents)
                if canReuseShared {
                    sharedDiscoveryAgents = builtAgents
                    sharedDiscoveryLookups = builtLookups
                }
                discoveryAgents = builtAgents
                discoveryLookups = builtLookups
            }
            for entry in entries {
                let candidateSnapshot = liveSnapshotsByTabID[entry.tabID]
                let liveSnapshot = candidateSnapshot?.sessionID == entry.id ? candidateSnapshot : nil
                let runState = liveSnapshot.map { Self.mapRunState($0.runState) }
                    ?? Self.mapPersistedRunState(entry.lastRunStateRaw)
                let transcriptRevision: UInt64?
                if let liveSnapshot {
                    transcriptRevision = revisionTracker?.observeLive(
                        sessionID: entry.id,
                        transcript: liveSnapshot.transcript,
                        mutationRevision: liveSnapshot.transcriptMutationRevision,
                        ownerToken: liveSnapshot.ownerToken
                    )
                } else if let cached = revisionTracker?.cachedPersistedRevision(sessionID: entry.id, savedAt: entry.savedAt) {
                    transcriptRevision = cached
                } else if bootstrapIDs == nil, revisionTracker?.revision(for: entry.id) != nil,
                          case .absent = await RemoteDetachedCanonicalHostResolver.resolveWriter(sessionID: entry.id, windows: windows),
                          let workspace = context.workspaceManager.workspace(withID: workspaceID),
                          let persisted = try? await AgentSessionDataService.shared.loadAgentSession(id: entry.id, for: workspace),
                          case .absent = await RemoteDetachedCanonicalHostResolver.resolveWriter(sessionID: entry.id, windows: windows)
                {
                    // A detached live owner must not alternate between saved and live revisions.
                    transcriptRevision = revisionTracker?.observePersisted(
                        sessionID: entry.id, savedAt: entry.savedAt,
                        fingerprint: .persisted(transcript: persisted.transcript ?? .empty)
                    )
                } else {
                    transcriptRevision = nil
                }
                let selectionCapabilities: AgentSessionSelectionCapabilities? = if let liveSnapshot {
                    await context.agentMode.mcpSessionSelectionCapabilitiesAsync(
                        tabID: liveSnapshot.tabID,
                        sessionID: entry.id,
                        discoveryAgents: discoveryAgents,
                        discoveryLookups: discoveryLookups
                    )
                } else if bootstrapIDs == nil {
                    context.agentMode.mcpPersistedSessionSelectionCapabilities(
                        agentRaw: entry.agentKindRaw,
                        modelRaw: entry.agentModelRaw,
                        reasoningEffortRaw: entry.agentReasoningEffortRaw,
                        isMutable: Self.isConfigurationMutable(runState: runState),
                        discoveryAgents: discoveryAgents,
                        discoveryLookups: discoveryLookups
                    )
                } else {
                    nil
                }
                let activity: String? = switch runState {
                case .opening, .working: liveSnapshot?.runningStatusText
                case .waitingForInput: liveSnapshot?.waitingPrompt
                default: nil
                }
                let record = RemoteSessionRecord(
                    sessionID: entry.id,
                    workspaceID: workspaceID,
                    composeTabID: entry.tabID,
                    parentSessionID: entry.parentSessionID,
                    sessionName: entry.name,
                    workflow: liveSnapshot?.originWorkflowDisplayName ?? entry.originWorkflowDisplayName,
                    agent: liveSnapshot?.selectedAgent.rawValue ?? entry.agentKindRaw,
                    model: selectionCapabilities?.resolvedModelRaw ?? entry.agentModelRaw,
                    reasoningEffort: selectionCapabilities?.resolvedReasoningEffortRaw ?? entry.agentReasoningEffortRaw,
                    runState: runState,
                    lifecycleStage: liveSnapshot?.runState.rawValue,
                    latestMeaningfulActivity: activity,
                    pendingInteraction: liveSnapshot?.pendingInteraction,
                    worktreeSummary: entry.worktreeBindingSummaries.isEmpty ? nil : "Worktree configured",
                    mergeAttention: entry.activeWorktreeMergeSummaries.isEmpty ? nil : "Merge review available",
                    failureSummary: runState == .failed ? "Agent run failed" : nil,
                    lastUpdatedAt: max(entry.savedAt, liveSnapshot?.activeAgentRunStartedAt ?? .distantPast),
                    isLive: liveSnapshot != nil,
                    workflowID: liveSnapshot?.originWorkflowID ?? entry.originWorkflowID,
                    runStartedAt: liveSnapshot?.lastRunStartedAt ?? entry.lastRunStartedAt,
                    transcriptRevision: transcriptRevision,
                    configurationControls: selectionCapabilities.map(Self.remoteConfigurationControls)
                )
                if let existing = records[record.sessionID], existing.lastUpdatedAt >= record.lastUpdatedAt {
                    continue
                }
                records[record.sessionID] = record
            }
        }
        // Persisted reads above can suspend. Snapshot only current detached owners now.
        for detached in await RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows) {
            let sessionID = detached.sessionID
            if let bootstrapIDs, !bootstrapIDs.contains(sessionID) { continue }
            let liveSnapshot = await detached.host.w25RemoteLiveSessionSnapshot(
                for: detached.session,
                sessionID: sessionID,
                workspaceID: detached.workspaceID
            )
            let runState = Self.mapRunState(liveSnapshot.runState)
            let availability = detached.modelAvailability
            let discoveryAgents = await AgentModeViewModel.remoteDiscoveryAgents(
                availability: availability,
                codexCoordinator: detached.host.codexCoordinator
            )
            let selectionCapabilities = await AgentModeViewModel.remoteSessionSelectionCapabilities(
                for: detached.session,
                availability: availability,
                discoveryAgents: discoveryAgents
            )
            let transcriptRevision = revisionTracker?.observeLive(
                sessionID: sessionID,
                transcript: liveSnapshot.transcript,
                mutationRevision: liveSnapshot.transcriptMutationRevision,
                ownerToken: liveSnapshot.ownerToken
            )
            let activity: String? = switch runState {
            case .opening, .working: liveSnapshot.runningStatusText
            case .waitingForInput: liveSnapshot.waitingPrompt
            default: nil
            }
            let rawEffort = liveSnapshot.selectedAgent.usesClaudeNativeRuntime
                ? liveSnapshot.selectedClaudeEffortRaw
                : liveSnapshot.selectedReasoningEffortRaw
            let record = RemoteSessionRecord(
                sessionID: sessionID,
                workspaceID: detached.workspaceID,
                composeTabID: liveSnapshot.tabID,
                parentSessionID: liveSnapshot.hasLoadedPersistedState ? liveSnapshot.parentSessionID : records[sessionID]?.parentSessionID,
                sessionName: RemoteDetachedCanonicalHostResolver.displayName(
                    for: detached,
                    fallback: records[sessionID]?.sessionName
                ),
                workflow: liveSnapshot.originWorkflowDisplayName ?? records[sessionID]?.workflow,
                agent: liveSnapshot.selectedAgent.rawValue,
                model: selectionCapabilities?.resolvedModelRaw ?? liveSnapshot.selectedModelRaw,
                reasoningEffort: selectionCapabilities?.resolvedReasoningEffortRaw ?? rawEffort,
                runState: runState,
                lifecycleStage: liveSnapshot.runState.rawValue,
                latestMeaningfulActivity: activity,
                pendingInteraction: liveSnapshot.pendingInteraction,
                worktreeSummary: liveSnapshot.hasWorktreeBindings ? "Worktree configured" : nil,
                mergeAttention: liveSnapshot.hasActiveWorktreeMergeSummaries ? "Merge review available" : nil,
                failureSummary: runState == .failed ? "Agent run failed" : nil,
                lastUpdatedAt: max(liveSnapshot.lastActivityAt, liveSnapshot.activeAgentRunStartedAt ?? .distantPast),
                isLive: true,
                workflowID: liveSnapshot.originWorkflowID ?? records[sessionID]?.workflowID,
                runStartedAt: liveSnapshot.lastRunStartedAt ?? records[sessionID]?.runStartedAt,
                transcriptRevision: transcriptRevision,
                configurationControls: selectionCapabilities.map(Self.remoteConfigurationControls)
            )
            records[sessionID] = record
        }
        return Array(records.values)
    }

    static func matchingLiveSession(
        entryID: UUID,
        tabID: UUID,
        liveByTabID: [UUID: AgentModeViewModel.TabSession]
    ) async -> AgentModeViewModel.TabSession? {
        await AgentSessionRuntimeHost.w25MatchingLiveSession(
            entryID: entryID,
            tabID: tabID,
            liveByTabID: liveByTabID
        )
    }

    nonisolated static func mapRunState(_ state: AgentSessionRunState) -> RemoteRunState {
        switch state {
        case .idle: .idle
        case .running: .working
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: .waitingForInput
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
    }

    nonisolated static func isConfigurationMutable(runState: RemoteRunState) -> Bool {
        switch runState {
        case .opening, .working, .waitingForInput:
            false
        case .idle, .blocked, .completed, .failed, .cancelled:
            true
        }
    }

    nonisolated static func mapPersistedRunState(_ rawValue: String?) -> RemoteRunState {
        mapRunState(rawValue.flatMap(AgentSessionRunState.init(rawValue:)) ?? .idle)
    }

    static func remoteConfigurationControls(
        _ capabilities: AgentSessionSelectionCapabilities
    ) -> RemoteSessionConfigurationControls {
        RemoteSessionConfigurationControls(
            agent: RemoteSelectionControl(
                isMutable: capabilities.isMutable && capabilities.allowedAgentRawValues.count > 1,
                allowedValueIDs: capabilities.allowedAgentRawValues,
                unavailableReason: capabilities.agentUnavailableReason
            ),
            model: RemoteSelectionControl(
                isMutable: capabilities.isMutable && !capabilities.allowedModelRawValues.isEmpty,
                allowedValueIDs: capabilities.allowedModelRawValues,
                unavailableReason: capabilities.selectionUnavailableReason
            ),
            reasoningEffort: RemoteSelectionControl(
                isMutable: capabilities.isMutable && !capabilities.allowedReasoningEffortRawValues.isEmpty,
                allowedValueIDs: capabilities.allowedReasoningEffortRawValues,
                unavailableReason: capabilities.selectionUnavailableReason
            )
        )
    }

    nonisolated static func projectInteraction(
        _ interaction: AgentRunMCPSnapshot.Interaction?,
        createdAt: Date,
        supportsPlainApproval: Bool = true,
        macOnlyApprovalID: UUID? = nil,
        requiresLocalUserInput: Bool = false
    ) -> RemoteInteractionSummary? {
        guard let interaction, interaction.kind != .instruction else { return nil }
        let isApproval = interaction.kind == .approval || interaction.kind == .hookApproval
        let isSecret = interaction.fields.contains { $0.isSecret == true }
        let isAskUser = interaction.kind == .question
        let isUserInput = interaction.kind == .userInput
        let unavailableReason: String? = if interaction.id == macOnlyApprovalID {
            "Review this decision on your Mac."
        } else if interaction.kind == .hookApproval {
            "Review hook trust and discovery on your Mac."
        } else if interaction.kind == .mcpElicitation {
            "Review the MCP request on your Mac."
        } else if isApproval, !supportsPlainApproval {
            "This request needs a specific approval option. Review it on your Mac."
        } else if isUserInput, requiresLocalUserInput {
            "Review this tool approval on your Mac."
        } else {
            nil
        }
        let details = interaction.details.map { "\($0.label): \($0.value)" }
        let prompt = unavailableReason == nil
            ? ([interaction.prompt ?? interaction.fields.first?.prompt].compactMap(\.self) + details).joined(separator: "\n\n")
            : nil
        let questionnaire: RemoteQuestionnaire? = if unavailableReason == nil,
                                                     isAskUser || isUserInput,
                                                     !interaction.fields.isEmpty
        {
            RemoteQuestionnaire(context: interaction.context, questions: interaction.fields.map { field in
                var options = field.options.map {
                    RemoteQuestionField.Option(label: $0.label, description: $0.description)
                }
                if isUserInput, field.allowsOther == true, !options.isEmpty {
                    options.append(.init(label: AgentRequestUserInputQuestion.otherOptionLabel))
                }
                return RemoteQuestionField(
                    id: field.id, header: field.header, prompt: field.prompt, context: field.context,
                    options: options, isSecret: field.isSecret == true,
                    allowsMultiple: field.allowsMultiple == true,
                    allowsCustom: isUserInput || field.allowsCustom == true,
                    allowsNote: isUserInput && !options.isEmpty, allowsSkip: isAskUser
                )
            })
        } else {
            nil
        }
        return RemoteInteractionSummary(
            id: interaction.id.uuidString,
            kind: isApproval ? .approval : (isSecret ? .secretInput : .question),
            title: unavailableReason == nil ? interaction.title : "Review on your Mac",
            prompt: prompt?.isEmpty == false ? prompt : nil,
            requiresSecureEntry: isSecret,
            responseUnavailableReason: unavailableReason,
            createdAt: createdAt,
            questionnaire: questionnaire
        )
    }
}

@MainActor
final class StaticRemoteCatalogService: WorkflowCatalogService {
    var catalog: RemoteCatalogRecord

    init(catalog: RemoteCatalogRecord = .empty) {
        self.catalog = catalog
    }

    func remoteCatalog() async -> RemoteCatalogRecord {
        catalog
    }
}

/// Projects the desktop's live workflow and provider stores into the compact
/// catalog used by mobile. The catalog contains identifiers and display
/// metadata only; templates, credentials, and provider configuration remain
/// on the Mac.
@MainActor
final class DesktopRemoteCatalogService: WorkflowCatalogService {
    private let agentModes: [AgentModeViewModel]
    private let precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]?

    init(
        agentModes: [AgentModeViewModel] = [],
        precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) {
        self.agentModes = agentModes
        self.precomputedDiscoveryAgents = precomputedDiscoveryAgents
    }

    static func workflowDescriptors(
        workflows: [AgentWorkflowDefinition],
        featuredWorkflowIDs: [String]
    ) -> [RemoteWorkflowDescriptor] {
        let featuredRankByID = featuredWorkflowIDs.enumerated().reduce(into: [String: Int]()) { ranks, entry in
            if ranks[entry.element] == nil {
                ranks[entry.element] = entry.offset
            }
        }
        return workflows.map {
            RemoteWorkflowDescriptor(
                id: $0.id,
                displayName: $0.displayName,
                isBuiltIn: $0.isBuiltIn,
                requiredAuthority: .control,
                iconName: $0.iconName,
                accentColorHex: $0.accentColorHex,
                descriptionText: $0.descriptionText,
                featuredRank: featuredRankByID[$0.id]
            )
        }
    }

    func remoteCatalog() async -> RemoteCatalogRecord {
        let store = AgentWorkflowStore.shared
        let workflows = Self.workflowDescriptors(
            workflows: store.allWorkflows.filter { AgentWorkflowAvailability.current($0) == .available },
            featuredWorkflowIDs: store.featuredWorkflowIDs
        )

        if let source = agentModes.first {
            let discoveryAgents = precomputedDiscoveryAgents ?? source.remoteDiscoveryAgents()
            let persistedDefault = source.remoteDefaultSelection(discoveryAgents: discoveryAgents)
            let preferredDefault = RemoteAgentSelection(
                agentID: persistedDefault.agentRaw,
                modelID: persistedDefault.modelRaw,
                reasoningEffort: persistedDefault.reasoningEffortRaw
            )
            let agents = Self.buildAgentDescriptors(
                availableAgents: source.availableAgents,
                discoveryForAgent: { discoveryAgents[$0] }
            )
            let resolvedDefault = Self.resolvedDefaultSelection(
                preferredDefault,
                agents: agents
            )
            let toolState = await source.remoteCodexToolBindingAsync()
            let hasRetainedCodexRun = await AgentSessionRuntimeStore.shared.w25HasActiveRetainedCodexRun()
            var allMutable = true
            for mode in agentModes {
                if !(await mode.remoteCodexToolBindingAsync().isMutable) {
                    allMutable = false
                    break
                }
            }
            let toolsAreMutable = allMutable && !hasRetainedCodexRun
            let toolCatalog = Self.toolCatalog(
                binding: toolState.binding,
                isMutable: toolsAreMutable
            )
            let metadata = RemoteCatalogMetadata(
                defaultAgentID: resolvedDefault?.agentID,
                defaultSelection: resolvedDefault,
                toolCatalog: toolCatalog,
                supportsStartSelection: true,
                supportsSessionConfiguration: true,
                supportsAttachments: true,
                supportsWorkspaceVoice: true
            )
            return RemoteCatalogRecord(workflows: workflows, agents: agents, metadata: metadata)
        }
        guard let detached = await RemoteDetachedCanonicalHostResolver.resolvedWriters().first else {
            return RemoteCatalogRecord(workflows: workflows, agents: [])
        }
        let detachedHost = detached.host
        let availability = detached.modelAvailability
        let persistedDefault = await AgentModeViewModel.remoteDefaultSelection(
            availability: availability,
            codexCoordinator: detachedHost.codexCoordinator
        )
        let preferredDefault = RemoteAgentSelection(
            agentID: persistedDefault.agentRaw,
            modelID: persistedDefault.modelRaw,
            reasoningEffort: persistedDefault.reasoningEffortRaw
        )
        let discoveryAgents = await AgentModeViewModel.remoteDiscoveryAgents(
            availability: availability,
            codexCoordinator: detachedHost.codexCoordinator
        )
        let agents = Self.buildAgentDescriptors(
            availableAgents: AgentModelCatalog.selectableAgents(availability: availability),
            discoveryForAgent: { discoveryAgents[$0] }
        )
        let resolvedDefault = Self.resolvedDefaultSelection(preferredDefault, agents: agents)
        let toolBinding = await detachedHost.w25TopLevelCodexSettingsControlsBinding()
        let toolCatalog = Self.toolCatalog(binding: toolBinding, isMutable: false)
        let metadata = RemoteCatalogMetadata(
            defaultAgentID: resolvedDefault?.agentID,
            defaultSelection: resolvedDefault,
            toolCatalog: toolCatalog,
            supportsStartSelection: true,
            supportsSessionConfiguration: true,
            supportsAttachments: true,
            supportsWorkspaceVoice: true
        )
        return RemoteCatalogRecord(workflows: workflows, agents: agents, metadata: metadata)
    }

    private static func buildAgentDescriptors(
        availableAgents: [AgentProviderKind],
        discoveryForAgent: (AgentProviderKind) -> AgentModelCatalog.DiscoveryAgent?
    ) -> [RemoteAgentDescriptor] {
        availableAgents.compactMap { agent -> RemoteAgentDescriptor? in
            guard let discovery = discoveryForAgent(agent) else { return nil }
            let models = discovery.models.map { model in
                RemoteModelDescriptor(
                    id: model.id,
                    displayName: model.name,
                    isAvailable: model.available,
                    reasoningEfforts: model.remoteReasoningEfforts(for: agent),
                    defaultReasoningEffortID: model.remoteDefaultReasoningEffort(for: agent)
                )
            }
            guard !models.isEmpty else { return nil }
            let defaultModelID = discovery.models.first { model in
                model.id.caseInsensitiveCompare(discovery.defaults.modelRaw ?? "") == .orderedSame
                    || model.startTargets.contains(where: \.isDefault)
            }?.id ?? models.first(where: \.isAvailable)?.id
            return RemoteAgentDescriptor(
                id: agent.rawValue,
                displayName: agent.displayName,
                models: models.map(\.id),
                isAvailable: true,
                modelDescriptors: models,
                defaultModelID: defaultModelID
            )
        }
    }

    static func resolvedDefaultSelection(
        _ preferred: RemoteAgentSelection,
        agents: [RemoteAgentDescriptor]
    ) -> RemoteAgentSelection? {
        guard let agent = agents.first(where: {
            $0.id.caseInsensitiveCompare(preferred.agentID) == .orderedSame && $0.isAvailable
        }) ?? agents.first(where: \.isAvailable) else { return nil }
        let modelIDs = agent.modelDescriptors?.map(\.id) ?? agent.models
        let isPreferredAgent = agent.id.caseInsensitiveCompare(preferred.agentID) == .orderedSame
        let requestedModel = isPreferredAgent ? modelIDs.first {
            $0.caseInsensitiveCompare(preferred.modelID) == .orderedSame
        } : nil
        let resolvedModelID = requestedModel ?? agent.defaultModelID.flatMap { fallback in
            modelIDs.first(where: { $0.caseInsensitiveCompare(fallback) == .orderedSame })
        }
        guard let resolvedModelID else { return nil }
        let model = agent.modelDescriptors?.first { $0.id == resolvedModelID }
        let preferredEffort = requestedModel.flatMap { _ in
            model?.reasoningEfforts.first { $0.id == preferred.reasoningEffort }?.id
        }
        return RemoteAgentSelection(
            agentID: agent.id,
            modelID: resolvedModelID,
            reasoningEffort: preferredEffort ?? model?.defaultReasoningEffortID
        )
    }

    static func toolCatalog(
        binding: AgentProviderControlsBinding,
        isMutable: Bool
    ) -> RemoteToolCatalog? {
        binding.codexTools.map { tools in
            var settings = [
                RemoteToolSettingDescriptor(id: "bash", displayName: "Bash", category: "tools", isEnabled: tools.bashToolEnabled),
                RemoteToolSettingDescriptor(id: "search", displayName: "Search", category: "tools", isEnabled: tools.searchToolEnabled),
                RemoteToolSettingDescriptor(id: "goals", displayName: "Goals", category: "tools", isEnabled: tools.goalSupportEnabled),
                RemoteToolSettingDescriptor(id: "reasoning_summaries", displayName: "Reasoning Summaries", category: "tools", isEnabled: tools.reasoningSummariesEnabled)
            ]
            settings += tools.mcpServerEntries.map { entry in
                let required = entry.normalizedName.caseInsensitiveCompare(MCPIntegrationHelper.repoPromptMCPServerName) == .orderedSame
                let key = entry.normalizedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return RemoteToolSettingDescriptor(
                    id: "mcp:\(entry.normalizedName)",
                    displayName: entry.normalizedName,
                    category: "mcp_servers",
                    isEnabled: required || (tools.mcpServerStatesByNormalizedName[key] ?? false),
                    isMutable: isMutable && !required,
                    isRequired: required
                )
            }
            return RemoteToolCatalog(
                providerID: AgentProviderKind.codexExec.rawValue,
                revision: binding.revision,
                settings: settings,
                isMutable: isMutable,
                unavailableReason: isMutable ? nil : "Tool controls are locked during an active Codex run."
            )
        }
    }
}

@MainActor
final class AppRemoteStateProjectionService: RemoteStateProjectionService {
    private let builder: RemoteSnapshotBuilder
    private let desktop: RemoteDesktopSummary
    private let connection: RemoteConnectionSummary
    private let authorization: RemoteAuthorizationState

    init(
        builder: RemoteSnapshotBuilder,
        desktop: RemoteDesktopSummary,
        connection: RemoteConnectionSummary = .init(state: .connected),
        authorization: RemoteAuthorizationState = .init()
    ) {
        self.builder = builder
        self.desktop = desktop
        self.connection = connection
        self.authorization = authorization
    }

    func snapshot() async -> RemoteSnapshot {
        await builder.build(
            desktop: desktop,
            connection: connection,
            authorization: authorization
        )
    }
}

extension AgentModelCatalog.DiscoveryModel {
    func remoteReasoningEfforts(for agent: AgentProviderKind) -> [RemoteReasoningEffortDescriptor] {
        if agent == .codexExec {
            return supportedReasoningEfforts.map { .init(id: $0.rawValue, displayName: $0.displayName) }
        }
        if agent.usesClaudeNativeRuntime {
            return AgentModelCatalog.supportedClaudeEfforts(forSelectedModelRaw: id, agentKind: agent)
                .map { .init(id: $0.rawValue, displayName: $0.displayName) }
        }
        return []
    }

    func remoteDefaultReasoningEffort(for agent: AgentProviderKind) -> String? {
        guard agent == .codexExec else { return nil }
        let allowed = supportedReasoningEfforts
        if let defaultReasoningEffort, allowed.contains(defaultReasoningEffort) {
            return defaultReasoningEffort.rawValue
        }
        return (allowed.contains(.medium) ? .medium : allowed.first)?.rawValue
    }
}
