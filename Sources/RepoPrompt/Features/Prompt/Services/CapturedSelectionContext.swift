import Foundation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Frozen copy settings for context rendering without an active window or published UI metrics.
struct CapturedSelectionContext: Equatable {
    let config: PromptContextResolved
    let metaText: String
    let missingMeta: Bool
    let duplicatePrompt: Bool
    let onlyIncludeSelectedRoots: Bool
    var storedPrompts: [StoredPromptRecord] = []

    /// `display` applies to the file blocks, and to the file list too unless `listDisplay` is set.
    /// `locations` adds each file's folder and its path in there. `partial` reads no files for their
    /// token counts, leaves out the counts of the file tree and the Git diff, and says so.
    func render(
        selection: StoredSelection,
        prompt: String,
        tabID: UUID,
        files: WorkspaceFileContextStore,
        lookup: WorkspaceLookupContext,
        reviewGitContext: FrozenPromptGitReviewContext,
        include: Set<String>,
        display: FilePathDisplay,
        listDisplay: FilePathDisplay? = nil,
        diffBlocks: Bool = true,
        selectedTreeDisplay: FilePathDisplay? = nil,
        locations: Bool = false,
        partial: Bool = false
    ) async throws -> ToolResultDTOs.PromptContextDTO {
        let git = AutomaticReviewGitDiffCoordinator(dependencies: .live(store: files))
        var counted = config
        if partial {
            counted.includeFileTree = false
            counted.gitInclusion = .none
        }
        let request = PromptContextPreAssemblyRequest(
            cfg: counted,
            selection: selection,
            store: files,
            lookupContext: lookup,
            filePathDisplay: display,
            onlyIncludeRootsWithSelectedFiles: onlyIncludeSelectedRoots,
            contentPolicy: partial && !include.contains("files") ? .cachedOnly : .loadContent,
            selectedGitDiffFolderPolicy: .expandFolders,
            reviewGitContext: reviewGitContext,
            sourceTabID: tabID,
            selectedGitDiffProvider: { await git.resolve($0) },
            completeGitDiffProvider: { await completeDiff(files: files, lookup: lookup, reviewGitContext: reviewGitContext) }
        )
        if !partial {
            try await PromptSelectedFileContentRequirement.awaitAppliedIngress(selection: selection, lookupContext: lookup, store: files)
        }
        return try await PromptContextPreAssemblyService.withResolved(request) { assembly in
            let blocks = !include.contains("files") ? nil : PromptPackagingService.generateFileBlocksDetailed(
                files: diffBlocks ? assembly.entries : assembly.entries.filter { $0.role != .authorizedGitDiffArtifact },
                filePathDisplay: display,
                displayPathResolver: { displayPath($0, in: assembly, display: display) }
            )
            let infos = await fileInfos(in: assembly, display: listDisplay ?? display, locations: locations)
            try Task.checkCancellation()
            let fileSlices = infos.compactMap { info in info.ranges.map {
                ToolResultDTOs.FileSliceDTO(path: info.path, ranges: $0, rootPath: info.rootPath, pathWithinRoot: info.pathWithinRoot)
            } }
            var selected = ToolResultDTOs.SelectedFilesReply.accounted(files: infos, slices: fileSlices)
            selected.projectCopyPreset(includeFiles: config.includeFiles)
            let selectedTokens = selected.totalTokens
            let components = TokenCalculationService.calculateComponentBreakdown(
                promptText: config.includeUserPrompt ? prompt : "", selectedInstructionsText: metaText,
                fileTreeText: assembly.fileTreeContent ?? "", gitDiffText: assembly.gitDiff, metadataText: nil,
                duplicateUserInstructionsAtTop: duplicatePrompt
            )
            func issuePath(_ path: String) -> String {
                MCPServerViewModel.SelectionReplyAssembler.logicalIssuePath(
                    path, roots: assembly.roots, rootDisplayNamesByRootID: assembly.logicalRootDisplayNamesByRootID,
                    lookupContext: lookup, display: listDisplay ?? display
                )
            }
            let unavailable = partial
                ? assembly.missingPaths + assembly.invalidPaths : PromptSelectedFileContentRequirement.unavailablePaths(in: assembly)
            let missing = unavailable.map(issuePath) + assembly.rejectedArtifactDiagnostics
            var incomplete: [String] = []
            if !missing.isEmpty || partial && assembly.entries.contains(where: { $0.loadedContent == nil }) { incomplete.append("files") }
            if counted.rendersFileTree != config.rendersFileTree { incomplete.append("file_tree") }
            if counted.gitInclusion != config.gitInclusion, assembly.gitDiff == nil { incomplete.append("git") }
            if missingMeta { incomplete.append("meta") }
            let accounting = ToolResultDTOs.TokenAccountingDTO(
                status: incomplete.isEmpty ? "fresh" : "incomplete",
                source: "captured_selection",
                refreshPending: false,
                incompleteComponents: incomplete.isEmpty ? nil : incomplete
            )
            var notes = MCPSelectionArguments.ignoredCodeMapNotice(for: selection)
            if !missing.isEmpty { notes.append("Unavailable selected paths: " + missing.joined(separator: ", ")) }
            if !incomplete.isEmpty { notes.append("Partial token estimate for " + incomplete.joined(separator: ", ")) }
            let contentTokens = (selected.summary?.fullTokens ?? 0) + (selected.summary?.sliceTokens ?? 0)
            func stats(_ files: Int, _ content: Int?) -> ToolResultDTOs.TokenStats {
                .from(breakdown: components, files: files, content: content.flatMap { $0 > 0 ? $0 : nil })
            }
            let scope = ToolResultDTOs.WorktreeScopeDTO.sessionBound(from: lookup.bindingProjection)
            var tree = (roots: assembly.roots.count, usesLegend: true, text: assembly.fileTreeContent ?? "")
            if include.contains("tree"), let selectedTreeDisplay {
                let selected = await files.makeFileTreePresentation(
                    selection: assembly.physicalSelection,
                    request: .init(
                        mode: .selected, filePathDisplay: selectedTreeDisplay, onlyIncludeRootsWithSelectedFiles: false,
                        includeLegend: true, rootScope: lookup.rootScope
                    ),
                    lookupContext: lookup
                )
                tree = (selected.rootCount, selected.usesLegend, selected.content)
            }
            var context = ToolResultDTOs.PromptContextDTO(
                prompt: include.contains("prompt") ? prompt : "",
                selection: include.contains("selection") ? selected : nil,
                fileBlocks: blocks?.map(\.text),
                fileTree: include.contains("tree") ? .init(rootsCount: tree.roots, usesLegend: tree.usesLegend, tree: tree.text, note: nil, worktreeScope: scope) : nil,
                tokenStats: include.contains("tokens") ? stats(selectedTokens, contentTokens) : nil,
                userTokenStats: nil,
                tokenStatsNote: notes.isEmpty ? nil : notes.joined(separator: ". "), tokenAccounting: accounting,
                copyPreset: nil,
                copyPresets: nil,
                worktreeScope: scope
            )
            context.unresolvedPaths = (assembly.missingPaths + assembly.invalidPaths).map(issuePath).sorted() + assembly.rejectedArtifactDiagnostics
            return context
        }
    }

    /// The text the user would get from the Copy button with these settings, and the files in it.
    func clipboard(
        selection: StoredSelection,
        prompt: String,
        tabID: UUID,
        files: WorkspaceFileContextStore,
        lookup: WorkspaceLookupContext,
        reviewGitContext: FrozenPromptGitReviewContext,
        display: FilePathDisplay,
        settings: GlobalSettingsStore
    ) async throws -> (text: String, files: [ToolResultDTOs.SelectedFileInfo]) {
        let git = AutomaticReviewGitDiffCoordinator(dependencies: .live(store: files))
        let request = PromptContextPreAssemblyRequest(
            cfg: config,
            selection: selection,
            store: files,
            lookupContext: lookup,
            filePathDisplay: display,
            onlyIncludeRootsWithSelectedFiles: onlyIncludeSelectedRoots,
            selectedGitDiffFolderPolicy: .filesOnly,
            selectedGitDiffLookupProfile: .mcpSelection,
            selectedGitDiffArtifactPolicy: .respectGitInclusion,
            reviewGitContext: reviewGitContext,
            sourceTabID: tabID,
            selectedGitDiffProvider: { await git.resolve($0) },
            completeGitDiffProvider: { await completeDiff(files: files, lookup: lookup, reviewGitContext: reviewGitContext) }
        )
        try await PromptSelectedFileContentRequirement.awaitAppliedIngress(selection: selection, lookupContext: lookup, store: files)
        return try await PromptContextPreAssemblyService.withResolved(request) { assembly in
            let text = await PromptPackagingService.generateClipboardContent(
                metaInstructions: storedPrompts.map { MetaInstruction(title: $0.title, content: $0.content) },
                userInstructions: config.includeUserPrompt ? prompt : "",
                files: assembly.entries,
                fileTreeContent: assembly.fileTreeContent,
                gitDiff: assembly.gitDiff,
                includeSavedPrompts: !storedPrompts.isEmpty,
                includeFiles: config.includeFiles,
                includeUserPrompt: config.includeUserPrompt,
                filePathDisplay: display,
                includeDatetimeInUserInstructions: settings.includeDatetimeInUserInstructions(),
                promptSectionsOrder: PromptViewModel.resolvedPromptSectionOrder(raw: settings.promptSectionsOrderRaw()),
                disabledPromptSections: [],
                duplicateUserInstructionsAtTop: duplicatePrompt,
                displayPathResolver: { assembly.displayPath(for: $0) }
            )
            return await (text, config.includeFiles ? fileInfos(in: assembly, display: display, locations: true) : [])
        }
    }

    private func completeDiff(
        files: WorkspaceFileContextStore, lookup: WorkspaceLookupContext, reviewGitContext: FrozenPromptGitReviewContext
    ) async -> String? {
        let roots = await files.rootRefs(scope: lookup.rootScope.excludingWorkspaceGitData)
        guard let rootPath = reviewGitContext.completeDiffRootPath,
              roots.contains(where: { StandardizedPath.isDescendant(rootPath, of: GitRepoRootAuthorization.canonicalPath($0.standardizedFullPath)) })
        else { return PromptContextGitDiffPolicy.unavailableCompleteGitDiffMessage }
        return await OraclePromptPackaging.resolveCompleteGitDiff(rootPath: rootPath, compareIntent: reviewGitContext.compareIntent, requiresExactRoot: true)
    }

    private func displayPath(_ entry: ResolvedPromptFileEntry, in assembly: PromptContextPreAssemblyResult, display: FilePathDisplay) -> String {
        assembly.artifactDisplayAliases[entry.file.standardizedFullPath] ?? assembly.displayPath(for: entry, display: display) ?? entry.file.standardizedRelativePath
    }

    private func fileInfos(
        in assembly: PromptContextPreAssemblyResult, display: FilePathDisplay, locations: Bool
    ) async -> [ToolResultDTOs.SelectedFileInfo] {
        let snapshots = await PromptContextAccountingService().makePromptFileEntrySnapshots(
            from: assembly.entries, filePathDisplay: display,
            displayPathResolver: { displayPath($0, in: assembly, display: display) }
        )
        let evaluation = await TokenCalculationService().evaluatePromptEntries(snapshots)
        return assembly.entries.map { entry in
            let metric = evaluation.entryResultsByFileID[entry.file.id]
            let mode = metric?.renderMode.rawValue ?? "full"
            let alias = assembly.artifactDisplayAliases[entry.file.standardizedFullPath]
            return ToolResultDTOs.SelectedFileInfo(
                path: displayPath(entry, in: assembly, display: display),
                tokens: metric?.displayTokens ?? 0,
                renderMode: mode,
                ranges: entry.lineRanges?.map(ToolResultDTOs.LineRangeDTO.init(range:)),
                copyPreset: nil,
                rootPath: !locations ? nil : alias == nil
                    ? assembly.logicalRootDisplayNamesByRootID[entry.file.rootID] ?? "workspace" : "_git_data",
                pathWithinRoot: !locations ? nil : alias.map { $0.hasPrefix("_git_data/") ? String($0.dropFirst("_git_data/".count)) : $0 }
                    ?? entry.file.standardizedRelativePath
            )
        }
    }
}

extension CapturedSelectionContext {
    init(
        workspaceID: UUID, preset: CopyPreset, customizations: CopyCustomizations?, selectedPromptIDs: [UUID],
        settings: GlobalSettingsStore
    ) throws {
        let copy = settings.values.copy[workspaceID] ?? CopyGlobalSettings(workspaceID: workspaceID)
        let manual = preset.builtInKind == .manual
        let config = PromptViewModel.resolvePromptContext(
            preset,
            custom: customizations,
            fileTreeOption: (manual ? copy.manualFileTreeOption : nil) ?? copy.fileTreeOption,
            gitMode: (manual ? copy.manualGitInclusion : nil) ?? copy.gitInclusion
        )
        let ids = Set(config.storedPromptIds?.isEmpty == false ? config.storedPromptIds! : config.includeMetaPrompts ? selectedPromptIDs : [])
        let prompts = try ids.isEmpty ? [] : OraclePromptPackaging.storedPrompts().filter { ids.contains($0.id) }
        self.init(
            config: config,
            metaText: prompts.map(\.content).joined(separator: "\n\n"),
            missingMeta: !ids.isSubset(of: Set(prompts.map(\.id))),
            duplicatePrompt: settings.duplicateUserInstructionsAtTop(),
            onlyIncludeSelectedRoots: UserDefaults.standard.object(forKey: "onlyIncludeRootsWithSelectedFiles") as? Bool ?? true,
            storedPrompts: prompts
        )
    }
}

extension ToolResultDTOs.PromptContextDTO {
    func selectionReply(status: String, invalid: [String] = []) -> ToolResultDTOs.SelectionReply {
        let diagnostics = invalid + [tokenStatsNote].compactMap(\.self)
        return .init(
            files: selection?.files,
            totalTokens: selection?.totalTokens,
            status: status,
            invalidPaths: diagnostics.isEmpty ? nil : diagnostics,
            blocks: fileBlocks,
            fileSlices: selection?.fileSlices,
            summary: selection?.summary,
            userCopyTokens: selection?.userCopyTokens,
            tokenStats: tokenStats,
            tokenAccounting: tokenAccounting,
            copyPresetProjection: selection?.copyPresetProjection
        )
    }
}
