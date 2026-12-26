import Foundation
import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Counting the tokens of a large selection can take longer than a reply may wait. The reply then
/// leaves with what is known and says so, and the count goes on for the next reply.
actor MCPTabTokenCounts {
    struct Request: Equatable {
        let settings: CapturedSelectionContext
        let selection: StoredSelection
        let prompt: String
        let tabID: UUID
        let lookup: WorkspaceLookupContext
        let reviewGitContext: FrozenPromptGitReviewContext
        let include: Set<String>
        let display: FilePathDisplay
        var listDisplay: FilePathDisplay?
        var diffBlocks = true
        var treeDisplay: FilePathDisplay?

        /// File contents and the tree must be current, so they never come from an earlier count.
        var asksForContent: Bool {
            !include.isDisjoint(with: ["files", "tree"])
        }

        func render(_ files: WorkspaceFileContextStore, partial: Bool = false) async throws -> ToolResultDTOs.PromptContextDTO {
            try await settings.render(
                selection: selection, prompt: prompt, tabID: tabID, files: files, lookup: lookup,
                reviewGitContext: reviewGitContext, include: include, display: display, listDisplay: listDisplay,
                diffBlocks: diffBlocks, selectedTreeDisplay: treeDisplay, locations: true, partial: partial
            )
        }
    }

    private final class Count {
        let request: Request
        var task: Task<Void, Never>?
        var outcome: Result<ToolResultDTOs.PromptContextDTO, Error>?
        /// The calls that wait for this count.
        var waiting: [AsyncStream<Void>.Continuation] = []

        init(_ request: Request) {
            self.request = request
        }
    }

    /// The newest count of each tab.
    private var counts: [UUID: Count] = [:]

    func reply(to request: Request, from lease: AgentHostWorkspaceResources.Lease) async throws -> ToolResultDTOs.PromptContextDTO {
        let files = lease.resources.files
        if request.include.contains("files"), request.settings.config.gitInclusion == .none {
            return try await request.render(files)
        }
        let count: Count
        if !request.asksForContent, let known = counts[request.tabID], known.request == request {
            count = known
        } else {
            count = Count(request)
            if !request.asksForContent {
                counts[request.tabID]?.task?.cancel()
                counts[request.tabID] = count
            }
        }

        // A count that began before this call can miss a newer change.
        let startedEarlier = count.task != nil
        let task = count.task ?? Task {
            do {
                let reply = try await request.render(files)
                guard await lease.retainedRootsAreCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
                count.outcome = .success(reply)
            } catch {
                count.outcome = .failure(error)
            }
            count.task = nil
            for call in count.waiting {
                call.finish()
            }
            count.waiting = []
        }
        if !startedEarlier { count.task = task }
        let (ending, call) = AsyncStream<Void>.makeStream()
        count.waiting.append(call)
        let limit = Task {
            try? await Task.sleep(for: MCPTabContent.editorWait)
            call.finish()
        }
        for await _ in ending {}
        limit.cancel()
        if request.asksForContent { task.cancel() }
        try Task.checkCancellation()
        if count.task == nil, !startedEarlier, let outcome = count.outcome {
            do {
                return try outcome.get()
            } catch is CancellationError {
                // Another client's count for this tab replaced it.
            }
        }
        let known: ToolResultDTOs.PromptContextDTO? = request.asksForContent ? nil : try? count.outcome?.get()
        var reply: ToolResultDTOs.PromptContextDTO = if let known { known } else { try await request.render(files, partial: true) }
        reply.tokenAccounting = reply.tokenAccounting.map {
            .init(
                status: known == nil ? $0.status : "stale", source: $0.source,
                refreshPending: count.task != nil && !request.asksForContent, incompleteComponents: $0.incompleteComponents
            )
        }
        return reply
    }
}
