import Foundation
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension MCPServerViewModel {
    enum SelectionReplyIngressPolicy: Equatable {
        case awaitPending
        case alreadyAwaited
    }

    struct CanonicalSelectionReadSnapshot: Equatable {
        let selection: StoredSelection
        let selectionRevision: UInt64
    }

    enum StabilizedSelectionReadSnapshotError: LocalizedError, Equatable {
        case canonicalTabUnavailable(workspaceID: UUID?, tabID: UUID)

        var errorDescription: String? {
            switch self {
            case let .canonicalTabUnavailable(workspaceID, tabID):
                let workspace = workspaceID?.uuidString ?? "unknown"
                return "Canonical selection is unavailable for workspace \(workspace), tab \(tabID.uuidString). Rebind the tab context and retry."
            }
        }
    }

    @MainActor
    private func canonicalSelectionReadSnapshot(
        for context: MCPTabContextSnapshot
    ) -> CanonicalSelectionReadSnapshot? {
        guard let manager = workspaceManager else { return nil }

        let identity: WorkspaceSelectionIdentity
        if let workspaceID = context.workspaceID {
            identity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: context.tabID)
        } else {
            guard let workspace = manager.workspaces.first(where: { workspace in
                workspace.composeTabs.contains(where: { $0.id == context.tabID })
            }) else { return nil }
            identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: context.tabID)
        }

        guard let selection = manager.composeTab(for: identity)?.selection else { return nil }
        return CanonicalSelectionReadSnapshot(
            selection: selection,
            selectionRevision: manager.selectionRevisionForMCP(
                workspaceID: identity.workspaceID,
                tabID: identity.tabID
            )
        )
    }

    @MainActor
    func stabilizedVirtualSelection(for context: MCPTabContextSnapshot) async -> StoredSelection {
        await stabilizedVirtualContext(for: context).selection
    }

    @MainActor
    func stabilizedVirtualContext(for context: MCPTabContextSnapshot) async -> MCPTabContextSnapshot {
        // For any tab-bound virtual context (including runs), prefer latest stored tab selection.
        // This prevents resurrecting stale slices from the run snapshot after the user clears them.
        guard let canonical = canonicalSelectionReadSnapshot(for: context) else { return context }
        var stabilized = context
        stabilized.selection = canonical.selection
        stabilized.selectionRevision = canonical.selectionRevision
        return stabilized
    }

    @MainActor
    func stabilizedSelectionReadSnapshot(
        _ resolved: MCPResolvedTabContextSnapshot
    ) throws -> MCPResolvedTabContextSnapshot {
        guard let canonical = canonicalSelectionReadSnapshot(for: resolved.snapshot) else {
            throw StabilizedSelectionReadSnapshotError.canonicalTabUnavailable(
                workspaceID: resolved.snapshot.workspaceID,
                tabID: resolved.snapshot.tabID
            )
        }

        var stabilized = resolved
        stabilized.snapshot.selection = canonical.selection
        stabilized.snapshot.selectionRevision = canonical.selectionRevision
        return stabilized
    }

    @MainActor
    func evaluateVirtualPromptEntries(
        for selection: StoredSelection,
        rootScope: WorkspaceLookupRootScope = .allLoaded
    ) async -> PromptEntriesEvaluation {
        let accounting = await PromptContextAccountingService().calculatePromptStats(
            request: PromptContextAccountingRequest(
                selection: selection,
                filePathDisplay: promptVM.filePathDisplayOption,
                rootScope: rootScope,
                pathLocateProfile: .uiAssisted
            ),
            store: promptVM.workspaceFileContextStore,
            lookupContext: WorkspaceLookupContext(rootScope: rootScope, bindingProjection: nil)
        )
        return await TokenCalculationService().evaluatePromptEntries(accounting.promptFileEntrySnapshots)
    }

    @MainActor
    private func virtualSelectionFileTreeText(
        selection: StoredSelection,
        resolvedContext: PromptContextResolved,
        lookupContext: WorkspaceLookupContext
    ) async -> String {
        guard resolvedContext.rendersFileTree else { return "" }
        let store = promptVM.workspaceFileContextStore
        let presentation = await store.makeFileTreePresentation(
            selection: lookupContext.physicalizeSelection(selection),
            request: WorkspaceFileTreePresentationRequest(
                mode: WorkspaceFileTreePresentationMode(fileTreeOption: resolvedContext.effectiveFileTreeMode),
                filePathDisplay: promptVM.filePathDisplayOption,
                onlyIncludeRootsWithSelectedFiles: promptVM.onlyIncludeRootsWithSelectedFiles,
                includeLegend: true,
                rootScope: lookupContext.rootScope
            ),
            lookupContext: lookupContext,
            profile: .uiAssisted
        )
        return presentation.content
    }

    @MainActor
    private func virtualSelectionGitDiffText(
        for selection: StoredSelection,
        resolvedContext: PromptContextResolved,
        lookupContext: WorkspaceLookupContext,
        context: MCPTabContextSnapshot
    ) async -> String? {
        switch resolvedContext.gitInclusion {
        case .none:
            return nil
        case .selected:
            let pathResolution = await WorkspaceGitDiffSelectionResolver.resolveSelectedGitDiffPaths(
                for: lookupContext.physicalizeSelection(selection),
                store: promptVM.workspaceFileContextStore,
                rootScope: lookupContext.rootScope,
                folderPolicy: .filesOnly,
                profile: .mcpSelection,
                allowFilesystemFallback: lookupContext.rootScope.allowsSelectedGitDiffFilesystemFallback,
                excluding: []
            )
            let reviewGitContext = await promptVM.freezePromptGitReviewContext(
                workspaceID: context.workspaceID,
                tabID: context.tabID,
                sessionID: context.activeAgentSessionID,
                bindings: context.worktreeBindings
            )
            return await AutomaticReviewGitDiffCoordinator().resolve(
                AutomaticReviewGitDiffRequest(
                    pathResolution: pathResolution,
                    compareIntent: reviewGitContext.compareIntent,
                    displayContext: reviewGitContext.displayContext
                )
            ).text
        case .complete:
            guard lookupContext.bindingProjection == nil else {
                return PromptContextGitDiffPolicy.deferredCompleteWorktreeGitDiffMessage
            }
            return await promptVM.gitViewModel.getDiffUsing(inclusionMode: .all, forceRefreshStatus: true)
        }
    }

    @MainActor
    func buildVirtualTokenBreakdown(
        for context: MCPTabContextSnapshot,
        resolvedContext: PromptContextResolved,
        lookupContext: WorkspaceLookupContext
    ) async -> TokenComponentBreakdown {
        let selectedInstructionsText = promptVM.metaInstructions(
            for: resolvedContext,
            selectedPromptIDsOverride: context.selectedMetaPromptIDs
        )
        .map(\.content)
        .joined(separator: "\n\n")
        let isActiveWorkspaceBound = context.workspaceID == nil || context.workspaceID == workspaceManager?.activeWorkspace?.id
        let fileTreeText = isActiveWorkspaceBound
            ? await virtualSelectionFileTreeText(
                selection: context.selection,
                resolvedContext: resolvedContext,
                lookupContext: lookupContext
            )
            : ""
        let gitDiffText = isActiveWorkspaceBound
            ? await virtualSelectionGitDiffText(
                for: context.selection,
                resolvedContext: resolvedContext,
                lookupContext: lookupContext,
                context: context
            )
            : nil
        let promptText = resolvedContext.includeUserPrompt ? context.promptText : ""
        let duplicateUserPrompt = resolvedContext.includeUserPrompt ? promptVM.duplicateUserInstructionsAtTop : false
        return TokenCalculationService.calculateComponentBreakdown(
            promptText: promptText,
            selectedInstructionsText: selectedInstructionsText,
            fileTreeText: fileTreeText,
            gitDiffText: gitDiffText,
            metadataText: nil,
            duplicateUserInstructionsAtTop: duplicateUserPrompt
        )
    }

    @MainActor
    func buildSelectionPreviewReply(
        selection: StoredSelection,
        includeBlocks: Bool,
        display: FilePathDisplay,
        extraInvalid: [String],
        viewMode: String?,
        lookupContext: WorkspaceLookupContext = .visibleWorkspace,
        virtualContext: MCPTabContextSnapshot? = nil,
        reviewGitContext: FrozenPromptGitReviewContext? = nil
    ) async -> ToolResultDTOs.SelectionReply {
        await buildTabSelectionReply(
            from: selection,
            includeBlocks: includeBlocks,
            display: display,
            extraInvalid: extraInvalid,
            viewMode: viewMode,
            virtualContext: virtualContext,
            lookupContextOverride: lookupContext,
            ingressPolicy: .alreadyAwaited,
            reviewGitContextOverride: reviewGitContext,
            statusOverride: "preview"
        )
    }

    @MainActor
    func buildTabSelectionReply(
        from selection: StoredSelection,
        includeBlocks: Bool,
        display: FilePathDisplay,
        extraInvalid: [String] = [],
        viewMode: String? = nil,
        virtualContext: MCPTabContextSnapshot? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil,
        ingressPolicy: SelectionReplyIngressPolicy = .awaitPending,
        reviewGitContextOverride: FrozenPromptGitReviewContext? = nil,
        statusOverride: String = "ok"
    ) async -> ToolResultDTOs.SelectionReply {
        await buildTabSelectionReplyCore(
            from: selection,
            includeBlocks: includeBlocks,
            display: display,
            extraInvalid: extraInvalid,
            viewMode: viewMode,
            virtualContext: virtualContext,
            lookupContextOverride: lookupContextOverride,
            ingressPolicy: ingressPolicy,
            reviewGitContextOverride: reviewGitContextOverride,
            allowsTokenRefresh: true,
            statusOverride: statusOverride
        )
    }

    @MainActor
    func buildBorrowedTabSelectionReply(
        from selection: StoredSelection,
        includeBlocks: Bool,
        display: FilePathDisplay,
        lookupContext: WorkspaceLookupContext
    ) async -> ToolResultDTOs.SelectionReply {
        await buildTabSelectionReplyCore(
            from: selection,
            includeBlocks: includeBlocks,
            display: display,
            lookupContextOverride: lookupContext,
            ingressPolicy: .alreadyAwaited,
            allowsTokenRefresh: false
        )
    }

    @MainActor
    private func buildTabSelectionReplyCore(
        from selection: StoredSelection,
        includeBlocks: Bool,
        display: FilePathDisplay,
        extraInvalid: [String] = [],
        viewMode: String? = nil,
        virtualContext: MCPTabContextSnapshot? = nil,
        lookupContextOverride: WorkspaceLookupContext? = nil,
        ingressPolicy: SelectionReplyIngressPolicy = .awaitPending,
        reviewGitContextOverride: FrozenPromptGitReviewContext? = nil,
        allowsTokenRefresh: Bool,
        statusOverride: String = "ok"
    ) async -> ToolResultDTOs.SelectionReply {
        let lookupContext = if let lookupContextOverride {
            lookupContextOverride
        } else if let virtualContext {
            await lookupContext(for: virtualContext)
        } else {
            WorkspaceLookupContext.visibleWorkspace
        }
        if ingressPolicy == .awaitPending {
            _ = await promptVM.workspaceFileContextStore.awaitAppliedIngress(rootScope: lookupContext.rootScope)
        }
        let effectiveSelection = lookupContext.physicalizeSelection(selection)
        let selectionHasGitArtifactCandidates = !SelectedGitArtifactSelectionClassifier
            .artifactCandidatePaths(from: effectiveSelection, capability: nil)
            .isEmpty
        let artifactAuthorization: SelectedGitArtifactAuthorizationResult
        if selectionHasGitArtifactCandidates {
            let reviewGitContext = if let reviewGitContextOverride {
                reviewGitContextOverride
            } else {
                await promptVM.freezePromptGitReviewContext(
                    workspaceID: virtualContext?.workspaceID,
                    tabID: virtualContext?.tabID,
                    sessionID: virtualContext?.activeAgentSessionID,
                    bindings: virtualContext?.worktreeBindings ?? [],
                    base: "HEAD"
                )
            }
            artifactAuthorization = await authorizeSelectedGitArtifacts(
                selection: effectiveSelection,
                reviewGitContext: reviewGitContext
            )
        } else {
            artifactAuthorization = SelectedGitArtifactAuthorizationResult(
                entries: [],
                consumedSelectionPaths: [],
                dispositions: []
            )
        }
        let ordinarySelection = selectionExcludingArtifacts(
            effectiveSelection,
            excluding: artifactAuthorization.consumedSelectionPaths
        )
        let ordinaryCollections = await SelectionReplyAssembler.collect(
            from: ordinarySelection,
            owner: self,
            rootScope: lookupContext.rootScope.excludingWorkspaceGitData,
            contentPolicy: includeBlocks ? .loadContent : .cachedOnly,
            lookupContext: WorkspaceLookupContext(
                rootScope: lookupContext.rootScope.excludingWorkspaceGitData,
                bindingProjection: lookupContext.bindingProjection
            ),
            issuePathDisplay: display
        )
        let collections = overlaySelectedGitArtifacts(
            artifactAuthorization,
            onto: ordinaryCollections
        )
        let resolvedPromptContext = promptVM.resolvePromptContext()
        let accountingContext = virtualContext ?? MCPTabContextSnapshot(
            tabID: promptVM.activeComposeTabID ?? UUID(),
            windowID: windowID,
            workspaceID: workspaceManager?.activeWorkspace?.id,
            promptText: promptVM.promptText,
            selection: effectiveSelection,
            selectedMetaPromptIDs: [],
            tabName: "Active",
            runID: nil,
            explicitlyBound: false
        )
        let useActivePublishedSnapshot = virtualContext == nil && allowsTokenRefresh
        let preparedAccounting = await prepareMCPTokenAccounting(
            context: accountingContext,
            effectiveSelection: effectiveSelection,
            collections: collections,
            resolvedContext: resolvedPromptContext,
            lookupContext: lookupContext,
            presentationActiveContext: useActivePublishedSnapshot,
            allowActivePublishedSnapshotRefresh: allowsTokenRefresh,
            allowVirtualTokenRefresh: allowsTokenRefresh
        )
        let artifactRootMetadata: [String: PathFormatter.RootMetadata] = Dictionary(
            uniqueKeysWithValues: artifactAuthorization.displayAliasesByAbsolutePath.compactMap { path, alias in
                guard artifactAuthorization.entries.contains(where: {
                    $0.file.standardizedFullPath == path
                }) else { return nil }
                let pathWithinRoot = alias.hasPrefix("_git_data/")
                    ? String(alias.dropFirst("_git_data/".count))
                    : alias
                return (
                    path,
                    PathFormatter.RootMetadata(
                        rootPath: "_git_data",
                        pathWithinRoot: pathWithinRoot
                    )
                )
            }
        )
        let formatter = PathFormatter(
            format: display,
            owner: self,
            projection: lookupContext.bindingProjection,
            rootScope: lookupContext.rootScope,
            displayPathOverrides: artifactAuthorization.displayAliasesByAbsolutePath,
            rootMetadataOverrides: artifactRootMetadata
        )
        let tokens = TokenServices(owner: self)

        let filesReply = await SelectionReplyAssembler.buildSelectedFilesReply(
            collections: collections,
            formatter: formatter,
            tokens: tokens,
            entryResultsByFileID: preparedAccounting.entryResultsByFileID
        )

        let filesContentTokens = (filesReply.summary?.fullTokens ?? 0) + (filesReply.summary?.sliceTokens ?? 0)
        let tokenStatsOverride = Self.makeTokenStats(
            filesTokens: filesReply.totalTokens,
            filesContentTokens: filesContentTokens > 0 ? filesContentTokens : nil,
            breakdown: preparedAccounting.breakdown
        )

        return await SelectionReplyAssembler.makeSelectionReply(
            filesReply: filesReply,
            collections: collections,
            includeBlocks: includeBlocks,
            display: display,
            status: statusOverride,
            extraInvalid: extraInvalid + artifactAuthorization.rejectedDisplayDiagnostics + MCPSelectionArguments.ignoredCodeMapNotice(for: selection),
            tokens: tokens,
            tokenStatsOverride: tokenStatsOverride,
            tokenAccountingOverride: preparedAccounting.tokenAccounting,
            pathProjection: lookupContext.bindingProjection,
            displayPathOverrides: artifactAuthorization.displayAliasesByAbsolutePath
        )
    }

    private func authorizeSelectedGitArtifacts(
        selection: StoredSelection,
        reviewGitContext: FrozenPromptGitReviewContext
    ) async -> SelectedGitArtifactAuthorizationResult {
        guard let capability = reviewGitContext.artifactCapability else {
            return SelectedGitArtifactAuthorizationResult(
                entries: [],
                consumedSelectionPaths: [],
                dispositions: []
            )
        }
        return await SelectedGitDiffArtifactAuthorizationService().authorize(
            SelectedGitArtifactAuthorizationRequest(
                physicalSelection: selection,
                capability: capability,
                store: promptVM.workspaceFileContextStore
            )
        )
    }

    private func selectionExcludingArtifacts(
        _ selection: StoredSelection,
        excluding consumedPaths: Set<String>
    ) -> StoredSelection {
        guard !consumedPaths.isEmpty else { return selection }
        let normalizedConsumed = Set(
            consumedPaths.compactMap(StoredSelectionPathNormalization.standardizedPath)
        )
        func isConsumed(_ path: String) -> Bool {
            consumedPaths.contains(path)
                || StoredSelectionPathNormalization.standardizedPath(path)
                .map(normalizedConsumed.contains) == true
        }
        return StoredSelection(
            selectedPaths: selection.selectedPaths.filter { !isConsumed($0) },
            manualCodemapPaths: selection.manualCodemapPaths,
            slices: selection.slices.filter { !isConsumed($0.key) },
            codemapAutoEnabled: selection.codemapAutoEnabled
        )
    }

    private func overlaySelectedGitArtifacts(
        _ authorization: SelectedGitArtifactAuthorizationResult,
        onto collections: SelectionReplyAssembler.SelectionCollections
    ) -> SelectionReplyAssembler.SelectionCollections {
        let artifactEntries = authorization.entries.map {
            SelectionReplyAssembler.SelectedEntry(entry: $0)
        }
        guard !artifactEntries.isEmpty else { return collections }
        return SelectionReplyAssembler.SelectionCollections(
            selected: artifactEntries + collections.selected,
            invalid: collections.invalid
        )
    }

    // MARK: - Unified Selection Reply Builder

    /// Unified entry point to build a selection reply from a resolved tab-context snapshot.
    @MainActor
    func buildCurrentSelectionReply(
        includeBlocks: Bool,
        display: FilePathDisplay,
        extraInvalid: [String] = [],
        viewMode: String? = nil,
        resolvedContext: MCPResolvedTabContextSnapshot,
        lookupContext: WorkspaceLookupContext
    ) async -> ToolResultDTOs.SelectionReply {
        var context = resolvedContext.snapshot
        context = await stabilizedVirtualContext(for: context)
        return await buildTabSelectionReply(
            from: context.selection,
            includeBlocks: includeBlocks,
            display: display,
            extraInvalid: extraInvalid,
            viewMode: viewMode,
            virtualContext: context,
            lookupContextOverride: lookupContext,
            ingressPolicy: .alreadyAwaited
        )
    }

    @MainActor
    func buildSelectionMutationReply(
        from selection: StoredSelection,
        includeBlocks: Bool,
        display: FilePathDisplay,
        extraInvalid: [String] = [],
        viewMode: String? = nil,
        virtualContext: MCPTabContextSnapshot?,
        lookupContext: WorkspaceLookupContext,
        reviewGitContext: FrozenPromptGitReviewContext? = nil
    ) async -> ToolResultDTOs.SelectionReply {
        var effectiveSelection = selection
        var effectiveVirtualContext = virtualContext
        if var context = virtualContext {
            context = await stabilizedVirtualContext(for: context)
            effectiveSelection = context.selection
            effectiveVirtualContext = context
        }
        return await buildTabSelectionReply(
            from: effectiveSelection,
            includeBlocks: includeBlocks,
            display: display,
            extraInvalid: extraInvalid,
            viewMode: viewMode,
            virtualContext: effectiveVirtualContext,
            lookupContextOverride: lookupContext,
            ingressPolicy: .alreadyAwaited,
            reviewGitContextOverride: reviewGitContext
        )
    }

    func selectedFilesWithStats(resolvedContext: MCPResolvedTabContextSnapshot) async -> ToolResultDTOs.SelectedFilesReply {
        let collections = await selectionCollections(for: resolvedContext.snapshot)
        let lookupContext = await lookupContext(for: resolvedContext.snapshot)
        let formatter = PathFormatter(
            format: .relative,
            owner: self,
            projection: lookupContext.bindingProjection,
            rootScope: lookupContext.rootScope
        )
        let tokens = TokenServices(owner: self)
        return await SelectionReplyAssembler.buildSelectedFilesReply(
            collections: collections,
            formatter: formatter,
            tokens: tokens
        )
    }

    // MARK: - Unmapped Paths Helper
}
