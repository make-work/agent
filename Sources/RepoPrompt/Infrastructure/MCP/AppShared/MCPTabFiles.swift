import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptMCPToolOutput
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// The folders, checkout and selection one file change in a bound tab works on. Each route
/// that serves a bound tab supplies this; the tools are written once against it.
struct MCPTabFiles {
    typealias SelectionChange = @Sendable (StoredSelection) -> StoredSelection

    let metadata: MCPRequestMetadata
    let workspaceID: UUID?
    let tabID: UUID
    let store: WorkspaceFileContextStore
    let lookup: WorkspaceLookupContext
    /// Decides between folders when a new file's relative path fits more than one.
    let selectedPaths: @Sendable () async -> Set<String>
    let requireCurrent: @Sendable () async throws -> Void
    /// Changes the newest selection of the tab. Returns nil when the call, its tab or its checkout
    /// is no longer current.
    let changeSelection: @Sendable (@escaping SelectionChange) async -> StoredSelection?
    /// Set for an Agent run, whose edits the user may have to review.
    var approvalScope: ApplyEditsApprovalScope?

    static func applyEdits(_ args: [String: Value], files: () async throws -> MCPTabFiles) async throws -> Value {
        try await MCPApplyEditsToolProvider.execute(args: args) {
            let files = try await files()
            return .init(
                metadata: files.metadata, workspaceID: files.workspaceID, tabID: files.tabID,
                store: files.store, lookup: files.lookup, approvalScope: files.approvalScope,
                selectedPaths: files.selectedPaths, requireCurrent: files.requireCurrent,
                mapFileError: { await MCPFileReadResources.fileError($0, path: $1, store: files.store) },
                selectCreated: { await files.selectCreated($0) }
            )
        }
    }

    static func performFileAction(
        _ args: [String: Value], files: @escaping @Sendable () async throws -> MCPTabFiles
    ) async throws -> Value {
        try await MCPFileActionExecution.reply(args: args) { action, path, content, newPath, ifExists, operationID in
            try Task.checkCancellation()
            await MCPToolExecutionHandlerPhaseContext.report(.fileActionsPreMutationChecks)
            let files = try await files()
            let execution = MCPFileActionExecution(
                store: files.store, selectedPaths: files.selectedPaths,
                mapError: { error, _, path in await MCPFileReadResources.fileError(error, path: path, store: files.store) }
            )
            return try await MCPDomainMutationCommitContext.checking(files.requireCurrent) {
                try await execution.perform(
                    action: action, path: path, content: content, newPath: newPath, ifExists: ifExists,
                    operationID: operationID, lookupContext: files.lookup
                ) { change in
                    guard case let .created(file) = change else { return nil }
                    return await files.selectCreated(file)
                }
            }
        }
    }

    /// Returns a warning when the new file isn't confirmed as selected.
    func selectCreated(_ file: WorkspaceFileRecord?) async -> String? {
        let warning = "The file was created, but its selection was not confirmed. Retry manage_selection for the same context_id."
        guard !Task.isCancelled, let file else { return warning }
        let added = lookup.logicalizeSelection(StoredSelection(selectedPaths: [file.standardizedFullPath])).selectedPaths
        guard let selection = await changeSelection({ [store] latest in
            WorkspaceSelectionMutationService(store: store)
                .mutatePreResolvedFullFilePaths(base: latest, absolutePaths: added, mode: .add)
        }) else { return warning }
        let selected = Set(StoredSelectionPathNormalization.standardizedPaths(selection.selectedPaths))
        return added.allSatisfy { selected.contains($0) && selection.slices[$0] == nil } ? nil : warning
    }
}

extension MCPTabFiles {
    /// What an outside app's read adds to the selection: the file, or only the lines it read.
    struct SelectedRead {
        private let physicalPath: String
        private let ranges: [LineRange]?

        init?(_ reply: ToolResultDTOs.ReadFileReply, requestedPath: String, physicalPath: String) {
            guard let read = AutoSliceSelection.readFileSelection(from: reply, fallbackPath: requestedPath) else { return nil }
            self.physicalPath = physicalPath
            ranges = if case let .slice(entry) = read { entry.ranges } else { nil }
        }

        /// The paths whose earlier edits must settle first. Empty for a whole file.
        func linePaths(_ lookup: WorkspaceLookupContext) -> [String] {
            guard ranges != nil else { return [] }
            return [physicalPath] + lookup.logicalizeSelection(StoredSelection(selectedPaths: [physicalPath])).selectedPaths
        }

        func added(to latest: StoredSelection, lookup: WorkspaceLookupContext) -> StoredSelection {
            let next = lookup.logicalizeSelection(
                lookup.physicalizeSelection(latest).addingRead(files: [physicalPath], slices: ranges.map { [physicalPath: $0] } ?? [:])
            )
            return StoredSelection(
                selectedPaths: next.selectedPaths, manualCodemapPaths: next.manualCodemapPaths,
                slices: next.slices, codemapAutoEnabled: false
            )
        }
    }
}

extension MCPDomainMutationCommitContext {
    static func checking<Answer>(
        _ requireCurrent: @escaping @Sendable () async throws -> Void, isolation: isolated (any Actor)? = #isolation,
        _ change: () async throws -> Answer
    ) async throws -> Answer {
        guard let controller else { return try await change() }
        return try await controllerTaskLocal.withValue(controller.checking(requireCurrent)) { try await change() }
    }
}

private extension DomainMutationCommitController {
    /// Checks the caller again around every step, so a call whose origin is gone writes nothing.
    func checking(_ requireCurrent: @escaping @Sendable () async throws -> Void) -> DomainMutationCommitController {
        DomainMutationCommitController(
            admitPhysicalTargets: { paths, mappings in
                try await requireCurrent()
                try await admitPhysicalTargets(paths, rootMappings: mappings)
                try await requireCurrent()
            }, physicalMutationGuard: {
                try await requireCurrent()
                let receipt = try await physicalMutationGuard()
                try await requireCurrent()
                return receipt
            }, physicalMutationCapability: {
                try await requireCurrent()
                let capability = try await physicalMutationCapability()
                try await requireCurrent()
                return capability
            }, willCommit: {
                try await requireCurrent()
                try await willCommit()
            }
        )
    }
}
