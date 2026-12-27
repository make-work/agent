import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import XCTest

/// What the optional features cost with a large number of windows and chats.
@MainActor
final class OptionalFeatureLaunchTests: XCTestCase {
    private let settings = GlobalSettingsStore.shared
    private var previous: [OptionalFeature: Bool] = [:]

    override func setUp() async throws {
        previous = Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.map {
            ($0, settings.optionalFeatures().isOn($0))
        })
    }

    override func tearDown() async throws {
        settings.setFeatures(previous)
    }

    func testFiftyWindowsWithFourThousandChatsRunOnlyWhatIsOn() async {
        settings.setFeatures(everyFeature(false))
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let presence = manager.operatorPresenceIndex
        var starts: [OptionalFeature] = [], stops: [OptionalFeature] = [], retired: [UUID] = []
        func counted(_ feature: OptionalFeature) -> OptionalFeatureReconciler.Worker {
            .init(start: { starts.append(feature) }, stop: { stops.append(feature) })
        }
        let reconciler = OptionalFeatureReconciler(
            settings: settings, manager: manager,
            workers: [
                .mobileRemote: counted(.mobileRemote), .spotlight: counted(.spotlight),
                .agentsMapLiveState: counted(.agentsMapLiveState),
                .operatorPresence: .init(start: {
                    starts.append(.operatorPresence)
                    presence.start(in: manager)
                }, stop: {
                    stops.append(.operatorPresence)
                    presence.stop()
                })
            ],
            retireProvider: { session, _ in retired.append(session.tabID) }
        )
        reconciler.start()

        var cursorChats: Set<UUID> = []
        var windows: [WindowState] = []
        for _ in 0 ..< 50 {
            let window = WindowState(windowStatesManager: manager)
            manager.registerWindowState(window)
            await window.agentModeViewModel.test_ensureRuntimeBootstrapped()
            let viewModel = window.agentModeViewModel
            let cursorChatID = await AgentSessionActor.run { () -> UUID? in
                let scope = viewModel.test_runtimeScope
                var cursorID: UUID?
                let sessions = (0 ..< 80).map { index in
                    let session = scope.makeSession(tabID: UUID())
                    session.selectedAgent = index == 0 ? .cursor : .claudeCode
                    if index == 0 { cursorID = session.tabID }
                    return session
                }
                scope.replaceSessions(Dictionary(uniqueKeysWithValues: sessions.map { ($0.tabID, $0) }))
                return cursorID
            }
            if let cursorChatID { cursorChats.insert(cursorChatID) }
            windows.append(window)
        }
        func assertRunning(_ isOn: Bool, line: UInt = #line) {
            XCTAssertEqual(presence.inputMonitor != nil, isOn, line: line)
            XCTAssertEqual(presence.observations.isEmpty, !isOn, line: line)
            for window in windows {
                XCTAssertEqual(
                    window.workspaceManager.test_workspaceDidSwitchListenerCount(label: "discover"), isOn ? 1 : 0, line: line
                )
            }
        }

        assertRunning(false)
        // Work that would wake an optional worker finds none.
        windows.forEach { $0.refreshOperatorPresence() }
        settings.setFeatures([.history: true])
        XCTAssertTrue(presence.records.isEmpty)
        XCTAssertTrue(starts.isEmpty)
        assertRunning(false)

        let appWide: Set<OptionalFeature> = [.mobileRemote, .spotlight, .operatorPresence, .agentsMapLiveState]
        settings.setFeatures(everyFeature(true))
        XCTAssertEqual(starts.count, appWide.count)
        XCTAssertEqual(Set(starts), appWide)
        XCTAssertTrue(stops.isEmpty)
        assertRunning(true)

        retired = []
        settings.setFeatures(everyFeature(false))
        XCTAssertEqual(starts.count, appWide.count)
        XCTAssertEqual(stops.count, appWide.count)
        XCTAssertEqual(Set(stops), appWide)
        await reconciler.test_awaitPendingSwitchReconcile()
        // The runtime store is process-wide, so count only the chats made here.
        XCTAssertEqual(retired.filter(cursorChats.contains).count, 50, "Each chat of a switched-off provider is reached once")
        assertRunning(false)

        reconciler.freeze()
        manager.setTerminatingForTesting(true)
        for window in windows {
            window.beginClose()
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
    }

    /// Detached chats wait for this check at launch and are refused without it.
    func testProviderSettingsBecomeReadyWithEveryFeatureOff() async {
        settings.setFeatures(everyFeature(false))
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let api = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys)
        defer { api.prepareForWindowClose() }
        let ready = await api.awaitInitialAgentProviderSettings(until: .now.advanced(by: .seconds(30)))
        XCTAssertTrue(ready)
    }

    private func everyFeature(_ isOn: Bool) -> [OptionalFeature: Bool] {
        Dictionary(uniqueKeysWithValues: OptionalFeature.allCases.map { ($0, isOn) })
    }
}

@MainActor
final class AgentsMapLiveStateProjectionTests: XCTestCase {
    private nonisolated func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsMapLiveStateProjectionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testAgentsMapConnectPublishesOnlyIDBeforeReplyEvenWithoutWindows() async throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("live-state.json")
        let record = dir.appendingPathComponent("connection.json")
        let connection = AgentsMapConnection(recordURL: record)
        let service = AgentsMapDirectSendService(connection: connection)
        let writer = AgentsMapLiveStateProjection(fileURL: file, debounceNanoseconds: 60_000_000_000) {
            let id = await connection.cachedTokenID
            return .init(connectionTokenID: id, windows: [], sessions: [:])
        }
        writer.start()
        defer { writer.stop() }
        func document() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        }
        await AgentsMapLiveStateProjection.flushConnectionChange()
        XCTAssertTrue(try document()["connection_token_id"] is NSNull)
        var previous: String?
        for _ in 0 ..< 2 {
            let reply = await service.handle(.connect(id: UUID())) { _ in .approved }
            guard case let .connect(_, payload?, nil) = reply else { return XCTFail("Connect failed") }
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
            let current = try XCTUnwrap(fields["token_id"] as? String)
            let secret = try XCTUnwrap(fields["token"] as? String)
            XCTAssertNotEqual(previous, current)
            XCTAssertEqual(try document()["connection_token_id"] as? String, current)
            XCTAssertEqual(try document()["version"] as? Int, 1)
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(secret))
            previous = current
        }
        try FileManager.default.removeItem(at: record)
        let cached = await connection.cachedTokenID
        XCTAssertEqual(cached, previous)
        try await connection.disconnect(ifUnchanged: connection.snapshot())
        await AgentsMapLiveStateProjection.flushConnectionChange()
        XCTAssertTrue(try document()["connection_token_id"] is NSNull)
        writer.stop()
        let count = await writer.recordedWriteCount()
        let reply = await service.handle(.connect(id: UUID())) { _ in .approved }
        guard case .connect(_, .some, nil) = reply else { return XCTFail("Disabled projection blocked connection") }
        let after = await writer.recordedWriteCount()
        XCTAssertEqual(count, after)
    }

    func testAgentsMapFailedConnectionWriteSchedulesAnotherCaptureWithoutSessionActivity() async throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("live-state.json")
        let connection = AgentsMapConnection(recordURL: dir.appendingPathComponent("connection.json"))
        let service = AgentsMapDirectSendService(connection: connection)
        // A directory at the destination prevents the forced atomic write. Clear it on the next capture.
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let captures = OSAllocatedUnfairLock(initialState: 0)
        let writer = AgentsMapLiveStateProjection(fileURL: file, debounceNanoseconds: 0) {
            guard let id = await connection.cachedTokenID else { return nil }
            let attempt = captures.withLock { count in
                count += 1
                return count
            }
            if attempt == 2 {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch {
                    XCTFail("Could not clear the live-state write obstruction: \(error)")
                    return nil
                }
            }
            return .init(connectionTokenID: id, windows: [], sessions: [:])
        }
        writer.start()
        defer { writer.stop() }
        _ = await writer.flushNow() // Drain the initial capture before connecting.
        let reply = await service.handle(.connect(id: UUID())) { _ in .approved }
        guard case .connect(_, .some, nil) = reply else { return XCTFail("Live status failure blocked approval") }
        try await AsyncTestWait.waitUntil("rescheduled live status write", timeout: 5) { await writer.recordedWriteCount() == 1 }
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let expected = await connection.cachedTokenID
        XCTAssertEqual(document["connection_token_id"] as? String, expected)
        XCTAssertEqual(captures.withLock { $0 }, 2)
    }

    func testLiveStateTimestampsKeepUTCMilliseconds() {
        let cases: [(TimeInterval, String)] = [
            (-0.125, "1969-12-31T23:59:59.875Z"),
            (0, "1970-01-01T00:00:00.000Z"),
            (951_782_400.5, "2000-02-29T00:00:00.500Z"),
            (1_766_650_000.123, "2025-12-25T08:06:40.123Z")
        ]
        for (seconds, expected) in cases {
            let date = Date(timeIntervalSince1970: seconds)
            XCTAssertEqual(AgentsMapLiveStateProjection.formatISO8601UTC(date), expected)
            XCTAssertEqual(AgentMCPToolHelpers.timestamp(date), expected)
            XCTAssertEqual(AgentSessionAdminRendering.iso(date), String(expected.prefix(19)) + "Z")
        }
    }

    @AgentSessionActor
    func testSettlementFollowsQueuesHelpersAndTerminalFacts() async throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let workspace = UUID(), parentID = UUID(), childID = UUID()
        let parent = scope.makeSession(tabID: UUID()), child = scope.makeSession(tabID: UUID())
        parent.installPersistentSessionBinding(.init(tabID: parent.tabID, sessionID: parentID, workspaceID: workspace))
        child.installPersistentSessionBinding(.init(tabID: child.tabID, sessionID: childID, workspaceID: workspace))
        child.parentSessionID = parentID
        scope.replaceSessions([parent.tabID: parent, child.tabID: child])
        let window = AgentsMapDirectSendRouting.OpenWindowLiveStateDescriptor(
            scope: scope, workspaceID: workspace, workspaceName: "Project", primaryRepoPath: nil,
            isSystemWorkspace: false, activeTabID: nil, fallbackActiveSessionID: nil, tabName: { _ in nil }, savedName: { _ in nil }
        )
        let url = try makeTempDirectory().appendingPathComponent("live-state.json")
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let writer = AgentsMapLiveStateProjection(fileURL: url, now: { clock.withLock { $0 } }, registerAsActive: false) { nil }
        @AgentSessionActor func readParent() async throws -> [String: Any] {
            let content = await AgentsMapDirectSendRouting.captureLiveStateContent(openWindows: [window], runtimeStore: store)
            await writer.writeIfChanged(content)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let rows = try XCTUnwrap(document["sessions"] as? [String: [String: Any]])
            return try XCTUnwrap(rows[parentID.uuidString])
        }
        parent.runState = .completed
        var row = try await readParent()
        XCTAssertNil(row["last_outcome"])
        XCTAssertNil(row["settled_at"])
        child.runState = .running
        row = try await readParent()
        XCTAssertEqual(row["settled"] as? Bool, false)
        child.runState = .completed
        parent.mcpFollowUpRunPending = true
        row = try await readParent()
        XCTAssertEqual(row["settled"] as? Bool, false)
        parent.mcpFollowUpRunPending = false
        parent.waitingPrompt = "Question"
        row = try await readParent()
        XCTAssertEqual(row["settled"] as? Bool, false)
        parent.waitingPrompt = nil
        let outcomes: [(AgentSessionRunState, String)] = [(.completed, "finished"), (.cancelled, "interrupted"), (.failed, "failed")]
        for (state, expected) in outcomes {
            parent.runState = state
            parent.runLifecycle.stageTerminalRevision(.init(
                commitID: UUID(), ownership: .init(binding: .init(tabID: parent.tabID, persistentSessionID: parentID)),
                terminalState: state, failureReason: state == .failed ? .outputLimitReached : nil, expectedRunID: nil,
                sourceItemsRevision: 0, assistantDeltaFlushGeneration: 0, providerDrainGeneration: 0,
                mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
            ))
            row = try await readParent()
            XCTAssertEqual(row["settled"] as? Bool, true)
            XCTAssertEqual(row["last_outcome"] as? String, expected)
            let stamp = AgentsMapLiveStateProjection.formatISO8601UTC(clock.withLock { $0 })
            XCTAssertEqual(row["settled_at"] as? String, stamp)
            clock.withLock { $0.addTimeInterval(1) }
            child.runState = child.runState == .completed ? .idle : .completed
            row = try await readParent()
            XCTAssertEqual(row["settled_at"] as? String, stamp)
        }
        parent.runLifecycle.invalidateTerminalRevisionForBindingTransition()
        row = try await readParent()
        XCTAssertNil(row["last_outcome"])
    }

    @AgentSessionActor
    func testParentStaysUnsettledDuringChildPublicationAndQueuedSuccessor() async throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let workspace = UUID(), parentID = UUID(), childID = UUID()
        let parent = scope.makeSession(tabID: UUID()), child = scope.makeSession(tabID: UUID())
        parent.installPersistentSessionBinding(.init(tabID: parent.tabID, sessionID: parentID, workspaceID: workspace))
        child.installPersistentSessionBinding(.init(tabID: child.tabID, sessionID: childID, workspaceID: workspace))
        child.parentSessionID = parentID
        scope.replaceSessions([parent.tabID: parent, child.tabID: child])
        let window = AgentsMapDirectSendRouting.OpenWindowLiveStateDescriptor(
            scope: scope, workspaceID: workspace, workspaceName: "Project", primaryRepoPath: nil,
            isSystemWorkspace: false, activeTabID: nil, fallbackActiveSessionID: nil, tabName: { _ in nil }, savedName: { _ in nil }
        )
        let url = try makeTempDirectory().appendingPathComponent("live-state.json")
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let writer = AgentsMapLiveStateProjection(fileURL: url, now: { clock.withLock { $0 } }, registerAsActive: false) { nil }
        @AgentSessionActor func checkRows(settled: Bool) async throws {
            let content = await AgentsMapDirectSendRouting.captureLiveStateContent(openWindows: [window], runtimeStore: store)
            await writer.writeIfChanged(content)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let rows = try XCTUnwrap(document["sessions"] as? [String: [String: Any]])
            for id in [parentID, childID] {
                XCTAssertEqual(rows[id.uuidString]?["settled"] as? Bool, settled)
                let stamp = AgentsMapLiveStateProjection.formatISO8601UTC(Date(timeIntervalSince1970: 3))
                XCTAssertEqual(rows[id.uuidString]?["settled_at"] as? String, settled ? stamp : nil)
            }
            clock.withLock { $0.addTimeInterval(1) }
        }

        parent.runState = .completed
        child.runState = .running
        child.pendingInstructions = ["continue"]
        let release = TestReleaseFence(name: "helper terminal publication")
        defer { release.release() }
        let barrier = AgentRunTerminalCommitBarrier()
        let binding = AgentRunTerminalSessionBinding(
            tabID: child.tabID, lifecycle: child.runLifecycle, hooks: .init(
                flushPendingAssistantDelta: {}, finalizeStreamingItems: {}, finalizePendingToolCalls: { _ in },
                finalizeNonCodexTurnUsage: {}, cancelPendingInteractions: { _ in }, finalizeAttachments: { _, _ in },
                setAgentRunInactive: {}, prepareTerminalPublication: {}, makeTerminalPublicationEnvelope: { _, _, _, _ in nil },
                updateBindings: {}, notifyAgentTurnComplete: {}, scheduleSave: {},
                publishTerminalCommit: { _, successor in
                    if successor != nil { await release.enterAndWait() }
                    return .accepted(successorEpoch: nil)
                }, startFollowUpRun: { _ in
                    child.runState = .running
                    child.mcpFollowUpRunPending = false
                }
            ),
            validatesOwnership: { child.isCurrentRunAttemptForCurrentBinding($0, expectedRunID: $1) },
            providerDrainGeneration: { 0 }, terminalTurnID: { nil }, queuedFollowUp: { child.pendingInstructions.first },
            setFollowUpPending: { child.mcpFollowUpRunPending = $0 }, removeFirstQueuedFollowUp: { child.pendingInstructions.removeFirst() },
            appendError: { _ in }, finishActiveState: { owner, state, source in
                _ = child.endRunAttempt(ifCurrent: owner, source: source)
                child.runState = state
            }, retainProcessRunIdentity: { _, _ in }, sourceItemsRevision: { child.sourceItemsRevision },
            assistantDeltaFlushGeneration: { child.assistantDeltaFlushGeneration }, latestFailureText: { nil }
        )
        @AgentSessionActor func finishChildTurn() async {
            let revision = await barrier.commit(.init(
                binding: binding, ownership: child.beginRunAttempt(source: "helper"), expectedRunID: child.runID,
                terminalState: .completed, source: "helper", attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false, supportsFollowUp: true, notifyTurnComplete: false
            ))
            XCTAssertNotNil(revision)
        }
        try await checkRows(settled: false)
        let first = Task { @AgentSessionActor in await finishChildTurn() }
        await release.waitUntilEntered()
        XCTAssertEqual(child.runState, .completed)
        XCTAssertTrue(child.mcpFollowUpRunPending)
        try await checkRows(settled: false)
        release.release()
        await first.value
        XCTAssertEqual(child.runState, .running)
        try await checkRows(settled: false)
        await finishChildTurn()
        try await checkRows(settled: true)
        try await checkRows(settled: true)
    }

    @AgentSessionActor
    func testCaptureLooksUpNamesOnlyForLoadedChats() async {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let workspaceID = UUID()
        let saved = (0 ..< 4000).map { (id: UUID(), name: "Saved \($0)") }
        let names = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0.name) })
        var loaded: [UUID: AgentTabSession] = [:]
        var expected: [String: String] = [:]
        var titles: [UUID: String] = [:]
        for (i, row) in saved.prefix(300).enumerated() {
            let tabID = UUID()
            let session = scope.makeSession(tabID: tabID)
            session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: row.id, workspaceID: workspaceID))
            loaded[tabID] = session
            if i.isMultiple(of: 2) {
                titles[tabID] = "Tab \(i)"
            }
            expected[row.id.uuidString] = titles[tabID] ?? row.name
        }
        let unbound = scope.makeSession(tabID: UUID())
        loaded[unbound.tabID] = unbound
        scope.replaceSessions(loaded)

        let tabReads = OSAllocatedUnfairLock(initialState: 0)
        let savedReads = OSAllocatedUnfairLock(initialState: 0)
        let window = AgentsMapDirectSendRouting.OpenWindowLiveStateDescriptor(
            scope: scope, workspaceID: workspaceID, workspaceName: "Project", primaryRepoPath: nil,
            isSystemWorkspace: false, activeTabID: nil, fallbackActiveSessionID: nil,
            tabName: { [titles] id in
                tabReads.withLock { $0 += 1 }
                return titles[id]
            },
            savedName: { id in
                savedReads.withLock { $0 += 1 }
                return names[id]
            }
        )
        let content = await AgentsMapDirectSendRouting.captureLiveStateContent(openWindows: [window], runtimeStore: store)
        XCTAssertEqual(content.sessions.mapValues(\.name), expected)
        XCTAssertEqual(tabReads.withLock { $0 }, 300)
        XCTAssertEqual(savedReads.withLock { $0 }, 150)
    }

    #if DEBUG
        func testWindowDescriptorsRefreshOnlyChangedWindowsAndStopObserving() async throws {
            let dir = try makeTempDirectory()
            let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: dir.appendingPathComponent("session.json"))
            let windows = (0 ..< 3).map { _ in WindowState(windowStatesManager: manager) }
            for window in windows {
                manager.registerWindowState(window)
                await window.workspaceManager.awaitInitialized()
            }
            let owner = windows[1].workspaceManager
            let workspace = WorkspaceModel(name: "First", repoPaths: [], ephemeralFlag: true)
            owner.workspaces = [workspace]
            owner.activeWorkspace = workspace
            var observations = manager.observeAgentsMapLiveStateChanges {}
            do {
                let cache = try XCTUnwrap(manager.agentsMapWindowCache)
                XCTAssertTrue(manager.agentsMapWindowSnapshot().contains { $0?.workspaceName == "First" })
                XCTAssertEqual(cache.refreshCount, windows.count)
                _ = manager.agentsMapWindowSnapshot()
                XCTAssertEqual(cache.refreshCount, windows.count)
                owner.workspaces[0].name = "Second"
                owner.workspaces[0].name = "Final"
                XCTAssertTrue(manager.agentsMapWindowSnapshot().contains { $0?.workspaceName == "Final" })
                XCTAssertEqual(cache.refreshCount, windows.count + 1)
                windows[1].beginClose()
                XCTAssertFalse(manager.agentsMapWindowSnapshot().contains { $0?.workspaceID == workspace.id })
                manager.unregisterWindowState(windows[1])
                XCTAssertEqual(manager.agentsMapWindowSnapshot().count, 2)
            }
            observations.removeAll()
            XCTAssertNil(manager.agentsMapWindowCache)
            let stopped = await manager.captureAgentsMapLiveStateContent(observedOnly: true)
            XCTAssertNil(stopped)
            manager.setTerminatingForTesting(true)
            for window in windows {
                if !window.isClosing {
                    window.beginClose()
                    manager.unregisterWindowState(window)
                }
                await window.tearDown()
            }
        }
    #endif

    /// The same names through a real window: an open tab's name comes before the saved one.
    func testWindowCaptureNamesOnlyLoadedChatsAndPrefersTheirTabs() async throws {
        let dir = try makeTempDirectory()
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: dir.appendingPathComponent("windowSessions.json"))
        let window = WindowState(windowStatesManager: manager)
        manager.registerWindowState(window)
        await window.workspaceManager.awaitInitialized()
        let entries = (0 ..< 20).map { index in
            AgentSessionIndexEntry(
                id: UUID(), tabID: UUID(), name: "Saved \(index)", savedAt: Date(timeIntervalSince1970: 0), itemCount: 1,
                autoEditEnabled: false, hasUnknownConversationContent: false, isMCPOriginated: false,
                worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
            )
        }
        // The first chat has no tab. The selected tab has no chat, so nothing is restored.
        let selected = ComposeTabState(name: "Selected")
        let tabs = [selected] + entries.dropFirst().map {
            ComposeTabState(id: $0.tabID, name: "Tab \($0.name)", activeAgentSessionID: $0.id)
        }
        let workspace = WorkspaceModel(
            name: "Live state", repoPaths: [], ephemeralFlag: true, composeTabs: tabs, activeComposeTabID: selected.id
        )
        window.workspaceManager.workspaces.append(workspace)
        await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "liveStateNameTest")
        let viewModel = window.agentModeViewModel
        let adopted = await viewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)
        let workspaceID = workspace.id
        let loaded = entries.prefix(5).map { (tabID: $0.tabID, sessionID: $0.id) }
        await AgentSessionActor.run {
            let scope = viewModel.test_runtimeScope
            var sessions = scope.sessions
            for chat in loaded {
                let session = scope.makeSession(tabID: chat.tabID)
                session.installPersistentSessionBinding(.init(tabID: chat.tabID, sessionID: chat.sessionID, workspaceID: workspaceID))
                sessions[chat.tabID] = session
            }
            scope.replaceSessions(sessions)
        }
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspaceID, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(
            Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }), owner: owner, latestOwner: owner, activeWorkspace: workspace
        )

        let content = await manager.captureAgentsMapLiveStateContent()
        for (index, entry) in entries.enumerated() {
            let expected = index >= loaded.count ? nil : index == 0 ? entry.name : "Tab \(entry.name)"
            XCTAssertEqual(content?.sessions[entry.id.uuidString]?.name, expected)
        }

        manager.setTerminatingForTesting(true)
        window.beginClose()
        manager.unregisterWindowState(window)
        await window.tearDown()
    }

    #if DEBUG
        func testWriteFailureLoggedOnceUntilRecovery() async throws {
            let parent = try makeTempDirectory().appendingPathComponent("AgentsMap")
            let file = parent.appendingPathComponent("live-state.json")
            let writer = AgentsMapLiveStateProjection(fileURL: file, registerAsActive: false) { nil }
            let empty = AgentsMapLiveStateProjection.Content(windows: [], sessions: [:])
            try Data().write(to: parent)
            for _ in 0 ..< 3 {
                let written = await writer.writeIfChanged(empty)
                XCTAssertFalse(written)
            }
            let first = await writer.writeFailureLogCount
            XCTAssertEqual(first, 1)
            try FileManager.default.removeItem(at: parent)
            let recovered = await writer.writeIfChanged(empty)
            XCTAssertTrue(recovered)
            try FileManager.default.removeItem(at: parent)
            try Data().write(to: parent)
            let window = AgentsMapLiveStateProjection.WindowEntry(
                workspaceID: UUID().uuidString, workspaceName: "Project", primaryRepoPath: nil,
                isSystemWorkspace: false, isWindowless: false, activeTabID: nil, activeSessionID: nil
            )
            let written = await writer.writeIfChanged(.init(windows: [window], sessions: [:]))
            XCTAssertFalse(written)
            let second = await writer.writeFailureLogCount
            XCTAssertEqual(second, 2)
        }
    #endif

    func testAtomicSchemaEncodingAndExplicitNulls() async throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("AgentsMap/live-state.json")
        let epoch = UUID()
        let fixedNow = Date(timeIntervalSince1970: 1_766_650_000.123)
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        let turnID = UUID()

        let writer = AgentsMapLiveStateProjection(
            fileURL: fileURL,
            appEpoch: epoch,
            pid: 4242,
            now: { fixedNow },
            registerAsActive: false,
            captureSnapshot: { nil }
        )

        let windowEntry = AgentsMapLiveStateProjection.WindowEntry(
            workspaceID: workspaceID.uuidString,
            workspaceName: "Demo",
            primaryRepoPath: "/tmp/demo",
            isSystemWorkspace: false,
            isWindowless: true,
            activeTabID: nil,
            activeSessionID: nil
        )
        let sessionEntry = AgentsMapLiveStateProjection.SessionEntry(
            workspaceID: workspaceID.uuidString,
            tabID: tabID.uuidString,
            name: "Worker",
            runState: AgentSessionRunState.idle.rawValue,
            hasPendingInteraction: false,
            pendingKind: nil,
            pendingInteractionID: nil,
            activeTurnID: nil,
            currentStep: nil,
            contextUsed: 12000,
            contextLimit: 200_000,
            lastTurnID: turnID.uuidString,
            lastReplyAt: AgentsMapLiveStateProjection.formatISO8601UTC(fixedNow),
            agentKind: AgentProviderKind.claudeCode.rawValue,
            agentModel: "claude-sonnet-4-6",
            agentReasoningEffort: "high"
        )
        let content = AgentsMapLiveStateProjection.Content(
            windows: [windowEntry],
            sessions: [sessionID.uuidString: sessionEntry]
        )

        let wroteFirst = await writer.writeIfChanged(content)
        XCTAssertTrue(wroteFirst)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Identical semantic content performs zero disk writes even if clock advances.
        let wroteSecond = await writer.writeIfChanged(content)
        XCTAssertFalse(wroteSecond)
        let writeCount = await writer.recordedWriteCount()
        XCTAssertEqual(writeCount, 1)

        let data = try Data(contentsOf: fileURL)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(raw["version"] as? Int, 1)
        XCTAssertEqual(raw["app_epoch"] as? String, epoch.uuidString)
        XCTAssertEqual(raw["pid"] as? Int, 4242)
        XCTAssertEqual(raw["updated_at"] as? String, "2025-12-25T08:06:40.123Z")

        let windows = try XCTUnwrap(raw["windows"] as? [[String: Any]])
        XCTAssertEqual(windows.count, 1)
        let win = windows[0]
        XCTAssertEqual(win["workspace_id"] as? String, workspaceID.uuidString)
        XCTAssertEqual(win["workspace_name"] as? String, "Demo")
        XCTAssertEqual(win["primary_repo_path"] as? String, "/tmp/demo")
        XCTAssertEqual(win["is_system_workspace"] as? Bool, false)
        XCTAssertEqual(win["is_windowless"] as? Bool, true)
        XCTAssertTrue(win["active_tab_id"] is NSNull)
        XCTAssertTrue(win["active_session_id"] is NSNull)

        let sessions = try XCTUnwrap(raw["sessions"] as? [String: [String: Any]])
        let session = try XCTUnwrap(sessions[sessionID.uuidString])
        XCTAssertEqual(session["workspace_id"] as? String, workspaceID.uuidString)
        XCTAssertEqual(session["tab_id"] as? String, tabID.uuidString)
        XCTAssertEqual(session["name"] as? String, "Worker")
        XCTAssertEqual(session["run_state"] as? String, "idle")
        XCTAssertEqual(session["has_pending_interaction"] as? Bool, false)
        XCTAssertTrue(session["pending_kind"] is NSNull)
        XCTAssertTrue(session["pending_interaction_id"] is NSNull)
        XCTAssertTrue(session["active_turn_id"] is NSNull)
        XCTAssertTrue(session["current_step"] is NSNull)
        XCTAssertEqual(session["context_used"] as? Int, 12000)
        XCTAssertEqual(session["context_limit"] as? Int, 200_000)
        XCTAssertEqual(session["last_turn_id"] as? String, turnID.uuidString)
        XCTAssertEqual(session["last_reply_at"] as? String, "2025-12-25T08:06:40.123Z")
        XCTAssertEqual(session["agent_kind"] as? String, AgentProviderKind.claudeCode.rawValue)
        XCTAssertEqual(session["agent_model"] as? String, "claude-sonnet-4-6")
        XCTAssertEqual(session["agent_reasoning_effort"] as? String, "high")
    }

    @AgentSessionActor
    func testLiveStateReusesLastUserAcrossCapturesAndTracksTurnEdits() async {
        let session = AgentTabSession(tabID: UUID())
        let workspaceID = UUID()
        let first = UUID()
        session.items = [.user("First", id: first, sequenceIndex: 0)] + (1 ... 300).map {
            AgentChatItem(kind: .assistant, text: "Output", sequenceIndex: $0)
        }
        session.runState = .running
        let reads = session.test_latestUserIndexReads
        for _ in 0 ..< 100 {
            let entry = AgentsMapDirectSendRouting.makeLiveStateSessionEntry(
                session: session, workspaceID: workspaceID, name: "Running"
            )
            XCTAssertEqual(entry.activeTurnID, first.uuidString)
        }
        XCTAssertEqual(session.test_latestUserIndexReads - reads, 100)
        let next = UUID()
        session.appendItem(.user("Next", id: next))
        XCTAssertEqual(AgentsMapDirectSendRouting.currentTurnRequestID(for: session), next)

        let replacement = UUID()
        session.replaceItem(at: 301, with: .user("Replacement", id: replacement, sequenceIndex: 301))
        XCTAssertEqual(AgentsMapDirectSendRouting.currentTurnRequestID(for: session), replacement)
        session.removeItem(at: 301)
        XCTAssertEqual(AgentsMapDirectSendRouting.currentTurnRequestID(for: session), first)
        session.items = []
        XCTAssertNil(session.latestUserItemID)
    }

    @AgentSessionActor
    func testSessionEntryNeverLeaksTranscriptBodyOrDraftTextAndNullsIdleStep() async throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("AgentsMap/live-state.json")
        let workspaceID = UUID()
        let tabID = UUID()
        let turnID = UUID()
        let userRequestID = UUID()
        let replyDate = Date(timeIntervalSince1970: 1_766_650_100)
        let secretUserText = "TOP_SECRET_USER_PROMPT_BODY_9911"
        let secretAssistantText = "TOP_SECRET_ASSISTANT_REPLY_BODY_8822"
        let secretDraftText = "TOP_SECRET_UNSENT_DRAFT_7733"

        let session = AgentTabSession(tabID: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-5.4"
        session.selectedReasoningEffortRaw = "high"
        session.draftText = secretDraftText
        session.items = [
            .user(secretUserText, id: userRequestID, sequenceIndex: 0),
            AgentChatItem(timestamp: replyDate, kind: .assistant, text: secretAssistantText, sequenceIndex: 1)
        ]
        session.transcript = AgentTranscript(turns: [
            AgentTranscriptTurn(id: turnID, startedAt: replyDate, lastActivityAt: replyDate, completedAt: replyDate)
        ])
        session.contextUsageSnapshot = ContextUsageSnapshot(
            used: 4096,
            window: 128_000,
            confidence: .exact,
            source: .codexNativeUsage
        )
        session.runState = .running
        _ = session.setRunningStatus("Running tool\nread_file\tfoo.swift", source: .transport)

        let runningEntry = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
            session: session,
            workspaceID: workspaceID,
            name: "Alpha"
        )
        XCTAssertEqual(runningEntry.runState, "running")
        XCTAssertNil(runningEntry.pendingInteractionID)
        XCTAssertEqual(runningEntry.activeTurnID, userRequestID.uuidString)
        XCTAssertEqual(runningEntry.activeTurnID, AgentsMapDirectSendRouting.currentTurnRequestID(for: session)?.uuidString)
        XCTAssertEqual(runningEntry.currentStep, "Running tool read_file foo.swift")
        XCTAssertEqual(runningEntry.contextUsed, 4096)
        XCTAssertEqual(runningEntry.contextLimit, 128_000)
        XCTAssertEqual(runningEntry.lastTurnID, turnID.uuidString)
        XCTAssertEqual(runningEntry.lastReplyAt, AgentsMapLiveStateProjection.formatISO8601UTC(replyDate))

        let writer = AgentsMapLiveStateProjection(
            fileURL: fileURL,
            appEpoch: UUID(),
            pid: 100,
            registerAsActive: false,
            captureSnapshot: { nil }
        )
        _ = await writer.writeIfChanged(.init(windows: [], sessions: [UUID().uuidString: runningEntry]))
        let jsonText = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(jsonText.contains(secretUserText))
        XCTAssertFalse(jsonText.contains(secretAssistantText))
        XCTAssertFalse(jsonText.contains(secretDraftText))

        // Once idle, current_step and active_turn_id must become nil even if stale runningStatusText remained set.
        session.runState = .idle
        let idleEntry = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
            session: session,
            workspaceID: workspaceID,
            name: "Alpha"
        )
        XCTAssertNil(idleEntry.currentStep)
        XCTAssertNil(idleEntry.activeTurnID)
        XCTAssertNil(idleEntry.pendingInteractionID)
    }

    func testPendingInteractionIDActiveTurnIDAndBackToBackNotifications() async throws {
        let dir = try makeTempDirectory()
        let sessionURL = dir.appendingPathComponent("windowSessions.json")
        let liveStateURL = dir.appendingPathComponent("AgentsMap/live-state.json")
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: sessionURL)
        let window = WindowState(windowStatesManager: manager)
        manager.registerWindowState(window)
        await window.agentModeViewModel.test_ensureRuntimeBootstrapped()
        let viewModel = window.agentModeViewModel
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        let session = await AgentSessionActor.run {
            let scope = viewModel.test_runtimeScope
            let session = scope.makeSession(tabID: tabID)
            scope.replaceSessions([tabID: session])
            return session
        }

        let notifications = OSAllocatedUnfairLock(initialState: 0)
        let observations = manager.observeAgentsMapLiveStateChanges {
            notifications.withLock { $0 += 1 }
        }

        let writer = AgentsMapLiveStateProjection(
            fileURL: liveStateURL,
            appEpoch: UUID(),
            pid: 5150,
            registerAsActive: false,
            captureSnapshot: { nil }
        )

        try await Task { @AgentSessionActor in
            // Waiting instruction alone does not produce a Direct-Send pending_interaction_id.
            session.runState = .waitingForUser
            session.waitingPrompt = "SECRET_WAITING_PROMPT"
            let waitingEntry = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
                session: session,
                workspaceID: workspaceID,
                name: "Atlas"
            )
            XCTAssertTrue(waitingEntry.hasPendingInteraction)
            XCTAssertNil(waitingEntry.pendingInteractionID)
            session.waitingPrompt = nil

            // Back-to-back same-kind questions without leaving .waitingForQuestion must change
            // pending_interaction_id, trigger live-state notification, and force a fresh write.
            let turn1ID = UUID()
            session.appendItem(.user("SECRET_TURN_1", id: turn1ID))
            session.runState = .waitingForQuestion
            let q1ID = UUID()
            let q2ID = UUID()
            session.pendingAskUser = AgentAskUserPendingState(
                interaction: AgentAskUserInteraction(
                    id: q1ID,
                    questions: [AgentAskUserQuestion(id: "q1", question: "SECRET_QUESTION_1")]
                )
            )
            let entry1 = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
                session: session,
                workspaceID: workspaceID,
                name: "Atlas"
            )
            XCTAssertEqual(entry1.pendingInteractionID, q1ID.uuidString)
            XCTAssertEqual(entry1.activeTurnID, turn1ID.uuidString)
            let wroteEntry1 = await writer.writeIfChanged(.init(windows: [], sessions: [sessionID.uuidString: entry1]))
            XCTAssertTrue(wroteEntry1)
            let countAfterQ1 = await writer.recordedWriteCount()
            XCTAssertEqual(countAfterQ1, 1)

            let notifyBeforeQ2 = notifications.withLock { $0 }
            session.pendingAskUser = AgentAskUserPendingState(
                interaction: AgentAskUserInteraction(
                    id: q2ID,
                    questions: [AgentAskUserQuestion(id: "q2", question: "SECRET_QUESTION_2")]
                )
            )
            XCTAssertGreaterThan(notifications.withLock { $0 }, notifyBeforeQ2)
            let entry2 = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
                session: session,
                workspaceID: workspaceID,
                name: "Atlas"
            )
            XCTAssertEqual(entry2.pendingInteractionID, q2ID.uuidString)
            let wroteEntry2 = await writer.writeIfChanged(.init(windows: [], sessions: [sessionID.uuidString: entry2]))
            XCTAssertTrue(wroteEntry2)
            let countAfterQ2 = await writer.recordedWriteCount()
            XCTAssertEqual(countAfterQ2, 2)

            // pendingApplyEditsReview takes priority over pendingAskUser (matching Direct-Send v1.1).
            let reviewID = UUID()
            session.pendingApplyEditsReview = PendingApplyEditsReview(
                id: reviewID,
                scope: ApplyEditsApprovalScope(windowID: 1, tabID: tabID),
                path: "Foo.swift",
                unifiedDiff: "@@ -1 +1 @@"
            )
            let reviewEntry = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
                session: session,
                workspaceID: workspaceID,
                name: "Atlas"
            )
            XCTAssertEqual(reviewEntry.pendingInteractionID, reviewID.uuidString)
            session.pendingApplyEditsReview = nil
            session.pendingAskUser = nil

            // Appending a new turn while already .running notifies live-state observers and updates active_turn_id.
            session.runState = .running
            let notifyBeforeTurn2 = notifications.withLock { $0 }
            let turn2ID = UUID()
            session.appendItem(.user("SECRET_TURN_2", id: turn2ID))
            XCTAssertGreaterThan(notifications.withLock { $0 }, notifyBeforeTurn2)
            let turn2Entry = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
                session: session,
                workspaceID: workspaceID,
                name: "Atlas"
            )
            XCTAssertEqual(turn2Entry.activeTurnID, turn2ID.uuidString)
            XCTAssertEqual(turn2Entry.activeTurnID, AgentsMapDirectSendRouting.currentTurnRequestID(for: session)?.uuidString)
            XCTAssertNil(turn2Entry.pendingInteractionID)
            let wroteTurn2 = await writer.writeIfChanged(.init(windows: [], sessions: [sessionID.uuidString: turn2Entry]))
            XCTAssertTrue(wroteTurn2)

            let data = try Data(contentsOf: liveStateURL)
            let text = try String(contentsOf: liveStateURL, encoding: .utf8)
            XCTAssertFalse(text.contains("SECRET_QUESTION_1"))
            XCTAssertFalse(text.contains("SECRET_QUESTION_2"))
            XCTAssertFalse(text.contains("SECRET_TURN_1"))
            XCTAssertFalse(text.contains("SECRET_TURN_2"))
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(raw["version"] as? Int, 1)
            let sessions = try XCTUnwrap(raw["sessions"] as? [String: [String: Any]])
            let encoded = try XCTUnwrap(sessions[sessionID.uuidString])
            XCTAssertTrue(encoded["pending_interaction_id"] is NSNull)
            XCTAssertEqual(encoded["active_turn_id"] as? String, turn2ID.uuidString)

            session.runState = .idle
            let idleEntry = WindowStatesManager.makeAgentsMapLiveStateSessionEntry(
                session: session,
                workspaceID: workspaceID,
                name: "Atlas"
            )
            XCTAssertNil(idleEntry.activeTurnID)
            XCTAssertNil(idleEntry.pendingInteractionID)
            let wroteIdle = await writer.writeIfChanged(.init(windows: [], sessions: [sessionID.uuidString: idleEntry]))
            XCTAssertTrue(wroteIdle)
            let idleRaw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: liveStateURL)) as? [String: Any])
            let idleSessions = try XCTUnwrap(idleRaw["sessions"] as? [String: [String: Any]])
            let idleEncoded = try XCTUnwrap(idleSessions[sessionID.uuidString])
            XCTAssertTrue(idleEncoded["active_turn_id"] is NSNull)
            XCTAssertTrue(idleEncoded["pending_interaction_id"] is NSNull)
        }.value

        withExtendedLifetime(observations) {}
        manager.setTerminatingForTesting(true)
        window.beginClose()
        manager.unregisterWindowState(window)
        await window.tearDown()
    }

    func testProjectionLifecycleDebouncesDeduplicatesAndStopsCleanly() async throws {
        let dir = try makeTempDirectory()
        let sessionURL = dir.appendingPathComponent("windowSessions.json")
        let liveStateURL = dir.appendingPathComponent("AgentsMap/live-state.json")
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: sessionURL)
        let captureCount = OSAllocatedUnfairLock(initialState: 0)
        let projection = AgentsMapLiveStateProjection(
            fileURL: liveStateURL,
            debounceNanoseconds: 20_000_000,
            registerAsActive: false,
            captureSnapshot: { [weak manager] in
                let content = await manager?.captureAgentsMapLiveStateContent()
                captureCount.withLock { $0 += 1 }
                return content
            }
        )

        func waitUntil(
            timeoutNanoseconds: UInt64 = 5_000_000_000,
            condition: () async -> Bool
        ) async throws -> Bool {
            let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if await condition() {
                    return true
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return await condition()
        }

        projection.start()
        let wroteInitial = try await waitUntil { await projection.recordedWriteCount() == 1 }
        XCTAssertTrue(wroteInitial, "Initial debounced projection write did not finish in time")
        let countAfterStart = await projection.recordedWriteCount()
        XCTAssertEqual(countAfterStart, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveStateURL.path))

        // Repeated dirty signals with unchanged state produce zero extra disk writes.
        let capturesAfterStart = captureCount.withLock { $0 }
        projection.markDirty()
        projection.markDirty()
        let capturedNoOp = try await waitUntil { captureCount.withLock { $0 } > capturesAfterStart }
        XCTAssertTrue(capturedNoOp, "Debounced capture after markDirty did not finish in time")
        let countAfterNoOp = await projection.recordedWriteCount()
        XCTAssertEqual(countAfterNoOp, 1)

        // Rapid stop() -> start() must not cancel the new generation or strand hasScheduledFlush.
        projection.stop()
        projection.start()
        let wroteAfterRestart = try await waitUntil { await projection.recordedWriteCount() == 2 }
        XCTAssertTrue(wroteAfterRestart, "A restart did not write a fresh document in time")
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveStateURL.path))

        projection.freezeForTermination()
        let flushedAfterFreeze = await projection.flushNow()
        XCTAssertFalse(flushedAfterFreeze)
    }

    func testSwitchingOffRemovesTheFileAndSwitchingOnWritesUnchangedStateAgain() async throws {
        let fileURL = try makeTempDirectory().appendingPathComponent("AgentsMap/live-state.json")
        let stoppedDuringWrite = OSAllocatedUnfairLock<AgentsMapLiveStateProjection?>(initialState: nil)
        let projection = AgentsMapLiveStateProjection(
            fileURL: fileURL,
            debounceNanoseconds: 0,
            now: {
                // The clock is read in the middle of a write.
                stoppedDuringWrite.withLock { $0 }?.stop()
                return Date()
            },
            registerAsActive: false,
            captureSnapshot: { AgentsMapLiveStateProjection.Content(windows: [], sessions: [:]) }
        )

        projection.start()
        try await AsyncTestWait.waitUntil("first document") { await projection.recordedWriteCount() == 1 }
        projection.stop()
        try await AsyncTestWait.waitUntil("removal") { !FileManager.default.fileExists(atPath: fileURL.path) }

        projection.start()
        try await AsyncTestWait.waitUntil("fresh document") { await projection.recordedWriteCount() == 2 }
        // The cleanup of the earlier stop arrives only now.
        await projection.finishStop(throughGeneration: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        projection.stop()
        stoppedDuringWrite.withLock { $0 = projection }
        projection.start()
        try await AsyncTestWait.waitUntil("document written during the stop") { await projection.recordedWriteCount() == 3 }
        try await AsyncTestWait.waitUntil("removal after the write") { !FileManager.default.fileExists(atPath: fileURL.path) }
        stoppedDuringWrite.withLock { $0 = nil }
    }

    @AgentSessionActor
    func testRestartPreservesSettlementUntilAnotherTurnEnds() async throws {
        let url = try makeTempDirectory().appendingPathComponent("live-state.json")
        let workspace = UUID(), id = UUID()
        let session = AgentTabSession(tabID: UUID())
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: id, workspaceID: workspace))
        session.runState = .completed
        @AgentSessionActor func completeTurn() {
            session.runLifecycle.stageTerminalRevision(.init(
                commitID: UUID(), ownership: .init(binding: .init(tabID: session.tabID, persistentSessionID: id)),
                terminalState: .completed, failureReason: nil, expectedRunID: nil,
                sourceItemsRevision: 0, assistantDeltaFlushGeneration: 0, providerDrainGeneration: 0,
                mcpPublicationEnvelope: nil, successorKind: nil, providerSuccessorID: nil
            ))
        }
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1))
        let writer = AgentsMapLiveStateProjection(
            fileURL: url, debounceNanoseconds: 0, now: { clock.withLock { $0 } }, registerAsActive: false
        ) {
            let row = await AgentsMapDirectSendRouting.makeLiveStateSessionEntry(session: session, workspaceID: workspace, name: "Chat")
            return .init(windows: [], sessions: [id.uuidString: row])
        }
        defer { writer.stop() }
        func stamp() throws -> String {
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let rows = try XCTUnwrap(document["sessions"] as? [String: [String: Any]])
            return try XCTUnwrap(rows[id.uuidString]?["settled_at"] as? String)
        }
        completeTurn()
        writer.start()
        try await AsyncTestWait.waitUntil("first completion") { await writer.recordedWriteCount() == 1 }
        let original = try stamp()
        writer.stop()
        try await AsyncTestWait.waitUntil("file removed") { !FileManager.default.fileExists(atPath: url.path) }
        clock.withLock { $0.addTimeInterval(1) }
        writer.start()
        try await AsyncTestWait.waitUntil("file recreated") { await writer.recordedWriteCount() == 2 }
        XCTAssertEqual(try stamp(), original)
        clock.withLock { $0.addTimeInterval(1) }
        completeTurn()
        writer.markDirty()
        try await AsyncTestWait.waitUntil("next completion") { await writer.recordedWriteCount() == 3 }
        XCTAssertEqual(try stamp(), AgentsMapLiveStateProjection.formatISO8601UTC(clock.withLock { $0 }))
    }

    func testSwitchingOffNeverRemovesADirectoryAtTheFilePath() async throws {
        let fileURL = try makeTempDirectory().appendingPathComponent("AgentsMap/live-state.json")
        let kept = fileURL.appendingPathComponent("kept.txt")
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept)
        let projection = AgentsMapLiveStateProjection(
            fileURL: fileURL,
            registerAsActive: false,
            captureSnapshot: { AgentsMapLiveStateProjection.Content(windows: [], sessions: [:]) }
        )

        projection.start()
        projection.stop()
        await projection.finishStop(throughGeneration: .max)
        XCTAssertEqual(try Data(contentsOf: kept), Data("kept".utf8))

        // Nothing at the path is fine, and the next start still writes there.
        try FileManager.default.removeItem(at: fileURL)
        await projection.finishStop(throughGeneration: .max)
        let wrote = await projection.flushNow()
        XCTAssertTrue(wrote)
    }

    /// The live state used to be gathered chat by chat on the main thread, up to four times a second.
    func testLoadedChatsAddNoMainThreadWorkToACaptureAndUnchangedStateWritesNothing() async throws {
        let dir = try makeTempDirectory()
        let project = dir.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("AgentsMap/live-state.json")
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: dir.appendingPathComponent("windowSessions.json"))
        let projection = AgentsMapLiveStateProjection(
            fileURL: fileURL,
            registerAsActive: false,
            captureSnapshot: { [weak manager] in await manager?.captureAgentsMapLiveStateContent() }
        )
        var windows: [WindowState] = []
        for index in 0 ..< 35 {
            let window = WindowState(windowStatesManager: manager)
            manager.registerWindowState(window)
            await window.workspaceManager.awaitInitialized()
            // Creating it through the manager makes the other windows reload their list from disk. Without the
            // app's workspace runtime, that drops the unsaved workspaces they already show.
            let workspace = WorkspaceModel(name: "Project \(index)", repoPaths: [project.path], ephemeralFlag: true)
            window.workspaceManager.workspaces.append(workspace)
            await window.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "liveStateLoadTest")
            let adopted = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
            XCTAssertTrue(adopted)
            windows.append(window)
        }
        /// CPU time of the main thread for one capture. The best of ten leaves out unrelated main-thread work.
        func mainThreadTimeOfOneCapture() async -> UInt64 {
            var best = UInt64.max
            for _ in 0 ..< 10 {
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                await projection.flushNow()
                best = min(best, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
            }
            return best
        }
        func waitUntilNothingChanges() async throws {
            try await AsyncTestWait.waitUntil("a capture without a write", timeout: 30) { await !projection.flushNow() }
        }

        try await waitUntilNothingChanges()
        let withoutChats = await mainThreadTimeOfOneCapture()

        var chatIDs: Set<String> = []
        for (index, window) in windows.enumerated() {
            let viewModel = window.agentModeViewModel
            let workspaceID = window.workspaceManager.activeWorkspaceID
            let added = await AgentSessionActor.run { () -> [String] in
                let scope = viewModel.test_runtimeScope
                var sessions = scope.sessions
                var added: [String] = []
                for _ in 0 ..< (index < 20 ? 9 : 8) {
                    let tabID = UUID(), sessionID = UUID()
                    let session = scope.makeSession(tabID: tabID)
                    session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
                    session.items = [.assistant("Done", sequenceIndex: 0)]
                    sessions[tabID] = session
                    added.append(sessionID.uuidString)
                }
                scope.replaceSessions(sessions)
                return added
            }
            chatIDs.formUnion(added)
        }
        XCTAssertEqual(chatIDs.count, 300)
        try await waitUntilNothingChanges()
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        XCTAssertGreaterThanOrEqual((raw["windows"] as? [Any])?.count ?? 0, 35)
        let written = try XCTUnwrap(raw["sessions"] as? [String: Any])
        XCTAssertTrue(chatIDs.isSubset(of: written.keys))

        let writes = await projection.recordedWriteCount()
        let withChats = await mainThreadTimeOfOneCapture()
        let writesAfterwards = await projection.recordedWriteCount()
        XCTAssertEqual(writesAfterwards, writes)
        // The main thread only looks at the windows. Compared with itself, a slow machine needs no other limit.
        XCTAssertLessThan(withChats, withoutChats * 3, "300 chats cost the main thread \(withChats) ns, none cost \(withoutChats) ns")

        manager.setTerminatingForTesting(true)
        for window in windows {
            window.beginClose()
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
    }

    func testLiveStateProjectionAndDirectSendShareProcessAppEpoch() {
        let projection = AgentsMapLiveStateProjection(registerAsActive: false, captureSnapshot: { nil })
        let service = AppDomainRuntimeComposition.makeAgentsMapDirectSendService()
        XCTAssertEqual(projection.appEpoch, AppDomainRuntimeComposition.appEpoch)
        XCTAssertEqual(service.epoch, AppDomainRuntimeComposition.appEpoch)
    }
}
