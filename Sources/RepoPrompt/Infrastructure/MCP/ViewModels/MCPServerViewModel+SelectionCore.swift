import Foundation
import MCP
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension MCPServerViewModel {
    /// Returns selection-aware workspace records for the resolved tab context snapshot.
    @MainActor
    func selectedRecordsForCurrentTabContext(
        route routeResources: MCPHostRouteResources,
        metadataOverride: MCPRequestMetadata? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil
    ) async throws -> [WorkspaceFileRecord] {
        do {
            let collections = try await selectionCollectionsForCurrentTabContext(
                route: routeResources,
                metadataOverride: metadataOverride,
                lookupContextOverride: lookupContextOverride
            )
            return collections.selected.map(\.entry.file)
        } catch let error as StabilizedSelectionReadSnapshotError {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }

    @MainActor
    func selectionCollections(
        for context: MCPTabContextSnapshot,
        lookupContextOverride: WorkspaceLookupContext? = nil
    ) async -> SelectionReplyAssembler.SelectionCollections {
        let lookupContext: WorkspaceLookupContext = if let lookupContextOverride {
            lookupContextOverride
        } else {
            await self.lookupContext(for: context)
        }
        return await SelectionReplyAssembler.collect(
            from: lookupContext.physicalizeSelection(context.selection),
            owner: self,
            rootScope: lookupContext.rootScope,
            lookupContext: lookupContext
        )
    }

    @MainActor
    func lookupContext(for context: MCPTabContextSnapshot) async -> WorkspaceLookupContext {
        if let authority = context.frozenFileToolAuthority,
           let workspaceManager
        {
            do {
                try await authority.validate(
                    workspaceManager: workspaceManager,
                    store: promptVM.workspaceFileContextStore
                )
                return authority.lookupContext
            } catch {
                return AgentWorkspaceLookupContextResolver.failClosedLookupContext
            }
        }
        return await AgentWorkspaceLookupContextResolver.authoritativeLookupContextOrFailClosed(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: context.activeAgentSessionID,
                worktreeBindingState: context.worktreeBindingState
            ),
            store: promptVM.workspaceFileContextStore
        )
    }

    @MainActor
    func selectionCollectionsForCurrentTabContext(
        route routeResources: MCPHostRouteResources,
        metadataOverride: MCPRequestMetadata? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil
    ) async throws -> SelectionReplyAssembler.SelectionCollections {
        let metadata: MCPRequestMetadata = if let metadataOverride {
            metadataOverride
        } else {
            await captureRequestMetadata()
        }
        let resolved = try resolveTabContextSnapshot(
            route: routeResources,
            from: metadata,
            toolName: "selection",
            startMirroring: false
        )
        let stabilized = try stabilizedSelectionReadSnapshot(resolved)
        return await selectionCollections(
            for: stabilized.snapshot,
            lookupContextOverride: lookupContextOverride
        )
    }

    @MainActor
    func physicalSelectionForCurrentTabContext(
        route routeResources: MCPHostRouteResources,
        metadataOverride: MCPRequestMetadata? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil
    ) async throws -> StoredSelection {
        do {
            let metadata: MCPRequestMetadata = if let metadataOverride {
                metadataOverride
            } else {
                await captureRequestMetadata()
            }
            let resolved = try resolveTabContextSnapshot(
                route: routeResources,
                from: metadata,
                toolName: "selection",
                startMirroring: false
            )
            let stabilized = try stabilizedSelectionReadSnapshot(resolved)
            let lookupContext: WorkspaceLookupContext = if let lookupContextOverride {
                lookupContextOverride
            } else {
                await self.lookupContext(for: stabilized.snapshot)
            }
            return lookupContext.physicalizeSelection(stabilized.snapshot.selection)
        } catch let error as StabilizedSelectionReadSnapshotError {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }

    struct PathFormatter {
        struct RootMetadata {
            let rootPath: String
            let pathWithinRoot: String
        }

        let format: FilePathDisplay
        unowned let owner: MCPServerViewModel
        let projection: WorkspaceRootBindingProjection?
        let rootScope: WorkspaceLookupRootScope
        let displayPathOverrides: [String: String]
        let rootMetadataOverrides: [String: RootMetadata]

        init(
            format: FilePathDisplay,
            owner: MCPServerViewModel,
            projection: WorkspaceRootBindingProjection? = nil,
            rootScope: WorkspaceLookupRootScope = .allLoaded,
            displayPathOverrides: [String: String] = [:],
            rootMetadataOverrides: [String: RootMetadata] = [:]
        ) {
            self.format = format
            self.owner = owner
            self.projection = projection
            self.rootScope = rootScope
            self.displayPathOverrides = displayPathOverrides
            self.rootMetadataOverrides = rootMetadataOverrides
        }

        func displayPath(for file: WorkspaceFileRecord) async -> String {
            if let override = displayPathOverrides[file.standardizedFullPath] {
                return override
            }
            let store = await MainActor.run { owner.promptVM.workspaceFileContextStore }
            let roots = await store.rootRefs(scope: rootScope)
            let lookupContext = WorkspaceLookupContext(
                rootScope: rootScope,
                bindingProjection: projection
            )
            let labels = await lookupContext.logicalRootDisplayNamesByRootID(store: store)
            if format == .full,
               let metadata = projection?.projectedLogicalRootMetadata(forPhysicalPath: file.standardizedFullPath)
            {
                let rootName = labels[file.rootID]
                    ?? URL(fileURLWithPath: metadata.rootPath).lastPathComponent
                return metadata.pathWithinRoot.isEmpty
                    ? rootName
                    : "\(rootName)/\(metadata.pathWithinRoot)"
            }
            return lookupContext.logicalDisplayPath(
                for: file,
                roots: roots,
                rootDisplayNamesByRootID: labels,
                display: format
            ) ?? file.standardizedRelativePath
        }
    }

    struct TokenServices {
        unowned let owner: MCPServerViewModel

        func fullTokens(for entry: ResolvedPromptFileEntry) -> Int {
            if let content = entry.loadedContent {
                return TokenCalculationService.estimateTokens(for: content)
            }
            return 0
        }

        func sliceTokens(for entry: ResolvedPromptFileEntry, ranges: [LineRange]) async -> Int {
            guard let content = entry.loadedContent else { return 0 }
            let lines = content.components(separatedBy: .newlines)
            let selected = ranges.flatMap { range -> [String] in
                let start = max(1, range.start) - 1
                let end = min(lines.count, range.end) - 1
                guard start <= end, lines.indices.contains(start) else { return [] }
                return Array(lines[start ... end])
            }.joined(separator: "\n")
            return TokenCalculationService.estimateTokens(for: selected)
        }
    }

    enum SelectionReplyAssembler {
        struct SelectedEntry {
            let entry: ResolvedPromptFileEntry
            var ranges: [LineRange]? {
                entry.lineRanges
            }

            var file: WorkspaceFileRecord {
                entry.file
            }
        }

        struct SelectionCollections {
            let selected: [SelectedEntry]
            let invalid: [String]

            static var empty: SelectionCollections {
                SelectionCollections(selected: [], invalid: [])
            }
        }

        static func collect(
            from selection: StoredSelection,
            owner: MCPServerViewModel,
            rootScope: WorkspaceLookupRootScope = .allLoaded,
            contentPolicy: PromptContextAccountingContentPolicy = .loadContent,
            lookupContext: WorkspaceLookupContext? = nil,
            issuePathDisplay: FilePathDisplay = .relative
        ) async -> SelectionCollections {
            let store = await MainActor.run { owner.promptVM.workspaceFileContextStore }
            let effectiveLookupContext = lookupContext ?? WorkspaceLookupContext(
                rootScope: rootScope,
                bindingProjection: nil
            )
            let rootDisplayNames = await effectiveLookupContext.logicalRootDisplayNamesByRootID(
                store: store
            )
            let resolution = await PromptContextAccountingService().resolveEntries(
                selection: selection,
                store: store,
                rootScope: rootScope,
                profile: .uiAssisted,
                contentPolicy: contentPolicy
            )
            let roots = await store.rootRefs(scope: rootScope)
            let invalid = (resolution.missingPaths + resolution.invalidPaths).map { path in
                logicalIssuePath(
                    path,
                    roots: roots,
                    rootDisplayNamesByRootID: rootDisplayNames,
                    lookupContext: effectiveLookupContext,
                    display: issuePathDisplay
                )
            }.sorted(by: utf8Precedes)
            guard !Task.isCancelled else { return .empty }
            return SelectionCollections(
                selected: resolution.entries.map { SelectedEntry(entry: $0) },
                invalid: invalid
            )
        }

        static func logicalIssuePath(
            _ path: String,
            roots: [WorkspaceRootRef],
            rootDisplayNamesByRootID: [UUID: String],
            lookupContext: WorkspaceLookupContext,
            display: FilePathDisplay
        ) -> String {
            guard path.hasPrefix("/") else { return path }
            let absolute = StandardizedPath.absolute(path)
            let authorizingRoots = roots.filter {
                absolute == $0.standardizedFullPath || absolute.hasPrefix($0.standardizedFullPath + "/")
            }
            guard authorizingRoots.count == 1, let authorizedRoot = authorizingRoots.first else {
                return "unmapped:\(URL(fileURLWithPath: path).lastPathComponent)"
            }
            if let projected = lookupContext.bindingProjection?.projectedLogicalDisplayPath(
                forPhysicalPath: absolute,
                display: display
            ) {
                return projected
            }
            if display == .full {
                return absolute
            }
            if let label = rootDisplayNamesByRootID[authorizedRoot.id] {
                let relative = String(absolute.dropFirst(authorizedRoot.standardizedFullPath.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return relative.isEmpty ? label : "\(label)/\(relative)"
            }
            return "unmapped:\(URL(fileURLWithPath: path).lastPathComponent)"
        }

        private static func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
            lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }

        private static func pathMetadata(
            for file: WorkspaceFileRecord,
            entry _: ResolvedPromptFileEntry? = nil,
            formatter: PathFormatter
        ) async -> (rootPath: String, pathWithinRoot: String) {
            if let override = formatter.rootMetadataOverrides[file.standardizedFullPath] {
                let safeRootPath = override.rootPath.hasPrefix("/")
                    ? URL(fileURLWithPath: override.rootPath).lastPathComponent
                    : override.rootPath
                return (safeRootPath, override.pathWithinRoot)
            }
            let store = await MainActor.run { formatter.owner.promptVM.workspaceFileContextStore }
            let lookupContext = WorkspaceLookupContext(
                rootScope: formatter.rootScope,
                bindingProjection: formatter.projection
            )
            let labels = await lookupContext.logicalRootDisplayNamesByRootID(store: store)
            return (
                labels[file.rootID] ?? "workspace",
                file.standardizedRelativePath
            )
        }

        static func buildSelectedFilesReply(
            collections: SelectionCollections,
            formatter: PathFormatter,
            tokens: TokenServices,
            projection: MCPServerViewModel.CopyPresetProjectionConfig? = nil,
            entryResultsByFileID: [UUID: PromptEntriesEvaluation.EntryResult]? = nil
        ) async -> ToolResultDTOs.SelectedFilesReply {
            var files: [ToolResultDTOs.SelectedFileInfo] = []
            var fileSlices: [ToolResultDTOs.FileSliceDTO] = []

            for entry in collections.selected {
                let file = entry.file
                let displayPath = await formatter.displayPath(for: file)
                let metadata = await pathMetadata(for: file, entry: entry.entry, formatter: formatter)
                let ranges = entry.ranges ?? []
                let hasSlices = !ranges.isEmpty
                let entryResult = entryResultsByFileID?[file.id]
                let tokenCount = if let entryResult {
                    entryResult.displayTokens
                } else if hasSlices {
                    await tokens.sliceTokens(for: entry.entry, ranges: ranges)
                } else {
                    tokens.fullTokens(for: entry.entry)
                }

                if hasSlices {
                    let dtoRanges = ranges.map { ToolResultDTOs.LineRangeDTO(range: $0) }
                    fileSlices.append(.init(
                        path: displayPath,
                        ranges: dtoRanges,
                        rootPath: metadata.rootPath,
                        pathWithinRoot: metadata.pathWithinRoot
                    ))
                }

                let rangesDTOs = hasSlices ? ranges.map { ToolResultDTOs.LineRangeDTO(range: $0) } : nil
                let autoRenderMode = hasSlices ? "slice" : "full"

                files.append(
                    ToolResultDTOs.SelectedFileInfo(
                        path: displayPath,
                        tokens: tokenCount,
                        renderMode: autoRenderMode,
                        ranges: rangesDTOs,
                        isAuto: false,
                        codemapOrigin: nil,
                        copyPreset: nil,
                        rootPath: metadata.rootPath,
                        pathWithinRoot: metadata.pathWithinRoot
                    )
                )
            }

            var reply = ToolResultDTOs.SelectedFilesReply.accounted(files: files, slices: fileSlices)

            if let projection {
                reply.projectCopyPreset(includeFiles: projection.includeFiles)
            }

            return reply
        }

        static func makeSelectionReply(
            filesReply: ToolResultDTOs.SelectedFilesReply,
            collections: SelectionCollections,
            includeBlocks: Bool,
            display: FilePathDisplay,
            status: String,
            extraInvalid: [String],
            tokens: TokenServices? = nil,
            tokenStatsOverride: ToolResultDTOs.TokenStats? = nil,
            tokenAccountingOverride: ToolResultDTOs.TokenAccountingDTO? = nil,
            pathProjection: WorkspaceRootBindingProjection? = nil,
            displayPathOverrides: [String: String] = [:]
        ) async -> ToolResultDTOs.SelectionReply {
            var blocks: [String]? = nil
            if includeBlocks {
                let generated = await generateBlocks(
                    selected: collections.selected,
                    display: display,
                    projection: pathProjection,
                    displayPathOverrides: displayPathOverrides
                )
                blocks = generated
            }

            var invalid = collections.invalid
            for candidate in extraInvalid where !invalid.contains(candidate) {
                invalid.append(candidate)
            }

            // MCP replies never await an immediate recount. Use the latest published
            // active-tab snapshot only when no tab-scoped override was prepared, and do not
            // schedule a refresh from reply formatting itself.
            let needsFallbackPublished = tokenStatsOverride == nil || tokenAccountingOverride == nil
            let fallbackPublished: TokenCountingViewModel.PublishedTokenSnapshot? = if needsFallbackPublished {
                await MainActor.run {
                    tokens?.owner.promptVM.tokenCountingViewModel.latestPublishedTokenSnapshot(
                        for: nil,
                        scheduleRefreshIfNeeded: false
                    )
                }
            } else {
                nil
            }
            let tokenStats: ToolResultDTOs.TokenStats? = tokenStatsOverride
                ?? fallbackPublished.map(MCPServerViewModel.publishedTokenStats)
            let tokenAccounting = tokenAccountingOverride ?? fallbackPublished.map { snapshot in
                ToolResultDTOs.TokenAccountingDTO(
                    status: !snapshot.isComplete ? "incomplete" : (snapshot.isStale ? "stale" : "fresh"),
                    source: "active_tab_published",
                    refreshPending: snapshot.refreshPending,
                    incompleteComponents: snapshot.isComplete ? nil : ["published_snapshot"]
                )
            }

            return ToolResultDTOs.SelectionReply(
                files: filesReply.files,
                totalTokens: filesReply.totalTokens,
                status: status,
                invalidPaths: invalid.isEmpty ? nil : invalid,
                blocks: blocks,
                codeStructure: nil,
                fileSlices: filesReply.fileSlices,
                summary: filesReply.summary,
                userCopyCodeMapUsage: filesReply.userCopyCodeMapUsage,
                userChatCodeMapUsage: filesReply.userChatCodeMapUsage,
                userCopyTokens: filesReply.userCopyTokens,
                userChatTokens: filesReply.userChatTokens,
                normalizedCodeMapUsage: filesReply.normalizedCodeMapUsage,
                tokenStats: tokenStats,
                tokenAccounting: tokenAccounting,
                copyPresetProjection: filesReply.copyPresetProjection
            )
        }

        static func generateBlocks(
            selected: [SelectedEntry],
            display: FilePathDisplay,
            projection: WorkspaceRootBindingProjection? = nil,
            displayPathOverrides: [String: String] = [:]
        ) async -> [String] {
            PromptPackagingService.generateFileContents(
                selected.map(\.entry),
                filePathDisplay: display,
                displayPathResolver: { entry in
                    displayPathOverrides[entry.file.standardizedFullPath]
                        ?? projection?.projectedLogicalDisplayPath(
                            forPhysicalPath: entry.file.standardizedFullPath,
                            display: display
                        )
                }
            )
        }
    }
}
