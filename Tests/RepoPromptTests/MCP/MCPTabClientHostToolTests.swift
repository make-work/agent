import Combine
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
@testable import RepoPromptMCPToolOutput
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

/// Calls from an outside app that is bound to a tab, on the route that Agent runs already use.
@MainActor
final class MCPTabClientHostToolTests: XCTestCase {
    private struct NotATabClient: Error {}

    // MARK: Without a window

    func testPromptChangesAreSavedWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "First")
        let client = try await fixture.client()

        let initial = try await fixture.prompt(client, ["op": .string("get")])
        XCTAssertEqual(initial, "First")
        let appended = try await fixture.prompt(client, ["op": .string("append"), "text": .string(" second")])
        XCTAssertEqual(appended, "First second")
        let saved = try await fixture.savedTab()
        XCTAssertEqual(saved.promptText, "First second")
        _ = try await fixture.prompt(client, ["op": .string("set"), "text": .string("<taskname=\"Fix login\"/> Go")])
        let titled = try await fixture.savedTab()
        XCTAssertEqual(titled.promptText, "<taskname=\"Fix login\"/> Go")
        XCTAssertEqual(titled.name, "Fix login", "A tab with a default name takes the title from the prompt")
        _ = try await fixture.prompt(client, ["op": .string("clear")])
        let cleared = try await fixture.savedTab()
        XCTAssertEqual(cleared.promptText, "")
        XCTAssertEqual(cleared.name, "Fix login")
    }

    /// Each of three writers can lose the race at most twice, and a change is tried four times.
    func testSimultaneousAppendsAllLand() async throws {
        let fixture = try await makeFixture(prompt: "")
        let client = try await fixture.client()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for text in ["a", "b", "c"] {
                group.addTask { @MainActor in
                    _ = try await fixture.prompt(client, ["op": .string("append"), "text": .string(text)])
                }
            }
            try await group.waitForAll()
        }
        let saved = try await fixture.savedTab()
        XCTAssertEqual(saved.promptText.sorted(), ["a", "b", "c"])
    }

    /// Without an open window that holds the tab, a busy or frozen app must not slow an outside app down.
    func testNoToolNeedsTheMainThreadWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "First", files: ["Edited.swift": "let edited = 1\n"])
        let root = try XCTUnwrap(fixture.root)
        let git = try ReviewGitRepositoryFixture()
        try git.initializeRepository(at: root)
        try git.stage("Edited.swift", at: root)
        try git.commit("Initial commit", at: root)
        try await fixture.select([])
        // The first use of the presets loads them on the main thread.
        _ = CopyPresetManager.shared
        let client = try await fixture.client()
        let route = fixture.route, invocation = client.invocation, resources = fixture.resources
        func call(_ name: String, _ args: [String: Value]) throws -> String {
            let reply = try answerWithMainThreadBlocked {
                guard case let .boundTab(tab) = await route.toolOrigin(invocation) else { throw NotATabClient() }
                return try await "\(tab.execute(name: name, args: args, resources: resources))"
            }
            return try XCTUnwrap(reply, "\(name) needed the main thread")
        }

        XCTAssertTrue(try call("get_file_tree", [:]).contains("Edited.swift"))
        XCTAssertTrue(try call("file_search", ["pattern": .string("edited")]).contains("Edited.swift"))
        XCTAssertTrue(try call("read_file", ["path": .string("Edited.swift")]).contains("let edited = 1"))
        XCTAssertTrue(try call("apply_edits", [
            "path": .string("Edited.swift"), "search": .string("= 1"), "replace": .string("= 2")
        ]).contains("applied"))
        XCTAssertTrue(try call("file_actions", [
            "action": .string("create"), "path": .string(root.appendingPathComponent("New.swift").path), "content": .string("let new = 1\n")
        ]).contains("New.swift"))
        XCTAssertTrue(try call("git", ["op": .string("status")]).contains("main"))
        XCTAssertTrue(try call("manage_selection", ["op": .string("get")]).contains("New.swift"))
        XCTAssertTrue(try call("manage_selection", ["op": .string("set"), "paths": .array([.string("New.swift")])]).contains("New.swift"))
        XCTAssertTrue(try call("prompt", ["op": .string("append"), "text": .string(" second")]).contains("First second"))
        XCTAssertTrue(try call("prompt", ["op": .string("select_preset"), "preset": .string("manual")]).contains("anual"))
        XCTAssertTrue(try call("workspace_context", [:]).contains("First second"))

        let saved = try await fixture.savedWorkspace()
        let tab = try XCTUnwrap(saved.composeTabs.first)
        XCTAssertEqual(tab.promptText, "First second")
        XCTAssertEqual(tab.selection.selectedPaths, [root.appendingPathComponent("New.swift").path])
        XCTAssertEqual(saved.copyPresetId, BuiltInCopyPresets.manual.id)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Edited.swift"), encoding: .utf8), "let edited = 2\n")
    }

    func testSelectingAPresetNeedsAnExplicitBindingAndIsSaved() async throws {
        let fixture = try await makeFixture(prompt: "")
        let preset = BuiltInCopyPresets.manual
        let args: [String: Value] = ["op": .string("select_preset"), "preset": .string(preset.id.uuidString)]
        let implicit = try await fixture.client(explicit: false)
        await assertThrows("requires an explicitly bound tab") { _ = try await fixture.call(implicit, args) }
        let unchanged = try await fixture.savedWorkspace()
        XCTAssertNil(unchanged.copyPresetId)

        _ = try await fixture.call(fixture.client(), args)
        let selected = try await fixture.savedWorkspace()
        XCTAssertEqual(selected.copyPresetId, preset.id)
    }

    func testContextAndExportUseTheSavedTabAndRefuseToOverwrite() async throws {
        let fixture = try await makeFixture(prompt: "Explain this", files: ["Selected.swift": "let selected = 1\n"])
        let client = try await fixture.client()

        let value = try await client.execute(
            name: "workspace_context", args: ["include": .array([.string("prompt"), .string("selection"), .string("tree")])],
            resources: fixture.resources
        )
        let context = try XCTUnwrap(value.decode(ToolResultDTOs.PromptContextDTO.self))
        XCTAssertEqual(context.prompt, "Explain this")
        XCTAssertEqual(context.selection?.files.count, 1)
        XCTAssertTrue(context.fileTree?.tree.contains("Selected.swift") == true)
        XCTAssertNil(context.tokenStats)
        XCTAssertNil(context.promptNote)

        let args: [String: Value] = ["op": .string("export"), "path": .string("export.md")]
        let export = try await fixture.call(client, args)
        XCTAssertEqual(export.export?.files.count, 1)
        let file = try XCTUnwrap(fixture.root).appendingPathComponent("export.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("Explain this"))
        XCTAssertTrue(text.contains("let selected = 1"))

        _ = try await fixture.prompt(client, ["op": .string("set"), "text": .string("Something else")])
        do {
            _ = try await fixture.call(client, args)
            XCTFail("An export must not replace an existing file")
        } catch {}
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
    }

    func testAnExportLeavesNoFileWhenTheCheckoutChangesBeforeTheWrite() async throws {
        let fixture = try await makeFixture(prompt: "Explain this", files: ["Selected.swift": "let selected = 1\n"])
        try await fixture.setChat(UUID())
        let generation = OSAllocatedUnfairLock(initialState: UInt64(1))
        let resources = fixture.resources(checkout: { .hydrated([]) }, generation: { generation.withLock { $0 } }, moving: {})
        let client = try await fixture.client()
        let change = DomainMutationCommitController(willCommit: { generation.withLock { $0 += 1 } })
        do {
            _ = try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(change) {
                try await client.execute(name: "prompt", args: ["op": .string("export"), "path": .string("export.md")], resources: resources)
            }
            XCTFail("The export must be refused")
        } catch {}
        XCTAssertEqual(generation.withLock { $0 }, 2)
        XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(fixture.root).appendingPathComponent("export.md").path))
    }

    func testEditsAndFileActionsWorkAndSelectOnlyNewFiles() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Selected.swift": "let selected = 1\n"])
        let root = try XCTUnwrap(fixture.root)
        let client = try await fixture.client()
        let existing = root.appendingPathComponent("Selected.swift")
        let before = try await fixture.savedTab().selection.selectedPaths

        let edited = try await client.execute(name: "apply_edits", args: [
            "path": .string(existing.path), "search": .string("= 1"), "replace": .string("= 2")
        ], resources: fixture.resources)
        XCTAssertEqual(edited.objectValue?["mutation_state"], .string("applied"))
        XCTAssertNil(edited.objectValue?["review_status"], "An outside app's edit asks for no approval")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "let selected = 2\n")
        let untouched = try await fixture.savedTab().selection.selectedPaths
        XCTAssertEqual(untouched, before)

        for (tool, name) in [("file_actions", "Created.swift"), ("apply_edits", "Written.swift")] {
            let path = Value.string(root.appendingPathComponent(name).path)
            let args: [String: Value] = tool == "file_actions"
                ? ["action": .string("create"), "path": path, "content": .string("let new = 1\n")]
                : ["path": path, "rewrite": .string("let new = 1\n"), "on_missing": .string("create")]
            let reply = try await client.execute(name: tool, args: args, resources: fixture.resources)
            XCTAssertEqual(reply.objectValue?["mutation_state"], .string("applied"))
            XCTAssertNil(reply.objectValue?["warning"])
            XCTAssertNil(reply.objectValue?["note"])
        }
        let selected = try await fixture.savedTab().selection.selectedPaths
        XCTAssertEqual(selected, before + ["Created.swift", "Written.swift"].map { root.appendingPathComponent($0).path })
    }

    func testReadsWorkWithoutAWindowAndSelectWhatTheyReturned() async throws {
        let fixture = try await makeFixture(prompt: "", files: [
            "Lines.swift": "let one = 1\nlet two = 2\nlet three = 3\n", "Whole.swift": "let whole = 1\n"
        ])
        let root = try XCTUnwrap(fixture.root)
        let client = try await fixture.client()
        let tree = try await client.execute(name: "get_file_tree", args: [:], resources: fixture.resources)
        XCTAssertTrue(tree.objectValue?["tree"]?.stringValue?.contains("Lines.swift *") == true, "\(tree)")
        try await fixture.select([])

        let found = try await client.execute(name: "file_search", args: ["pattern": .string("two")], resources: fixture.resources)
        XCTAssertEqual(found.objectValue?["total_matches"], .int(1), "\(found)")
        let searched = try await fixture.savedTab().selection
        XCTAssertEqual(searched, StoredSelection(), "A search selects nothing for an outside app")

        let lines = root.appendingPathComponent("Lines.swift").path, whole = root.appendingPathComponent("Whole.swift").path
        let read = try await client.execute(name: "read_file", args: [
            "path": .string("Lines.swift"), "start_line": .int(2), "limit": .int(1)
        ], resources: fixture.resources)
        XCTAssertEqual(read.objectValue?["content"], .string("let two = 2\n"), "\(read)")
        _ = try await client.execute(name: "read_file", args: ["path": .string(whole)], resources: fixture.resources)
        let selection = try await fixture.savedTab().selection
        XCTAssertEqual(Set(selection.selectedPaths), [lines, whole])
        XCTAssertEqual(selection.slices, [lines: [LineRange(start: 2, end: 2)]])
    }

    /// A read keeps its retryable reply when its tab was bound again, and brings nothing back.
    func testAReadByAReboundClientIsRefusedAndSelectsNothing() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Removed.swift": "let removed = 1\n"])
        let connectionID = UUID()
        let stale = try await fixture.client(connectionID: connectionID)
        try await fixture.select([])
        await fixture.bind(connectionID: connectionID, tabID: fixture.context.contextID)
        let reply = try await stale.execute(name: "read_file", args: ["path": .string("Removed.swift")], resources: fixture.resources)
        XCTAssertEqual(reply.objectValue?["error_code"], .string("workspace_authority_superseded"), "\(reply)")
        XCTAssertEqual(reply.objectValue?["retryable"], .bool(true))
        let selection = try await fixture.savedTab().selection
        XCTAssertEqual(selection.selectedPaths, [])
    }

    /// As in a window: tools that need every folder say so, the others go on with the folders that are there.
    func testAMissingFolderStopsOnlyToolsThatNeedEveryFolder() async throws {
        let fixture = try await makeFixture(prompt: "Old", files: ["Here.swift": "let here = 1\n"], missingFolder: true)
        let here = try XCTUnwrap(fixture.root).appendingPathComponent("Here.swift")
        let workspace = try await fixture.savedWorkspace()
        let gone = try XCTUnwrap(workspace.repoPaths.last) + "/Gone.swift"
        let client = try await fixture.client()
        func call(_ name: String, _ args: [String: Value]) async throws -> Value {
            try await client.execute(name: name, args: args, resources: fixture.resources)
        }

        try await fixture.select([gone])
        let added = try await call("manage_selection", ["op": .string("add"), "paths": .array([.string(here.path)])])
        XCTAssertEqual(added.objectValue?["status"], .string("ok"), "\(added)")
        let saved = try await fixture.savedTab().selection.selectedPaths
        XCTAssertEqual(Set(saved), [gone, here.path], "Files in the missing folder stay selected")
        let context = try await call("workspace_context", ["include": .array([.string("prompt"), .string("selection")])])
        let shown = context.decode(ToolResultDTOs.PromptContextDTO.self)?.selection?.files.map { ($0.path as NSString).lastPathComponent }
        XCTAssertEqual(shown, ["Here.swift"], "\(context)")
        let edited = try await call("apply_edits", ["path": .string(here.path), "search": .string("= 1"), "replace": .string("= 2")])
        XCTAssertEqual(edited.objectValue?["mutation_state"], .string("applied"), "\(edited)")
        let prompt = try await fixture.prompt(client, ["op": .string("set"), "text": .string("New")])
        XCTAssertEqual(prompt, "New")

        for (name, args) in [
            ("get_file_tree", [:]), ("read_file", ["path": .string(here.path)]), ("file_search", ["pattern": .string("here")])
        ] as [(String, [String: Value])] {
            let reply = try await call(name, args)
            XCTAssertEqual(reply.objectValue?["error_code"], .string("workspace_authority_mismatch"), "\(name): \(reply)")
        }
        let refusal = try XCTUnwrap(MCPFileToolAuthorityFailure.mismatchedProjection.errorDescription)
        await assertThrows(refusal) { _ = try await call("prompt", ["op": .string("export"), "path": .string("export.md")]) }
        let export = here.deletingLastPathComponent().appendingPathComponent("export.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
        await assertThrows(refusal) { _ = try await call("context_builder", ["instructions": .string("Find it")]) }
        XCTAssertTrue(fixture.route.contextBuilderRuns.isEmpty)
    }

    /// The reply keeps the fields that outside apps get from a window.
    func testSelectionChangesWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "", files: [
            "Lines.swift": "let one = 1\nlet two = 2\nlet three = 3\n", "Whole.swift": "let whole = 1\n"
        ])
        let root = try XCTUnwrap(fixture.root)
        let lines = root.appendingPathComponent("Lines.swift").path, whole = root.appendingPathComponent("Whole.swift").path
        let gone = root.appendingPathComponent("Gone.swift").path
        try await fixture.select([gone])
        let client = try await fixture.client()
        func call(_ args: [String: Value]) async throws -> ToolResultDTOs.SelectionReply {
            let value = try await client.execute(name: "manage_selection", args: args, resources: fixture.resources)
            return try XCTUnwrap(value.decode(ToolResultDTOs.SelectionReply.self))
        }

        let paths: Value = .array([.string("Lines.swift#L2-2"), .string("Whole.swift")])
        let preview = try await call(["op": .string("preview"), "paths": paths])
        XCTAssertEqual(preview.status, "preview")
        XCTAssertEqual(preview.files?.count, 2)
        let untouched = try await fixture.savedTab().selection
        XCTAssertEqual(untouched.selectedPaths, [gone], "A preview saves nothing")

        let added = try await call(["op": .string("add"), "paths": paths])
        XCTAssertEqual(added.status, "ok")
        XCTAssertEqual(added.invalidPaths, ["project/Gone.swift"])
        XCTAssertEqual(added.files.map { Set($0.map(\.path)) }, ["Lines.swift", "Whole.swift"])
        XCTAssertEqual(added.files.map { Set($0.map(\.pathWithinRoot)) }, ["Lines.swift", "Whole.swift"])
        XCTAssertEqual(added.files.map { Set($0.map(\.rootPath)) }, ["project"])
        XCTAssertEqual(added.fileSlices?.map(\.path), ["Lines.swift"])
        XCTAssertNil(added.copyPresetProjection)
        let saved = try await fixture.savedTab().selection
        XCTAssertEqual(Set(saved.selectedPaths), [gone, lines, whole])
        XCTAssertEqual(saved.slices, [lines: [LineRange(start: 2, end: 2)]])

        for _ in 0 ..< 2 {
            let cleared = try await call(["op": .string("clear")])
            XCTAssertEqual(cleared.status, "ok")
            XCTAssertEqual(cleared.files, [])
        }
        let empty = try await fixture.savedTab().selection
        XCTAssertEqual(empty, StoredSelection())
    }

    /// A saved diff is selected for the client, which can then remove it, add it again and read it.
    func testGitWorksWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Changed.swift": "let answer = 41\n"])
        let root = try XCTUnwrap(fixture.root)
        let git = try ReviewGitRepositoryFixture()
        try git.initializeRepository(at: root)
        try git.stage("Changed.swift", at: root)
        try git.commit("Initial commit", at: root)
        try git.write("let answer = 42\n", to: "Changed.swift", at: root)
        let client = try await fixture.client()
        func call(_ name: String, _ args: [String: Value]) async throws -> Value {
            try await client.execute(name: name, args: args, resources: fixture.resources)
        }

        let status = try await call("git", ["op": .string("status")])
        XCTAssertEqual(status.objectValue?["status"]?.objectValue?["branch"], .string("main"), "\(status)")
        let published = try await call("git", ["op": .string("diff"), "artifacts": .bool(true), "scope": .string("selected")])
        let primary = try XCTUnwrap(published.objectValue?["primary_artifacts"]?.objectValue, "\(published)")
        let alias = try XCTUnwrap(primary["map"])
        XCTAssertEqual(primary["auto_selected"]?.arrayValue?.contains(alias), true, "\(published)")

        let removed = try await call("manage_selection", ["op": .string("remove"), "paths": .array([alias]), "strict": .bool(true)])
        XCTAssertFalse("\(removed)".contains(alias.stringValue ?? ""), "\(removed)")
        do {
            _ = try await call("read_file", ["path": alias])
            XCTFail("Only a selected diff can be read")
        } catch {}
        let added = try await call("manage_selection", ["op": .string("add"), "paths": .array([alias]), "strict": .bool(true)])
        XCTAssertTrue("\(added)".contains(alias.stringValue ?? "-"), "\(added)")
        let read = try await call("read_file", ["path": alias])
        XCTAssertTrue(read.objectValue?["content"]?.stringValue?.contains("Changed.swift") == true, "\(read)")
    }

    // MARK: Worktrees

    /// The client makes a checkout for the tab's open chat, which then works there.
    func testAClientMovesAnOpenChatToANewCheckoutWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["A.swift": "let a = 1\n"])
        let root = try XCTUnwrap(fixture.root)
        let git = try ReviewGitRepositoryFixture()
        try git.initializeRepository(at: root)
        try git.stage("A.swift", at: root)
        try git.commit("Initial commit", at: root)
        func call(_ args: [String: Value]) async throws -> [String: Value] {
            let reply = try await fixture.client().execute(name: "manage_worktree", args: args, resources: fixture.resources)
            return try XCTUnwrap(reply.objectValue)
        }

        let listed = try await call(["op": .string("list")])
        XCTAssertEqual(listed["worktrees"]?.arrayValue?.count, 1, "\(listed)")
        let create: [String: Value] = ["op": .string("create"), "branch": .string("topic"), "bind": .bool(true)]
        await assertThrows("session_id is required") { _ = try await call(create) }

        let chat = UUID()
        try await fixture.setChat(chat)
        await assertThrows("not currently available") { _ = try await call(create) }
        let (owner, session) = try await openChat(chat, in: fixture)
        defer { withExtendedLifetime(owner) {} }
        let stillOne = try await call(["op": .string("list")])
        XCTAssertEqual(stillOne["worktrees"]?.arrayValue?.count, 1, "A refused request makes no checkout")

        let created = try await call(create)
        let made = try XCTUnwrap(created["created_worktree"]?.objectValue?["worktree_id"]?.stringValue, "\(created)")
        XCTAssertEqual(created["binding"]?.objectValue?["worktree_id"]?.stringValue, made, "\(created)")
        let boundWorktreeIDs = await AgentSessionActor.run { session.worktreeBindings.map(\.worktreeID) }
        XCTAssertEqual(boundWorktreeIDs, [made])
    }

    /// A client that was bound elsewhere meanwhile must not move the chat it left.
    func testAReboundClientCannotMoveTheChatItLeft() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["A.swift": "let a = 1\n"])
        let connectionID = UUID(), chat = UUID()
        let left = try await fixture.client(connectionID: connectionID)
        let (owner, session) = try await openChat(chat, in: fixture)
        defer { withExtendedLifetime(owner) {} }
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        let bindings = [Self.checkout(of: fixture)]
        await AgentSessionActor.run { session.worktreeBindings = bindings }
        let provider = MCPWorktreeToolProvider(tab: left, resources: fixture.resources)
        await assertSuperseded {
            _ = try await provider.executeManageWorktree(
                args: ["op": .string("unbind"), "all": .bool(true), "session_id": .string(chat.uuidString)],
                invocationContext: left.invocation
            )
        }
        let currentBindings = await AgentSessionActor.run { session.worktreeBindings }
        XCTAssertEqual(currentBindings, bindings)
    }

    private static func checkout(of fixture: Fixture) -> AgentSessionWorktreeBinding {
        let path = fixture.root?.path ?? ""
        return .init(
            id: "primary", repositoryID: "repo", repoKey: "repo", logicalRootPath: path, logicalRootName: "project",
            worktreeID: "worktree", worktreeRootPath: path + "-checkout", source: "test"
        )
    }

    /// An Agent chat that is open, but in no window.
    private func openChat(_ id: UUID, in fixture: Fixture) async throws -> (AgentModeViewModel, AgentTabSession) {
        let root = try XCTUnwrap(fixture.root).path
        let owner = AgentModeViewModel(
            testWindowID: -1, testWorkspacePath: root,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("No provider may start") },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        await owner.test_ensureRuntimeBootstrapped()
        owner.test_setAgentSessionSaver { _, _, _ in URL(fileURLWithPath: root) }
        let session = await AgentSessionActor.run {
            owner.test_linkExecution.activeMCPToolProbe = { _ in false }
            return AgentTabSession(tabID: fixture.context.contextID)
        }
        await owner.test_installLiveSession(session)
        _ = await owner.test_installPersistentSessionBinding(sessionID: id, on: session)
        let files = try await fixture.resources.lease(fixture.context).resources.files
        let workspace = try await fixture.savedWorkspace()
        let workspaceID = fixture.context.workspaceID
        try await AgentSessionActor.run {
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: id, workspaceID: workspaceID))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id) else { throw NotATabClient() }
            writer.scope.persistence.composition = .init(
                workspace: { workspace },
                workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { _ in "Chat" },
                isSuppressed: { false },
                bypassesSuppression: { false },
                isPreparedSavedHost: { true },
                creationIsCurrent: { _ in true },
                admitBinding: { session in session.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
            )
            writer.scope.worktrees.captureResources = { _ in
                .init(store: files, fallbackWorkspacePath: root, declaredRepoPaths: [root], awaitRootReadiness: {}, isCurrent: { true })
            }
            writer.scope.worktrees.effects = .init(
                drainOracle: { _ in true },
                cancelRun: { _ in },
                stageRecovery: { _ in .unchanged },
                retireProvider: { _ in }
            )
        }
        return (owner, session)
    }

    // MARK: Two clients

    /// The loser of the race works its change out again from the winner's selection.
    func testTwoClientsSelectingAtOnceBothLand() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["One.swift": "let one = 1\n", "Two.swift": "let two = 2\n"])
        let root = try XCTUnwrap(fixture.root)
        try await fixture.select([])
        let clients = try await [("One.swift", fixture.client()), ("Two.swift", fixture.client())]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (name, client) in clients {
                group.addTask { @MainActor in
                    let value = try await client.execute(
                        name: "manage_selection", args: ["op": .string("add"), "paths": .array([.string(name)])], resources: fixture.resources
                    )
                    XCTAssertEqual(value.objectValue?["status"], .string("ok"), "\(value)")
                }
            }
            try await group.waitForAll()
        }
        let selection = try await fixture.savedTab().selection
        XCTAssertEqual(Set(selection.selectedPaths), Set(clients.map { root.appendingPathComponent($0.0).path }))
    }

    func testASelectionIsNotSavedOnceItsBasisIsGone() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Kept.swift": "let kept = 1\n"])
        let folders = try [XCTUnwrap(fixture.root).path]
        let before = try await fixture.savedTab().selection
        let client = try await fixture.client()
        let content = MCPTabContent(context: fixture.context, store: fixture.runtime.workspaceStore, namedWindow: nil)
        let basis = try await content.basis(client.lookupSource, resources: fixture.resources)
        let moved = MCPTabContent.Basis(workspaceID: basis.workspaceID, tabID: basis.tabID, source: basis.source, folders: folders + ["/other"], checkoutIsCurrent: { true })
        await assertSuperseded {
            _ = try await content.changeSelection(from: client, madeFor: moved) { _ in .init() }
        }
        await assertSuperseded {
            _ = try await content.changeSelection(from: client, madeFor: basis, onlyIf: { false }) { _ in .init() }
        }
        try await fixture.setChat(UUID())
        await assertSuperseded {
            _ = try await content.changeSelection(from: client, madeFor: basis) { _ in .init() }
        }
        let after = try await fixture.savedTab().selection
        XCTAssertEqual(after, before)
    }

    /// The next call works in the new chat's checkout, and a call that was running ends.
    func testAClientFollowsItsTabToAnotherChat() async throws {
        let fixture = try await makeFixture(prompt: "Keep")
        let connectionID = UUID()
        let client = try await fixture.client(connectionID: connectionID)
        let chat = UUID()
        try await fixture.setChat(chat)
        await fixture.route.followChat(fixture.invocation(connectionID), resources: fixture.resources)
        let bound = try XCTUnwrap(fixture.route.runRouteBindings.tabContextByConnectionID[connectionID])
        XCTAssertEqual(bound.activeAgentSessionID, chat)
        XCTAssertEqual(bound.worktreeBindingState, .hydrated([]))
        let isCurrent = await client.isCurrent()
        XCTAssertFalse(isCurrent)
        guard case let .boundTab(next) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else { throw NotATabClient() }
        await fixture.route.followChat(fixture.invocation(connectionID), resources: fixture.resources)
        let nextIsCurrent = await next.isCurrent()
        XCTAssertTrue(nextIsCurrent, "The same chat doesn't end a client's calls")
    }

    /// The tab gets another chat, or its chat another checkout, after the call looked them up.
    func testACallIsRefusedWhenItsTabMovesOnMeanwhile() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Kept.swift": "let kept = 1\n"])
        let file = try XCTUnwrap(fixture.root).appendingPathComponent("Kept.swift")
        let checkout = OSAllocatedUnfairLock(initialState: AgentSessionWorktreeBindingState.hydrated([]))
        try await fixture.setChat(UUID())
        let moves: [@Sendable () async throws -> Void] = [
            { try await fixture.setChat(UUID()) }, { checkout.withLock { $0 = .unavailable } }
        ]
        for move in moves {
            let resources = fixture.resources(checkout: { checkout.withLock { $0 } }, moving: move)
            let read = try await fixture.client().execute(name: "read_file", args: ["path": .string("Kept.swift")], resources: resources)
            XCTAssertEqual(read.objectValue?["error_code"], .string("workspace_authority_superseded"), "\(read)")
            await assertSuperseded {
                _ = try await fixture.client().execute(name: "manage_selection", args: ["op": .string("get")], resources: resources)
            }
            _ = try? await fixture.client().execute(name: "apply_edits", args: [
                "path": .string(file.path), "rewrite": .string("let kept = 2\n")
            ], resources: resources)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let kept = 1\n", "The edit went to the checkout the tab left")
        }
    }

    /// The app's own resources find the checkout in the chat's file, then follow the chat once it is open.
    func testAChatsOwnCheckoutIsKnownWhetherOrNotItIsOpen() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let id = UUID()
        let binding = try AgentSessionWorktreeBinding(
            id: "feature", repositoryID: "repository", repoKey: "repo", logicalRootPath: XCTUnwrap(fixture.root).path,
            worktreeID: "feature", worktreeRootPath: "/worktrees/feature", boundAt: Date(timeIntervalSinceReferenceDate: 0), source: "test"
        )
        try await saveChat(id, in: fixture, tabID: fixture.context.contextID, name: "Saved", checkout: [binding])
        let resources = MCPTabClientResources(
            store: fixture.runtime.workspaceStore, settings: .shared, chats: .shared,
            lease: fixture.resources.lease, providers: fixture.resources.providers
        )
        let tab = MCPTabContent(context: fixture.context, store: resources.store, namedWindow: nil)
        let saved = try await resources.lookupSource(of: tab)
        XCTAssertEqual(saved.worktreeBindingState, .hydrated([binding]))
        let basis = try await tab.basis(saved, resources: resources)

        let (owner, session) = try await openChat(id, in: fixture)
        defer { withExtendedLifetime(owner) {} }
        await AgentSessionActor.run {
            session.worktreeBindings = []
            session.hasLoadedPersistedState = true
        }
        let open = try await resources.lookupSource(of: tab)
        XCTAssertEqual(open.worktreeBindingState, .hydrated([]))
        await assertSuperseded { try await tab.validate(basis) }
    }

    /// A handoff has the conversation and the selected files of one chat.
    func testAHandoffIsRefusedWhenItsTabGetsAnotherChat() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Selected.swift": "let selected = 1\n"])
        let id = UUID()
        try await fixture.setChat(id)
        let (owner, session) = try await openChat(id, in: fixture)
        defer { withExtendedLifetime(owner) {} }
        await AgentSessionActor.run { session.hasLoadedPersistedState = true }
        let args: [String: Value] = [
            "op": .string("extract_handoff"), "session_id": .string(id.uuidString), "include_file_contents": .bool(true)
        ]
        let handoff = try await fixture.manage(fixture.client(), args)
        XCTAssertEqual(handoff["handoff_xml"]?.stringValue?.contains("let selected = 1"), true, "\(handoff)")
        let moving = fixture.resources(checkout: { .hydrated([]) }) { try await fixture.setChat(UUID()) }
        await assertSuperseded { _ = try await fixture.client().execute(name: "agent_manage", args: args, resources: moving) }
    }

    // MARK: Oracle

    func testOracleStartsAndContinuesAChatWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let client = try await fixture.client()
        let first = try await fixture.ask(client, "First question", startingChat: true)
        XCTAssertEqual(first["response"], .string("Answer 1"))
        let current = try await fixture.savedTab().activeChatSessionID
        let chat = try await fixture.chat(XCTUnwrap(current))
        XCTAssertEqual(first["chat_id"], .string(chat.shortID), "The new chat becomes the tab's current one")
        XCTAssertNil(chat.agentModeSessionID)

        let second = try await fixture.ask(client, "Second question")
        XCTAssertEqual(second["chat_id"], first["chat_id"], "A question without a chat ID goes on with the current chat")
        XCTAssertEqual(second["response"], .string("Answer 2"))

        let listed = try await client.execute(name: "oracle_utils", args: ["op": .string("sessions")], resources: fixture.resources)
        let chats = try XCTUnwrap(listed.objectValue?["chats"]?.arrayValue)
        XCTAssertEqual(chats.count, 1)
        XCTAssertEqual(chats.first?.objectValue?["message_count"], .int(4))
        XCTAssertEqual(chats.first?.objectValue?["is_active_for_tab"], .bool(true))
        XCTAssertEqual(chats.first?.objectValue?["is_current"], .bool(false), "No window displays it")
    }

    func testGoingOnWithAnotherTabsChatMovesTheClientThere() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let started = try await fixture.ask(fixture.client(), "First question", startingChat: true)
        let connectionID = UUID()
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        guard case let .boundTab(elsewhere) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else { throw NotATabClient() }

        let continued = try await fixture.ask(elsewhere, "Second question", chatID: started["chat_id"])
        XCTAssertEqual(continued["chat_id"], started["chat_id"])
        XCTAssertEqual(continued["context_id"], .string(fixture.context.contextID.uuidString))
        let bound = fixture.route.runRouteBindings.tabContextByConnectionID[connectionID]
        XCTAssertEqual(bound?.tabID, fixture.context.contextID)
    }

    func testAnExpiredQuestionLeavesTheClientInItsTab() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let started = try await fixture.ask(fixture.client(), "First question", startingChat: true)
        try await fixture.setChat(UUID())
        let connectionID = UUID()
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        guard case let .boundTab(elsewhere) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else { throw NotATabClient() }
        let expiring = elsewhere.arriving(at: .now.advanced(by: .seconds(2) - MCPTabContent.longRunWait))
        let looked = OSAllocatedUnfairLock(initialState: false)
        // The lookup of the other tab's checkout comes right before the move.
        let resources = fixture.resources(checkout: {
            looked.withLock { $0 = true }
            while ContinuousClock.now < expiring.editorDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            return .hydrated([])
        }, moving: {})
        let args: [String: Value] = try ["message": .string("Second question"), "chat_id": XCTUnwrap(started["chat_id"])]
        await assertThrows("did not answer in time") {
            _ = try await expiring.execute(name: "oracle_send", args: args, resources: resources)
        }
        XCTAssertTrue(looked.withLock { $0 })
        XCTAssertEqual(fixture.route.runRouteBindings.tabContextByConnectionID[connectionID]?.tabID, fixture.otherTabID)
    }

    /// A question that fails after the move leaves the client in the tab it had, not in one it bound since.
    func testAFailedMoveIsUndoneUnlessTheClientWasBoundAgain() async throws {
        let fixture = try await makeFixture(prompt: "")
        let bindings = fixture.route.runRouteBindings.tabContextByConnectionID
        let tabs = try await fixture.savedWorkspace().composeTabs
        let other = try XCTUnwrap(tabs.first { $0.id == fixture.otherTabID })
        for isBoundAgain in [false, true] {
            let connectionID = UUID()
            let client = try await fixture.client(connectionID: connectionID)
            let moved = fixture.route.tabSnapshot(other, workspaceID: fixture.context.workspaceID, checkout: .notApplicable)
            await client.follow(moved)
            XCTAssertEqual(bindings[connectionID]?.tabID, other.id)
            if isBoundAgain {
                await fixture.route.bindTabClient(connectionID, clientName: nil, to: fixture.route.tabSnapshot(
                    other, workspaceID: fixture.context.workspaceID, checkout: .notApplicable
                ))
            }
            try fixture.route.undoMove(of: XCTUnwrap(client.connection), clientName: nil, to: moved)
            let expected = isBoundAgain ? other.id : fixture.context.contextID
            XCTAssertEqual(bindings[connectionID]?.tabID, expected)

            // The app's next call works there once the binding is published.
            var next: MCPBoundTab?
            for _ in 0 ..< 100 where next == nil {
                await Task.yield()
                await fixture.route.settleRoutingPublications()
                if case let .boundTab(tab) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) { next = tab }
            }
            XCTAssertEqual(next?.tabID, expected)
        }
    }

    func testWorkThatWaitedTooLongForTheMainActorNeverRuns() async throws {
        let ran = OSAllocatedUnfairLock(initialState: false)
        let late = try answerWithMainThreadBlocked {
            try await MCPTabContent.onMainActor(before: .now.advanced(by: .milliseconds(20))) { ran.withLock { $0 = true } } == nil
        }
        XCTAssertEqual(late, true)
        // Main-actor work runs in order, so this comes after the late work had its turn.
        let next: Bool? = try await MCPTabContent.onMainActor(before: .now.advanced(by: .seconds(10))) { ran.withLock { $0 } }
        XCTAssertEqual(next, false)
    }

    /// An outside app must not write into a conversation that belongs to an Agent.
    func testAnAgentsOracleChatIsRefusedAndMovesNobody() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let workspace = try await fixture.savedWorkspace()
        let owned = ChatSession(
            workspaceID: workspace.id, composeTabID: fixture.context.contextID, agentModeSessionID: UUID(), agentModeRunID: UUID(),
            name: "Agent's", preferredAIModel: AIModel.gpt54.rawValue
        )
        _ = try await fixture.chats.saveChatSession(owned, for: workspace)
        let connectionID = UUID()
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        guard case let .boundTab(client) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else { throw NotATabClient() }

        await assertThrows("belongs to a different") {
            _ = try await fixture.ask(client, "Question", chatID: .string(owned.shortID))
        }
        XCTAssertEqual(fixture.oracle.asked, 0)
        XCTAssertEqual(fixture.route.runRouteBindings.tabContextByConnectionID[connectionID]?.tabID, fixture.otherTabID)
    }

    func testAnAnswerForAClientThatMovedOnChangesNoTab() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let connectionID = UUID()
        let client = try await fixture.client(connectionID: connectionID)
        fixture.oracle.whileAnswering = { await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID) }
        await assertSuperseded { _ = try await fixture.ask(client, "Question", startingChat: true) }
        XCTAssertEqual(fixture.oracle.asked, 1)
        let saved = try await fixture.savedWorkspace()
        XCTAssertTrue(saved.composeTabs.allSatisfy { $0.activeChatSessionID == nil })
    }

    func testAFinishedAnswerIsSavedWhenTheClientDisconnectsDuringCleanup() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let connectionID = UUID()
        let client = try await fixture.client(connectionID: connectionID)
        var asking: Task<[String: Value], Error>?
        fixture.oracle.whileCleaningUp = {
            await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
            asking?.cancel()
        }
        let task = Task { try await fixture.ask(client, "Question", startingChat: true) }
        asking = task
        let reply = try? await task.value
        XCTAssertNil(reply, "Nobody is left to answer")
        let files = try await fixture.chats.listChatSessions(for: fixture.savedWorkspace())
        XCTAssertEqual(files.count, 1)
        let chat = try await fixture.chats.loadChatSession(from: XCTUnwrap(files.first))
        XCTAssertEqual(chat.messages.map(\.rawText), ["Question", "Answer 1"])
    }

    // MARK: Context Builder

    /// Text the user typed meanwhile is replaced, as before, but files they picked are not.
    func testSavingBuiltContextKeepsASelectionTheUserChangedMeanwhile() async throws {
        let fixture = try await makeFixture(prompt: "Old", files: ["Read.swift": "let read = 1\n", "Found.swift": "let found = 1\n"])
        let root = try XCTUnwrap(fixture.root)
        let client = try await fixture.client()
        let content = client.content(fixture.resources)
        var built = try await fixture.savedTab()
        let start = built.selection
        built.selection = StoredSelection(selectedPaths: [root.appendingPathComponent("Found.swift").path])
        built.promptText = "New"
        let basis = try await content.basis(client.lookupSource, resources: fixture.resources)

        let first = try await content.save(built, replacing: start, clearsOverride: false, from: client, madeFor: basis)
        XCTAssertEqual(first.selection, built.selection)
        try await fixture.select([])
        let second = try await content.save(built, replacing: start, clearsOverride: false, from: client, madeFor: basis)
        XCTAssertEqual(second.selection.selectedPaths, [])
        let saved = try await fixture.savedTab()
        XCTAssertEqual(saved.selection.selectedPaths, [])
        XCTAssertEqual(saved.promptText, "New")
    }

    #if DEBUG
        func testContextBuilderSavesItsResultOnceWithoutAWindow() async throws {
            let fixture = try await makeFixture(prompt: "Old", files: ["Read.swift": "let read = 1\n", "Found.swift": "let found = 1\n"])
            let found = try XCTUnwrap(fixture.root).appendingPathComponent("Found.swift").path
            fixture.oracle.helper = { agent, receipt in
                RoutedDiscoveryProvider(registration: receipt, name: agent.mcpClientNameHint ?? "") { helper in
                    func call(_ name: String, _ args: [String: Value]) async throws -> String {
                        let reply = try await helper.client.callTool(name: name, arguments: args)
                        let text = await ContextBuilderMultiRootDiscoveryDriver.text(reply)
                        XCTAssertNotEqual(reply.isError, true, text)
                        return text
                    }
                    let read = try await call("read_file", ["path": .string("Read.swift")])
                    XCTAssertTrue(read.contains("let read = 1"), read)
                    _ = try await call("prompt", ["op": .string("set"), "text": .string("<taskname=\"Fix login\"/> New")])
                    _ = try await call("manage_selection", ["op": .string("set"), "paths": .array([.string(found)])])
                    let context = try await call("workspace_context", ["include": .array([.string("prompt"), .string("selection")])])
                    XCTAssertTrue(context.contains("Fix login"), context)
                    XCTAssertTrue(context.contains("Found.swift"), context)
                    let meanwhile = try await fixture.savedTab()
                    XCTAssertEqual(meanwhile.promptText, "Old", "The helper's drafts stay out of the tab")
                }
            }
            try await withRegisteredTools(fixture) {
                let reply = try await fixture.build(fixture.client(), ["instructions": .string("Find it"), "response_type": .string("plan")])
                XCTAssertEqual(reply.objectValue?["status"], .string("completed"))
                XCTAssertEqual(reply.objectValue?["plan"]?.objectValue?["response"], .string("Answer 1"))
                let saved = try await fixture.savedTab()
                XCTAssertEqual(saved.promptText, "<taskname=\"Fix login\"/> New")
                XCTAssertEqual(saved.name, "Fix login")
                XCTAssertEqual(saved.selection.selectedPaths, [found])
                let chat = try await fixture.chat(XCTUnwrap(saved.activeChatSessionID))
                XCTAssertEqual(chat.name, "Fix login")
                XCTAssertNil(chat.agentModeSessionID)
                XCTAssertTrue(fixture.route.contextBuilderRuns.isEmpty)
            }
        }

        func testContextBuilderAnswersFromTheFilesItsHelperChose() async throws {
            let fixture = try await makeFixture(prompt: "Old", files: ["Read.swift": "let read = 1\n", "Found.swift": "let found = 1\n"])
            let root = try XCTUnwrap(fixture.root)
            let found = root.appendingPathComponent("Found.swift").path, users = root.appendingPathComponent("Read.swift").path
            fixture.oracle.helper = { agent, receipt in
                RoutedDiscoveryProvider(registration: receipt, name: agent.mcpClientNameHint ?? "") { helper in
                    let set = try await helper.client.callTool(
                        name: "manage_selection", arguments: ["op": .string("set"), "paths": .array([.string(found)])]
                    )
                    XCTAssertNotEqual(set.isError, true)
                    try await fixture.select([users])
                }
            }
            try await withRegisteredTools(fixture) {
                let reply = try await fixture.build(fixture.client(), ["instructions": .string("Find it"), "response_type": .string("plan")])
                XCTAssertNotNil(reply.objectValue?["plan"]?.objectValue?["response"], "\(reply)")
                let selection = try XCTUnwrap(reply.objectValue?["selection"]?.stringValue)
                XCTAssertTrue(selection.contains("Found.swift"), selection)
                XCTAssertFalse(selection.contains("Read.swift"), selection)
                let saved = try await fixture.savedTab()
                XCTAssertEqual(saved.selection.selectedPaths, [users])
            }
        }

        /// The question appears in the tab's open chat, which isn't running and stays that way.
        func testContextBuilderAsksInTheTabsOpenChat() async throws {
            let fixture = try await makeFixture(prompt: "Old", files: ["Read.swift": "let read = 1\n"])
            let settings = GlobalSettingsStore.shared
            let original = settings.contextBuilderBehaviorSettings()
            var behavior = original
            behavior.allowMCPClarifyingQuestions = true
            settings.setContextBuilderBehaviorSettings(behavior, commit: false)
            defer { settings.setContextBuilderBehaviorSettings(original, commit: false) }
            var replies: [String] = [], tools: [Bool] = []
            fixture.oracle.helper = { agent, receipt in
                RoutedDiscoveryProvider(registration: receipt, name: agent.mcpClientNameHint ?? "") { helper in
                    let mayAsk = try await helper.client.listTools().tools.contains { $0.name == "ask_user" }
                    tools.append(mayAsk)
                    guard mayAsk else { return }
                    let reply = try await helper.client.callTool(name: "ask_user", arguments: ["question": .string("Which file?")])
                    replies.append(ContextBuilderMultiRootDiscoveryDriver.text(reply))
                }
            }
            try await withRegisteredTools(fixture) {
                _ = try await fixture.build(fixture.client(), [:])
                XCTAssertEqual(tools, [false], "Without an open chat there is nowhere to ask")

                let chat = UUID()
                try await fixture.setChat(chat)
                let (owner, session) = try await openChat(chat, in: fixture)
                let state = await AgentSessionActor.run { session.runState }
                let client = try await fixture.client()
                let building = Task { try await fixture.build(client, [:]) }
                defer { building.cancel() }
                try await AsyncTestWait.waitUntil("the question is shown", timeout: 20) {
                    await AgentSessionActor.run { session.askUserContinuation != nil }
                }
                let runStateWhileWaiting = await AgentSessionActor.run { session.runState }
                XCTAssertEqual(runStateWhileWaiting, state)
                let (updatedDraft, resolvedResponse) = try await AgentSessionActor.run {
                    let question = try XCTUnwrap(session.pendingAskUser?.interaction)
                    let command = try XCTUnwrap(try owner.test_runtimeHost.w25RuntimeCommandSync(sessionID: chat))
                    let field = try XCTUnwrap(question.questions.first?.id)
                    let interactions = try XCTUnwrap(owner.test_interactions)
                    let updated = interactions.updateAskUserDraft(
                        command: command, interactionID: question.id, questionID: field, draft: .init(customResponse: "Read.swift")
                    )
                    let resolved = try interactions.resolveAskUserResponse(command: command, interactionID: question.id, skipAll: false)
                    return (updated, resolved)
                }
                XCTAssertTrue(updatedDraft)
                XCTAssertTrue(resolvedResponse)
                _ = try await building.value
                XCTAssertEqual(tools, [false, true])
                XCTAssertEqual(replies.count, 1)
                XCTAssertTrue(replies.first?.contains("Read.swift") == true, "\(replies)")
                let (hasPendingAskUser, finalRunState) = await AgentSessionActor.run {
                    (session.pendingAskUser != nil, session.runState)
                }
                XCTAssertFalse(hasPendingAskUser)
                XCTAssertEqual(finalRunState, state, "An answer must not make an idle chat look busy")
            }
        }

        func testContextBuilderForAClientThatMovedOnSavesNothing() async throws {
            let fixture = try await makeFixture(prompt: "Old", files: ["Read.swift": "let read = 1\n"])
            let connectionID = UUID()
            fixture.oracle.helper = { agent, receipt in
                RoutedDiscoveryProvider(registration: receipt, name: agent.mcpClientNameHint ?? "") { helper in
                    let set = try await helper.client.callTool(name: "prompt", arguments: ["op": .string("set"), "text": .string("New")])
                    XCTAssertNotEqual(set.isError, true)
                    await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
                }
            }
            try await withRegisteredTools(fixture) {
                let client = try await fixture.client(connectionID: connectionID)
                do {
                    let reply = try await fixture.build(client, [:])
                    XCTFail("The result must not be saved: \(reply)")
                } catch {}
                let saved = try await fixture.savedWorkspace()
                XCTAssertEqual(saved.composeTabs.map(\.promptText), ["Old", ""])
                XCTAssertTrue(fixture.route.contextBuilderRuns.isEmpty)
            }
        }

        func testATabHasOneContextBuilderRunAndNoneOnceSwitchedOff() async throws {
            let fixture = try await makeFixture(prompt: "Old", files: ["Read.swift": "let read = 1\n"])
            let helper = ParkedHostDiscovery()
            var started = 0
            fixture.oracle.helper = { _, _ in
                started += 1
                return helper
            }
            let settings = GlobalSettingsStore.shared
            let wasOn = settings.optionalFeatures().isOn(.contextBuilder)
            settings.setFeatures([.contextBuilder: true])
            defer { settings.setFeatures([.contextBuilder: wasOn]) }
            try await withRegisteredTools(fixture) {
                let first = try await fixture.client()
                let building = Task { try await fixture.build(first, [:]) }
                defer { building.cancel() }
                try await AsyncTestWait.waitUntil("the helper has started", timeout: 20) { helper.started }
                XCTAssertEqual(fixture.route.contextBuilderRuns.count, 1)
                await assertThrows("already running for this tab") { _ = try await fixture.build(fixture.client(), [:]) }

                settings.setFeatures([.contextBuilder: false])
                await assertThrows("Context Builder is turned off") { _ = try await building.value }
                XCTAssertTrue(helper.disposed)
                XCTAssertTrue(fixture.route.contextBuilderRuns.isEmpty)
                await assertThrows("Context Builder is turned off") { _ = try await fixture.build(fixture.client(), [:]) }
                XCTAssertEqual(started, 1)
                let saved = try await fixture.savedTab()
                XCTAssertEqual(saved.promptText, "Old")
            }
        }

        /// Agents connect through the registered tools, like any other client.
        private func withRegisteredTools(_ fixture: Fixture, _ body: () async throws -> Void) async throws {
            let network = ServerNetworkManager.shared
            let wasRunning = await network.isRunning()
            addTeardownBlock { if !wasRunning { await network.stop() } }
            let settings = GlobalSettingsStore.shared
            let original = settings.globalAgentModelsProfile()
            var profile = original
            profile.contextBuilderAgentRaw = AgentProviderKind.claudeCode.rawValue
            profile.planningModelRaw = AIModel.gpt54.rawValue
            profile.additionalOracleModelRaws = []
            settings.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .userInitiated)
            defer { settings.setGlobalAgentModelsProfile(original, contextBuilderWriteIntent: .userInitiated) }
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                let service = MCPService(hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {})
                try await fixture.route.registerHostCapabilities(
                    service: service, workspaceID: fixture.context.workspaceID, tabClients: fixture.resources
                )
                try await body()
            }
        }
    #endif

    // MARK: Agent chats

    #if DEBUG
        func testStartingInAUsersChatDoesNotGrantDeletion() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            let id = UUID()
            try await saveChat(id, in: fixture, tabID: fixture.otherTabID, name: "User", message: "Keep this")
            fixture.oracle.settings.isClaudeCodeConnected = true
            let routed = XCTestExpectation(description: "The detached run installed its route")
            fixture.oracle.claude = { _, tabID, _, _ in
                MonitorFakeNativeController { receipt in
                    _ = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: tabID)
                    routed.fulfill()
                }
            }
            let model = try XCTUnwrap(AgentModelCatalog.options(for: .claudeCode).first)
            try await withRegisteredTools(fixture) {
                let started = try await fixture.run(fixture.client(), [
                    "op": .string("start"), "message": .string("Continue"), "detach": .bool(true),
                    "_tabID": .string(fixture.otherTabID.uuidString),
                    "model_id": .string(AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: model.rawValue).rawValue)
                ])
                XCTAssertEqual(started["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)), id)
                let resolvedWriter = await AgentSessionActor.run { () -> (host: AgentSessionRuntimeHost, isMCPOriginated: Bool)? in
                    guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id),
                          let host = writer.scope.executableHost else { return nil }
                    return (host, writer.session.isMCPOriginated)
                }
                guard let (host, isMCPOriginated) = resolvedWriter else { return XCTFail("Missing user chat") }
                let linksHost = WindowStatesManager.shared.agentSessionLinksHost
                addTeardownBlock {
                    let drain = await AgentSessionActor.run {
                        linksHost.startSavedHostRetirement(host, sessionID: id, destructive: true)
                    }
                    _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                }
                XCTAssertFalse(isMCPOriginated)
                // The detached start returns before the fake transport acquires its policy.
                let installation = await XCTWaiter.fulfillment(of: [routed], timeout: 3)
                XCTAssertEqual(installation, .completed)
                let result = try await fixture.delete([id], as: fixture.client())
                XCTAssertEqual(result.kept, [id: "not_mcp_originated"])
            }
        }

        func testAClientStartsAndControlsAChatWithoutAWindow() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            var controllers: [MonitorFakeNativeController] = []
            fixture.oracle.settings.isClaudeCodeConnected = true
            fixture.oracle.claude = { _, tabID, _, _ in
                let controller = MonitorFakeNativeController { receipt in
                    _ = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: tabID)
                }
                controllers.append(controller)
                return controller
            }
            let model = try XCTUnwrap(AgentModelCatalog.options(for: .claudeCode).first)
            try await withRegisteredTools(fixture) {
                let connectionID = UUID()
                let client = try await fixture.client(connectionID: connectionID)
                let started = try await fixture.run(client, [
                    "op": .string("start"), "message": .string("Say hello"), "session_name": .string("From outside"), "detach": .bool(true),
                    "model_id": .string(AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: model.rawValue).rawValue)
                ])
                let reference = try XCTUnwrap(started["session_id"], "\(started)")
                let id = try XCTUnwrap(reference.stringValue.flatMap(UUID.init(uuidString:)))
                let resolvedWriter = await AgentSessionActor.run { () -> (host: AgentSessionRuntimeHost, isMCPOriginated: Bool, parentSessionID: UUID?, ownedSubagentOf: UUID?)? in
                    guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id),
                          let host = writer.scope.executableHost else { return nil }
                    return (host, writer.session.isMCPOriginated, writer.session.parentSessionID, writer.session.ownedSubagentOf)
                }
                guard let (host, isMCPOriginated, parentSessionID, ownedSubagentOf) = resolvedWriter else {
                    return XCTFail("The chat must be running: \(started)")
                }
                let linksHost = WindowStatesManager.shared.agentSessionLinksHost
                addTeardownBlock {
                    let drain = await AgentSessionActor.run {
                        linksHost.startSavedHostRetirement(host, sessionID: id, destructive: true)
                    }
                    _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                }
                XCTAssertTrue(isMCPOriginated)
                XCTAssertNil(parentSessionID, "The chat belongs to the user")
                XCTAssertNil(ownedSubagentOf)
                let saved = try await fixture.savedWorkspace()
                XCTAssertEqual(saved.composeTabs.count, 3)
                XCTAssertEqual(saved.composeTabs.filter { $0.activeAgentSessionID == id }.map(\.name), ["From outside"])
                let own = try await fixture.savedTab()
                XCTAssertNil(own.activeAgentSessionID, "The client keeps its own tab")

                // Another tab, or another client, can follow the run.
                await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
                let polled = try await fixture.run(fixture.client(), ["op": .string("poll"), "session_id": reference])
                XCTAssertEqual(polled["status"], .string("running"), "\(polled)")
                let waiter = try await fixture.client(connectionID: connectionID)
                let waiting = Task { try await fixture.run(waiter, ["op": .string("wait"), "session_id": reference, "timeout": .int(20)]) }
                let refused = try await fixture.delete([id], as: fixture.client())
                XCTAssertEqual(refused.kept, [id: "skipped_active"], "A running chat stays")
                try await AsyncTestWait.waitUntil("the agent controller started") { !controllers.isEmpty }
                let controller = try XCTUnwrap(controllers.first)
                try await AsyncTestWait.waitUntil("the agent got the message") { await controller.sentMessages.count == 1 }

                // A steer would cancel the message that carries a provider switch, so it waits.
                try await AgentSessionActor.run {
                    let command = try host.scope.admit(session: XCTUnwrap(host.scope.sessions.values.first { $0.activeAgentSessionID == id }))
                    let session = command.writer.session
                    session.pendingHandoff = .init(payload: nil, createdAt: Date(), sourceItemID: nil, providerSwitchDelivery: .sending)
                    session.pendingHandoff.isStagedForSend = true
                    session.pendingHandoff.providerSwitchDispatch = try AgentProviderSwitchPhysicalDispatch(
                        binding: session.currentRestorationBindingToken,
                        admission: .init(
                            writerIdentity: command.identity, agent: session.selectedAgent, model: session.selectedModelRaw,
                            computerUseArmed: false, instructionsDigest: AgentProviderSwitchAdmissionEvidence.digest([])
                        ),
                        delivery: .ready, cutoff: nil, acceptedInputID: XCTUnwrap(session.items.last { $0.kind == .user }?.id),
                        composerAttemptID: nil, autoWakeID: nil, stopFence: AgentRunStartStopFence(session: session)
                    )
                }
                await assertThrows(AgentSessionLinkSendFailure.targetBusy.message) {
                    _ = try await fixture.run(fixture.client(), ["op": .string("steer"), "session_id": reference, "message": .string("Too early")])
                }
                await AgentSessionActor.run {
                    let session = host.scope.sessions.values.first { $0.activeAgentSessionID == id }
                    XCTAssertEqual(session?.items.contains { $0.text.contains("Too early") }, false)
                    session?.pendingHandoff.clearAfterSend()
                }
                await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
                await controller.completeLastTurn(text: "Hello")
                let finished = try await waiting.value
                XCTAssertEqual(finished["status"], .string("completed"), "Moving on must not end the wait: \(finished)")

                _ = try await fixture.run(fixture.client(), ["op": .string("steer"), "session_id": reference, "message": .string("Go on")])
                try await AsyncTestWait.waitUntil("the agent got the second message") {
                    var sent = 0
                    for controller in controllers {
                        sent += await controller.sentMessages.count
                    }
                    return sent == 2
                }
                let cancelled = try await fixture.run(fixture.client(), ["op": .string("cancel"), "session_id": reference])
                XCTAssertEqual(cancelled["status"], .string("cancelled"), "\(cancelled)")
            }
        }
    #endif

    #if DEBUG
        /// The chat waits for its first message, and the client works in its tab from then on.
        func testAClientMakesAndReopensAChatWithoutAWindow() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            fixture.oracle.settings.isClaudeCodeConnected = true
            let model = try XCTUnwrap(AgentModelCatalog.options(for: .claudeCode).first)
            let modelID = Value.string(AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: model.rawValue).rawValue)
            let saved = UUID()
            try await saveChat(saved, in: fixture, tabID: fixture.otherTabID, name: "Saved", message: "Hello")
            try await withRegisteredTools(fixture) {
                await assertThrows("Unknown model_id") {
                    _ = try await fixture.manage(fixture.client(), ["op": .string("create_session"), "model_id": .string("no-such-model")])
                }
                let untouched = try await fixture.savedWorkspace()
                XCTAssertEqual(untouched.composeTabs.count, 2, "A wrong model leaves no empty chat")

                let connectionID = UUID()
                let linksHost = WindowStatesManager.shared.agentSessionLinksHost
                func boundTabID() -> UUID? {
                    fixture.route.runRouteBindings.tabContextByConnectionID[connectionID]?.tabID
                }
                @MainActor func retire(_ id: UUID) async throws -> AgentTabSession {
                    let (host, session) = try await AgentSessionActor.run {
                        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id),
                              let host = writer.scope.executableHost else { throw NotATabClient() }
                        return (host, writer.session)
                    }
                    addTeardownBlock {
                        let drain = await AgentSessionActor.run {
                            linksHost.startSavedHostRetirement(host, sessionID: id, destructive: true)
                        }
                        _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    }
                    return session
                }
                let made = try await fixture.manage(fixture.client(connectionID: connectionID), [
                    "op": .string("create_session"), "session_name": .string("From outside"), "model_id": modelID
                ])
                let id = try XCTUnwrap(made["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)), "\(made)")
                let session = try await retire(id)
                await AgentSessionActor.run {
                    XCTAssertFalse(session.runState.isActive)
                    XCTAssertNotNil(session.mcpControlContext)
                    XCTAssertFalse(AgentSessionMCPRuntime.isMCPResidentAppOwned(session))
                }
                XCTAssertEqual(made["name"], .string("From outside"))
                let tabs = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(tabs.count, 3)
                XCTAssertEqual(boundTabID(), tabs.first { $0.activeAgentSessionID == id }?.id)

                let reopened = try await fixture.manage(fixture.client(connectionID: connectionID), [
                    "op": .string("resume_session"), "session_id": .string(saved.uuidString)
                ])
                XCTAssertEqual(reopened["is_live"], .bool(true), "\(reopened)")
                let reopenedSession = try await retire(saved)
                let reopenedIsActive = await AgentSessionActor.run { reopenedSession.runState.isActive }
                XCTAssertFalse(reopenedIsActive)
                XCTAssertEqual(boundTabID(), fixture.otherTabID)

                let stopped = try await fixture.manage(fixture.client(), ["op": .string("stop_session"), "session_id": .string(saved.uuidString)])
                XCTAssertEqual(stopped["stop_requested"], .bool(false), "Nothing was running: \(stopped)")

                let removed = try await fixture.delete([id, saved], as: fixture.client())
                XCTAssertEqual(removed.deleted, [id], "An open chat that never ran can go: \(removed)")
                XCTAssertEqual(removed.kept, [saved: "not_mcp_originated"], "Reopening the user's chat doesn't let an app delete it")
                let isAbsent = await AgentSessionActor.run {
                    if case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id) {
                        return true
                    }
                    return false
                }
                XCTAssertTrue(isAbsent, "The deleted chat must not stay open")
                let left = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(left.map(\.id), [fixture.context.contextID, fixture.otherTabID])
            }
        }
    #endif

    func testAClientReadsSavedChatsWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let id = UUID(), reference = Value.string(id.uuidString)
        try await saveChat(id, in: fixture, tabID: fixture.context.contextID, name: "Old name", message: "Fix the login")
        try await fixture.changeRecord { $0.composeTabs[0].name = "Login" }

        let listed = try await fixture.manage(fixture.client(), ["op": .string("list_sessions")])
        let row = try XCTUnwrap(listed["sessions"]?.arrayValue?.first?.objectValue, "\(listed)")
        XCTAssertEqual(row["session_id"], reference)
        XCTAssertEqual(row["name"], .string("Login"), "A chat is renamed by its tab")
        XCTAssertEqual(row["is_live"], .bool(false))
        let running = try await fixture.manage(fixture.client(), ["op": .string("list_sessions"), "state": .string("running")])
        XCTAssertEqual(running["sessions"], .array([]))

        let log = try await fixture.manage(fixture.client(), ["op": .string("get_log"), "session_id": reference])
        XCTAssertEqual(log["total_turns"], .int(1))
        XCTAssertEqual(log["transcript_xml"]?.stringValue?.contains("Fix the login"), true, "\(log)")
        let handoff = try await fixture.manage(fixture.client(), ["op": .string("extract_handoff"), "session_id": reference])
        XCTAssertEqual(handoff["source"], .string("persisted"))
        XCTAssertEqual(handoff["source_tab_name"], .string("Login"))
        XCTAssertEqual(handoff["handoff_xml"]?.stringValue?.contains("Fix the login"), true, "\(handoff)")

        await assertThrows("is not currently live") {
            _ = try await fixture.manage(fixture.client(), ["op": .string("stop_session"), "session_id": reference])
        }
        await assertThrows("was not found in the active workspace") {
            _ = try await fixture.manage(fixture.client(), ["op": .string("get_log"), "session_id": .string(UUID().uuidString)])
        }
    }

    func testAClientPinsAndOrdersChatsWithoutAWindow() async throws {
        let fixture = try await makeFixture(prompt: "Keep", files: ["Read.swift": "let read = 1\n"])
        let chats = [UUID(), UUID()]
        for (id, tabID) in zip(chats, [fixture.context.contextID, fixture.otherTabID]) {
            try await saveChat(id, in: fixture, tabID: tabID, name: "Chat \(id)", message: "Hello")
        }
        for id in chats {
            let pin: [String: Value] = ["op": .string("set_session_pin"), "session_id": .string(id.uuidString), "pinned": .bool(true)]
            let first = try await fixture.manage(fixture.client(), pin)
            XCTAssertEqual(first["changed"], .bool(true))
            let again = try await fixture.manage(fixture.client(), pin)
            XCTAssertEqual(again["changed"], .bool(false))
        }
        func order() async throws -> [Value] {
            let listed = try await fixture.manage(fixture.client(), ["op": .string("list_pinned_sessions")])
            return try XCTUnwrap(listed["session_ids"]?.arrayValue)
        }
        let before = try await order()
        XCTAssertEqual(Set(before), Set(chats.map { .string($0.uuidString) }))
        let reorder: [String: Value] = [
            "op": .string("reorder_pinned_sessions"), "expected_session_ids": .array(before), "session_ids": .array(before.reversed())
        ]
        _ = try await fixture.manage(fixture.client(), reorder)
        let after = try await order()
        XCTAssertEqual(after, before.reversed())
        let saved = try await fixture.savedWorkspace()
        XCTAssertEqual(saved.composeTabs.map(\.isPinned), [true, true])
        XCTAssertEqual(Set(saved.composeTabs.map(\.pinnedOrder)), [0, 1])
        XCTAssertEqual(saved.composeTabs[0].promptText, "Keep")
        await assertThrows("Pinned session order changed") { _ = try await fixture.manage(fixture.client(), reorder) }

        let connectionID = UUID()
        let left = try await fixture.client(connectionID: connectionID)
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        await assertSuperseded {
            _ = try await fixture.manage(left, [
                "op": .string("set_session_pin"), "session_id": .string(chats[0].uuidString), "pinned": .bool(false)
            ])
        }
        let kept = try await order()
        XCTAssertEqual(kept, after)
    }

    /// Only the finished chat that an app made goes. Its tab goes with it unless it holds something else.
    func testAClientDeletesOnlyFinishedChatsThatAppsMade() async throws {
        for text in ["", "Draft"] {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            let users = UUID(), made = UUID(), unrelated = UUID(), missing = UUID()
            try await saveChat(users, in: fixture, tabID: fixture.context.contextID, name: "Mine", message: "Hello")
            try await saveChat(made, in: fixture, tabID: fixture.otherTabID, name: "Made", message: "Hello", isMCPOriginated: true)
            try await saveChat(unrelated, in: fixture, tabID: UUID(), name: "Unrelated", message: "Hello", isMCPOriginated: true)
            try await fixture.changeRecord { $0.composeTabs[1].promptText = text }

            let connectionID = UUID()
            let left = try await fixture.client(connectionID: connectionID)
            await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
            await assertSuperseded { _ = try await fixture.delete([made], as: left) }

            let result = try await fixture.delete([made, users, missing], as: fixture.client())
            XCTAssertEqual(result.deleted, [made])
            XCTAssertEqual(result.kept, [users: "not_mcp_originated", missing: "already_absent"])
            let workspace = try await fixture.savedWorkspace()
            let records = try await AgentSessionDataService.shared.metadataRecords(for: workspace)
            XCTAssertEqual(Set(records.map(\.id)), [users, unrelated])
            let tabs = [fixture.context.contextID] + (text.isEmpty ? [] : [fixture.otherTabID])
            XCTAssertEqual(workspace.composeTabs.map(\.id), tabs)
            XCTAssertEqual(workspace.composeTabs.compactMap(\.activeAgentSessionID), [users])
        }
        let fixture = try await makeFixture(prompt: "")
        await assertThrows("requires an active routed Agent Mode session") {
            _ = try await fixture.manage(fixture.client(), ["op": .string("cleanup_subagents"), "action": .string("delete")])
        }
    }

    func testAClosedChatWithADraftIsNotDeleted() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let made = UUID(), tabID = fixture.otherTabID
        try await saveChat(made, in: fixture, tabID: tabID, name: "Made", message: "Hello", isMCPOriginated: true)
        let workspace = try await fixture.savedWorkspace()
        let folder = WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()).directory
        let text = folder.appendingPathComponent(AgentUnsentTextStore.filename)
        let drafts = [tabID.uuidString: [AgentQueuedDraft(text: "Not sent yet", tags: [], workflow: nil)]]
        try JSONEncoder().encode(drafts).write(to: text)
        addTeardownBlock { try? FileManager.default.removeItem(at: text) }

        let result = try await fixture.delete([made], as: fixture.client())
        XCTAssertEqual(result.deleted, [])
        XCTAssertEqual(result.kept, [made: "unsent_input"])
        let chat = try await AgentSessionDataService.shared.loadAgentSession(id: made, for: workspace)
        XCTAssertNotNil(chat)
        let kept = try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: text))
        XCTAssertEqual(kept, drafts)
    }

    func testAClientThatMovedOnStartsNoChat() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let connectionID = UUID()
        let admission = try await AgentRunHostAdmission(tab: fixture.client(connectionID: connectionID), resources: fixture.resources)
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        await assertSuperseded {
            _ = try await admission.executeAgentRun(["op": .string("start"), "message": .string("Say hello"), "detach": .bool(true)])
        }
        let saved = try await fixture.savedWorkspace()
        XCTAssertEqual(saved.composeTabs.count, 2)
    }

    /// As in a window: a chat that isn't running reads as an expired handle, and can't be stopped.
    func testAnUnknownRunReadsAsExpired() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let unknown = Value.string(UUID().uuidString)
        for op in ["poll", "wait"] {
            let reply = try await fixture.run(fixture.client(), ["op": .string(op), "session_id": unknown, "timeout": .int(0)])
            XCTAssertEqual(reply["status"], .string("expired"), "\(op): \(reply)")
        }
        await assertThrows("is not available to this caller's scope") {
            _ = try await fixture.run(fixture.client(), ["op": .string("cancel"), "session_id": unknown])
        }
        await assertThrows("was not found in the active workspace") {
            _ = try await fixture.run(fixture.client(), ["op": .string("steer"), "session_id": unknown, "message": .string("Go on")])
        }
    }

    /// A new chat must not land in the base folder while the checkout to share is still unknown.
    func testANewChatSharesTheCheckoutOfTheClientsChat() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
        let tab = try await fixture.savedTab(), checkout = Self.checkout(of: fixture)
        func admission(_ state: AgentSessionWorktreeBindingState) async throws -> AgentRunHostAdmission {
            let connectionID = UUID()
            await fixture.route.bindTabClient(
                connectionID, clientName: nil,
                to: fixture.route.tabSnapshot(tab, workspaceID: fixture.context.workspaceID, checkout: state)
            )
            guard case let .boundTab(client) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else { throw NotATabClient() }
            return try await AgentRunHostAdmission(tab: client, resources: fixture.resources)
        }
        let known = try await admission(.hydrated([checkout]))
        let inherited = try await AgentSessionActor.run { try known.inheritedWorktreeBindings() }
        XCTAssertEqual(inherited, [checkout])
        let unknown = try await admission(.unhydrated)
        do {
            _ = try await AgentSessionActor.run { try unknown.inheritedWorktreeBindings() }
            XCTFail("Expected inheritedWorktreeBindings to throw for unhydrated checkout")
        } catch {}
    }

    // MARK: Who may call

    func testAClientThatMovedOnWritesAndSelectsNothing() async throws {
        let fixture = try await makeFixture(prompt: "", files: ["Selected.swift": "let selected = 1\n"])
        let root = try XCTUnwrap(fixture.root)
        let connectionID = UUID()
        let stale = try await fixture.client(connectionID: connectionID)
        let before = try await fixture.savedTab().selection
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)

        let created = root.appendingPathComponent("Created.swift")
        let refused = try await stale.execute(name: "file_actions", args: [
            "action": .string("create"), "path": .string(created.path), "content": .string("let new = 1\n")
        ], resources: fixture.resources)
        XCTAssertEqual(refused.objectValue?["mutation_state"], .string("not_applied"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
        let existing = root.appendingPathComponent("Selected.swift")
        do {
            _ = try await stale.execute(name: "apply_edits", args: [
                "path": .string(existing.path), "rewrite": .string("")
            ], resources: fixture.resources)
            XCTFail("The edit must be refused")
        } catch {}
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "let selected = 1\n")
        let after = try await fixture.savedTab().selection
        XCTAssertEqual(after, before)
    }

    func testAReboundClientCannotChangeTheTabItLeft() async throws {
        let fixture = try await makeFixture(prompt: "Keep")
        let connectionID = UUID()
        let stale = try await fixture.client(connectionID: connectionID)
        await fixture.bind(connectionID: connectionID, tabID: fixture.otherTabID)
        for args in [["op": Value.string("get")], ["op": .string("append"), "text": .string("!")]] {
            await assertSuperseded { _ = try await fixture.call(stale, args) }
        }
        let saved = try await fixture.savedWorkspace()
        XCTAssertEqual(saved.composeTabs.map(\.promptText), ["Keep", ""])
    }

    func testClosingTheNamedWindowEndsOnlyThatClientsCalls() async throws {
        let fixture = try await makeFixture(prompt: "Keep")
        let closed = NSObject()
        let named = try await fixture.client(window: ObjectIdentifier(closed))
        let other = try await fixture.client()
        await assertSuperseded { _ = try await fixture.call(named, ["op": .string("get")]) }
        await assertSuperseded { _ = try await fixture.call(named, ["op": .string("clear")]) }
        let text = try await fixture.prompt(other, ["op": .string("append"), "text": .string("!")])
        XCTAssertEqual(text, "Keep!")
        withExtendedLifetime(closed) {}
    }

    /// An ended run must not fall back to the wider rights of an outside app.
    func testARunsConnectionIsNeverATabClient() async throws {
        let fixture = try await makeFixture(prompt: "")
        let run = UUID()
        await fixture.bind(connectionID: run, tabID: fixture.context.contextID, runID: UUID())
        let runOrigin = await fixture.route.toolOrigin(fixture.invocation(run))
        XCTAssertNil(runOrigin)

        let connectionID = UUID()
        await fixture.bind(connectionID: connectionID, tabID: fixture.context.contextID)
        await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: connectionID)
        let purposeOrigin = await fixture.route.toolOrigin(fixture.invocation(connectionID))
        await ServerNetworkManager.shared.setRunPurpose(.unknown, for: connectionID)
        XCTAssertNil(purposeOrigin)
        guard case .boundTab = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else {
            return XCTFail("The same connection without a run is a tab client")
        }
    }

    // MARK: Through the registered catalog

    #if DEBUG
        /// The catalog ties a read to its binding, so the client has to follow its tab before that.
        func testTheFirstReadAfterTheTabGotAnotherChatWorks() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            try await withCatalog(fixture) {
                let connectionID = UUID(), chat = UUID()
                _ = try await fixture.client(connectionID: connectionID)
                try await fixture.setChat(chat)
                let reply = try await catalogCall(fixture, "read_file", ["path": .string("Read.swift")], from: connectionID)
                XCTAssertEqual(reply.objectValue?["content"], .string("let read = 1\n"), "\(reply)")
                XCTAssertEqual(fixture.route.runRouteBindings.tabContextByConnectionID[connectionID]?.activeAgentSessionID, chat)
            }
        }

        /// An app that is bound to no tab can name one for a single call. Calls for different tabs run side by side.
        func testAnUnboundAppNamesTheTabOfEachCall() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            try await withCatalog(fixture) {
                let connectionID = UUID(), tabID = fixture.context.contextID
                @MainActor @Sendable func selection(_ tab: UUID) async throws -> String {
                    try await "\(catalogCall(fixture, "manage_selection", ["op": .string("get")], from: connectionID, tab: tab))"
                }
                async let first = selection(tabID)
                async let second = selection(fixture.otherTabID)
                let (selected, empty) = try await (first, second)
                XCTAssertTrue(selected.contains("Read.swift"), selected)
                XCTAssertFalse(empty.contains("Read.swift"), empty)

                let read = try await catalogCall(fixture, "read_file", ["path": .string("Read.swift")], from: connectionID, tab: fixture.otherTabID)
                XCTAssertEqual(read.objectValue?["content"], .string("let read = 1\n"), "\(read)")
                let tabsAfterRead = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(
                    tabsAfterRead.first { $0.id == fixture.otherTabID }?.selection.selectedPaths.count,
                    0,
                    "A one-shot unbound read does not auto-select in the named tab"
                )
                _ = try await catalogCall(
                    fixture,
                    "manage_selection",
                    ["op": .string("add"), "paths": .array([.string("Read.swift")])],
                    from: connectionID,
                    tab: fixture.otherTabID
                )
                let tabs = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(tabs.first { $0.id == fixture.otherTabID }?.selection.selectedPaths.count, 1, "Explicit selection applies to the named tab")

                await assertThrows("bind_context") {
                    _ = try await catalogCall(fixture, "manage_selection", ["op": .string("get")], from: connectionID)
                }
                await assertThrows("not available") { _ = try await selection(UUID()) }
                XCTAssertTrue(fixture.route.runRouteBindings.tabContextByConnectionID.snapshot.isEmpty, "No call leaves a binding behind")
            }
        }

        func testABoundAppOrARunCannotNameAnotherTab() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            try await withCatalog(fixture) {
                let bound = UUID(), run = UUID()
                _ = try await fixture.client(connectionID: bound)
                await assertThrows("conflicts") {
                    _ = try await catalogCall(fixture, "read_file", ["path": .string("Read.swift")], from: bound, tab: fixture.otherTabID)
                }
                await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: run)
                do {
                    let reply = try await catalogCall(fixture, "read_file", ["path": .string("Read.swift")], from: run, tab: fixture.context.contextID)
                    XCTFail("The run got \(reply)")
                } catch {}
                await ServerNetworkManager.shared.setRunPurpose(.unknown, for: run)
            }
        }

        /// Each app gets its own tab, stays bound to it, and leaves the user's tabs alone.
        func testContextBuilderGivesUnboundAppsTheirOwnTabs() async throws {
            let fixture = try await makeFixture(prompt: "Keep", files: ["Read.swift": "let read = 1\n"])
            fixture.oracle.helper = { agent, receipt in
                RoutedDiscoveryProvider(registration: receipt, name: agent.mcpClientNameHint ?? "") { helper in
                    let set = try await helper.client.callTool(name: "prompt", arguments: ["op": .string("set"), "text": .string("Built")])
                    XCTAssertNotEqual(set.isError, true)
                }
            }
            try await withRegisteredTools(fixture) {
                let before = try await fixture.savedWorkspace().composeTabs
                let bindings = fixture.route.runRouteBindings.tabContextByConnectionID
                await assertThrows("page is only") { _ = try await catalogCall(fixture, "context_builder", ["page": .int(1)], from: UUID()) }
                let refused = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(refused.map(\.id), before.map(\.id), "A refused call adds no tab")

                let apps = [UUID(), UUID()]
                for app in apps {
                    _ = try await catalogCall(fixture, "context_builder", ["instructions": .string("Find it")], from: app)
                }
                let after = try await fixture.savedWorkspace()
                let added = after.composeTabs.dropFirst(before.count)
                XCTAssertEqual(added.map(\.promptText), ["Built", "Built"])
                XCTAssertEqual(Set(added.map(\.name)).count, 2)
                XCTAssertEqual(apps.map { bindings[$0]?.tabID }, added.map(\.id))
                XCTAssertEqual(bindings.snapshot.count, 2)
                XCTAssertEqual(after.composeTabs.first?.promptText, "Keep")
                XCTAssertEqual(after.activeComposeTabID, fixture.context.contextID)

                // Naming a tab binds the app to it as well.
                let app = UUID()
                _ = try await catalogCall(
                    fixture, "context_builder", ["instructions": .string("Find it")], from: app, tab: fixture.otherTabID
                )
                XCTAssertEqual(bindings[app]?.tabID, fixture.otherTabID)
                let named = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(named.count, after.composeTabs.count)
            }
        }

        /// An unbound context_builder call refused for a missing folder must not leave an empty tab or binding behind.
        func testContextBuilderRefusesAMissingFolderWithoutAddingATab() async throws {
            let fixture = try await makeFixture(prompt: "Keep", files: ["Here.swift": "let here = 1\n"], missingFolder: true)
            let refusal = try XCTUnwrap(MCPFileToolAuthorityFailure.mismatchedProjection.errorDescription)
            try await withCatalog(fixture) {
                let before = try await fixture.savedWorkspace().composeTabs
                let app = UUID()
                await assertThrows(refusal) {
                    _ = try await catalogCall(fixture, "context_builder", ["instructions": .string("Find it")], from: app)
                }
                let after = try await fixture.savedWorkspace().composeTabs
                XCTAssertEqual(after.map(\.id), before.map(\.id), "A missing folder must not leave an empty tab behind")
                XCTAssertTrue(fixture.route.runRouteBindings.tabContextByConnectionID.snapshot.isEmpty, "A refused call must not bind the app")
            }
        }

        /// Tools that work without a tab today keep working without one, while every tab-requiring
        /// tool or operation stays strictly refused (and ended runs never inherit outside-app rights).
        func testTablessCallsWorkWithoutWideningAccess() async throws {
            let fixture = try await makeFixture(prompt: "Keep", files: ["Changed.swift": "let answer = 41\n"])
            let root = try XCTUnwrap(fixture.root)
            let git = try ReviewGitRepositoryFixture()
            try git.initializeRepository(at: root)
            try git.stage("Changed.swift", at: root)
            try git.commit("Initial commit", at: root)
            try git.write("let answer = 42\n", to: "Changed.swift", at: root)

            // Seed one saved Oracle chat, one user Agent chat, and one MCP-originated saved Agent chat.
            let oracleChat = ChatSession(
                workspaceID: fixture.context.workspaceID, composeTabID: fixture.context.contextID,
                name: "Workspace Oracle", preferredAIModel: AIModel.gpt54.rawValue
            )
            _ = try await fixture.chats.saveChatSession(oracleChat, for: fixture.savedWorkspace())
            let userChat = UUID(), appChat = UUID()
            try await saveChat(userChat, in: fixture, tabID: fixture.context.contextID, name: "User Chat", message: "Keep me")
            try await saveChat(appChat, in: fixture, tabID: fixture.otherTabID, name: "App Chat", message: "Clean me", isMCPOriginated: true)

            let (owner, liveSession) = try await openChat(userChat, in: fixture)
            defer { withExtendedLifetime(owner) {} }
            await AgentSessionActor.run { liveSession.hasLoadedPersistedState = true }

            fixture.oracle.settings.isClaudeCodeConnected = true
            let model = try XCTUnwrap(AgentModelCatalog.options(for: .claudeCode).first)
            let modelID = Value.string(AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: model.rawValue).rawValue)

            try await withRegisteredTools(fixture) {
                let unbound = UUID()
                let bindings = fixture.route.runRouteBindings.tabContextByConnectionID
                func call(_ name: String, _ args: [String: Value], from app: UUID = unbound) async throws -> Value {
                    try await catalogCall(fixture, name, args, from: app)
                }

                // 1. git: status, diff, log, show, blame, and diff with artifacts (scope=all) work unbound.
                let status = try await call("git", ["op": .string("status")])
                XCTAssertEqual(status.objectValue?["status"]?.objectValue?["branch"], .string("main"), "\(status)")
                let diff = try await call("git", ["op": .string("diff")])
                XCTAssertNotNil(diff.objectValue?["diff"], "\(diff)")
                let log = try await call("git", ["op": .string("log"), "count": .int(1)])
                XCTAssertNotNil(log.objectValue?["log"], "\(log)")
                let show = try await call("git", ["op": .string("show"), "ref": .string("HEAD")])
                XCTAssertNotNil(show.objectValue?["show"], "\(show)")
                let blame = try await call("git", ["op": .string("blame"), "path": .string("Changed.swift")])
                XCTAssertNotNil(blame.objectValue?["blame"], "\(blame)")
                let artifacts = try await call("git", ["op": .string("diff"), "artifacts": .bool(true), "scope": .string("all")])
                XCTAssertNotNil(artifacts.objectValue?["primary_artifacts"], "\(artifacts)")
                XCTAssertTrue(artifacts.objectValue?["warning"]?.stringValue?.contains("could not be committed") == true, "\(artifacts)")
                // Refused: git diff with artifacts=true, scope=selected, and no explicit pathspecs.
                await assertThrows("bind_context") {
                    _ = try await call("git", ["op": .string("diff"), "artifacts": .bool(true), "scope": .string("selected")])
                }

                // 2. oracle_utils: models and workspace/explicit-context sessions work; scope=tab without context_id is refused.
                let models = try await call("oracle_utils", ["op": .string("models")])
                XCTAssertFalse("\(models)".isEmpty)
                let oracleSessions = try await call("oracle_utils", ["op": .string("sessions")])
                XCTAssertEqual(oracleSessions.objectValue?["chats"]?.arrayValue?.count, 1, "\(oracleSessions)")
                let scopedSessions = try await call("oracle_utils", [
                    "op": .string("sessions"), "scope": .string("tab"), "context_id": .string(fixture.context.contextID.uuidString)
                ])
                XCTAssertEqual(scopedSessions.objectValue?["chats"]?.arrayValue?.count, 1, "\(scopedSessions)")
                await assertThrows("scope=tab requires") {
                    _ = try await call("oracle_utils", ["op": .string("sessions"), "scope": .string("tab")])
                }

                // 3 & 4. agent_manage read/discovery/workflows work unbound.
                let agents = try await call("agent_manage", ["op": .string("list_agents")])
                XCTAssertNotNil(agents.objectValue, "\(agents)")
                let workflows = try await call("agent_manage", ["op": .string("list_workflows")])
                XCTAssertNotNil(workflows.objectValue?["workflows"], "\(workflows)")
                let sessions = try await call("agent_manage", ["op": .string("list_sessions")])
                XCTAssertEqual(sessions.objectValue?["sessions"]?.arrayValue?.count, 2, "\(sessions)")
                let chatLog = try await call("agent_manage", ["op": .string("get_log"), "session_id": .string(appChat.uuidString)])
                XCTAssertEqual(chatLog.objectValue?["total_turns"], .int(1), "\(chatLog)")
                let handoff = try await call("agent_manage", ["op": .string("extract_handoff"), "session_id": .string(appChat.uuidString)])
                XCTAssertEqual(handoff.objectValue?["handoff_xml"]?.stringValue?.contains("Clean me"), true, "\(handoff)")

                // 5. agent_manage pins work unbound.
                let pinned = try await call("agent_manage", [
                    "op": .string("set_session_pin"), "session_id": .string(userChat.uuidString), "pinned": .bool(true)
                ])
                XCTAssertEqual(pinned.objectValue?["changed"], .bool(true), "\(pinned)")
                let pinList = try await call("agent_manage", ["op": .string("list_pinned_sessions")])
                let pinIDs = try XCTUnwrap(pinList.objectValue?["session_ids"]?.arrayValue)
                XCTAssertEqual(pinIDs, [.string(userChat.uuidString)])
                _ = try await call("agent_manage", [
                    "op": .string("reorder_pinned_sessions"), "expected_session_ids": .array(pinIDs), "session_ids": .array(pinIDs)
                ])

                // 6. agent_manage lifecycle works unbound; cleanup_subagents stays refused.
                let stopReply = try await call("agent_manage", ["op": .string("stop_session"), "session_id": .string(userChat.uuidString)])
                XCTAssertEqual(stopReply.objectValue?["stop_requested"], .bool(false), "\(stopReply)")
                let cleanup = try await call("agent_manage", [
                    "op": .string("cleanup_sessions"), "session_ids": .array([.string(appChat.uuidString), .string(userChat.uuidString)])
                ])
                XCTAssertEqual(cleanup.objectValue?["deleted_sessions"]?.arrayValue?.count, 1, "\(cleanup)")
                XCTAssertEqual(cleanup.objectValue?["skipped_sessions"]?.arrayValue?.count, 1, "\(cleanup)")
                await assertThrows("requires an active routed Agent Mode session") {
                    _ = try await call("agent_manage", ["op": .string("cleanup_subagents"), "action": .string("delete")])
                }

                // create_session and resume_session work from fresh unbound apps and bind them to the chat's tab.
                let creator = UUID()
                let createdChat = try await call("agent_manage", [
                    "op": .string("create_session"), "session_name": .string("Unbound Created"), "model_id": modelID
                ], from: creator)
                let createdID = try XCTUnwrap(createdChat.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                let createdHost = await AgentSessionActor.run { () -> AgentSessionRuntimeHost? in
                    guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: createdID) else { return nil }
                    return writer.scope.executableHost
                }
                if let host = createdHost {
                    let linksHost = WindowStatesManager.shared.agentSessionLinksHost
                    addTeardownBlock {
                        let drain = await AgentSessionActor.run {
                            linksHost.startSavedHostRetirement(host, sessionID: createdID, destructive: true)
                        }
                        _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
                    }
                }
                XCTAssertNotNil(bindings[creator]?.tabID)

                let resumer = UUID()
                let resumedChat = try await call("agent_manage", [
                    "op": .string("resume_session"), "session_id": .string(createdID.uuidString)
                ], from: resumer)
                XCTAssertEqual(resumedChat.objectValue?["is_live"], .bool(true), "\(resumedChat)")
                XCTAssertEqual(bindings[resumer]?.tabID, bindings[creator]?.tabID)

                // 7. agent_run control ops work unbound; start stays strictly refused (even with _tabID).
                let unknown = Value.string(UUID().uuidString)
                let polled = try await call("agent_run", ["op": .string("poll"), "session_id": unknown])
                XCTAssertEqual(polled.objectValue?["status"], .string("expired"), "\(polled)")
                let waited = try await call("agent_run", ["op": .string("wait"), "session_id": unknown, "timeout": .int(0)])
                XCTAssertEqual(waited.objectValue?["status"], .string("expired"), "\(waited)")
                await assertThrows("is not available to this caller's scope") {
                    _ = try await call("agent_run", ["op": .string("cancel"), "session_id": unknown])
                }
                await assertThrows("was not found in the active workspace") {
                    _ = try await call("agent_run", ["op": .string("steer"), "session_id": unknown, "message": .string("Ping")])
                }
                await assertThrows("is not available to this caller's scope") {
                    _ = try await call("agent_run", [
                        "op": .string("respond"), "session_id": unknown, "interaction_id": .string(UUID().uuidString)
                    ])
                }
                await assertThrows("agent_run.start requires") {
                    _ = try await call("agent_run", ["op": .string("start"), "message": .string("Hello"), "detach": .bool(true)])
                }
                await assertThrows("agent_run.start requires") {
                    _ = try await call("agent_run", [
                        "op": .string("start"), "message": .string("Hello"), "detach": .bool(true),
                        "_tabID": .string(fixture.context.contextID.uuidString)
                    ])
                }

                // 8. manage_worktree list/show/create + session_id bind/select/unbind work; tabless bind/select/unbind and all merge ops stay refused.
                let wtList = try await call("manage_worktree", ["op": .string("list")])
                XCTAssertEqual(wtList.objectValue?["worktrees"]?.arrayValue?.count, 1, "\(wtList)")
                let wtShow = try await call("manage_worktree", ["op": .string("show")])
                XCTAssertNotNil(wtShow.objectValue?["worktree"], "\(wtShow)")
                let wtCreated = try await call("manage_worktree", ["op": .string("create"), "branch": .string("unbound-topic"), "bind": .bool(false)])
                let wtID = try XCTUnwrap(wtCreated.objectValue?["created_worktree"]?.objectValue?["worktree_id"]?.stringValue)
                let wtBound = try await call("manage_worktree", [
                    "op": .string("bind"), "worktree_id": .string(wtID), "session_id": .string(userChat.uuidString)
                ])
                XCTAssertEqual(wtBound.objectValue?["binding"]?.objectValue?["worktree_id"], .string(wtID), "\(wtBound)")
                let wtSelected = try await call("manage_worktree", [
                    "op": .string("select"), "worktree_id": .string(wtID), "session_id": .string(userChat.uuidString)
                ])
                XCTAssertEqual(wtSelected.objectValue?["binding"]?.objectValue?["worktree_id"], .string(wtID), "\(wtSelected)")
                _ = try await call("manage_worktree", ["op": .string("unbind"), "all": .bool(true), "session_id": .string(userChat.uuidString)])
                let worktreeBindingsEmpty = await AgentSessionActor.run { liveSession.worktreeBindings.isEmpty }
                XCTAssertTrue(worktreeBindingsEmpty)

                for op in ["bind", "select"] {
                    await assertThrows("session_id is required") {
                        _ = try await call("manage_worktree", ["op": .string(op), "worktree": .string(wtID)])
                    }
                }
                await assertThrows("session_id is required") {
                    _ = try await call("manage_worktree", ["op": .string("unbind"), "all": .bool(true)])
                }
                await assertThrows("session_id is required") {
                    _ = try await call("manage_worktree", ["op": .string("create"), "branch": .string("no-session"), "bind": .bool(true)])
                }
                for mergeOp in ["preview", "apply", "status", "continue", "abort"] {
                    await assertThrows("bind_context") {
                        _ = try await call("manage_worktree", ["op": .string(mergeOp), "session_id": .string(userChat.uuidString)])
                    }
                }

                // All 9 tab-only tools stay refused when unbound.
                let refusedCalls: [(String, [String: Value])] = [
                    ("get_file_tree", [:]),
                    ("read_file", ["path": .string("Changed.swift")]),
                    ("file_search", ["pattern": .string("answer")]),
                    ("manage_selection", ["op": .string("get")]),
                    ("prompt", ["op": .string("get")]),
                    ("workspace_context", [:]),
                    ("apply_edits", ["path": .string("Changed.swift"), "search": .string("42"), "replace": .string("43")]),
                    ("file_actions", ["action": .string("create"), "path": .string("No.swift"), "content": .string("")]),
                    ("oracle_send", ["message": .string("Hello")])
                ]
                for (tool, args) in refusedCalls {
                    await assertThrows("bind_context") { _ = try await call(tool, args) }
                }

                // The read-only/refused unbound app never acquired a binding.
                XCTAssertNil(bindings[unbound])

                // An ended Agent run must never fall back to unbound outside-app rights.
                let endedRun = UUID()
                await ServerNetworkManager.shared.setRunPurpose(.agentModeRun, for: endedRun)
                addTeardownBlock { await ServerNetworkManager.shared.setRunPurpose(.unknown, for: endedRun) }
                do {
                    let reply = try await call("git", ["op": .string("status")], from: endedRun)
                    XCTFail("An ended run must not execute tabless git: \(reply)")
                } catch {}
                do {
                    let reply = try await call("agent_manage", ["op": .string("list_sessions")], from: endedRun)
                    XCTFail("An ended run must not execute tabless agent_manage: \(reply)")
                } catch {}
            }
        }

        private func withCatalog(_ fixture: Fixture, _ body: () async throws -> Void) async throws {
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
                let service = MCPService(hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {})
                try await fixture.route.registerHostCapabilities(
                    service: service, workspaceID: fixture.context.workspaceID, tabClients: fixture.resources
                )
                try await body()
            }
        }

        private func catalogCall(
            _ fixture: Fixture, _ name: String, _ args: [String: Value], from connectionID: UUID, tab: UUID? = nil
        ) async throws -> Value {
            let routeID = fixture.route.identity.routeID
            let resolved = await fixture.runtime.toolRegistry.resolve(toolName: name, scope: .window(id: routeID))
            let tool = try XCTUnwrap(resolved)
            let invocationID = UUID()
            let securityContext = DomainToolInvocationSecurityContext(
                principal: DomainClientPrincipal(
                    principalID: connectionID,
                    stableKey: "tab-client-test",
                    displayName: "tab-client-test",
                    kind: .appProxy,
                    assurance: .verifiedProcess,
                    processID: getpid(),
                    runID: nil,
                    provider: nil
                ),
                connectionID: connectionID,
                connectionGeneration: 1,
                invocationID: invocationID,
                runtimeID: fixture.runtime.identity.runtimeID,
                runtimeGeneration: fixture.runtime.identity.lifecycleGeneration,
                workspaceID: fixture.context.workspaceID,
                ephemeralGrantedToolNames: []
            )
            return try await MCPDomainInvocationSecurityContext.currentTaskLocal.withValue(securityContext) {
                try await MCPInvocationContextBridge.withInvocation(.trustedLocal(toolName: name, metadata: .init(
                    connectionID: connectionID, clientName: nil, windowID: routeID,
                    tabContextHint: tab.map { MCPTabContextHint(tabID: $0, workspaceID: nil, windowID: nil) }, invocationID: invocationID
                ))) { try await tool.binding(args) }
            }
        }

        /// The catalog also starts, tracks and ends each call.
        func testACatalogCallNeedsNoMainThreadWithoutAWindow() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Read.swift": "let read = 1\n"])
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(fixture.runtime) {
                let service = MCPService(hostBootstrapOperation: {}, controllerStartOperation: {}, controllerFullShutdownOperation: {})
                try await fixture.route.registerHostCapabilities(
                    service: service, workspaceID: fixture.context.workspaceID, tabClients: fixture.resources
                )
                let connectionID = UUID()
                _ = try await fixture.client(connectionID: connectionID)
                let routeID = fixture.route.identity.routeID, registry = fixture.runtime.toolRegistry
                let calls: [(name: String, args: [String: Value], expected: String)] = [
                    ("read_file", ["path": .string("Read.swift")], "let read = 1"),
                    ("manage_selection", ["op": .string("get")], "Read.swift")
                ]
                for (name, args, expected) in calls {
                    let reply = try answerWithMainThreadBlocked {
                        guard let tool = await registry.resolve(toolName: name, scope: .window(id: routeID)) else { throw NotATabClient() }
                        return try await MCPInvocationContextBridge.withInvocation(.trustedLocal(
                            toolName: name, metadata: .init(connectionID: connectionID, clientName: nil, windowID: routeID)
                        )) { try await "\(tool.binding(args))" }
                    }
                    XCTAssertTrue(try XCTUnwrap(reply, "\(name) needed the main thread").contains(expected), reply ?? "")
                }
                XCTAssertEqual(fixture.route.toolExecutionRuntime.activeExecutionCount, 0)
            }
        }
    #endif

    // MARK: Slow token counts

    #if DEBUG
        /// The reply leaves without a count that takes too long. That count goes on, and later replies have it.
        func testASlowTokenCountDoesNotHoldTheReplyBack() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Slow.swift": "let slow = 1\n"])
            let client = try await fixture.client()
            let files = try await fixture.resources.lease(fixture.context).resources.files
            let roots = await files.rootRefs(scope: .allLoaded)
            let rootID = try XCTUnwrap(roots.first).id
            final class AsyncGate: @unchecked Sendable {
                private let state = OSAllocatedUnfairLock<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>(initialState: (false, []))

                func wait() async {
                    await withCheckedContinuation { continuation in
                        let shouldResumeNow = state.withLock { state -> Bool in
                            if state.open { return true }
                            state.waiters.append(continuation)
                            return false
                        }
                        if shouldResumeNow { continuation.resume() }
                    }
                }

                func signal() {
                    let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                        state.open = true
                        let pending = state.waiters
                        state.waiters.removeAll()
                        return pending
                    }
                    waiters.forEach { $0.resume() }
                }
            }
            func holdReads() async throws -> AsyncGate {
                let gate = AsyncGate()
                try await files.setSearchContentReadChunkHandlerForTesting(rootID: rootID) { _ in
                    await gate.wait()
                }
                addTeardownBlock { gate.signal() }
                return gate
            }
            func select(_ op: String) async throws -> ToolResultDTOs.SelectionReply {
                let value = try await client.execute(name: "manage_selection", args: ["op": .string(op)], resources: fixture.resources)
                return try XCTUnwrap(value.decode(ToolResultDTOs.SelectionReply.self))
            }

            let first = try await holdReads()
            for _ in 0 ..< 2 {
                let early = try await select("get")
                XCTAssertEqual(early.files?.map(\.path), ["Slow.swift"])
                XCTAssertEqual(early.files?.map(\.tokens), [0])
                XCTAssertEqual(early.tokenAccounting?.status, "incomplete")
                XCTAssertEqual(early.tokenAccounting?.incompleteComponents?.contains("files"), true)
                XCTAssertEqual(early.tokenAccounting?.refreshPending, true)
                XCTAssertNil(early.invalidPaths, "An uncounted file is not a missing one")
            }
            first.signal()
            var counted = try await select("get")
            for _ in 0 ..< 20 where counted.tokenAccounting?.status == "incomplete" {
                counted = try await select("get")
            }
            let tokens = try XCTUnwrap(counted.files?.first?.tokens)
            XCTAssertGreaterThan(tokens, 0)

            let second = try await holdReads()
            let known = try await select("get")
            XCTAssertEqual(known.files?.map(\.tokens), [tokens])
            XCTAssertEqual(known.tokenAccounting?.status, "stale")
            XCTAssertEqual(known.tokenAccounting?.refreshPending, true)
            second.signal()
        }
    #endif

    // MARK: With a window

    #if DEBUG
        /// The window saves its own copy of a chat's tab over the record. A change made only in the
        /// record would be undone by that save, and text the user has just typed must not be lost.
        func testAChangeKeepsTypedTextAndSurvivesTheWindowsSave() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let workspaceID = fixture.context.workspaceID
                window.promptManager.promptText = "Typed by the user"
                let text = try await fixture.prompt(fixture.client(), ["op": .string("append"), "text": .string(", then the app")])
                XCTAssertEqual(text, "Typed by the user, then the app")
                XCTAssertEqual(window.promptManager.promptText, text)

                window.workspaceManager.markWorkspaceDirty(workspaceID: workspaceID)
                _ = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
                await window.workspaceManager.debugDrainScheduledSaves()
                _ = await window.domainWorkspacePresentationBridgeForTesting?.refreshForAgentAdmission()
                let saved = try await fixture.savedTab()
                XCTAssertEqual(saved.promptText, text)
                let shown = window.workspaceManager.composeTab(for: .init(workspaceID: workspaceID, tabID: fixture.context.contextID))
                XCTAssertEqual(shown?.promptText, text)
            }
        }

        func testAChangeReachesASecondWindowUnlessTheUserTypedSomethingElseThere() async throws {
            try await withWindows(2) { fixture, windows in
                for window in windows {
                    window.promptManager.promptText = "Shared"
                }
                let client = try await fixture.client(window: ObjectIdentifier(windows[0]))
                _ = try await fixture.prompt(client, ["op": .string("append"), "text": .string(" text")])
                XCTAssertEqual(windows.map(\.promptManager.promptText), ["Shared text", "Shared text"])

                windows[1].promptManager.promptText = "Typed in the second window"
                _ = try await fixture.prompt(client, ["op": .string("append"), "text": .string("!")])
                XCTAssertEqual(windows.map(\.promptManager.promptText), ["Shared text!", "Typed in the second window"])
            }
        }

        func testCheckoutGenerationChangesAtRecordCommit() async throws {
            let fixture = try await makeFixture(prompt: "", files: ["Private.swift": "let privateValue = 1"])
            try await fixture.select([])
            try await fixture.setChat(UUID())
            let generation = OSAllocatedUnfairLock(initialState: UInt64(1))
            let resources = fixture.resources(checkout: { .hydrated([]) }, generation: { generation.withLock { $0 } }, moving: {})
            let client = try await fixture.client()
            let store = fixture.runtime.workspaceStore
            await store.testSetBeforeWorkingPersistence { _ in generation.withLock { $0 += 1 } }
            await assertSuperseded {
                _ = try await client.execute(name: "manage_selection", args: [
                    "op": .string("set"), "paths": .array([.string("Private.swift")]), "view": .string("content")
                ], resources: resources)
            }
            await store.testSetBeforeWorkingPersistence(nil)
            XCTAssertGreaterThan(generation.withLock { $0 }, 1)
            let saved = try await fixture.savedTab()
            XCTAssertEqual(saved.selection.selectedPaths, [])
        }

        func testBuilderDoesNotWritePromptAfterSelectionChangesChat() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let client = try await fixture.client()
                let content = client.content(fixture.resources)
                let basis = try await content.basis(client.lookupSource, resources: fixture.resources)
                let start = try await content.read()
                var built = start.tab
                built.promptText = "For the previous chat"
                built.selection = StoredSelection(selectedPaths: ["/tab-client/Found.swift"])
                let next = UUID()
                let subscription = window.selectionCoordinator.changes.prefix(1).sink { _ in
                    _ = window.workspaceManager.compareAndSetActiveAgentSessionID(
                        expected: start.agentSessionID, replacement: next, forTabID: start.tab.id
                    )
                }
                defer { subscription.cancel() }
                await assertSuperseded {
                    _ = try await content.save(built, replacing: start.selection, clearsOverride: true, from: client, madeFor: basis)
                }
                XCTAssertEqual(window.workspaceManager.activeAgentSessionID(forTabID: start.tab.id), next)
                XCTAssertEqual(window.promptManager.promptText, start.text)
            }
        }

        func testDisagreeingWindowsCannotMixPromptAndCheckout() async throws {
            try await withWindows(2) { fixture, windows in
                let client = try await fixture.client(window: ObjectIdentifier(windows[1]))
                windows[1].promptManager.promptText = "Other chat"
                XCTAssertTrue(windows[1].workspaceManager.compareAndSetActiveAgentSessionID(
                    expected: client.lookupSource.activeAgentSessionID, replacement: UUID(), forTabID: fixture.context.contextID
                ))
                await assertSuperseded { _ = try await fixture.prompt(client, ["op": .string("get")]) }
                await assertSuperseded { _ = try await fixture.prompt(client, ["op": .string("set"), "text": .string("Wrong")]) }
                XCTAssertEqual(windows[1].promptManager.promptText, "Other chat")
            }
        }

        /// A window saves its own copy of the tab, so built context has to go through it.
        func testBuiltContextReachesTheOpenWindow() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let client = try await fixture.client()
                let content = client.content(fixture.resources)
                let start = try await content.read()
                var built = try await fixture.savedTab()
                built.promptText = "New"
                built.selection = StoredSelection(selectedPaths: ["/tab-client/Found.swift"])
                let tab = try await content.save(
                    built, replacing: start.selection, clearsOverride: true, from: client,
                    madeFor: content.basis(client.lookupSource, resources: fixture.resources)
                )
                XCTAssertEqual(tab.promptText, "New")
                XCTAssertEqual(tab.selection, built.selection)
                XCTAssertEqual(window.promptManager.promptText, "New")
                let saved = try await fixture.savedTab()
                XCTAssertEqual(saved.promptText, "New")
                XCTAssertEqual(saved.selection, built.selection)
            }
        }

        /// The window saves its own pins over the record's.
        func testAPinReachesTheOpenWindowAndItsRecord() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let before = try await fixture.savedTab()
                let id = try XCTUnwrap(before.activeAgentSessionID)
                let reply = try await fixture.manage(fixture.client(), [
                    "op": .string("set_session_pin"), "session_id": .string(id.uuidString), "pinned": .bool(true)
                ])
                XCTAssertEqual(reply["changed"], .bool(true))
                XCTAssertEqual(window.workspaceManager.composeTab(with: fixture.context.contextID)?.isPinned, true)
                await window.workspaceManager.debugDrainScheduledSaves()
                let saved = try await fixture.savedTab()
                XCTAssertTrue(saved.isPinned)
            }
        }

        /// Its tab closes in the open window too, unless it is the client's own or holds something else.
        func testDraftTypedAtDiskCommitBelongsToTheSurvivingTab() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let vm = window.agentModeViewModel
                let tabID = fixture.context.contextID
                let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let rawOld = await AgentSessionActor.run { vm.test_session(for: tabID) }
                let old = try XCTUnwrap(rawOld)
                let rawID = await AgentSessionActor.run { old.activeAgentSessionID }
                let id = try XCTUnwrap(rawID)
                let attempt = try await AgentManageMCPToolService.beginCleanup(id, in: workspace, saved: nil, origin: .mcpClient())
                addTeardownBlock {
                    await AgentSessionActor.run { AgentSessionDeletionRegistry.shared.didFailDurableDeletion(attempt) }
                }
                _ = try await AgentSessionDataService.destructiveCommitFence.withValue({
                    await MainActor.run { vm.storeDraftText(for: tabID, "after admission") }
                    try? await AsyncTestWait.waitUntil("draft stored before commit") {
                        await AgentSessionActor.run { vm.test_drafts.text(for: tabID) == "after admission" }
                    }
                    return true
                }) {
                    try await vm.deleteSession(tabID: tabID, workspace: workspace)
                }
                XCTAssertTrue(window.promptManager.currentComposeTabs.contains { $0.id == tabID })
                let (oldDraftText, runtimeDraftText) = await AgentSessionActor.run {
                    (old.draftText, vm.test_drafts.text(for: tabID))
                }
                XCTAssertEqual(oldDraftText, "")
                XCTAssertEqual(runtimeDraftText, "after admission")
                XCTAssertNil(window.workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspace.id))
            }
        }

        /// The import can also end after the chat is gone.
        func testFilesAndTagsAddedDuringADeletionBelongToTheSurvivingTab() async throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("Added-\(UUID()).txt")
            try Data("added".utf8).write(to: file)
            defer {
                AgentModeViewModel.attachmentIntakeDidImportForTesting = nil
                try? FileManager.default.removeItem(at: file)
            }
            for isSlow in [false, true] {
                try await withWindows(1) { fixture, windows in
                    let window = try XCTUnwrap(windows.first)
                    let vm = window.agentModeViewModel
                    let tabID = fixture.context.contextID
                    let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                    let rawOld = await AgentSessionActor.run { vm.test_session(for: tabID) }
                    let old = try XCTUnwrap(rawOld)
                    let rawID = await AgentSessionActor.run { old.activeAgentSessionID }
                    let id = try XCTUnwrap(rawID)
                    let attempt = try await AgentManageMCPToolService.beginCleanup(id, in: workspace, saved: nil, origin: .mcpClient())
                    addTeardownBlock {
                        await AgentSessionActor.run { AgentSessionDeletionRegistry.shared.didFailDurableDeletion(attempt) }
                    }
                    let (deleted, end) = AsyncStream<Void>.makeStream()
                    AgentModeViewModel.attachmentIntakeDidImportForTesting = { _ in
                        if isSlow { for await _ in deleted {} }
                    }
                    let intake = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
                    _ = try await AgentSessionDataService.destructiveCommitFence.withValue({ @MainActor in
                        let started = vm.attachFiles(tabID: tabID, urls: [file])
                        intake.withLock { $0 = started }
                        if !isSlow {
                            vm.addPendingTaggedFile(tabID: tabID, relativePath: "Tagged.swift")
                            try? await AsyncTestWait.waitUntil("tagged file stored before commit") {
                                await AgentSessionActor.run {
                                    vm.test_drafts.pendingTabDrafts[tabID]?.tags.contains { $0.relativePath == "Tagged.swift" } == true
                                }
                            }
                            await started.value
                        }
                        return true
                    }) {
                        try await vm.deleteSession(tabID: tabID, workspace: workspace)
                    }
                    end.finish()
                    await intake.withLock { $0 }?.value
                    XCTAssertTrue(window.promptManager.currentComposeTabs.contains { $0.id == tabID })
                    let next = await vm.session(for: tabID)
                    XCTAssertFalse(next === old)
                    let (nextFileNames, nextTaggedPaths, oldHasDraft) = await AgentSessionActor.run {
                        (
                            next.pendingFileAttachments.map(\.fileName),
                            next.pendingTaggedFileAttachments.map(\.relativePath),
                            old.composerState.hasDraft
                        )
                    }
                    XCTAssertEqual(nextFileNames, [file.lastPathComponent])
                    XCTAssertEqual(nextTaggedPaths, isSlow ? [] : ["Tagged.swift"])
                    XCTAssertFalse(oldHasDraft)
                }
            }
        }

        /// The second import waits behind the first until nothing else holds the deleted chat. The third
        /// repeats the first, which only the tab still knows.
        func testFilesWaitingBehindAnotherImportOutliveTheirDeletedChat() async throws {
            let files = ["First", "Second"].map {
                FileManager.default.temporaryDirectory.appendingPathComponent("\($0)-\(UUID()).txt")
            }
            for file in files {
                try Data(file.lastPathComponent.utf8).write(to: file)
            }
            defer {
                AgentModeViewModel.attachmentIntakeDidImportForTesting = nil
                for file in files {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let vm = window.agentModeViewModel
                let tabID = fixture.context.contextID
                let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
                let rawID = await AgentSessionActor.run { vm.test_session(for: tabID)?.activeAgentSessionID }
                let id = try XCTUnwrap(rawID)
                let attempt = try await AgentManageMCPToolService.beginCleanup(id, in: workspace, saved: nil, origin: .mcpClient())
                addTeardownBlock {
                    await AgentSessionActor.run { AgentSessionDeletionRegistry.shared.didFailDurableDeletion(attempt) }
                }
                let (deleted, end) = AsyncStream<Void>.makeStream()
                AgentModeViewModel.attachmentIntakeDidImportForTesting = { _ in
                    for await _ in deleted {}
                }
                let last = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
                _ = try await AgentSessionDataService.destructiveCommitFence.withValue({ @MainActor in
                    for file in files + files.prefix(1) {
                        let started = vm.attachFiles(tabID: tabID, urls: [file])
                        last.withLock { $0 = started }
                    }
                    return true
                }) {
                    try await vm.deleteSession(tabID: tabID, workspace: workspace)
                }
                end.finish()
                await last.withLock { $0 }?.value
                let next = await vm.session(for: tabID)
                let attachedFileNames = await AgentSessionActor.run { next.pendingFileAttachments.map(\.fileName) }
                XCTAssertEqual(attachedFileNames, files.map(\.lastPathComponent))
            }
        }

        func testDeletingAChatInAnOpenWindowKeepsATabStillInUse() async throws {
            for (isOwnTab, text) in [(true, ""), (false, "Prompt"), (false, "")] {
                try await withWindows(1) { fixture, windows in
                    let window = try XCTUnwrap(windows.first)
                    let vm = window.agentModeViewModel
                    let tabID = fixture.context.contextID, workspaceID = fixture.context.workspaceID
                    let rawSession = await AgentSessionActor.run { vm.test_session(for: tabID) }
                    let session = try XCTUnwrap(rawSession)
                    let rawID = await AgentSessionActor.run { session.activeAgentSessionID }
                    let id = try XCTUnwrap(rawID)
                    var clients = fixture
                    if !isOwnTab {
                        let createdTab = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
                        let created = try XCTUnwrap(createdTab)
                        window.workspaceManager.markWorkspaceDirty(workspaceID: workspaceID)
                        _ = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
                        await window.workspaceManager.debugDrainScheduledSaves()
                        let savedTabs = try await fixture.savedWorkspace().composeTabs
                        XCTAssertTrue(savedTabs.contains(where: { $0.id == created.id }))
                        clients = Fixture(
                            runtime: fixture.runtime, route: fixture.route,
                            context: .init(workspaceID: workspaceID, contextID: created.id),
                            otherTabID: tabID, root: nil, lease: nil
                        )
                    }
                    window.workspaceManager.setActiveChatSessionID(nil, forTabID: tabID)
                    window.promptManager.promptText = text
                    let refused = try await clients.delete([id], as: clients.client())
                    XCTAssertEqual(refused.kept, [id: "not_mcp_originated"])
                    await AgentSessionActor.run { session.isMCPOriginated = true }
                    let result = try await clients.delete([id], as: clients.client())
                    XCTAssertEqual(result.deleted, [id])
                    let currentSession = await AgentSessionActor.run { vm.test_session(for: tabID) }
                    XCTAssertFalse(currentSession === session)
                    let shown = try XCTUnwrap(window.workspaceManager.workspace(withID: workspaceID))
                    let tab = shown.composeTabs.first { $0.id == tabID }
                    XCTAssertEqual(
                        tab != nil, isOwnTab || !text.isEmpty,
                        "isOwnTab=\(isOwnTab) text=\(text.debugDescription) tab=\(String(describing: tab)) tabs=\(shown.composeTabs.map(\.id)) active=\(String(describing: shown.activeComposeTabID))"
                    )
                    XCTAssertNil(tab?.activeAgentSessionID)
                    let saved = try await AgentSessionDataService.shared.metadataRecordForSessionID(id, for: shown)
                    XCTAssertNil(saved)
                }
            }
        }

        func testStrictReadRequiresTheOriginalEditorAndUsesItsPromptSelections() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let content = try await fixture.client().content(fixture.resources)
                let editors = content.editorIDs()
                let meta = UUID(), discovery = UUID(), chat = UUID()
                let active = await window.oracleViewModel.startNewChatSession(tabID: fixture.context.contextID, reuseBlankSession: false)
                window.promptManager.selectedPromptIDsForChat = [chat]
                window.promptManager.selectedPromptIDs = [meta]
                window.contextBuilderAgentViewModel.selectedContextBuilderPromptIDs = [discovery]
                let reading = try await content.read(deadline: .now.advanced(by: .seconds(1)))
                XCTAssertEqual(reading.activeChatID, active)
                XCTAssertEqual(reading.chatPromptIDs, [chat])
                XCTAssertEqual(reading.tab.selectedMetaPromptIDs, [meta])
                XCTAssertEqual(reading.tab.contextBuilder.selectedContextBuilderPromptIDs, [discovery])
                await assertSuperseded {
                    // No editor was open when the call arrived. This one may have newer text than the record.
                    _ = try await content.read(deadline: .now.advanced(by: .seconds(1)), editors: [])
                }
                WindowStatesManager.shared.unregisterWindowState(window)
                await assertSuperseded {
                    _ = try await content.read(deadline: .now.advanced(by: .seconds(1)), editors: editors)
                }
            }
        }

        func testAClosedEditorOfTheOtherTabRefusesTheQuestion() async throws {
            try await withWindows(1) { fixture, windows in
                let window = try XCTUnwrap(windows.first)
                let workspaceID = fixture.context.workspaceID
                let created = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
                window.workspaceManager.markWorkspaceDirty(workspaceID: workspaceID)
                _ = await window.workspaceManager.pollAndSaveStateWithOutcomeAsync(workspaceID: workspaceID)
                await window.workspaceManager.debugDrainScheduledSaves()
                let chat = ChatSession(
                    workspaceID: workspaceID, composeTabID: fixture.context.contextID, name: "Other tab's",
                    preferredAIModel: AIModel.gpt54.rawValue
                )
                _ = try await fixture.chats.saveChatSession(chat, for: fixture.savedWorkspace())
                let connectionID = UUID()
                try await fixture.bind(connectionID: connectionID, tabID: XCTUnwrap(created).id)
                guard case let .boundTab(client) = await fixture.route.toolOrigin(fixture.invocation(connectionID)) else { throw NotATabClient() }
                let closed = OSAllocatedUnfairLock(initialState: false)
                let resources = fixture.resources(checkout: {
                    let wasClosed = closed.withLock { closed in
                        defer { closed = true }
                        return closed
                    }
                    if !wasClosed {
                        let unregistered = DispatchSemaphore(value: 0)
                        Task { @MainActor in
                            WindowStatesManager.shared.unregisterWindowState(window)
                            unregistered.signal()
                        }
                        unregistered.wait()
                    }
                    return .hydrated([])
                }, moving: {})
                await assertSuperseded {
                    _ = try await client.execute(
                        name: "oracle_send", args: ["message": .string("Question"), "chat_id": .string(chat.shortID)], resources: resources
                    )
                }
                XCTAssertTrue(closed.withLock { $0 })
                XCTAssertEqual(fixture.oracle.asked, 0)
                XCTAssertEqual(fixture.route.runRouteBindings.tabContextByConnectionID[connectionID]?.tabID, created?.id)
            }
        }

        func testEditorDeadlineIncludesMainActorAdmission() async throws {
            try await withWindows(1) { fixture, _ in
                let expired = try await fixture.client().arriving(at: .now.advanced(by: .seconds(-11)))
                let resources = fixture.resources
                let errors = try answerWithMainThreadBlocked { () -> [String] in
                    var errors: [String] = []
                    for (name, key) in [("oracle_send", "message"), ("context_builder", "instructions")] {
                        do { _ = try await expired.execute(name: name, args: [key: .string("Review")], resources: resources) }
                        catch { errors.append(error.localizedDescription) }
                    }
                    return errors
                }
                XCTAssertEqual(errors, Array(repeating: MCPTabContent.editorTimeout.localizedDescription, count: 2))
                XCTAssertEqual(fixture.oracle.asked, 0)
            }
        }

        /// The window's text is not the saved one yet, but a busy app can't be asked for it.
        func testABusyWindowYieldsTheSavedTextAndSaysSo() async throws {
            try await withWindows(1) { fixture, windows in
                try XCTUnwrap(windows.first).promptManager.promptText = "Typed by the user"
                let prompt = MCPTabContent(context: fixture.context, store: fixture.runtime.workspaceStore, namedWindow: nil)
                let late = try XCTUnwrap(try answerWithMainThreadBlocked {
                    let reading = try await prompt.read()
                    return [reading.text, reading.note]
                }, "Reading the prompt must not need the main thread")
                XCTAssertEqual(late, ["", MCPTabContent.savedVersionNote])
                // Oracle and Context Builder never work from it.
                let refusal = try XCTUnwrap(try answerWithMainThreadBlocked { () -> [String] in
                    do {
                        return try await [prompt.read(deadline: .now.advanced(by: .milliseconds(20))).text]
                    } catch { return [error.localizedDescription] }
                })
                XCTAssertTrue(refusal.first?.contains("did not answer in time") == true, "\(refusal)")
                let reading = try await prompt.read()
                XCTAssertEqual(reading.text, "Typed by the user")
                XCTAssertNil(reading.note)
            }
        }

        /// Opens the same chat in every window.
        private func withWindows(_ count: Int, _ body: (Fixture, [WindowState]) async throws -> Void) async throws {
            try await MCPSharedServerTestLease.shared.withLease { _ in
                try await AppGlobalMCPServiceComposition.shared.ensureRegistered()
                let runtime = AppDomainRuntimeComposition.shared.runtime
                let windows = (0 ..< count).map { _ in WindowState(domainRuntime: runtime) }
                for window in windows {
                    WindowStatesManager.shared.registerWindowState(window)
                    await window.workspaceManager.awaitInitialized()
                }
                let first = try XCTUnwrap(windows.first)
                let sessionID = UUID()
                let tab = ComposeTabState(name: "Chat", activeAgentSessionID: sessionID)
                var workspace = WorkspaceModel(name: "Tab client \(UUID())", repoPaths: [])
                workspace.composeTabs = [tab]
                workspace.activeComposeTabID = tab.id
                let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: first.windowID)
                let fileURL = first.workspaceManager.workspaceFileURL(
                    for: workspace, baseRoot: runtime.configuration.workspaceStorageDirectory
                )
                let route = MCPHostRouteResources(
                    identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
                )
                func cleanUp() async {
                    await route.close()
                    for window in windows.reversed() {
                        await window.agentModeViewModel.test_retireAndCancelFixture()
                        await window.tearDown()
                        await WindowStatesManager.shared.unregisterWindowState(window)
                    }
                    _ = await authority.delete(workspaceID: workspace.id, expectedCatalogRevision: nil, expectedWorkspaceRevision: nil)
                    try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
                }
                do {
                    _ = try await authority.create(workspace, fileURL: fileURL)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
                        id: sessionID, workspaceID: workspace.id, composeTabID: tab.id,
                        name: tab.name, agentKind: AgentProviderKind.claudeCode.rawValue
                    ), for: workspace)
                    for window in windows {
                        let projection = try XCTUnwrap(window.domainWorkspacePresentationBridgeForTesting)
                        _ = await projection.refreshForAgentAdmission()
                        window.workspaceManager.allowsLegacyDuplicateWorkspaceForTesting = window !== first
                        let switched = await window.workspaceManager.switchWorkspace(to: workspace, saveState: false)
                        XCTAssertTrue(switched.didSwitch)
                        _ = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
                        window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                        _ = await window.agentModeViewModel.ensureSessionReady(tabID: tab.id, reconnectActiveProviders: false)
                    }
                    try await body(Fixture(
                        runtime: runtime, route: route, context: .init(workspaceID: workspace.id, contextID: tab.id),
                        otherTabID: tab.id, root: nil, lease: nil
                    ), windows)
                } catch {
                    await cleanUp()
                    throw error
                }
                await cleanUp()
            }
        }
    #endif

    // MARK: Helpers

    /// Answers every question at once, with the number of the question.
    @MainActor
    private final class FakeOracle {
        var asked = 0
        var whileAnswering: (() async -> Void)?
        var whileCleaningUp: (() async -> Void)?
        /// Plays Context Builder's helper.
        var helper: ((AgentProviderKind, MCPRunRoutingCleanupReceipt) -> HeadlessAgentProvider)?
        /// Plays a started Agent chat.
        var claude: ClaudeAgentModeCoordinator.ClaudeControllerFactory?
        lazy var settings: APISettingsViewModel = {
            let keys = KeyManager()
            return APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
        }()

        func providers() -> MCPTabProviders {
            var providers = MCPTabProviders(isAvailable: { _ in true }, runtime: OracleHeadlessRuntime(
                sendPrompt: { [self] _, _ in
                    asked += 1
                    await whileAnswering?()
                    let answer = ChatStreamOutput(
                        text: "Answer \(asked)", reasoning: nil, tokens: ChatTokenInfo(promptTokens: 1), terminalOutcome: .completed,
                        cleanupHandle: .init(provider: "fixture", conversationID: "conversation")
                    )
                    return (UUID(), AsyncThrowingStream { continuation in
                        continuation.yield(answer)
                        continuation.finish()
                    })
                },
                cancelStream: { _ in }, cleanupConversation: { [self] _, _ in await whileCleaningUp?() }
            ), discoveryAgents: { .init(claudeCodeAvailable: true) }, agents: .init(resources: .init(
                headless: { _, _ in preconditionFailure("No agent may start") },
                acp: { _, _ in preconditionFailure("No agent may start") },
                controller: { _, _ in preconditionFailure("No agent may start") }
            ), settings: settings, claudeControllerFactory: claude))
            if let helper { providers.makeDiscovery = { authority, receipt, _ in helper(authority.agentKind, receipt) } }
            return providers
        }
    }

    private struct Fixture {
        let oracle: FakeOracle
        let runtime: MCPDomainRuntime
        let route: MCPHostRouteResources
        let context: DomainContextIdentity
        let otherTabID: UUID
        let root: URL?
        let resources: MCPTabClientResources

        @MainActor
        init(
            runtime: MCPDomainRuntime, route: MCPHostRouteResources, context: DomainContextIdentity,
            otherTabID: UUID, root: URL?, lease: AgentHostWorkspaceResources.Lease?
        ) {
            self.runtime = runtime
            self.route = route
            self.context = context
            self.otherTabID = otherTabID
            self.root = root
            let oracle = FakeOracle()
            self.oracle = oracle
            resources = .init(
                store: runtime.workspaceStore, settings: .shared,
                lease: { _ in
                    guard let lease else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                    return lease
                },
                checkout: { _, _ in (.hydrated([]), 0) },
                providers: { oracle.providers() }
            )
        }

        /// `move` happens in the middle of each call, between looking up its chat and its files.
        func resources(
            checkout: @escaping @Sendable () -> AgentSessionWorktreeBindingState, generation: @escaping @Sendable () -> UInt64 = { 0 },
            moving move: @escaping @Sendable () async throws -> Void
        ) -> MCPTabClientResources {
            .init(
                store: resources.store, settings: resources.settings,
                lease: { [resources] context in
                    try await move()
                    return try await resources.lease(context)
                },
                checkout: { _, _ in (checkout(), generation()) }, providers: resources.providers
            )
        }

        @MainActor
        func bind(connectionID: UUID, tabID: UUID, runID: UUID? = nil, explicit: Bool = true) async {
            var snapshot = MCPTabContextSnapshot(
                tabID: tabID, windowID: route.identity.routeID, workspaceID: context.workspaceID, promptText: "",
                selection: .init(), selectedMetaPromptIDs: [], tabName: "Tab", runID: runID, activeAgentSessionID: nil,
                worktreeBindings: [], explicitlyBound: explicit
            )
            snapshot.bindingGeneration = route.runRouteBindings.takeBindingGeneration()
            snapshot.routeOwnerIdentity = ObjectIdentifier(route)
            let publishedSnapshot = snapshot
            route.runRouteBindings.tabContextByConnectionID[connectionID] = publishedSnapshot
            await AgentSessionActor.run {
                route.publishBinding(connectionID: connectionID, context: publishedSnapshot)
            }
            await route.settleRoutingPublications()
        }

        @MainActor
        func invocation(_ connectionID: UUID, window: ObjectIdentifier? = nil) -> ToolInvocationContext {
            let hint = window.map {
                MCPExplicitWindowRoutingHint(
                    connectionID: connectionID, toolName: "prompt", windowID: 9999, windowStateIdentity: $0,
                    serverViewModelIdentity: $0, provenance: .hiddenWindowArgument
                )
            }
            return .trustedLocal(toolName: "prompt", metadata: .init(
                connectionID: connectionID, clientName: nil, windowID: route.identity.routeID, explicitWindowRoutingHint: hint
            ))
        }

        @MainActor
        func client(connectionID: UUID = UUID(), explicit: Bool = true, window: ObjectIdentifier? = nil) async throws -> MCPBoundTab {
            await bind(connectionID: connectionID, tabID: context.contextID, explicit: explicit)
            await route.followChat(invocation(connectionID, window: window), resources: resources)
            guard case let .boundTab(tab) = await route.toolOrigin(invocation(connectionID, window: window)) else { throw NotATabClient() }
            return tab
        }

        @MainActor
        func call(_ client: MCPBoundTab, _ args: [String: Value]) async throws -> ToolResultDTOs.PromptToolEnvelope {
            let value = try await client.execute(name: "prompt", args: args, resources: resources)
            return try XCTUnwrap(value.decode(ToolResultDTOs.PromptToolEnvelope.self))
        }

        @MainActor
        func prompt(_ client: MCPBoundTab, _ args: [String: Value]) async throws -> String {
            let reply = try await call(client, args)
            XCTAssertNil(reply.note)
            return try XCTUnwrap(reply.prompt).prompt
        }

        var chats: ChatDataService {
            ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory)
        }

        func chat(_ id: UUID) async throws -> ChatSession {
            let saved = try await chats.oracleSession(id: id, workspace: savedWorkspace())
            return try XCTUnwrap(saved)
        }

        @MainActor
        func ask(_ client: MCPBoundTab, _ message: String, startingChat: Bool = false, chatID: Value? = nil) async throws -> [String: Value] {
            var args: [String: Value] = ["message": .string(message)]
            if startingChat {
                // One named model, so the test doesn't depend on the saved Oracle settings.
                args["new_chat"] = .bool(true)
                args["model"] = .string(AIModel.gpt54.rawValue)
                args["additional_oracles"] = .array([])
            }
            args["chat_id"] = chatID
            let reply = try await client.execute(name: "oracle_send", args: args, resources: resources)
            return try XCTUnwrap(reply.objectValue)
        }

        @MainActor
        func build(_ client: MCPBoundTab, _ args: [String: Value]) async throws -> Value {
            try await client.execute(name: "context_builder", args: args, resources: resources)
        }

        @MainActor
        func run(_ client: MCPBoundTab, _ args: [String: Value]) async throws -> [String: Value] {
            let reply = try await client.execute(name: "agent_run", args: args, resources: resources)
            return try XCTUnwrap(reply.objectValue)
        }

        @MainActor
        func manage(_ client: MCPBoundTab, _ args: [String: Value]) async throws -> [String: Value] {
            let reply = try await client.execute(name: "agent_manage", args: args, resources: resources)
            return try XCTUnwrap(reply.objectValue)
        }

        /// The chats that `client` could delete, and why it couldn't delete the others.
        @MainActor
        func delete(_ ids: [UUID], as client: MCPBoundTab) async throws -> (deleted: [UUID], kept: [UUID: String]) {
            let reply = try await manage(client, [
                "op": .string("cleanup_sessions"), "session_ids": .array(ids.map { .string($0.uuidString) })
            ])
            func rows(_ key: String) throws -> [(UUID, String?)] {
                try XCTUnwrap(reply[key]?.arrayValue).map { row in
                    let id = try XCTUnwrap(row.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                    return (id, row.objectValue?["reason"]?.stringValue)
                }
            }
            let deleted = try rows("deleted_sessions"), kept = try rows("skipped_sessions")
            XCTAssertEqual(deleted.compactMap(\.1), [], "\(reply)")
            return (deleted.map(\.0), Dictionary(uniqueKeysWithValues: kept.map { ($0.0, $0.1 ?? "") }))
        }

        func savedWorkspace() async throws -> WorkspaceModel {
            let snapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(context.workspaceID)
            return try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(snapshot).document.documentBytes)
        }

        /// Replaces the saved selection, as a user would.
        @MainActor
        func select(_ paths: [String]) async throws {
            let editor = try await client()
            _ = try await MCPTabContent(context: context, store: runtime.workspaceStore, namedWindow: nil)
                .changeSelection(
                    from: editor, madeFor: editor.content(resources).basis(editor.lookupSource, resources: resources)
                ) { _ in StoredSelection(selectedPaths: paths) }
        }

        /// Gives the saved tab another Agent chat, as a user would.
        func setChat(_ id: UUID) async throws {
            try await changeRecord { workspace in
                guard let index = workspace.composeTabs.firstIndex(where: { $0.id == context.contextID }) else { return }
                workspace.composeTabs[index].activeAgentSessionID = id
            }
        }

        /// Changes the saved workspace, as another window would.
        func changeRecord(_ change: (inout WorkspaceModel) -> Void) async throws {
            let store = runtime.workspaceStore
            let current = await store.canonicalWorkspaceSnapshot(context.workspaceID)
            let snapshot = try XCTUnwrap(current)
            var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
            change(&workspace)
            let outcome = try await store.replaceWorkingContext(
                document: .decode(documentBytes: JSONEncoder().encode(workspace), fileURL: snapshot.document.fileURL),
                workspaceRevision: snapshot.revisions.workingRevision,
                contextRevision: nil, connectionID: UUID(), validatesOrigin: { true }
            )
            XCTAssertNil(outcome.errorCode)
        }

        func savedTab() async throws -> ComposeTabState {
            let workspace = try await savedWorkspace()
            return try XCTUnwrap(workspace.composeTabs.first { $0.id == context.contextID })
        }
    }

    private func makeFixture(
        prompt: String, files contents: [String: String] = [:], missingFolder: Bool = false
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tab-client-\(UUID())").resolvingSymlinksInPath()
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: UUID().uuidString, storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let root = contents.isEmpty ? nil : directory.appendingPathComponent("project")
        var tab = ComposeTabState()
        tab.promptText = prompt
        if let root {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (name, text) in contents {
                try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            tab.selection = StoredSelection(selectedPaths: contents.keys.sorted().map { root.appendingPathComponent($0).path })
        }
        let other = ComposeTabState()
        var workspace = WorkspaceModel(name: "Tab client", repoPaths: root.map { [$0.path] } ?? [])
        workspace.customStoragePath = runtime.configuration.workspaceStorageDirectory.appendingPathComponent("tab-client-\(workspace.id)")
        if missingFolder { workspace.repoPaths.append(directory.appendingPathComponent("missing").path) }
        workspace.composeTabs = [tab, other]
        workspace.activeComposeTabID = tab.id
        let route = MCPHostRouteResources(
            identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: runtime.routingCoordinator, runtime: runtime
        )
        _ = try await DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: route.identity.routeID).create(
            workspace, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        let context = DomainContextIdentity(workspaceID: workspace.id, contextID: tab.id)
        var lease: AgentHostWorkspaceResources.Lease?
        if missingFolder {
            let snapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
            let held = try await AgentHostWorkspaceResources(files: WorkspaceFileContextStore(), contexts: runtime.contextStore)
                .prepareVisibleWorkspace(
                    XCTUnwrap(snapshot), fileSystemSettings: GlobalSettingsStore.shared.fileSystemSettingsSnapshot(),
                    keepsAvailableFolders: true
                ) { true }
            addTeardownBlock { await held.release() }
            lease = held
        } else if let root {
            let files = WorkspaceFileContextStore()
            let record = try await files.loadRoot(path: root.path)
            let held = try await AgentHostWorkspaceResources(files: files, contexts: runtime.contextStore)
                .acquire(context: context, rootIDs: [record.id])
            addTeardownBlock {
                await held.release()
                await files.unloadRoot(id: record.id)
            }
            lease = held
        }
        addTeardownBlock { await route.close() }
        return Fixture(runtime: runtime, route: route, context: context, otherTabID: other.id, root: root, lease: lease)
    }

    /// Saves a finished chat and gives it a tab.
    private func saveChat(
        _ id: UUID, in fixture: Fixture, tabID: UUID, name: String, message: String? = nil, isMCPOriginated: Bool = false,
        checkout: [AgentSessionWorktreeBinding] = []
    ) async throws {
        try await fixture.changeRecord { workspace in
            guard let index = workspace.composeTabs.firstIndex(where: { $0.id == tabID }) else { return }
            workspace.composeTabs[index].activeAgentSessionID = id
        }
        let workspace = try await fixture.savedWorkspace()
        let transcript = message.map {
            AgentTranscriptIO.buildTranscript(from: [.user($0, sequenceIndex: 0)], terminalState: .completed)
        }
        _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(
            id: id, workspaceID: workspace.id, composeTabID: tabID, name: name, transcript: transcript,
            itemCount: message == nil ? 0 : 1, lastUserMessageAt: message == nil ? nil : Date(),
            agentKind: AgentProviderKind.claudeCode.rawValue, lastRunState: AgentSessionRunState.completed.rawValue,
            isMCPOriginated: isMCPOriginated, worktreeBindings: checkout
        ), for: workspace)
        if let folder = try await AgentSessionDataService.shared.existingAgentSessionsFolder(for: workspace) {
            addTeardownBlock { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        }
    }

    private func assertSuperseded(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("The call must be refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? MCPFileToolAuthorityFailure, .superseded, "Unexpected error (\(type(of: error))): \(error)", file: file, line: line)
        }
    }

    private func assertThrows(_ message: String, _ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("The call must be refused", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription, file: file, line: line)
        }
    }
}

private extension MCPBoundTab {
    /// The same call, had it arrived at `instant`.
    func arriving(at instant: ContinuousClock.Instant) -> MCPBoundTab {
        let timed = ToolInvocationContext(
            origin: .trustedLocal, invocationID: invocation.invocationID, requestID: nil,
            toolName: "oracle_send", metadata: invocation.metadata, dispatchAuthorization: nil,
            budget: .init(ingressInstant: instant, clientHardAbortSeconds: nil)
        )
        if let connection, let handle {
            return .init(route: route, invocation: timed, connection: connection, handle: handle, staging: staging)
        }
        return .init(route: route, invocation: timed, workspaceID: workspaceID, connectionID: connectionID)
    }
}
