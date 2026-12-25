import Foundation
import MCP
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

struct WorkspaceGitDiffArtifactSelectionMergeResult: Equatable {
    let selection: StoredSelection
    let newlyAddedArtifacts: [GitDiffPublishedArtifact]
}

struct WorkspaceGitDiffArtifactSelectionService {
    func mergePrimaryArtifacts(
        existing: StoredSelection,
        candidates: [GitDiffPublishedArtifact]
    ) -> WorkspaceGitDiffArtifactSelectionMergeResult {
        var selectedPaths = existing.selectedPaths
        var selectedIdentities = Set(existing.selectedPaths.compactMap {
            StoredSelectionPathNormalization.standardizedPath($0)
        })
        var newlyAddedArtifacts: [GitDiffPublishedArtifact] = []
        var seenCandidates = Set<String>()

        for candidate in candidates where candidate.selectionDisposition == .primaryAutoSelect {
            guard let identity = StoredSelectionPathNormalization.standardizedPath(candidate.absolutePath),
                  identity.hasPrefix("/"),
                  seenCandidates.insert(identity).inserted
            else { continue }
            guard selectedIdentities.insert(identity).inserted else { continue }
            selectedPaths.append(identity)
            newlyAddedArtifacts.append(candidate)
        }

        return WorkspaceGitDiffArtifactSelectionMergeResult(
            selection: StoredSelection(
                selectedPaths: selectedPaths,
                manualCodemapPaths: existing.manualCodemapPaths,
                slices: existing.slices,
                codemapAutoEnabled: existing.codemapAutoEnabled
            ),
            newlyAddedArtifacts: newlyAddedArtifacts
        )
    }
}

extension MCPServerViewModel {
    /// Selects what an outside app just read, before its reply returns. `tab` is the one the read
    /// started on. Best effort: nothing is selected when that tab, its binding or its checkout
    /// changed since, or when the lines may still move because of an earlier edit.
    @MainActor
    func selectReadFile(
        route routeResources: MCPHostRouteResources,
        reply: ToolResultDTOs.ReadFileReply,
        requestedPath: String,
        physicalPath: String,
        metadata: MCPRequestMetadata,
        tab: MCPResolvedTabContextSnapshot,
        authority: MCPFrozenFileToolAuthority
    ) async throws {
        guard let connectionID = metadata.connectionID else {
            throw MCPError.invalidParams("read_file auto-selection requires an admitted MCP connection")
        }
        guard !tab.isRunlessOneShotHint else { return }
        var purpose = metadata.runPurpose
        if purpose == nil { purpose = await ServerNetworkManager.shared.runPurpose(for: connectionID) }
        guard purpose == .unknown, let workspaceManager,
              let read = MCPTabFiles.SelectedRead(reply, requestedPath: requestedPath, physicalPath: physicalPath)
        else { return }

        let lookup = authority.lookupContext
        // A rebase still pending from an earlier edit would shift the lines this read reported.
        let fence = await workspaceManager.fileManager.waitForPendingSliceRebasesAndCaptureFence(
            affectingCandidatePaths: read.linePaths(lookup)
        )
        var context = tab.snapshot
        context.worktreeBindingState = context.activeAgentSessionID.map {
            agentWorktreeBindingStateProvider?($0, context.tabID) ?? .unhydrated
        } ?? .notApplicable
        let source = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: context.activeAgentSessionID, worktreeBindingState: context.worktreeBindingState
        )
        guard source.authorityIdentity == authority.sourceIdentity,
              (try? authority.performIfCurrent(workspaceManager: workspaceManager) {}) == true
        else { return }

        _ = await commitToolSelection(route: routeResources, for: context, connectionID: connectionID) { latest in
            guard workspaceManager.fileManager.isSliceRebaseFenceCurrent(fence) else { return latest }
            return read.added(to: latest, lookup: lookup)
        }
    }

    /// Changes the latest selection of the tab a call works on and refreshes the connection's copy.
    /// Returns nil when the call, its tab or its checkout is no longer current.
    @MainActor
    func commitToolSelection(
        route routeResources: MCPHostRouteResources,
        for context: MCPTabContextSnapshot,
        connectionID: UUID?,
        _ change: (StoredSelection) -> StoredSelection
    ) async -> StoredSelection? {
        guard let workspaceID = context.workspaceID, let selectionCoordinator else { return nil }
        let identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID)
        let source = AgentWorkspaceLookupContextSource(
            activeAgentSessionID: context.activeAgentSessionID,
            worktreeBindingState: context.worktreeBindingState
        )
        var accepted = false
        guard let transaction = await selectionCoordinator.transformSelection(
            for: identity,
            source: .mcpTabContext,
            mirrorToUIIfActive: context.worktreeBindings.isEmpty,
            { latest in
                guard !Task.isCancelled,
                      fileToolLookupSnapshotIsCurrent(route: routeResources, context, connectionID: connectionID),
                      fileToolBindingSourceIsCurrent(source, for: context)
                else { return latest }
                accepted = true
                return change(latest)
            }
        ), accepted,
        let canonical = selectionCoordinator.selectionSnapshot(
            for: identity,
            flushPendingUIIfActive: false
        )?.selection
        else { return nil }

        if let connectionID,
           var latest = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
           fileToolLookupSnapshotMatches(latest, context)
        {
            latest.selection = canonical
            latest.selectionRevision = workspaceManager?.selectionRevisionForMCP(
                workspaceID: workspaceID,
                tabID: context.tabID
            ) ?? transaction.revision
            routeResources.runRouteBindings.tabContextByConnectionID[connectionID] = latest
        }
        return canonical
    }

    @MainActor
    func mergePrimaryGitDiffArtifactsIntoSelection(
        existing: StoredSelection,
        candidates: [GitDiffPublishedArtifact]
    ) -> WorkspaceGitDiffArtifactSelectionMergeResult {
        WorkspaceGitDiffArtifactSelectionService().mergePrimaryArtifacts(
            existing: existing,
            candidates: candidates
        )
    }
}
