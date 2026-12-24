import Cocoa
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
@testable import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

@MainActor
final class DockMenuTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AppWindowOpener.shared.resetForTesting()
    }

    override func tearDown() {
        AppWindowOpener.shared.resetForTesting()
        super.tearDown()
    }

    func testDockNewWindowMenuItemMetadataAndNilSenderRouting() throws {
        var events: [String] = []
        let controller = DockMenuController(
            activateApplication: {
                events.append("activate")
            },
            requestNewWindow: {
                events.append("request")
            },
            reopenBackgroundProject: { _ in }
        )

        let menu = controller.makeMenu()
        XCTAssertEqual(menu.items.count, 1)

        let item = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(item.title, "New Window")
        XCTAssertTrue(item.target === controller)
        XCTAssertNotNil(item.action)
        XCTAssertTrue(item.isEnabled)

        let didSend = try NSApplication.shared.sendAction(
            XCTUnwrap(item.action),
            to: item.target,
            from: nil
        )
        XCTAssertTrue(didSend)
        XCTAssertEqual(events, ["request", "activate"])
    }

    func testDockListsBackgroundProjectsAndReopensTheChosenOneWithoutASender() throws {
        let first = BackgroundProject(id: UUID(), name: "Alpha", isRunning: true)
        let second = BackgroundProject(id: UUID(), name: "Beta", isRunning: false)
        var projects = [first, second]
        var reopened: [UUID] = []
        var activations = 0
        let controller = DockMenuController(
            activateApplication: { activations += 1 },
            requestNewWindow: { XCTFail("Choosing a project must not open an empty window") },
            backgroundProjects: { projects },
            reopenBackgroundProject: { reopened.append($0) }
        )
        let menu = controller.makeMenu()
        XCTAssertEqual(menu.items.map(\.title), ["New Window", "Background Projects"])
        let entries = try XCTUnwrap(menu.items.last?.submenu?.items)
        XCTAssertEqual(entries.map(\.title), ["Alpha (Running)", "Beta"])
        XCTAssertTrue(try NSApplication.shared.sendAction(XCTUnwrap(entries[1].action), to: entries[1].target, from: nil))
        XCTAssertEqual(reopened, [second.id])
        XCTAssertEqual(activations, 1)

        projects = []
        XCTAssertEqual(controller.makeMenu().items.map(\.title), ["New Window"])
    }

    func testDockRequestsQueueUntilOpenerIsInstalled() throws {
        var activationCount = 0
        var openCount = 0
        let controller = DockMenuController(
            activateApplication: { activationCount += 1 },
            reopenBackgroundProject: { _ in }
        )
        let item = try XCTUnwrap(controller.makeMenu().items.first)
        let action = try XCTUnwrap(item.action)

        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: nil))
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: nil))
        XCTAssertFalse(AppWindowOpener.shared.isAvailable)
        XCTAssertEqual(activationCount, 2)
        XCTAssertEqual(openCount, 0)

        AppWindowOpener.shared.install { _ in
            openCount += 1
        }
        XCTAssertEqual(activationCount, 2)
        XCTAssertEqual(openCount, 2)

        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: nil))
        XCTAssertEqual(activationCount, 3)
        XCTAssertEqual(openCount, 3)
    }

    func testQueuedNewAndURLKeepTheirOwnKeysAcrossOutOfOrderReplay() throws {
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        defer { opener.resetForTesting() }
        var keys: [UUID] = []
        opener.requestEmptyMainWindow()
        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        opener.install { keys.append($0) }
        let slot = UUID()
        try opener.openMainWindow(intent: .restore(slotID: slot))
        XCTAssertEqual(Set(keys).count, 3)
        XCTAssertNil(opener.claimPendingIntent(for: nil))
        XCTAssertEqual(opener.claimPendingIntent(for: slot), .nativeRestored)
        XCTAssertEqual(opener.claimPendingIntent(for: keys.last), .restore(slotID: slot))
        for key in keys.dropLast().reversed() {
            XCTAssertEqual(opener.pendingIntent(for: key), .empty)
            XCTAssertEqual(opener.claimPendingIntent(for: key), .empty)
            XCTAssertNil(opener.pendingIntent(for: key))
        }
    }

    func testLateCancelledSceneDoesNotConsumeAnotherOpenIntent() throws {
        let opener = AppWindowOpener.shared
        var values: [UUID] = []
        opener.install { values.append($0) }

        let abandoned = MainWindowOpenIntent.mcp(requestID: UUID())
        let key = UUID()
        try opener.openMainWindow(intent: .restore(slotID: key))
        XCTAssertNotEqual(values.first, key)
        XCTAssertEqual(opener.claimPendingIntent(for: key), .nativeRestored)
        XCTAssertEqual(opener.claimPendingIntent(for: values.removeFirst()), .restore(slotID: key))

        let live = MainWindowOpenIntent.mcp(requestID: UUID())
        try opener.openMainWindow(intent: abandoned)
        try opener.openMainWindow(intent: live)
        opener.discardPendingIntent(abandoned)

        let lateValue = try XCTUnwrap(values.first)
        let liveValue = try XCTUnwrap(values.last)
        XCTAssertNotEqual(lateValue, liveValue)
        XCTAssertNil(opener.claimPendingIntent(for: nil))
        XCTAssertEqual(opener.claimPendingIntent(for: lateValue), .expiredProgrammatic)
        XCTAssertEqual(opener.claimPendingIntent(for: liveValue), live)
        XCTAssertEqual(opener.claimPendingIntent(for: liveValue), .nativeRestored)
    }

    func testOutOfOrderScenesClaimOnlyTheirOwnOpenIntent() async throws {
        let opener = AppWindowOpener.shared
        var values: [UUID] = []
        opener.install { values.append($0) }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRequestRouting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: directory.appendingPathComponent("windowSessions.json"),
            startupRestorePolicy: .workspaceChooser,
            openMainWindowTimeout: .seconds(10)
        )
        manager.loadWindowRestoreSessionIfNeeded()

        let first = Task { @MainActor in
            try await manager.openNewMainWindow()
        }
        defer { first.cancel() }
        try await AsyncTestWait.waitUntil("first programmatic open") { values.count == 1 }
        opener.requestEmptyMainWindow()

        opener.requestWindowForQueuedURLs(hasLiveWindows: false, hasPendingURLs: true)
        let agentRequest = UUID()
        let second = Task { @MainActor in
            try await manager.openNewMainWindow(requestID: agentRequest, admitDispatch: { true })
        }
        defer { second.cancel() }
        try await AsyncTestWait.waitUntil("MCP, empty, URL and open_workspace requests") { values.count == 4 }

        func registerWindow(_ requestID: UUID?) -> WindowState {
            let window = WindowState(openRequestID: requestID, windowStatesManager: manager)
            manager.registerWindowState(window)
            addTeardownBlock { @MainActor in
                manager.unregisterWindowState(window)
                await window.tearDown()
            }
            return window
        }

        let untagged = registerWindow(nil)
        let empty = registerWindow(values[1])
        XCTAssertNil(untagged.openIntent)
        XCTAssertEqual(empty.openIntent, .empty)

        let url = registerWindow(values[2])
        XCTAssertEqual(url.openIntent, .empty)
        let returning = registerWindow(UUID())
        XCTAssertNil(returning.mcpOpenRequestID)
        let secondWindow = registerWindow(values[3])
        XCTAssertEqual(secondWindow.mcpOpenRequestID, agentRequest)
        let firstWindow = registerWindow(values[0])
        let resolvedFirst = try await first.value
        let resolvedSecond = try await second.value
        XCTAssertTrue(resolvedFirst === firstWindow)
        XCTAssertTrue(resolvedSecond === secondWindow)
        XCTAssertNotEqual(firstWindow.openIntent, secondWindow.openIntent)
        if case .mcp = firstWindow.openIntent {} else { XCTFail("Expected .mcp intent for firstWindow") }
        if case .mcp = secondWindow.openIntent {} else { XCTFail("Expected .mcp intent for secondWindow") }
    }

    func testThrowingOpenMainWindowStillReportsUnavailableOpener() {
        XCTAssertThrowsError(try AppWindowOpener.shared.openMainWindow()) { error in
            guard let windowError = error as? WindowOpenError,
                  case .openerUnavailable = windowError
            else {
                return XCTFail("Expected WindowOpenError.openerUnavailable, got \(error)")
            }
        }
    }
}

/// Reopening policy only. Listing real hosts is covered where host fixtures live.
@MainActor
final class BackgroundProjectsTests: XCTestCase {
    private func makeManager() -> WindowStatesManager {
        WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            agentRuntimeStore: AgentSessionRuntimeStore()
        )
    }

    func testDockClickWithoutAnyProjectOpensAnEmptyWindow() {
        var emptyWindows = 0
        let projects = BackgroundProjects(
            manager: makeManager(),
            openWorkspace: { _ in XCTFail("There is no project to open")
                return false
            },
            openEmptyWindow: { emptyWindows += 1 }
        )
        XCTAssertTrue(projects.projects.isEmpty)
        XCTAssertNil(projects.reopenFromDock())
        XCTAssertEqual(emptyWindows, 1)
    }

    func testDockClickWaitsForAnyWindowAlreadyOnItsWay() throws {
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        defer { opener.resetForTesting() }
        var keys: [UUID] = []
        opener.install { keys.append($0) }
        let projects = BackgroundProjects(manager: makeManager(), openWorkspace: { _ in false })

        let agentWindow = MainWindowOpenIntent.mcp(requestID: UUID())
        try opener.openMainWindow(intent: agentWindow)
        projects.reopenFromDock()
        XCTAssertEqual(keys.count, 1, "The window already opening answers the click")
        opener.discardPendingIntent(agentWindow)
        projects.reopenFromDock()
        XCTAssertEqual(keys.count, 2, "An abandoned window does not")

        // The same for the window an approval opens for itself.
        XCTAssertEqual(opener.claimPendingIntent(for: keys.last), .empty)
        opener.requestFirstMainWindow()
        projects.reopenFromDock()
        XCTAssertEqual(keys.count, 3)
        opener.requestEmptyMainWindow()
        XCTAssertEqual(keys.count, 4, "New Window still always opens one")
    }

    func testFailedReopenWithoutWindowsFallsBackToAnEmptyWindow() async throws {
        for succeeds in [true, false] {
            let id = UUID()
            var requested: [UUID] = []
            var emptyWindows = 0
            let projects = BackgroundProjects(
                manager: makeManager(),
                openWorkspace: { requested.append($0)
                    return succeeds
                },
                openEmptyWindow: { emptyWindows += 1 }
            )
            let reopening = try XCTUnwrap(projects.reopen(id))
            XCTAssertNil(projects.reopen(id), "A second click joins the reopen already under way")
            XCTAssertNil(projects.reopenFromDock())
            XCTAssertEqual(emptyWindows, 0, "A Dock click during a reopen must not add a window")
            await reopening.value
            XCTAssertEqual(requested, [id])
            XCTAssertEqual(emptyWindows, succeeds ? 0 : 1)
        }
    }
}

@MainActor
final class AgentSessionRowDefaultsTests: XCTestCase {
    func testRowsAreInteractiveByDefault() {
        let row = AgentSessionRow(
            title: "Regular",
            isActive: false,
            isPinned: false,
            isMCPControlled: false,
            runState: .idle,
            threadDepth: 0,
            onSelectionGesture: { _ in .ignored },
            onSelect: {},
            onTogglePin: {},
            onDelete: {},
            onRename: { _ in },
            sessionIDCopyAction: .systemClipboard(sessionID: nil)
        )
        XCTAssertTrue(row.isInteractionEnabled)
    }
}

@MainActor
final class AgentComposerDraftAutoEditTests: XCTestCase {
    func testUntouchedDraftFollowsTheGlobalDefaultAndAChoiceStays() {
        let key = MCPFilesystemIdentity.current.authorityPreferenceKey("agentModeAutoEditEnabled")
        let prior = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(prior, forKey: key) }
        ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(true)
        let untouched = AgentComposerDraftState()
        var chosen = AgentComposerDraftState()
        chosen.autoEdit = true
        XCTAssertTrue(untouched.effectiveAutoEdit)

        ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(false)
        XCTAssertFalse(untouched.effectiveAutoEdit, "An open draft follows a later change to the default")
        XCTAssertNil(untouched.autoEdit)
        XCTAssertTrue(chosen.effectiveAutoEdit)
    }
}

@MainActor
final class WorkspaceLibraryAndFolderTests: XCTestCase {
    override func setUp() {
        super.setUp()
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
    }

    func testCanonicalClassificationAndMenuParityPreserveLegitimateUUIDNames() throws {
        var workspaces: [WorkspaceModel] = []
        for explicit in [nil, true, false] as [Bool?] {
            for ephemeral in [false, true] {
                for root in ["/Users/example/project", "/tmp/scratch", "/Users/example/.repoprompt-worktrees/scratch"] {
                    var workspace = WorkspaceModel(name: UUID().uuidString, repoPaths: [root], isSavedWorkspace: explicit)
                    workspace.isEphemeral = ephemeral
                    workspaces.append(workspace)
                    let expected = ephemeral || (explicit.map { !$0 } ?? (root.contains("/tmp/") || root.contains(".repoprompt-worktrees")))
                    XCTAssertEqual(workspace.isTemporaryWorkspace, expected)
                }
            }
        }
        var hidden = WorkspaceModel(name: "Hidden", repoPaths: ["/Users/example/hidden"], isSavedWorkspace: true)
        hidden.isHiddenInMenus = true
        workspaces.append(hidden)
        let metadata = try workspaces.map { workspace in
            try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(workspace), fileURL: URL(fileURLWithPath: "/tmp/\(workspace.id)/workspace.json")).metadata
        }
        XCTAssertEqual(WorkspaceMenuPolicy.items(in: workspaces).map(\.id), WorkspaceMenuPolicy.items(in: metadata).map(\.id))
        XCTAssertTrue(WorkspaceMenuPolicy.items(in: metadata).contains { UUID(uuidString: $0.name) != nil && $0.isSavedWorkspace == true })
        let absent = DomainWorkspaceMetadata(workspaceID: UUID(), schemaVersion: 1, dateModified: Date(), lastUsed: Date(), name: "Legacy", repoPaths: [], customStoragePath: nil, isSystemWorkspace: false, isHiddenInMenus: false, isEphemeral: false, activeContextID: nil, contexts: [])
        XCTAssertNil(absent.isSavedWorkspace)
    }

    func testDistinctModelParametersAreMergedByIdentity() {
        let effort = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: "base", kind: .thinking, configID: "effort", valueRaw: "low")
        let mode = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: "base", kind: .speed, configID: "mode", valueRaw: "fast")
        let updated = ACPModelParameterSelection(providerID: .cursor, baseModelRaw: "base", kind: .thinking, configID: "effort", valueRaw: "high")
        let first = AgentComposerProjection.merging([mode], into: [effort])
        XCTAssertEqual(Set(first.map(\.configID)), ["effort", "mode"])
        let second = AgentComposerProjection.merging([updated], into: first)
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(second.first { $0.configID == "effort" }?.valueRaw, "high")
    }

    func testFolderResolverCreatesThenReusesCanonicalLibraryIdentityWithoutActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("library-folder-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Picked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(mode: .app, profileIdentifier: UUID().uuidString, storageDirectory: root.appendingPathComponent("State"), eventDirectory: root.appendingPathComponent("Events"), temporaryDirectory: root.appendingPathComponent("Tmp"), externalReloadInterval: nil))
        try await runtime.start()
        let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 9001)
        do {
            let file: (WorkspaceModel) -> URL = { root.appendingPathComponent("State/Workspaces/\($0.id)/workspace.json") }
            let first = try await client.openMatchingOrCreateFolderWorkspace(folderURL: folder, fileURL: file)
            XCTAssertEqual(first.provenance, .created)
            XCTAssertEqual(first.workspace.isSavedWorkspace, true)
            let second = try await client.openMatchingOrCreateFolderWorkspace(folderURL: folder, fileURL: file)
            XCTAssertEqual(second.provenance, .reused)
            XCTAssertEqual(first.workspace.id, second.workspace.id)
            XCTAssertEqual(first.workspace.lastUsed, second.workspace.lastUsed, "Resolve alone must not advance activation recency")
        } catch {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        _ = await runtime.shutdown()
        try FileManager.default.removeItem(at: root)
    }
}

@MainActor
final class SavedConversationReadTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func session(workspaceID: UUID) -> AgentSession {
        AgentSession(
            id: UUID(), workspaceID: workspaceID, composeTabID: UUID(), name: "Saved history",
            savedAt: Date(timeIntervalSince1970: 100), autoEditEnabled: false
        ).withItems([.user("Saved question", sequenceIndex: 0), .assistant("Saved answer", sequenceIndex: 1)])
    }

    private func write(_ session: AgentSession, in directory: URL, fileID: UUID? = nil) throws -> URL {
        let folder = directory.appendingPathComponent("AgentSessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("AgentSession-\((fileID ?? session.id).uuidString).json")
        try JSONEncoder().encode(session).write(to: file)
        return file
    }

    private func texts(_ session: AgentSession) -> [String] {
        session.workingSourceItems().map(\.text)
    }

    func testSavedHistoryLoadsWithoutWindowRuntimeOrStorageRepair() async throws {
        let root = try directory(), workspaceID = UUID()
        var saved = session(workspaceID: workspaceID)
        saved.serializationVersion = 0
        let file = try write(saved, in: root)
        let original = try Data(contentsOf: file)
        let originalFiles = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        let originalWindows = Set(WindowStatesManager.shared.allWindows.map(\.windowID))
        let service = AgentSessionDataService()
        let loaded = try await service.readSavedConversation(id: saved.id, workspaceID: workspaceID, directory: root)
        let value = try XCTUnwrap(loaded)
        XCTAssertEqual(texts(value), ["Saved question", "Saved answer"])
        XCTAssertEqual(Set(WindowStatesManager.shared.allWindows.map(\.windowID)), originalWindows)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path), originalFiles)
        XCTAssertEqual(value.serializationVersion, 0, "Browsing must not run persistence migrations")
    }

    func testMissingHistoryDoesNotCreateStorageAndForeignOrCorruptPayloadIsRefused() async throws {
        let root = try directory(), workspaceID = UUID(), service = AgentSessionDataService()
        let absent = root.appendingPathComponent("absent")
        let missing = try await service.readSavedConversation(id: UUID(), workspaceID: workspaceID, directory: absent)
        XCTAssertNil(missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
        let foreign = session(workspaceID: UUID())
        let file = try write(foreign, in: root)
        do {
            _ = try await service.readSavedConversation(id: foreign.id, workspaceID: workspaceID, directory: root)
            XCTFail("Foreign workspace payload must not be presented")
        } catch {}
        let wrongID = UUID()
        _ = try write(foreign, in: root, fileID: wrongID)
        do {
            _ = try await service.readSavedConversation(id: wrongID, workspaceID: XCTUnwrap(foreign.workspaceID), directory: root)
            XCTFail("Filename and payload session IDs must agree")
        } catch {}
        let corrupt = Data("not JSON".utf8)
        try corrupt.write(to: file)
        do {
            _ = try await service.readSavedConversation(id: foreign.id, workspaceID: XCTUnwrap(foreign.workspaceID), directory: root)
            XCTFail("Corrupt history must be refused")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testClosedProjectHistoryLoadsWithoutRuntimeOrWrites() async throws {
        let root = try directory()
        let folder = root.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let workspaceRoot = root.appendingPathComponent("Workspaces")
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: UUID().uuidString,
            storageDirectory: root.appendingPathComponent("State"), workspaceStorageDirectory: workspaceRoot,
            eventDirectory: root.appendingPathComponent("Events"), temporaryDirectory: root.appendingPathComponent("Tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock { _ = await runtime.shutdown() }
        let client = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let resolution = try await client.openMatchingOrCreateFolderWorkspace(
            folderURL: folder,
            fileURL: { WorkspaceSessionSidecarMigration.workspaceDirectory(for: $0, root: workspaceRoot).appendingPathComponent("workspace.json") }
        )
        let workspace = resolution.workspace
        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(workspaceRoot)
        let saved = session(workspaceID: workspace.id)
        let file = try await service.saveAgentSession(saved, for: workspace)
        XCTAssertEqual(file.deletingLastPathComponent().deletingLastPathComponent(), resolution.snapshot.document.fileURL.deletingLastPathComponent())
        let before = try Data(contentsOf: file)
        let index = file.deletingLastPathComponent().appendingPathComponent("AgentSessionIndex.json")
        let indexBefore = try Data(contentsOf: index)
        let windows = WindowStatesManager.shared.allWindows.map(\.windowID)
        XCTAssertNil(SessionAdminWindows.runtimeOwner(for: saved.id))
        let loaded = try await service.readSavedConversation(id: saved.id, for: workspace)
        XCTAssertEqual(try texts(XCTUnwrap(loaded)), ["Saved question", "Saved answer"])
        XCTAssertNil(SessionAdminWindows.runtimeOwner(for: saved.id))
        XCTAssertEqual(WindowStatesManager.shared.allWindows.map(\.windowID), windows)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try Data(contentsOf: index), indexBefore)
    }

    func testLegacyHistoryWithoutWorkspaceOrTabAndEarlierMessagesRemainReadable() async throws {
        let root = try directory(), workspaceID = UUID(), service = AgentSessionDataService()
        var saved = session(workspaceID: workspaceID)
        saved.workspaceID = nil
        saved.composeTabID = nil
        saved.transcript = nil
        saved.items = (0 ..< 550).map { AgentChatItemPersist(from: .user("Message \($0)", sequenceIndex: $0)) }
        _ = try write(saved, in: root)
        let loaded = try await service.readSavedConversation(id: saved.id, workspaceID: workspaceID, directory: root)
        let value = try XCTUnwrap(loaded)
        let messages = texts(value)
        XCTAssertEqual(messages.count, 550)
        XCTAssertEqual(messages.first, "Message 0")
        XCTAssertEqual(messages.last, "Message 549")
    }
}
