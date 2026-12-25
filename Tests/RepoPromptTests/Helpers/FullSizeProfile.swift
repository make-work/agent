import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    /// A profile about the size of the largest one in use: 50 windows, 11 workspaces and 4,000 saved chats.
    /// 40 windows share one workspace of 350 tabs and about 3.4 MB, each showing its own chat, because every
    /// save reads that whole file. The other 10 each show a workspace with 365 saved chats.
    ///
    /// Also compiles in build 73, so that build can write the profile for `UpgradeAndBackTests`.
    @MainActor
    enum FullSizeProfile {
        struct Window {
            let workspace: WorkspaceModel
            let tabID: UUID
        }

        /// - Parameters:
        ///   - root: The folder shown by each workspace, by index.
        ///   - idleTranscript: Keeps "Saved chat 40" of the shared workspace open too, with this history and no window.
        ///   - prepare: Adds saved fields to a chat before it is written. The number counts all chats.
        static func write(
            to authority: DomainWorkspaceAuthorityClient,
            chats service: AgentSessionDataService,
            root: (Int) throws -> String,
            fileURL: (WorkspaceModel) -> URL,
            idleTranscript: AgentTranscript? = nil,
            prepare: (inout AgentSession, Int) -> Void = { _, _ in }
        ) async throws -> [Window] {
            let savedItems = AgentTranscriptProjectionTimingDiagnostics.makeDeterministicFixture(turnCount: 3)
            let savedTranscript = AgentTranscriptIO.buildTranscript(
                from: savedItems.items, terminalState: .completed, nextSequenceIndex: savedItems.nextSequenceIndex, compact: true
            )
            var windows: [Window] = []
            var chatCount = 0
            for index in 0 ... 10 {
                let isShared = index == 0
                let windowCount = isShared ? 40 : 1
                let idle = isShared ? idleTranscript : nil
                let openCount = windowCount + (idle == nil ? 0 : 1)
                let saved = (0 ..< (isShared ? 350 : 365)).map {
                    AgentSession(id: UUID(), name: "Saved chat \($0)", transcript: $0 == windowCount ? idle ?? savedTranscript : savedTranscript)
                }
                let tabs = saved.enumerated().map { offset, session in
                    let isOpen = offset < openCount
                    // A fixed folder keeps the file size the same wherever the test runs. These tabs stay closed.
                    let folder = "/Users/developer/projects/example/Sources/Feature\(offset % 20)"
                    let paths = isShared && !isOpen ? (0 ..< 46).map { "\(folder)/Component\($0).swift" } : []
                    let ranges = [1, 101, 201].map { LineRange(start: $0, end: $0 + 40) }
                    return ComposeTabState(
                        name: session.name,
                        activeAgentSessionID: session.id,
                        selection: StoredSelection(selectedPaths: paths, slices: Dictionary(uniqueKeysWithValues: paths.map { ($0, ranges) }))
                    )
                }
                let open = Array(tabs.prefix(openCount))
                let workspace = try WorkspaceModel(
                    name: "Load \(index)",
                    repoPaths: [root(index)],
                    composeTabs: open,
                    activeComposeTabID: open[0].id,
                    stashedTabs: tabs.dropFirst(open.count).map { StashedTab(tab: $0) }
                )
                let url = fileURL(workspace)
                let created = try await authority.create(workspace, fileURL: url)
                guard created.disposition == .applied else { throw Failure.workspaceNotCreated(index) }
                await WorkspaceDiskWriterComposition.processWriter.flush(url: url)
                if isShared {
                    let snapshot = await authority.canonicalWorkspaceSnapshot(workspace.id)
                    let bytes = try XCTUnwrap(snapshot).document.documentBytes.count
                    print("FULL_SIZE_PROFILE_WORKSPACE bytes=\(bytes) tabs=\(tabs.count)")
                    XCTAssertTrue((3_000_000 ... 3_800_000).contains(bytes), "The shared workspace is \(bytes) bytes")
                }
                // Chats are filed beside the document the store registered, not in the default profile.
                let registered = workspace.registered(at: url)
                for (tab, chat) in zip(tabs, saved) {
                    var session = chat
                    session.workspaceID = workspace.id
                    session.composeTabID = tab.id
                    prepare(&session, chatCount)
                    chatCount += 1
                    _ = try await service.saveAgentSession(session, for: registered, preparation: .alreadyCanonicalTranscript)
                }
                windows += open.prefix(windowCount).map { Window(workspace: registered, tabID: $0.id) }
            }
            return windows
        }

        enum Failure: Error {
            case workspaceNotCreated(Int)
        }
    }
#endif
