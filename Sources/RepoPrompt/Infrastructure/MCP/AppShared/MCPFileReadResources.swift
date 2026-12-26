import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Shared file read resources for one independent workspace activation. Each invocation uses
/// its own connection proof and borrows this activation's root retention.
@MainActor
struct MCPFileReadResources {
    nonisolated static let toolNames: Set<String> = [MCPWindowToolName.getFileTree]
    nonisolated static let contentToolNames: Set<String> = [MCPWindowToolName.readFile, MCPWindowToolName.search]

    struct ReadResourceCheck {
        let validate: @MainActor @Sendable () async throws -> Void

        @MainActor
        func callAsFunction() async throws {
            try await validate()
        }
    }

    struct ContentEffects {
        let artifact: MCPAppPhysicalCapabilityAdapters.ReadSelectedAuthorizedGitArtifact
        let selectRead: @MainActor @Sendable (MCPHostRouteResources.FileReadConnection, DomainWorkspaceSnapshot, ReadResourceCheck, WorkspaceLookupContext, ToolResultDTOs.ReadFileReply, String, String) async throws -> DomainWorkspaceSnapshot?
        let selectSearch: @MainActor @Sendable (MCPHostRouteResources.FileReadConnection, DomainWorkspaceSnapshot, ReadResourceCheck, WorkspaceLookupContext, SearchMode, Int, ToolResultDTOs.SearchResultDTO, [String]) async throws -> DomainWorkspaceSnapshot?
    }

    @MainActor
    private final class SelectionReceipt {
        var workspace: DomainWorkspaceSnapshot?
    }

    let workspace: AgentHostWorkspaceResources.Lease
    let settings: GlobalSettingsStore
    var contentEffects: ContentEffects?
    var hostExecutionTab: (@MainActor (DomainWorkspaceSnapshot, MCPHostRouteResources.FileReadConnection) -> ComposeTabState?)?

    var boundToolNames: Set<String> {
        guard contentEffects != nil else { return Self.toolNames }
        return Self.toolNames.union(Self.contentToolNames)
    }

    #if DEBUG
        var beforeReplyValidationForTesting: (@MainActor () async -> Void)?
    #endif

    /// These bindings use the route's coordinator and the shared read tool definitions.
    func binding(named name: String, route: MCPHostRouteResources) -> MCPDomainToolBinding? {
        guard boundToolNames.contains(name) else { return nil }
        guard let definition = MCPDomainReadToolDefinitions.definition(named: name) else {
            preconditionFailure("Missing canonical read definition for \(name)")
        }
        return MCPDomainToolBinding(definition: definition) { args in
            try await invoke(tool: name, route: route, args: args)
        }
    }

    private func invoke(tool: String, route: MCPHostRouteResources, args: [String: Value]) async throws -> Value {
        // Defer reporting routing errors until the shared provider has checked parameters.
        let admission = Result {
            let request = try MCPInvocationContextBridge.require(toolName: tool, expectedWindowID: route.identity.routeID)
            return try route.fileReadConnection(metadata: request.metadata, workspaceID: workspace.snapshot.document.workspaceID)
        }
        return try await route.performRead(tool, args: args, connection: { try admission.get() }) { tool, invocation, args, effects in
            try await execute(tool: tool, route: route, connection: admission.get(), invocation: invocation, args: args, effects: effects)
        }
    }

    private func execute(
        tool: String, route: MCPHostRouteResources, connection: MCPHostRouteResources.FileReadConnection,
        invocation: DomainReadInvocationContext, args: [String: Value], effects: MCPDomainReadSideEffectEmitter
    ) async throws -> Value {
        do {
            let context = connection.context
            guard let handle = invocation.handle, handle.context == context,
                  route.fileReadConnectionIsCurrent(connection)
            else { throw MCPFileToolAuthorityFailure.superseded }
            let lease: AgentHostWorkspaceResources.Lease
            let selection: StoredSelection
            let contextRevision: UInt64
            let source = connection.lookupSource
            if let hostExecutionTab {
                lease = try await workspace.capture(workspaceID: context.workspaceID) { hostExecutionTab($0, connection) != nil }
                guard let tab = hostExecutionTab(lease.snapshot, connection), tab.activeAgentSessionID == source.activeAgentSessionID else {
                    throw MCPFileToolAuthorityFailure.superseded
                }
                if connection.savedCarrierSessionID != nil {
                    contextRevision = lease.snapshot.revisions.workingRevision
                } else {
                    guard let canonical = lease.snapshot.contexts.first(where: { $0.metadata.identity == context }) else {
                        throw MCPFileToolAuthorityFailure.unavailable
                    }
                    contextRevision = canonical.revisions.workingRevision
                }
                selection = tab.selection
            } else {
                guard connection.savedCarrierSessionID == nil else { throw MCPFileToolAuthorityFailure.unavailable }
                lease = try await workspace.capture(context: context)
                guard let canonical = lease.snapshot.contexts.first(where: { $0.metadata.identity == context }),
                      source.activeAgentSessionID == canonical.metadata.activeAgentSessionID
                else {
                    throw MCPFileToolAuthorityFailure.unavailable
                }
                contextRevision = canonical.revisions.workingRevision
                selection = try JSONDecoder().decode(ComposeTabState.self, from: canonical.metadata.documentBytes).selection
            }
            guard handle.workspaceRevision == lease.snapshot.revisions.workingRevision,
                  handle.contextRevision == contextRevision, route.fileReadConnectionIsCurrent(connection)
            else { throw MCPFileToolAuthorityFailure.superseded }
            let store = lease.resources.files
            let usesRetainedRoots = hostExecutionTab != nil
            let roots = if usesRetainedRoots { lease.roots } else { await store.rootRefs(scope: .visibleWorkspace) }
            guard Set(roots.compactMap { StandardizedPath.canonicalWorkspaceRootPath($0.fullPath) })
                == lease.snapshot.document.metadata.canonicalLoadableRepoPathSet
            else {
                throw MCPFileToolAuthorityFailure.mismatchedProjection
            }
            let lookup: WorkspaceLookupContext = if let discoveryLookup = try await route.validatedDiscoveryLookup(for: connection) {
                discoveryLookup
            } else {
                try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                    source: source, visibleRoots: roots, store: store, usesRetainedRoots: usesRetainedRoots
                )
            }
            let lifetime: WorkspaceSessionRootLifetimeSnapshot?
            if let projection = lookup.bindingProjection {
                lifetime = await store.sessionBoundRootScopeValidationSnapshot(
                    lookup.rootScope, expectedPhysicalRoots: projection.physicalRootRefs
                )
                guard lifetime != nil else { throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable }
            } else { lifetime = nil }
            let selectionReceipt = SelectionReceipt()
            let validate: @MainActor @Sendable () async throws -> Void = {
                try Task.checkCancellation()
                // Only the exact receipt of this read's committed selection may advance its
                // baseline. An unrelated concurrent workspace change is still supersession.
                let expectedWorkspace = selectionReceipt.workspace ?? lease.snapshot
                let expectedContext = selectionReceipt.workspace?.contexts.first(where: { $0.metadata.identity == context })?.revisions.workingRevision
                    ?? handle.contextRevision
                let refreshed = try await route.fileReadHandle(for: connection)
                let retained: Bool
                if selectionReceipt.workspace != nil {
                    let authority: AgentHostWorkspaceResources.SnapshotAuthority = hostExecutionTab != nil ? .canonical : lease.snapshotAuthority
                    let snapshotMatches = await lease.resources.workspaceSnapshot(for: context.workspaceID, authority: authority) == expectedWorkspace
                    retained = snapshotMatches ? await lease.retainedRootsAreCurrent() : false
                } else {
                    retained = await lease.isCurrent(requiresExactSnapshot: true)
                }
                let rootSetIsCurrent = if usesRetainedRoots { true } else { await Set(store.rootRefs(scope: .visibleWorkspace)) == Set(roots) }
                guard refreshed.runtimeID == handle.runtimeID, refreshed.runtimeGeneration == handle.runtimeGeneration,
                      refreshed.connectionGeneration == handle.connectionGeneration, refreshed.bindingKind == handle.bindingKind,
                      refreshed.workspaceRevision == expectedWorkspace.revisions.workingRevision,
                      refreshed.contextRevision == expectedContext, retained, rootSetIsCurrent
                else { throw MCPFileToolAuthorityFailure.superseded }
                if let lifetime, await !lifetime.isCurrent() {
                    throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
                }
                // Recheck synchronous revocations after the last actor hop as well.
                guard lease.rootsAreCurrent, route.fileReadConnectionIsCurrent(connection),
                      hostExecutionTab.map({ $0(expectedWorkspace, connection) != nil }) ?? true
                else {
                    throw MCPFileToolAuthorityFailure.superseded
                }
            }
            let value: Value
            if tool == MCPWindowToolName.getFileTree {
                value = try await executeTree(
                    args: args, store: store, lookup: lookup, selection: selection,
                    isRootless: lease.snapshot.document.metadata.canonicalLoadableRepoPaths.isEmpty, validate: validate
                )
            } else {
                guard let contentEffects else { throw MCPFileToolAuthorityFailure.unavailable }
                let invocationContext = try MCPInvocationContextBridge.require(toolName: tool, expectedWindowID: route.identity.routeID)
                value = try await MCPFileToolProvider.executeContentRead(toolName: tool, args: args, authority: .init(
                    metadata: invocationContext.metadata, lookupContext: lookup, store: store,
                    isRunlessOneShotHint: false, validate: validate,
                    readFile: Self.readFile(in: store, messageScope: lookup.rootScope), readArtifact: contentEffects.artifact,
                    search: Self.search(in: store), selectRead: { @MainActor reply, path, physical in
                        try await validate()
                        selectionReceipt.workspace = try await contentEffects.selectRead(connection, lease.snapshot, .init(validate: validate), lookup, reply, path, physical)
                    }, selectSearch: { @MainActor mode, context, reply, paths in
                        try await validate()
                        selectionReceipt.workspace = try await contentEffects.selectSearch(connection, lease.snapshot, .init(validate: validate), lookup, mode, context, reply, paths)
                    }
                ), sideEffects: effects)
            }
            #if DEBUG
                await beforeReplyValidationForTesting?()
            #endif
            try await validate()
            return value
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as MCPFileToolAuthorityFailure {
            return try MCPFileToolProvider.authorityFailureValue(toolName: tool, args: args, failure: failure)
        } catch is AgentHostWorkspaceResources.Failure {
            return try MCPFileToolProvider.authorityFailureValue(toolName: tool, args: args, failure: .superseded)
        } catch is AgentWorkspaceLookupContextResolutionError {
            return try MCPFileToolProvider.authorityFailureValue(toolName: tool, args: args, failure: .worktreeScopeUnavailable)
        }
    }

    private func executeTree(
        args: [String: Value], store: WorkspaceFileContextStore, lookup: WorkspaceLookupContext,
        selection: StoredSelection, isRootless: Bool, validate: @escaping @Sendable () async throws -> Void
    ) async throws -> Value {
        let display = FilePathDisplay(rawValue: settings.filePathDisplayOptionRaw()) ?? .full
        return try await MCPFileToolProvider.executeDomainRead(args: args, tree: .init(
            store: store, lookupContext: lookup, filePathDisplay: display,
            isGenuinelyRootless: isRootless,
            validate: validate,
            build: { mode, depth, path, lookup in
                try await validate()
                return try await Self.build(
                    store: store, selection: selection, display: display,
                    mode: mode, maxDepth: depth, startPath: path, lookupContext: lookup
                )
            }
        ))
    }

    /// Shared production builder, also used by the legacy physical adapter. No traversal or
    /// schema is duplicated by the independent route composition.
    nonisolated static func build(
        store: WorkspaceFileContextStore, selection logicalSelection: StoredSelection,
        display: FilePathDisplay,
        mode: String, maxDepth: Int?, startPath: String?, lookupContext: WorkspaceLookupContext,
        workspaceMessage: ((String?) async -> String)? = nil
    ) async throws -> (result: FileTreeResult, rootCount: Int, emptyReason: MCPStoreBackedFileTreeEmptyReason?) {
        let presentationMode: WorkspaceFileTreePresentationMode
        switch mode.lowercased() {
        case "selected": presentationMode = .selected
        case "full": presentationMode = .full
        case "folders": presentationMode = .folders
        case "auto": presentationMode = .auto
        default: throw MCPError.invalidParams("invalid mode: \(mode)")
        }
        let selection = lookupContext.physicalizeSelection(logicalSelection)
        if presentationMode == .selected, selection.isEmptyForSelectedFileTree {
            return (FileTreeResult(tree: "No files are selected.", usedSelectedMarker: false, wasTruncated: false, note: "Selection is empty"), 0, .selectionEmpty)
        }
        let fileTree = await store.makeFileTreePresentation(
            selection: selection,
            request: WorkspaceFileTreePresentationRequest(
                mode: presentationMode, filePathDisplay: display,
                onlyIncludeRootsWithSelectedFiles: presentationMode == .selected, includeLegend: false,
                rootScope: lookupContext.rootScope,
                startPath: startPath.map { lookupContext.translateInputPath($0) }, maxDepth: maxDepth
            ), lookupContext: lookupContext, profile: .mcpRead
        )
        let selectedProjectionIsEmpty = presentationMode == .selected
            && fileTree.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if fileTree.rootCount == 0 || selectedProjectionIsEmpty {
            let hasStartPath = startPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let selectedPathsUnavailable = presentationMode == .selected && !hasStartPath
            let msg: String = if selectedPathsUnavailable {
                "No selected files could be resolved in the loaded workspace."
            } else if hasStartPath {
                if let workspaceMessage { await workspaceMessage(startPath) }
                else { await self.workspaceMessage(store: store, rootScope: lookupContext.rootScope, path: startPath) }
            } else { "The resolved workspace has no configured roots." }
            let reason: MCPStoreBackedFileTreeEmptyReason = hasStartPath ? .requestedPathOutsideLoadedRoots : (presentationMode == .selected ? .selectionEmpty : .rootProjectionEmpty)
            let note = selectedPathsUnavailable ? "Selected files are unavailable" : (hasStartPath ? "Requested path is outside the loaded roots" : "No roots configured")
            return (FileTreeResult(tree: msg, usedSelectedMarker: false, wasTruncated: false, note: note), 0, reason)
        }
        return (FileTreeResult(tree: fileTree.content, usedSelectedMarker: fileTree.content.contains(" *"), wasTruncated: false, note: nil), fileTree.rootCount, nil)
    }

    /// `messageScope` decides which folders an error names when the file isn't found.
    nonisolated static func readFile(
        in store: WorkspaceFileContextStore, messageScope: WorkspaceLookupRootScope
    ) -> MCPAppPhysicalCapabilityAdapters.ReadFile {
        { input, start, count, lookup, worktreeScope in
            try await MCPWorkspaceFileRead.readStoreFile(
                input: input, startLine1Based: start, lineCount: count, lookupContext: lookup, store: store,
                worktreeScope: worktreeScope,
                workspaceMessage: { await workspaceMessage(store: store, rootScope: messageScope, path: $0) }
            )
        }
    }

    nonisolated static func search(in store: WorkspaceFileContextStore) -> MCPAppPhysicalCapabilityAdapters.WorkspaceSearch {
        { pattern, mode, regex, insensitive, maxPaths, maxMatches, paths, extensions, excludes, context, wholeWord, countOnly, fuzzy, scope in
            try await StoreBackedWorkspaceSearch.search(
                pattern: pattern, mode: mode, isRegex: regex, caseInsensitive: insensitive,
                maxPaths: maxPaths, maxMatches: maxMatches, paths: paths, includeExtensions: extensions,
                excludePatterns: excludes, contextLines: context, wholeWord: wholeWord, countOnly: countOnly,
                fuzzySpaceMatching: fuzzy, rootScope: scope, store: store, workspaceManager: nil
            )
        }
    }

    nonisolated static func fileError(_ error: FileManagerError, path: String?, store: WorkspaceFileContextStore) async -> MCPError {
        if case let .fileSystemServiceNotFoundWithContext(message) = error { return .invalidParams(message) }
        return await .invalidParams(workspaceMessage(store: store, rootScope: .visibleWorkspace, path: path))
    }

    nonisolated static func workspaceMessage(
        store: WorkspaceFileContextStore,
        rootScope: WorkspaceLookupRootScope,
        path: String?
    ) async -> String {
        let roots = await store.rootRefs(scope: rootScope)
        if roots.isEmpty {
            if case .visibleWorkspace = rootScope {
                return "No workspace is currently loaded in this window. Use the 'manage_workspaces' tool with action: 'list' to see available workspaces, then action: 'switch' to load one."
            }
            return "The resolved workspace has no loaded roots."
        }
        let rootsList = roots.map { "\($0.name) → \($0.fullPath)" }.joined(separator: "; ")
        if let path, !path.isEmpty {
            let standardized = StandardizedPath.absolute((path as NSString).expandingTildeInPath)
            let underRoot = roots.contains { standardized == $0.standardizedFullPath || StandardizedPath.isDescendant(standardized, of: $0.standardizedFullPath) }
            guard path.hasPrefix("/"), !underRoot else { return "Loaded roots: \(rootsList)" }
            if case .visibleWorkspace = rootScope {
                return "The requested path '\(path)' is not inside any loaded folder in this window. Loaded roots: \(rootsList). Use the 'manage_workspaces' tool to switch to a workspace containing this path, or add the folder to the current workspace."
            }
            return "The requested path '\(path)' is not inside any loaded folder for this bound workspace. Loaded roots: \(rootsList)."
        }
        return "Loaded roots: \(rootsList)"
    }
}

extension MCPHostRouteResources {
    /// Runs one read tool with the argument checks, routing checks and ordering that every caller
    /// shares. Argument errors are reported before a missing connection.
    nonisolated func performRead(
        _ name: String, args: [String: Value],
        connectionID: UUID? = nil,
        connection: @escaping @Sendable () throws -> FileReadConnection?,
        execute: @escaping MCPDomainReadToolBackend.Execute
    ) async throws -> Value {
        let provider = MCPDomainReadToolProvider(
            resolveContext: { _, _ in
                guard let connection = try connection() else {
                    return .init(handle: nil, connectionID: connectionID, refreshesDomainRouting: false)
                }
                return try await .init(
                    handle: self.fileReadHandle(for: connection), connectionID: connection.connectionID,
                    refreshesDomainRouting: connection.isRegistered
                )
            },
            refreshContext: { handle in
                guard let coordinator = self.coordinator else { throw MCPFileToolAuthorityFailure.unavailable }
                return try await coordinator.refreshReadContext(handle)
            },
            resolveFailure: { tool, args, error in
                guard let failure = error as? MCPFileToolAuthorityFailure else { return nil }
                return try MCPFileToolProvider.authorityFailureValue(toolName: tool, args: args, failure: failure)
            },
            backend: .init(execute: execute),
            sideEffects: readSideEffectCoordinator
        )
        guard let binding = provider.binding(named: name) else {
            preconditionFailure("Missing canonical read binding for \(name)")
        }
        return try await binding(args)
    }
}
