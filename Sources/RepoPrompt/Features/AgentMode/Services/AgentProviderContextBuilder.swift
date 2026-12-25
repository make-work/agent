import Foundation
import RepoPromptWorkspaceContext

enum AgentProviderContextBuilder {
    static func initialFileTree(
        selection: StoredSelection,
        store: WorkspaceFileContextStore,
        lookupContext: WorkspaceLookupContext
    ) async -> String {
        let fileTree = await store.makeFileTreePresentation(
            selection: lookupContext.physicalizeSelection(selection),
            request: WorkspaceFileTreePresentationRequest(
                mode: .auto,
                filePathDisplay: .relative,
                onlyIncludeRootsWithSelectedFiles: false,
                includeLegend: true,
                rootScope: lookupContext.rootScope
            ),
            lookupContext: lookupContext,
            profile: .uiAssisted
        )
        return fileTree.content
    }

    static func forkFileContentsBlock(
        selection logicalSelection: StoredSelection,
        tokenCap: Int,
        store: WorkspaceFileContextStore,
        lookupContext: WorkspaceLookupContext,
        overTokenCapSummaryProvider: ((StoredSelection, WorkspaceLookupContext) async -> String?)? = nil,
        overTokenCapSummaryWillBegin: (() async -> Void)? = nil
    ) async -> String {
        let roots = await store.rootRefs(scope: lookupContext.rootScope)
        let rootDisplayNames = await lookupContext.logicalRootDisplayNamesByRootID(store: store)
        let displayPathResolver: (ResolvedPromptFileEntry) -> String? = { entry in
            lookupContext.logicalDisplayPath(
                for: entry.file,
                roots: roots,
                rootDisplayNamesByRootID: rootDisplayNames,
                display: .relative
            )
        }
        let accounting = await PromptContextAccountingService().calculatePromptStats(
            request: PromptContextAccountingRequest(
                selection: lookupContext.physicalizeSelection(logicalSelection),
                filePathDisplay: .relative,
                rootScope: lookupContext.rootScope,
                pathLocateProfile: .uiAssisted
            ),
            store: store,
            displayPathResolver: displayPathResolver
        )
        let entries = accounting.resolvedEntries
        let selectionTokens = accounting.tokenResult.totalTokenCountFilesOnly

        if selectionTokens > tokenCap {
            await overTokenCapSummaryWillBegin?()
            if let summary = await overTokenCapSummaryProvider?(logicalSelection, lookupContext),
               !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return summary
            }
            return "<selection_summary>\(entries.count) files, ~\(selectionTokens) tokens (contents omitted, exceeds \(tokenCap) token cap)</selection_summary>"
        }

        let contentBlocks = PromptPackagingService.generateFileContents(
            entries,
            filePathDisplay: .relative,
            displayPathResolver: displayPathResolver
        )
        guard !contentBlocks.isEmpty else { return "" }
        return """
        <file_contents>
        \(contentBlocks.joined(separator: "\n\n"))
        </file_contents>
        """
    }
}
