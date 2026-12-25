import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPToolOutput
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Workspace-backed read projection for both physical and independent MCP routes.
enum MCPWorkspaceFileRead {
    static func readStoreFile(
        input: WorkspaceExactFileInput, startLine1Based: Int?, lineCount: Int?,
        lookupContext: WorkspaceLookupContext, store: WorkspaceFileContextStore,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO? = nil,
        workspaceMessage: (String) async -> String
    ) async throws -> MCPAppFileReadResult {
        try await MCPToolWorkCountDiagnostics.withReadFileInvocation {
            try await readFileBody(
                input: input, startLine1Based: startLine1Based, lineCount: lineCount,
                lookupContext: lookupContext, store: store, worktreeScope: worktreeScope,
                workspaceMessage: workspaceMessage
            )
        }
    }

    /// What a tab may read from its published Git artifacts.
    struct GitArtifactSource {
        /// The workspace's own directory, which holds `_git_data`.
        let directory: URL
        let selection: StoredSelection
        let store: WorkspaceFileContextStore
        let capability: @Sendable () async -> SelectedGitArtifactCapability?
        let requireCurrent: @Sendable () async throws -> Void
    }

    /// Reads a published Git artifact that the tab has selected. Returns nil for any other path.
    static func selectedGitArtifact(
        requested: String, translated: String, start: Int?, count: Int?, lookup: WorkspaceLookupContext,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO?, source makeSource: () async throws -> GitArtifactSource
    ) async throws -> ToolResultDTOs.ReadFileReply? {
        let paths = Set([requested, translated].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let usesAlias = paths.contains { $0 == "_git_data" || $0.hasPrefix("_git_data/") }
        guard usesAlias || paths.contains(where: { $0.hasPrefix("/") && $0.contains("/_git_data/") }) else { return nil }
        let source = try await makeSource()
        let artifactRoot = source.directory.appendingPathComponent("_git_data", isDirectory: true).standardizedFileURL.path
        guard usesAlias || paths.contains(where: { StandardizedPath.isDescendant($0, of: artifactRoot) }) else { return nil }
        let denied = MCPError.invalidParams("Cannot read '\(requested)'. Git-data artifacts must already be selected and authorized.")
        guard let capability = await source.capability() else { throw denied }
        let authorization = await SelectedGitDiffArtifactAuthorizationService().authorize(.init(
            physicalSelection: lookup.physicalizeSelection(source.selection), capability: capability, store: source.store
        ))
        guard let entry = authorization.entries.first(where: {
            let path = $0.file.standardizedFullPath
            return paths.contains(path) || authorization.displayAliasesByAbsolutePath[path].map(paths.contains) == true
        }), let content = entry.loadedContent,
        let alias = authorization.displayAliasesByAbsolutePath[entry.file.standardizedFullPath]
        else { throw denied }
        let prepared = await WorkspaceInteractiveReadProcessor.prepareOffActor(content)
        do {
            let reply = try await MCPReadFileToolProjection.makeReply(
                preparedContent: prepared, startLine1Based: start, lineCount: count, displayPath: alias,
                worktreeScope: worktreeScope
            )
            try await source.requireCurrent()
            return reply.reply
        } catch let error as WorkspaceInteractiveReadRangeError {
            throw rangeError(error)
        }
    }

    static func resolveReadFileRequestAfterFreshness(
        _ input: WorkspaceExactFileInput,
        readableService: WorkspaceReadableFileService,
        rootScope: WorkspaceLookupRootScope,
        rootRefs: [WorkspaceRootRef],
        namespace: WorkspaceExactFileNamespace,
        timeout: Duration = MCPTimeoutPolicy.workspaceFreshnessWaitTimeout
    ) async throws -> WorkspaceReadableFileResolution {
        try await readableService.awaitFreshnessForExplicitRequest(
            input,
            namespace: namespace,
            timeout: timeout
        )
        try Task.checkCancellation()
        let resolution = try await EditFlowPerf.measure(EditFlowPerf.Stage.ReadFile.resolveReadableFile) {
            try await readableService.resolveReadFileRequest(
                input,
                rootScope: rootScope,
                rootRefs: rootRefs,
                namespace: namespace
            )
        }
        try Task.checkCancellation()
        return resolution
    }

    private static func readFileBody(
        input: WorkspaceExactFileInput,
        startLine1Based: Int?,
        lineCount: Int?,
        lookupContext: WorkspaceLookupContext,
        store: WorkspaceFileContextStore,
        worktreeScope: ToolResultDTOs.WorktreeScopeDTO?,
        workspaceMessage: (String) async -> String
    ) async throws -> MCPAppFileReadResult {
        try Task.checkCancellation()
        let readableService = WorkspaceReadableFileService(store: store)
        let roots = await store.rootRefs(scope: lookupContext.rootScope)
        let namespace = lookupContext.exactFileNamespace(storeRoots: roots)
        let requestedPath = input.renderedPath
        let resolution = try await Self.resolveReadFileRequestAfterFreshness(
            input,
            readableService: readableService,
            rootScope: lookupContext.rootScope,
            rootRefs: roots,
            namespace: namespace
        )

        let readableFile: WorkspaceReadableFileHandle
        let displayPath: String
        switch resolution {
        case let .workspace(match):
            readableFile = .workspace(match.file)
            displayPath = match.canonicalPath
        case let .external(file):
            readableFile = .external(file)
            displayPath = file.displayPath
        case let .folder(folderDisplayPath):
            throw MCPError.invalidParams("'\(folderDisplayPath)' is a folder; read_file requires a file path. Use get_file_tree or file_search to find specific files.")
        case let .issue(issue):
            throw MCPError.invalidParams(PathResolutionIssueRenderer.message(for: issue))
        case .noCandidate:
            if readableService.isAlwaysReadableExternalPath(requestedPath) {
                throw MCPError.invalidParams("File not found: '\(readableService.displayPath(forExternalPath: requestedPath))'.")
            }
            let msg = await workspaceMessage(requestedPath)
            throw MCPError.invalidParams("Cannot read '\(requestedPath)'. \(msg)")
        }

        let preparedContent: WorkspaceInteractiveReadPreparedContent
        let cacheHit: Bool
        switch readableFile {
        case let .workspace(file):
            guard let snapshot = try await Self.workspaceContentLoad(store: store, file: file)
            else { throw MCPError.internalError("content unavailable") }
            preparedContent = snapshot.preparedContent
            cacheHit = snapshot.cacheHit
        case let .external(externalFile):
            preparedContent = try await Self.prepareAlwaysReadableExternalFile(
                externalFile,
                readableService: readableService
            )
            cacheHit = false
        }
        try Task.checkCancellation()

        let preparedReply: MCPReadFileToolProjection.PreparedReply
        do {
            preparedReply = try await MCPReadFileToolProjection.makeReply(
                preparedContent: preparedContent,
                startLine1Based: startLine1Based,
                lineCount: lineCount,
                displayPath: displayPath,
                worktreeScope: worktreeScope
            )
        } catch let error as WorkspaceInteractiveReadRangeError {
            throw rangeError(error)
        }

        MCPToolWorkCountDiagnostics.recordReadFileResult(
            returnedBytes: preparedReply.reply.content.utf8.count,
            returnedLines: preparedReply.returnedLineCount,
            cacheHit: cacheHit
        )
        switch readableFile {
        case let .workspace(file):
            return .workspace(reply: preparedReply.reply, absolutePhysicalPath: file.standardizedFullPath)
        case .external:
            return .nonSelecting(reply: preparedReply.reply)
        }
    }

    private static func rangeError(_ error: WorkspaceInteractiveReadRangeError) -> MCPError {
        switch error {
        case .limitWithNegativeStart:
            .invalidParams("limit parameter is not allowed with negative start_line. Use start_line=-N to read the last N lines.")
        case .zeroStart:
            .invalidParams("start_line must be positive (1-based) or negative (tail-like behavior)")
        }
    }

    private static func workspaceContentLoad(
        store: WorkspaceFileContextStore,
        file: WorkspaceFileRecord
    ) async throws -> WorkspaceInteractiveReadSnapshot? {
        EditFlowPerf.lifecycleEvent(EditFlowPerf.Lifecycle.ReadFile.contentLoadBegan)
        do {
            let snapshot = try await EditFlowPerf.measure(
                EditFlowPerf.Stage.ReadFile.workspaceContentLoad,
                operation: { try await store.interactiveReadSnapshot(for: file) }
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.contentLoadEnded,
                EditFlowPerf.Dimensions(
                    outcome: snapshot == nil ? "unavailable" : "returned",
                    cacheHit: snapshot?.cacheHit
                )
            )
            return snapshot
        } catch {
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.contentLoadEnded,
                EditFlowPerf.Dimensions(outcome: error is CancellationError ? "cancelled" : "error")
            )
            throw error
        }
    }

    #if DEBUG
        static func workspaceContentLoadForTesting(
            store: WorkspaceFileContextStore,
            file: WorkspaceFileRecord
        ) async throws -> WorkspaceInteractiveReadSnapshot? {
            try await workspaceContentLoad(store: store, file: file)
        }
    #endif

    private static func prepareAlwaysReadableExternalFile(
        _ externalFile: WorkspaceExternalReadableFile,
        readableService: WorkspaceReadableFileService
    ) async throws -> WorkspaceInteractiveReadPreparedContent {
        do {
            let full = try await readableService.readAlwaysReadableExternalFile(externalFile)
            return await WorkspaceInteractiveReadProcessor.prepareOffActor(full)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ContentReadSchedulerError {
            throw error
        } catch {
            throw MCPError.invalidParams("Cannot read '\(externalFile.displayPath)': \(error.localizedDescription)")
        }
    }

    #if DEBUG
        static func prepareAlwaysReadableExternalFileThroughEnvelopeForTesting(
            _ externalFile: WorkspaceExternalReadableFile,
            readableService: WorkspaceReadableFileService
        ) async throws -> WorkspaceInteractiveReadPreparedContent {
            try await prepareAlwaysReadableExternalFile(externalFile, readableService: readableService)
        }
    #endif
}
