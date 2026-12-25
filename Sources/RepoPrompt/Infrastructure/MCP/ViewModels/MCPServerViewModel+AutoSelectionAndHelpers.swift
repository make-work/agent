import RepoPromptAgentRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

//
//  MCPServerViewModel.swift
//  RepoPrompt
//
//  Created by Repo Prompt – MCP integration
//

import AppKit
import Combine
import Foundation
import JSONSchema
import Logging
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptRegexCore
import RepoPromptShared
import RepoPromptWorkspaceCore

@MainActor
extension MCPServerViewModel {
    /// Root-aware path helpers (useful for multi-root disambiguation)
    func prefixedRelativePath(
        for file: WorkspaceFileRecord,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> String {
        let roots = await promptVM.workspaceFileContextStore.rootRefs(scope: rootScope)
        guard let root = roots.first(where: { $0.id == file.rootID }) else { return file.standardizedFullPath }
        return ClientPathFormatter.displayPath(root: root, relativePath: file.standardizedRelativePath, visibleRoots: roots)
    }

    nonisolated static func prefixedRelativePath(forPath path: String, rootRefs: [WorkspaceRootRef]) -> String {
        ClientPathFormatter.displayAbsolutePath(fullPath: path, visibleRoots: rootRefs)
    }

    nonisolated static func mcpDisplayPath(
        forPath path: String,
        visibleRoots: [WorkspaceRootRef],
        allRoots: [WorkspaceRootRef]
    ) -> String {
        let visible = ClientPathFormatter.displayAbsolutePath(fullPath: path, visibleRoots: visibleRoots)
        if visible != StandardizedPath.absolute(path) { return visible }
        return ClientPathFormatter.displayAbsolutePath(fullPath: path, visibleRoots: allRoots)
    }

    nonisolated static func makeCachedMCPDisplayPathResolver(
        visibleRoots: [WorkspaceRootRef],
        allRoots: [WorkspaceRootRef]
    ) -> (String) -> String {
        var cache: [String: String] = [:]
        return { rawPath in
            // Search results already carry full paths, so the raw full path is a
            // root-safe cache identity without adding an extra standardization pass.
            if let cached = cache[rawPath] {
                return cached
            }
            let result = mcpDisplayPath(forPath: rawPath, visibleRoots: visibleRoots, allRoots: allRoots)
            cache[rawPath] = result
            return result
        }
    }

    func readSelectedAuthorizedGitArtifact(
        route routeResources: MCPHostRouteResources,
        requestedPath: String,
        translatedLookupPath: String,
        startLine1Based: Int?,
        lineCount: Int?,
        metadata: RequestMetadata,
        lookupContext: WorkspaceLookupContext,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) async throws -> ToolResultDTOs.ReadFileReply? {
        guard Self.shouldAttemptSelectedGitArtifactRead(
            requestedPath: requestedPath,
            translatedLookupPath: translatedLookupPath
        ) else { return nil }

        guard var resolvedContext = try? resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: MCPWindowToolName.readFile
        ) else { return nil }

        resolvedContext.snapshot = await stabilizedVirtualContext(for: resolvedContext.snapshot)
        let context = resolvedContext.snapshot
        let reviewGitContext = await promptVM.freezePromptGitReviewContext(
            workspaceID: context.workspaceID,
            tabID: context.tabID,
            sessionID: context.activeAgentSessionID,
            bindings: context.worktreeBindings,
            base: "HEAD"
        )
        let targetsGitData = isGitDataArtifactRequest(
            requestedPath,
            resolvedPath: translatedLookupPath,
            capability: reviewGitContext.artifactCapability
        )
        guard let capability = reviewGitContext.artifactCapability else {
            if targetsGitData {
                throw MCPError.invalidParams(
                    "Cannot read '\(requestedPath)'. Git-data artifacts must already be selected and authorized."
                )
            }
            return nil
        }

        let physicalSelection = lookupContext.physicalizeSelection(context.selection)
        let authorization = await SelectedGitDiffArtifactAuthorizationService().authorize(
            SelectedGitArtifactAuthorizationRequest(
                physicalSelection: physicalSelection,
                capability: capability,
                store: promptVM.workspaceFileContextStore
            )
        )
        let requestedCandidates = Set([requestedPath, translatedLookupPath].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        })
        guard let entry = authorization.entries.first(where: { entry in
            let absolutePath = entry.file.standardizedFullPath
            return requestedCandidates.contains(absolutePath)
                || authorization.displayAliasesByAbsolutePath[absolutePath]
                .map(requestedCandidates.contains) == true
        }),
            let content = entry.loadedContent,
            let displayPath = authorization.displayAliasesByAbsolutePath[entry.file.standardizedFullPath]
        else {
            if targetsGitData {
                throw MCPError.invalidParams(
                    "Cannot read '\(requestedPath)'. Git-data artifacts must already be selected and authorized."
                )
            }
            return nil
        }

        let preparedContent = await WorkspaceInteractiveReadProcessor.prepareOffActor(content)
        do {
            let preparedReply = try await MCPReadFileToolProjection.makeReply(
                preparedContent: preparedContent,
                startLine1Based: startLine1Based,
                lineCount: lineCount,
                displayPath: displayPath,
                worktreeScope: worktreeScope
            )
            return preparedReply.reply
        } catch WorkspaceInteractiveReadRangeError.limitWithNegativeStart {
            throw MCPError.invalidParams("limit parameter is not allowed with negative start_line. Use start_line=-N to read the last N lines.")
        } catch WorkspaceInteractiveReadRangeError.zeroStart {
            throw MCPError.invalidParams("start_line must be positive (1-based) or negative (tail-like behavior)")
        }
    }

    private nonisolated static func shouldAttemptSelectedGitArtifactRead(
        requestedPath: String,
        translatedLookupPath: String
    ) -> Bool {
        // Advertised aliases retain the `_git_data/` prefix and absolute artifacts retain
        // the same path component, so ordinary reads never need selected-artifact authorization.
        [requestedPath, translatedLookupPath]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains {
                $0 == "_git_data"
                    || $0.hasPrefix("_git_data/")
                    || $0.contains("/_git_data/")
            }
    }

    #if DEBUG
        nonisolated static func shouldAttemptSelectedGitArtifactReadForTesting(
            requestedPath: String,
            translatedLookupPath: String
        ) -> Bool {
            shouldAttemptSelectedGitArtifactRead(
                requestedPath: requestedPath,
                translatedLookupPath: translatedLookupPath
            )
        }
    #endif

    private func isGitDataArtifactRequest(
        _ requestedPath: String,
        resolvedPath: String,
        capability: SelectedGitArtifactCapability?
    ) -> Bool {
        let candidates = [requestedPath, resolvedPath].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if candidates.contains(where: {
            $0 == "_git_data"
                || $0.hasPrefix("_git_data/")
                || $0.contains("/_git_data/")
        }) {
            return true
        }
        guard let rootPath = capability?.gitDataRoot.standardizedFullPath else { return false }
        return candidates.contains {
            $0 == rootPath || StandardizedPath.isDescendant($0, of: rootPath)
        }
    }

    func readFile(
        input: WorkspaceExactFileInput,
        startLine1Based: Int? = nil,
        lineCount: Int? = nil,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil
    ) async throws -> MCPAppFileReadResult {
        try await MCPWorkspaceFileRead.readStoreFile(
            input: input, startLine1Based: startLine1Based, lineCount: lineCount,
            lookupContext: lookupContext, store: promptVM.workspaceFileContextStore,
            worktreeScope: worktreeScope,
            workspaceMessage: { [weak self] path in
                await self?.workspaceContextMessage(forOperation: "read file", path: path) ?? "Workspace authority unavailable."
            }
        )
    }

    /// Supplies the shared edit and file action tools for a call on this window's route.
    @MainActor
    func tabFiles(
        route routeResources: MCPHostRouteResources, metadata: MCPRequestMetadata, toolName: String
    ) async throws -> MCPTabFiles {
        let store = promptVM.workspaceFileContextStore
        if toolName == MCPWindowToolName.fileActions, await store.rootRefs(scope: .visibleWorkspace).isEmpty {
            throw await MCPError.invalidParams(workspaceContextMessage())
        }
        let (resolved, lookup) = try await resolveMutationFileToolContext(route: routeResources, from: metadata, toolName: toolName)
        if let failure = MCPMutationRetryableFailure.unresolvedRouteFailure(for: resolved.snapshot) { throw failure }
        // An Agent run reaches a window by naming it or one of its tabs. Its edits keep their review.
        var approvalScope: ApplyEditsApprovalScope?
        if toolName == MCPWindowToolName.applyEdits, let caller = metadata.connectionID,
           await ServerNetworkManager.shared.runPurpose(for: caller) == .agentModeRun
        {
            let tabID = resolved.snapshot.tabID
            guard workspaceManager?.activeWorkspace?.composeTabs.contains(where: { $0.id == tabID }) == true else {
                throw MCPError.invalidParams("Tab not found for bound tab.")
            }
            approvalScope = ApplyEditsApprovalScope(windowID: routeResources.identity.routeID, tabID: tabID)
        }
        let connectionID = fileToolAuthorityConnectionID(metadata: metadata, routed: resolved)
        return MCPTabFiles(
            metadata: metadata, workspaceID: resolved.snapshot.workspaceID, tabID: resolved.snapshot.tabID,
            store: store, lookup: lookup, selectedPaths: { [weak self] in await self?.displayedSelectedPaths() ?? [] },
            requireCurrent: { try Task.checkCancellation() },
            changeSelection: { [weak self] change in
                await self?.commitToolSelection(route: routeResources, for: resolved.snapshot, connectionID: connectionID, change)
            },
            approvalScope: approvalScope
        )
    }

    @MainActor
    private func displayedSelectedPaths() -> Set<String> {
        let selection = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: true).selection
        return Set(StoredSelectionPathNormalization.standardizedPaths(selection?.selectedPaths ?? []))
    }

    func resolvedDefaultOracleExportPath(mode: String, chatID: String?, destination: OracleExportDestination) throws -> String {
        try GeneratedOracleExportFileWriter(store: promptVM.workspaceFileContextStore).resolvedDefaultOracleExportPath(mode: mode, chatID: chatID, destination: destination)
    }

    static func makeOracleExportDestination(workspace: WorkspaceModel?, windowID: Int, tabID: UUID?, lookupContext: WorkspaceLookupContext = .visibleWorkspace) throws -> OracleExportDestination {
        guard let workspace else {
            throw MCPError.invalidParams("Cannot create generated Oracle export: no active workspace is available.")
        }
        return try GeneratedOracleExportFileWriter.makeOracleExportDestination(workspaceID: workspace.id, repoPaths: workspace.repoPaths, windowID: windowID, tabID: tabID, lookupContext: lookupContext)
    }

    func writeGeneratedOracleExportFile(
        path rawPath: String,
        content: String,
        destination: OracleExportDestination
    ) async throws -> String {
        try await GeneratedOracleExportFileWriter(store: promptVM.workspaceFileContextStore).write(
            path: rawPath,
            content: content,
            destination: destination
        )
    }

    /// Writes prompt export content inside an admitted workspace root; external destinations fail closed.
    func writePromptExportFile(
        path rawPath: String,
        content: String,
        lookupRootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        mutationRootMappings: [DomainMutationPhysicalRootMapping]
    ) async throws -> WorkspaceFileWriteDestination {
        let store = promptVM.workspaceFileContextStore
        return try await MCPPromptContextToolProvider.writeExport(
            path: rawPath, content: content,
            with: MCPFileActionExecution(
                store: store, selectedPaths: { [weak self] in await self?.displayedSelectedPaths() ?? [] },
                mapError: { error, _, path in await MCPFileReadResources.fileError(error, path: path, store: store) }
            ),
            lookupRootScope: lookupRootScope, mutationRootMappings: mutationRootMappings
        )
    }

    // MARK: - File-tree builder for get_file_tree

    /// Uses the headless store snapshot for get_file_tree requests.
    func buildStoreBackedFileTreeResult(
        route routeResources: MCPHostRouteResources,
        mode: String,
        maxDepth: Int?,
        startPath: String?,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace
    ) async throws -> (result: FileTreeResult, rootCount: Int, emptyReason: MCPStoreBackedFileTreeEmptyReason?) {
        // Keep historical mode-error precedence before resolving the physical selection.
        guard ["selected", "full", "folders", "auto"].contains(mode.lowercased()) else {
            throw MCPError.invalidParams("invalid mode: \(mode)")
        }
        let display = await MainActor.run { promptVM.filePathDisplayOption }
        let selection = try await storedSelectionForCurrentTabContext(route: routeResources)
        return try await MCPFileReadResources.build(
            store: promptVM.workspaceFileContextStore, selection: selection,
            display: display,
            mode: mode, maxDepth: maxDepth, startPath: startPath, lookupContext: lookupContext,
            workspaceMessage: { [self] path in await workspaceContextMessage(forOperation: MCPWindowToolName.getFileTree, path: path) }
        )
    }

    @MainActor
    private func storedSelectionForCurrentTabContext(route routeResources: MCPHostRouteResources) async throws -> StoredSelection {
        let metadata = await captureRequestMetadata()
        let resolved = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: MCPWindowToolName.getFileTree
        )
        return resolved.snapshot.selection
    }

    // MARK: - Error handling helpers

    nonisolated static func friendlySearchErrorParts(for pattern: String, isRegex: Bool, error: SearchPatternError) -> (issue: String, suggestion: String?) {
        SearchPatternErrorFormatter.parts(for: pattern, isRegex: isRegex, error: error)
    }

    private static func friendlySearchError(for pattern: String, isRegex: Bool, error: SearchPatternError) -> String {
        let base = error.localizedDescription
        switch error {
        case .unmatchedParentheses, .unmatchedBrackets, .invalidEscape, .invalidQuantifier:
            if isRegex {
                return base + " Tip: If you intended a literal search, set interpretation=\"literal\" (or regex=false). For regex, escape special characters: \"(\" as \"\\(\", \")\" as \"\\)\". Remember JSON doubles backslashes, so \"\\(\" in regex is written as \"\\\\(\" in JSON."
            } else {
                return base + " Tip: You're in literal mode. Backslashes are matched as normal characters. If you meant a regex, set interpretation=\"regex\" (or regex=true) and escape special characters (e.g., \"\\(\")."
            }
        default:
            return base
        }
    }

    nonisolated static func sanitizeSearchScopeInputs(_ inputs: [String]) -> [String] {
        var seen = Set<String>()
        var sanitized: [String] = []
        sanitized.reserveCapacity(inputs.count)
        for input in inputs {
            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                sanitized.append(trimmed)
            }
        }
        return sanitized
    }

    nonisolated static func pathFilterSuggestion(
        hadPathFilter: Bool,
        scopedFileCount: Int?
    ) -> String? {
        guard hadPathFilter, (scopedFileCount ?? 0) == 0 else { return nil }
        return "The specified path filter resolved to no files in the current workspace. Use get_file_tree to inspect the project structure and confirm the path."
    }

    private nonisolated static func parseContextAlias(_ args: [String: Value]) -> Int? {
        // Direct key "-C"
        if let alias = args["-C"] {
            if let value = alias.intValue { return value }
            if let string = alias.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int(string)
            {
                return parsed
            }
        }

        // Support variants like "-C: 2" or "-C=3"
        for (key, value) in args {
            let lower = key.lowercased()
            guard lower.hasPrefix("-c") else { continue }

            if lower == "-c" {
                if let intValue = value.intValue { return intValue }
                if let string = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let parsed = Int(string)
                {
                    return parsed
                }
                continue
            }

            var suffix = key.dropFirst(2)
            while let first = suffix.first, first == ":" || first == "=" || first == " " {
                suffix = suffix.dropFirst()
            }
            let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) {
                return parsed
            }
        }

        return nil
    }

    @MainActor
    func workspaceContextMessage(forOperation op: String? = nil, path: String? = nil) async -> String {
        await MCPFileReadResources.workspaceMessage(
            store: promptVM.workspaceFileContextStore, rootScope: .visibleWorkspace, path: path
        )
    }

    // MARK: - Tab workspace helpers

    @MainActor
    func tabWorkspaceContextMessage(forOperation op: String? = nil, path: String? = nil) async -> String {
        await workspaceContextMessage(forOperation: op, path: path)
    }

    var tabFileTreeToolName: String {
        MCPWindowToolName.getFileTree
    }

    // MARK: - Selection helpers

    func selectedFiles(route routeResources: MCPHostRouteResources) async throws -> [WorkspaceFileRecord] {
        let selection = try await storedSelectionForCurrentTabContext(route: routeResources)
        let paths = StoredSelectionPathNormalization.standardizedPaths(selection.selectedPaths)
        let resolved = await promptVM.workspaceFileContextStore.lookupFiles(atPaths: paths, profile: .mcpSelection, rootScope: .allLoaded)
        return paths.compactMap { resolved[$0] }
    }
}

extension MCPFrozenFileToolAuthority {
    @MainActor
    static func capture(
        lookupContext: WorkspaceLookupContext,
        rootCatalogSnapshot: WorkspaceRootCatalogSnapshot,
        store: WorkspaceFileContextStore,
        sourceIdentity: AgentWorkspaceLookupContextIdentity? = nil
    ) async throws -> MCPFrozenFileToolAuthority {
        try Task.checkCancellation()
        let lifetime: WorkspaceSessionRootLifetimeSnapshot?
        if let projection = lookupContext.bindingProjection {
            guard Set(projection.visibleLogicalRootRefs) == Set(rootCatalogSnapshot.primaryRoots) else {
                throw MCPFileToolAuthorityFailure.mismatchedProjection
            }
            lifetime = await store.sessionBoundRootScopeValidationSnapshot(
                lookupContext.rootScope,
                expectedPhysicalRoots: projection.physicalRootRefs
            )
        } else {
            lifetime = nil
        }
        let canonicalRoots = Set(rootCatalogSnapshot.primaryRoots)
        guard await Set(store.rootRefs(scope: .visibleWorkspace)) == canonicalRoots else {
            throw MCPFileToolAuthorityFailure.mismatchedProjection
        }
        try Task.checkCancellation()
        if lookupContext.bindingProjection != nil, lifetime == nil {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        if let lifetime, await !(lifetime.isCurrent()) {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        return MCPFrozenFileToolAuthority(
            lookupContext: lookupContext,
            rootCatalogSnapshot: rootCatalogSnapshot,
            sessionRootLifetimeSnapshot: lifetime,
            sourceIdentity: sourceIdentity
        )
    }

    @MainActor
    func validate(
        workspaceManager: WorkspaceManagerViewModel,
        store: WorkspaceFileContextStore
    ) async throws {
        guard rootCatalogSnapshot.workspaceID == rootCatalogSnapshot.ticket.workspaceID else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        do {
            try workspaceManager.validateWorkspaceSearchReadiness(
                rootCatalogSnapshot.ticket,
                admission: .rootCatalog
            )
        } catch {
            throw MCPFileToolAuthorityFailure.superseded
        }
        guard await Set(store.rootRefs(scope: .visibleWorkspace)) == canonicalRoots else {
            throw MCPFileToolAuthorityFailure.mismatchedProjection
        }
        if lookupContext.bindingProjection != nil {
            guard let sessionRootLifetimeSnapshot else {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            guard await sessionRootLifetimeSnapshot.isCurrent() else {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
        }
    }

    @MainActor
    func performIfCurrent(
        workspaceManager: WorkspaceManagerViewModel,
        operation: @MainActor () throws -> Void
    ) throws -> Bool {
        if let projection = lookupContext.bindingProjection {
            guard Set(projection.visibleLogicalRootRefs) == Set(rootCatalogSnapshot.primaryRoots) else {
                throw MCPFileToolAuthorityFailure.mismatchedProjection
            }
        }

        var operationError: Error?
        do {
            try workspaceManager.validateWorkspaceSearchReadiness(
                rootCatalogSnapshot.ticket,
                admission: .rootCatalog
            )
        } catch {
            return false
        }
        if lookupContext.bindingProjection != nil {
            guard let sessionRootLifetimeSnapshot else { return false }
            let performed = sessionRootLifetimeSnapshot.performIfGenerationCurrent {
                do {
                    try operation()
                } catch {
                    operationError = error
                }
            }
            if let operationError { throw operationError }
            return performed
        } else {
            try operation()
            return true
        }
    }
}

extension MCPServerViewModel {
    /// set_model alone must not use the generic resolver's rehydration, tab binding, mirroring,
    /// or persistence. Only an already-installed exact run route may identify its caller.
    @MainActor
    func resolveAgentSessionLinkModelObserverEndpoint(
        route routeResources: MCPHostRouteResources,
        metadata: RequestMetadata,
        network: ServerNetworkManager = .shared,
        modelRouteToken: AgentSessionLinkRunCatalogRouteToken? = nil
    ) async -> DomainAgentSessionLinkEndpointIdentity? {
        guard let connectionID = metadata.connectionID,
              let route = await network.cachedModelRunRoute(connectionID: connectionID),
              metadata.windowID == route.windowID else { return nil }
        return cachedModelObserverEndpoint(
            resources: routeResources,
            connectionID: connectionID,
            route: route,
            hint: metadata.tabContextHint,
            modelRouteToken: modelRouteToken
        )
    }

    @MainActor
    func cachedModelObserverEndpoint(
        resources routeResources: MCPHostRouteResources,
        connectionID: UUID,
        route: ServerNetworkManager.CachedModelRunRoute,
        hint: TabContextHint? = nil,
        modelRouteToken: AgentSessionLinkRunCatalogRouteToken? = nil
    ) -> DomainAgentSessionLinkEndpointIdentity? {
        guard let window = WindowStatesManager.shared.modelRoutingWindow(withID: route.windowID),
              window.mcpServer === self,
              routeResources.runRouteBindings.connectionIDToRunID[connectionID] == route.runID,
              routeResources.runRouteBindings.connectionIDByRunID[route.runID] == connectionID,
              let context = routeResources.runRouteBindings.tabContextByConnectionID[connectionID],
              context.runID == route.runID, context.windowID == route.windowID,
              context.workspaceID == route.workspaceID, context.tabID == route.tabID,
              hint.map({ Self.hint($0, matches: context) }) ?? true,
              let sessionID = context.activeAgentSessionID,
              let identity = window.agentModeViewModel.agentSessionLinkModelIdentity(
                  workspaceID: route.workspaceID, tabID: route.tabID, sessionID: sessionID
              ) else { return nil }
        guard let endpoint = identity.monitorEndpoint(windowID: route.windowID) else { return nil }
        if let token = modelRouteToken {
            guard token.connectionID == connectionID, token.runID == route.runID,
                  token.routingAuthorityGeneration == route.routingAuthorityGeneration,
                  token.connectionLifecycleGeneration == route.connectionLifecycleGeneration,
                  token.observerEndpoint == endpoint else { return nil }
        }
        return endpoint
    }
}
