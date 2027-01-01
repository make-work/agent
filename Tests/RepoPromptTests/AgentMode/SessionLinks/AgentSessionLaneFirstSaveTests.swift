import Foundation
import MCP
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSupport
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentSessionLaneFirstSaveTests: XCTestCase {
    private final class AdvertisementRecorder: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[UUID]>(initialState: [])

        var sessionIDs: [UUID] {
            get { lock.withLock { $0 } }
            set { lock.withLock { $0 = newValue } }
        }

        func record(_ sessionID: UUID) {
            lock.withLock { $0.append(sessionID) }
        }
    }

    private struct Fixture {
        let window: WindowState
        let root: URL
        let workspaceID: UUID
        let selection: AgentSessionLanePolicy.RoleSelection
        let runtime: MCPDomainRuntime?
    }

    /// `repoPaths` replaces the fixture's single scratch root with declared workspace roots.
    private func withFixture(
        ephemeral: Bool = true,
        runtimeBacked: Bool = false,
        missingWorkspaceID: UUID? = nil,
        repoPaths: [String]? = nil,
        beforeAdoption: (@MainActor () async -> Void)? = nil,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-first-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let runtime: MCPDomainRuntime?
        if runtimeBacked {
            if let missingWorkspaceID {
                let storage = root.appendingPathComponent("storage")
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                let missing = WorkspaceIndexEntry(
                    id: missingWorkspaceID, name: "Missing", customStoragePath: root.appendingPathComponent("missing"),
                    isSystemWorkspace: false, isHiddenInMenus: false
                )
                try JSONEncoder().encode([missing]).write(to: storage.appendingPathComponent("workspacesIndex.json"))
            }
            let authority = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "lane-admission",
                storageDirectory: root.appendingPathComponent("authority", isDirectory: true),
                workspaceStorageDirectory: root.appendingPathComponent("storage", isDirectory: true),
                eventDirectory: root.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: root.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            try await authority.start()
            runtime = authority
        } else {
            runtime = nil
        }
        let previousStoragePath = UserDefaults.standard.string(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
        if !ephemeral {
            UserDefaults.standard.set(root.appendingPathComponent("storage").path, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = runtime.map { WindowState(domainRuntime: $0) } ?? WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        let cleanup: @MainActor () async -> Void = {
            await window.agentModeViewModel.test_retireAndCancelFixture()
            window.beginClose()
            await window.domainWorkspacePresentationBridgeForTesting?.stopAndJoinForTesting()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            if let runtime { _ = await runtime.shutdown() }
            if !ephemeral {
                await WorkspaceDiskWriterComposition.processWriter.removeAllForTesting()
                if let previousStoragePath {
                    UserDefaults.standard.set(previousStoragePath, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        do {
            await window.workspaceManager.awaitInitialized()
            let workspace: WorkspaceModel
            if runtimeBacked {
                let creation = try window.workspaceManager.createPersistentWorkspace(
                    name: "Lane first save \(UUID().uuidString.prefix(8))", repoPaths: repoPaths ?? [root.path]
                )
                workspace = try await creation.publishedWorkspace()
            } else {
                workspace = window.workspaceManager.createWorkspace(
                    name: "Lane first save \(UUID().uuidString.prefix(8))",
                    repoPaths: repoPaths ?? [root.path], ephemeral: ephemeral
                )
            }
            if let beforeAdoption {
                window.agentModeViewModel.test_beforeWorkspaceSwitchAdoption = { owner in
                    if owner.workspaceID == workspace.id { await beforeAdoption() }
                }
            }
            let switched = await window.workspaceManager.switchWorkspace(
                to: workspace, saveState: false, reason: "laneFirstSaveTest"
            )
            if runtimeBacked, !switched.didSwitch {
                XCTFail(switched.message ?? "The authority-backed fixture workspace did not activate")
                throw CancellationError()
            }
            if beforeAdoption == nil {
                _ = await window.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
            }
            let selection = try await AgentSessionLanePolicy.resolveRole(
                "pair", availability: .current, workspaceID: workspace.id
            )
            try await body(Fixture(
                window: window, root: root, workspaceID: workspace.id, selection: selection,
                runtime: runtime
            ))
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    /// Model denied-role ownership at the property boundary: public MCP activation correctly
    /// refuses to capture an app-owned linked overseer. These races test proof revocation and
    /// rollback, not capture admission; the production didSet and release path still run.
    private func installDeniedRoleControlFixture(on session: AgentTabSession, sessionID: UUID) async {
        let registration = await AgentRunSessionStore.register(sessionID: sessionID)
        await AgentSessionActor.run {
            guard let identity = try? controlWriterIdentity(for: session) else {
                return XCTFail("The denied-role fixture requires its real persistent writer")
            }
            session.mcpControlContext = AgentModeViewModel.AgentMCPControlContext(
                sessionID: sessionID, activationID: UUID(), writerIdentity: identity, registration: registration,
                currentEpoch: nil, preparedEpoch: nil, pendingEpochTransition: nil,
                originatingConnectionID: nil,
                interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil),
                suppressUserNotifications: true, forceAutoEditEnabled: false,
                autoEditEnabledBeforeOverride: session.autoEditEnabled, taskLabelKind: .explore, autoEditOverride: nil
            )
        }
    }

    @AgentSessionActor
    private final class RetirementSinkGuard {
        private var previous: ((UUID) -> Void)?
        private var restored = false

        init(_ recorder: AdvertisementRecorder) {
            previous = AgentSessionLinkInvalidationSink.overseerActivationRetired
            AgentSessionLinkInvalidationSink.overseerActivationRetired = { recorder.record($0) }
        }

        func restore() {
            guard !restored else { return }
            restored = true
            AgentSessionLinkInvalidationSink.overseerActivationRetired = previous
            previous = nil
        }
    }

    /// Routes activation retirement to a local recorder, so tests that drive activation without
    /// attaching their own bridge never notify the shared production bridge. Install inside the
    /// fixture body: window registration re-attaches the production bridge. Restore the result.
    private func installLocalRetirementSink(
        _ recorder: AdvertisementRecorder
    ) async -> RetirementSinkGuard {
        await AgentSessionActor.run {
            RetirementSinkGuard(recorder)
        }
    }

    private func restoreLocalRetirementSink(_ guardToken: RetirementSinkGuard) async {
        await AgentSessionActor.run {
            guardToken.restore()
        }
    }

    @AgentSessionActor
    private static func runAsyncOnSessionActor<T>(
        _ body: @AgentSessionActor @Sendable () async throws -> T
    ) async rethrows -> T {
        try await body()
    }

    private func makeBridge(
        authority: DomainAgentSessionLinkAuthority,
        host: WindowStatesManager,
        toolAdvertisementInvalidator: @escaping @Sendable (UUID) async -> Void = { _ in },
        intentStoreURL: URL? = nil,
        backupsDirectoryURL: URL? = nil,
        attach: Bool = false
    ) async -> AgentSessionLinkRuntimeBridge {
        let linkHost = host.agentSessionLinksHost
        return await AgentSessionActor.run {
            let bridge = AgentSessionLinkRuntimeBridge(
                authority: authority, host: linkHost,
                toolAdvertisementInvalidator: toolAdvertisementInvalidator
            )
            if attach { bridge.attach(host: linkHost) }
            if let intentStoreURL, let backupsDirectoryURL {
                bridge.installIntentStore(AgentSessionOversightIntentStore(
                    fileURL: intentStoreURL,
                    backupsDirectoryURL: backupsDirectoryURL,
                    mode: .enabled
                ))
            }
            return bridge
        }
    }

    private func detachAndRestoreSharedBridge(
        _ bridge: AgentSessionLinkRuntimeBridge,
        host: WindowStatesManager
    ) async {
        let linkHost = host.agentSessionLinksHost
        await AgentSessionActor.run {
            bridge.freezeForTermination()
            AgentSessionLinkRuntimeBridge.shared.attach(host: linkHost)
        }
    }

    private func makeEndpoint(
        _ viewModel: AgentModeViewModel,
        tabID: UUID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> DomainAgentSessionLinkEndpointIdentity {
        try await AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID, file: file, line: line)
    }

    private func withSecondRegisteredWindow(
        domainRuntime: MCPDomainRuntime? = nil,
        _ body: (WindowState) async throws -> Void
    ) async throws {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        let window = domainRuntime.map { WindowState(domainRuntime: $0) } ?? WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        do {
            await window.workspaceManager.awaitInitialized()
            try await body(window)
        } catch {
            await window.agentModeViewModel.test_retireAndCancelFixture()
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            throw error
        }
        await window.agentModeViewModel.test_retireAndCancelFixture()
        window.beginClose()
        await window.tearDown()
        WindowStatesManager.shared.unregisterWindowState(window)
    }

    func testLaneWorkflowIsCheckedBeforeAllocatingItsSession() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        try await withFixture(ephemeral: false, runtimeBacked: true, beforeAdoption: {
            for await _ in gate {}
        }) { fixture in
            let vm = fixture.window.agentModeViewModel
            XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let original = workspace.composeTabs
            let saved = try await AgentSessionDataService.shared.listAgentSessions(for: workspace)
            // The lane call below owns the main actor until it suspends for adoption.
            Task { @MainActor in release.finish() }
            do {
                _ = try await WindowStatesManager.shared.agentSessionLinkCreateLane(
                    destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    creatorSessionID: UUID(), sessionName: "Unavailable export", selection: fixture.selection,
                    workflow: AgentWorkflow.oracleExport.definition
                )
                XCTFail("An unavailable workflow must refuse allocation")
            } catch let reason as AgentWorkflowAvailability.Reason {
                XCTAssertEqual(reason, .missingRouteCapabilities(["prompt"]))
            }
            XCTAssertFalse(vm.isAwaitingWorkspaceAdoption)
            let current = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace).composeTabs
            XCTAssertEqual(current.map(\.id), original.map(\.id))
            XCTAssertEqual(current.map(\.activeChatSessionID), original.map(\.activeChatSessionID))
            XCTAssertEqual(current.map(\.activeAgentSessionID), original.map(\.activeAgentSessionID))
            let after = try await AgentSessionDataService.shared.listAgentSessions(for: workspace)
            XCTAssertEqual(Set(after), Set(saved))
        }
    }

    func testScopedCreatorCreatesLaneThroughResolvedDestination() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let host = WindowStatesManager.shared
            let seed = try await host.agentSessionLinkCreateLane(
                destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                creatorSessionID: UUID(), sessionName: "Scoped creator", selection: fixture.selection
            )
            guard case let .created(creatorID, tabID, _) = seed else { return XCTFail("Creator must save") }
            let creator = try XCTUnwrap(fixture.window.agentModeViewModel.sessions[tabID])
            await AgentSessionActor.run { creator.createdByOverseerSessionID = nil }
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = await makeBridge(
                authority: authority, host: host,
                intentStoreURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: fixture.root.appendingPathComponent("Backups")
            )
            let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == creatorID }).domainEndpoint
            let activated = await bridge.becomeOverseer(endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() })
            XCTAssertNotNil(activated)
            let (scopes, grant) = try await AgentSessionActor.run {
                let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
                let request = try scopes.requestScope(
                    requesterSessionID: creatorID, requesterTabID: tabID,
                    kind: .workspace(workspaceID: fixture.workspaceID), capabilities: [.spawn, .worktree],
                    guardrails: .init(), reason: nil, idempotencyKey: nil
                ).get()
                let grant = try scopes.approve(requestID: request.id).get()
                return (scopes, grant)
            }
            var grantsToRevoke: [UUID] = [grant.id]
            do {
                // An unrelated physical carrier with no indexed provenance makes the capacity census
                // incomplete. With no capacity limits, it must not veto this known creator's spawn.
                let workspaceIndex = try XCTUnwrap(fixture.window.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
                fixture.window.workspaceManager.workspaces[workspaceIndex].composeTabs.append(ComposeTabState(name: "Unrelated unindexed tab", activeAgentSessionID: UUID()))
                let destination = try XCTUnwrap(AgentSessionLaneMCPToolService.resolveDestination(
                    workspaceSelector: nil, callerWindow: fixture.window
                ))
                XCTAssertEqual(AgentSessionLaneMCPToolService.resolveDestination(
                    workspaceSelector: fixture.workspaceID.uuidString, callerWindow: fixture.window
                ), destination)
                AgentModelCatalogRuntime.shared.record([
                    AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
                ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                try await AsyncTestWait.waitUntil("scoped destination model availability") {
                    fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
                }
                let lane = await bridge.createLane(
                    observerEndpoint: endpoint,
                    request: .init(idempotencyKey: "unlimited", role: nil, modelID: "claudeCode:sonnet:high", sessionName: "Scoped lane", message: nil, workflowReference: nil),
                    resolveDestination: { AgentSessionLaneMCPToolService.resolveDestination(workspaceSelector: nil, callerWindowID: endpoint.windowID, callerWorkspaceID: endpoint.workspaceID) }
                )
                XCTAssertEqual(lane.result, .created, "Scoped lane must save: \(lane)")
                var reachedStart = false
                var start = AgentRunMCPToolService(
                    toolName: MCPWindowToolName.agentRun,
                    captureRequestMetadata: { .init(connectionID: UUID(), clientName: "workspace-spawn-regression", windowID: fixture.window.windowID) },
                    requireTargetWindow: { fixture.window }, resolveRequestedTabID: { _ in nil },
                    resolveSpawnParentSourceTabID: { _ in nil }, resolveSpawnParentSessionID: { _, _ in creatorID },
                    withHeartbeat: { _, _, _, _, operation in try await operation() },
                    startRun: { target, _, _, viewModel, _, _, _, _, parent, _, _ in
                        reachedStart = true
                        XCTAssertEqual(parent, creatorID)
                        let targetSession = await viewModel.session(for: target.tabID)
                        let scopeID = await AgentSessionActor.run { targetSession.delegationScopeID }
                        XCTAssertEqual(scopeID, grant.id)
                        throw MCPError.internalError("WORKSPACE_SPAWN_ADMISSION_REACHED_STARTER")
                    }
                )
                start.resolveOracleReviewLaunchSource = { _, _ in
                    let snapshot = AgentRunOracleReviewLaunchSnapshot(
                        route: .explicitWindowActiveCompose, windowID: fixture.window.windowID,
                        workspaceID: fixture.workspaceID, tabID: tabID, selectionRevision: 0,
                        promptText: "", selection: StoredSelection(), sourceAgentSessionID: nil, routedRunID: nil
                    )
                    return ResolvedAgentRunOracleReviewLaunchSource(snapshot: snapshot, source: .unavailable(.init(
                        delegationID: UUID(), sourceTabID: tabID, workspaceID: fixture.workspaceID,
                        sourceAgentSessionID: nil, sourceAgentRunID: nil, reason: .sourceCaptureFailed("Synthetic spawn fixture")
                    )))
                }
                do {
                    _ = try await start.execute(args: [
                        "op": .string("start"), "model_id": .string("claudeCode:sonnet:high"),
                        "message": .string("Assigned test task"), "inherit_worktree": .bool(false)
                    ])
                    XCTFail("The fake starter must stop before any provider starts")
                } catch {
                    XCTAssertTrue(String(describing: error).contains("WORKSPACE_SPAWN_ADMISSION_REACHED_STARTER"), "Unexpected start refusal: \(error)")
                }
                XCTAssertTrue(reachedStart, "An unlimited workspace spawn grant must reach the real agent_run starter")
                let limited = try await AgentSessionActor.run {
                    scopes.revoke(scopeID: grant.id)
                    let limitedRequest = try scopes.requestScope(
                        requesterSessionID: creatorID, requesterTabID: tabID,
                        kind: .tree(rootSessionID: creatorID), capabilities: [.spawn, .worktree],
                        guardrails: .init(maxLiveSessions: 50), reason: nil, idempotencyKey: nil
                    ).get()
                    return try scopes.approve(requestID: limitedRequest.id).get()
                }
                grantsToRevoke = [limited.id]
                let count = fixture.window.workspaceManager.activeWorkspace?.composeTabs.count
                let refused = await bridge.createLane(
                    observerEndpoint: endpoint,
                    request: .init(idempotencyKey: "limited", role: nil, modelID: "claudeCode:sonnet:high", sessionName: "Must not allocate", message: nil, workflowReference: nil),
                    resolveDestination: { AgentSessionLaneMCPToolService.resolveDestination(workspaceSelector: fixture.workspaceID.uuidString, callerWindowID: endpoint.windowID, callerWorkspaceID: endpoint.workspaceID) }
                )
                XCTAssertEqual(refused.reason, .scopeDenied, "A configured limit must still require complete placement evidence, not blame the destination")
                XCTAssertTrue(refused.refusalDetail?.contains("placement_unresolved") == true)
                let windowID = fixture.window.windowID
                let forkRefusal = try await Self.runAsyncOnSessionActor {
                    var admin = SessionAdminMCPToolService(
                        captureRequestMetadata: { .init(connectionID: nil, clientName: "lane-regression", windowID: windowID) },
                        requireTargetWindow: { fixture.window }, resolveObserverEndpoint: { _, _ in endpoint },
                        scopes: { scopes }, administration: { AgentSessionLinkRuntimeBridge.shared.sessionAdministrationFrontDoor }
                    )
                    admin.isToolEnabled = { true }
                    return try await admin.execute(args: [
                        "op": .string("fork"), "session_id": .string(creatorID.uuidString), "idempotency_key": .string("limited-fork")
                    ])
                }
                XCTAssertEqual(forkRefusal.objectValue?["code"]?.stringValue, "placement_unresolved", "A capacity-proof refusal must not claim that session_admin disappeared")
                XCTAssertNil(forkRefusal.objectValue?["next_call"], "Placement has no executable repair")
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspace?.composeTabs.count, count)

                // Live regression: with Overseer full access the same legacy limited grant and incomplete
                // census no longer refuse; the identical create_lane allocates through the real bridge.
                let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
                OverseerGlobalAutoApprove.isEnabled = { true }
                defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
                let overridden = await bridge.createLane(
                    observerEndpoint: endpoint,
                    request: .init(idempotencyKey: "limited-full-access", role: nil, modelID: "claudeCode:sonnet:high", sessionName: "Full access lane", message: nil, workflowReference: nil),
                    resolveDestination: { AgentSessionLaneMCPToolService.resolveDestination(workspaceSelector: fixture.workspaceID.uuidString, callerWindowID: endpoint.windowID, callerWorkspaceID: endpoint.workspaceID) }
                )
                XCTAssertEqual(overridden.result, .created, "Full access must not be refused by delegated placement accounting: \(overridden)")
            } catch {
                let toRevoke = grantsToRevoke
                await AgentSessionActor.run {
                    for id in toRevoke {
                        scopes.revoke(scopeID: id)
                    }
                }
                throw error
            }
            let toRevoke = grantsToRevoke
            await AgentSessionActor.run {
                for id in toRevoke {
                    scopes.revoke(scopeID: id)
                }
            }
        }
    }

    func testFreshForegroundSessionPublishesToolbarEligibilityAfterConfiguredSave() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let host = WindowStatesManager.shared
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = await makeBridge(authority: authority, host: host)
            let retirements = AdvertisementRecorder()
            let previousRetirementSink = await installLocalRetirementSink(retirements)
            do {
                var preparingSnapshot: AgentMonitorPillProps?
                viewModel.test_afterFreshForegroundSessionCreation = { handle in
                    let (isCreating, handleTabID) = await AgentSessionActor.run {
                        (handle.session.qualifiedRestorationReadiness.isCreating, handle.session.tabID)
                    }
                    XCTAssertTrue(isCreating)
                    XCTAssertEqual(viewModel.currentTabID, handleTabID)
                    // Model the foreground publication while the new tab's first save is pending.
                    // No explicit UI refresh is allowed after persistence acknowledges readiness.
                    viewModel.applySessionToBindings(handle.session)
                    preparingSnapshot = viewModel.ui.statusPills.snapshot.monitor
                }

                let createdTabID = await viewModel.createAndActivateSessionTab()
                let tabID = try XCTUnwrap(createdTabID)
                let session = try XCTUnwrap(viewModel.sessions[tabID])
                let (rawSessionID, readiness) = await AgentSessionActor.run {
                    (session.activeAgentSessionID, session.qualifiedRestorationReadiness)
                }
                let sessionID = try XCTUnwrap(rawSessionID)
                let preparing = try XCTUnwrap(preparingSnapshot)
                XCTAssertNil(preparing.overseerBootstrapState)
                XCTAssertNotNil(preparing.canAddReason)
                guard case .authoritative(_, .freshBindingDurablyCreated) = readiness else {
                    viewModel.test_afterFreshForegroundSessionCreation = nil
                    await restoreLocalRetirementSink(previousRetirementSink)
                    return XCTFail("The foreground session must earn readiness from its configured first save")
                }
                // Capture before another suspension can incidentally repaint the toolbar.
                let rendered = viewModel.ui.statusPills.snapshot.monitor
                XCTAssertEqual(rendered, viewModel.currentMonitorPillProps(), "The toolbar cannot retain the pre-save loading snapshot")
                let endpoint = try XCTUnwrap(rendered.endpoint)
                let expected = try XCTUnwrap(rendered.overseerBootstrapState)
                XCTAssertNil(expected.activation)
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let payload = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
                XCTAssertEqual(payload?.id, sessionID)
                XCTAssertEqual(payload?.toLiveItems(), [])
                let enabled = await bridge.enableOverseerFromToolbar(
                    endpoint: endpoint, expected: expected, isEnabled: { true }
                )
                XCTAssertTrue(enabled)
                XCTAssertNotNil(viewModel.ui.statusPills.snapshot.monitor.overseerBootstrapState?.activation)
                XCTAssertFalse(viewModel.ui.statusPills.snapshot.monitor.isOverseer)
                let (pendingAutoWake, runID, itemsEmpty) = await AgentSessionActor.run {
                    (session.oversight.pendingAutoWake, session.runID, session.items.isEmpty)
                }
                XCTAssertNil(pendingAutoWake)
                XCTAssertNil(runID)
                XCTAssertTrue(itemsEmpty)
                let links = await authority.links(forObserver: sessionID)
                XCTAssertTrue(links.items.isEmpty, "Toolbar consent must not manufacture oversight grants")
            } catch {
                viewModel.test_afterFreshForegroundSessionCreation = nil
                await restoreLocalRetirementSink(previousRetirementSink)
                throw error
            }
            viewModel.test_afterFreshForegroundSessionCreation = nil
            await restoreLocalRetirementSink(previousRetirementSink)
        }
    }

    func testToolbarActivatedNoLinkCreatorDurablyCreatesFirstLaneInAnotherWindowWorkspace() async throws {
        try await exerciseActivatedFirstLaneFromAnotherWindow(toolbar: true)
    }

    func testActivatedNoLinkCreatorDurablyCreatesFirstLaneInAnotherWindowWorkspace() async throws {
        try await exerciseActivatedFirstLaneFromAnotherWindow(toolbar: false)
    }

    func testCanonicalLanePreservesPeerDocumentWhilePresentationIsParked() async throws {
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        try await withFixture(ephemeral: false, runtimeBacked: true) { fixture in
            let runtime = try XCTUnwrap(fixture.runtime)
            let linked = try await makeLinkedOverseer(fixture: fixture)
            defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
            let manager = fixture.window.workspaceManager
            let bridge = try XCTUnwrap(fixture.window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await bridge.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            let beforeValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let before = try XCTUnwrap(beforeValue)
            var peer = try JSONDecoder().decode(WorkspaceModel.self, from: before.document.documentBytes)
            peer.name = "Peer document before admission"
            let peerDocument = try DomainWorkspaceAuthorityClient.document(for: peer, fileURL: before.document.fileURL)

            let projectionParked = expectation(description: "Peer document decoded before local adoption")
            var releasePreparation: CheckedContinuation<Void, Never>?
            bridge.catalogPreparationDidFinishForTesting = { _ in
                guard releasePreparation == nil else { return }
                await withCheckedContinuation { continuation in
                    releasePreparation = continuation
                    projectionParked.fulfill()
                }
            }
            defer {
                bridge.catalogPreparationDidFinishForTesting = nil
                releasePreparation?.resume()
                releasePreparation = nil
            }
            let peerClient = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -990)
            let peerSave = try await peerClient.saveFailClosed(
                peerDocument, expectedWorkspaceRevision: before.revisions.workingRevision,
                expectedContentDigest: before.document.contentDigest
            )
            XCTAssertEqual(peerSave.saved?.disposition, .applied)
            await fulfillment(of: [projectionParked], timeout: 10)

            manager.installDomainCatalogRefresh(
                request: { [weak bridge] in bridge?.requestCatalogRefresh(isRetry: $0) },
                cancel: { [weak bridge] in bridge?.cancelCatalogRefresh() },
                awaitRefresh: {
                    XCTFail("Canonical lane publication must proceed while presentation is parked")
                    return false
                }
            )
            let lane = try await createLinkedLane(
                fixture: fixture, overseer: linked, name: "Initial witness lane",
                idempotencyKey: "initial-document-witness", omitWorkspaceSelector: true
            )
            XCTAssertNotNil(releasePreparation)
            XCTAssertFalse(manager.hasAdoptedFullDocumentBaseline(
                workspaceID: fixture.workspaceID, contentDigest: peerDocument.contentDigest
            ))
            let savedValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let saved = try XCTUnwrap(savedValue)
            XCTAssertNil(saved.revisions.dirtyRevision)
            let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: saved.document.documentBytes)
            XCTAssertEqual(canonical.name, peer.name)
            XCTAssertEqual(canonical.composeTabs.filter { $0.activeAgentSessionID == lane.sessionID }.map(\.id), [lane.tabID])
        }
    }

    func testCanonicalLaneRetirementIgnoresMissingWorkspaceOnlyWhenSessionStorageIsAbsent() async throws {
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        let missingID = UUID()
        try await withFixture(ephemeral: false, runtimeBacked: true, missingWorkspaceID: missingID) { fixture in
            let runtime = try XCTUnwrap(fixture.runtime)
            let linked = try await makeLinkedOverseer(fixture: fixture)
            defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
            let lane = try await createLinkedLane(
                fixture: fixture, overseer: linked, name: "Healthy lane",
                idempotencyKey: "missing-peer-retirement", omitWorkspaceSelector: true
            )
            let presentation = try XCTUnwrap(fixture.window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await presentation.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            let catalog = await runtime.workspaceStore.snapshot()
            XCTAssertTrue(catalog.unavailableWorkspaceIDs.contains(missingID))
            let missing = fixture.root.appendingPathComponent("missing")
            let sessions = missing.appendingPathComponent("AgentSessions")
            try FileManager.default.createSymbolicLink(at: missing, withDestinationURL: fixture.root.appendingPathComponent("offline"))
            let dangling = await runtime.workspaceStore.unavailableSessionStorageIsAbsent(for: [missingID])
            XCTAssertFalse(dangling, "A dangling workspace link is not proof that its sessions are gone")
            try FileManager.default.removeItem(at: missing)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let child = AgentSession(
                id: UUID(), name: "Running child", lastRunState: AgentSessionRunState.running.rawValue, parentSessionID: lane.sessionID
            )
            try JSONEncoder().encode(child).write(to: sessions.appendingPathComponent("AgentSession-\(child.id.uuidString).json"))
            let blocked = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID)
            XCTAssertEqual(blocked, .notRetired(sessionID: lane.sessionID, reason: .laneInUseDiskChild))

            try FileManager.default.removeItem(at: sessions)
            let workspaceID = fixture.workspaceID
            let childData = try JSONEncoder().encode(child)
            let childFile = sessions.appendingPathComponent("AgentSession-\(child.id.uuidString).json")
            await runtime.workspaceStore.testSetBeforeWorkingPersistence { id in
                guard id == workspaceID else { return }
                do {
                    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
                    try childData.write(to: childFile)
                } catch {
                    XCTFail("Could not restore the peer during archive: \(error)")
                }
            }
            let raced = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID)
            await runtime.workspaceStore.testSetBeforeWorkingPersistence(nil)
            XCTAssertTrue(FileManager.default.fileExists(atPath: childFile.path))
            // Final working persistence follows unlinking. A failed fence keeps the tab composed.
            XCTAssertEqual(raced, .unlinkedNotStashed(sessionID: lane.sessionID))
            let remaining = await linked.authority.links(forTarget: lane.sessionID)
            XCTAssertTrue(remaining.items.isEmpty)
            let current = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let document = try XCTUnwrap(current?.document)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: document.documentBytes)
            XCTAssertTrue(saved.composeTabs.contains { $0.id == lane.tabID && $0.activeAgentSessionID == lane.sessionID })
            try FileManager.default.removeItem(at: sessions)

            let fresh = try await createLinkedLane(
                fixture: fixture, overseer: linked, name: "Unrelated lane",
                idempotencyKey: "missing-peer-absent", omitWorkspaceSelector: true
            )
            let retired = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: fresh.sessionID)
            XCTAssertEqual(retired, .retired(sessionID: fresh.sessionID))
        }
    }

    func testCanonicalLaneRetirementFencesSelectionAndKeepsLinkWhileLaneIsPresented() async throws {
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        try await withFixture(ephemeral: false, runtimeBacked: true) { fixture in
            let host = WindowStatesManager.shared
            let linked = try await makeLinkedOverseer(fixture: fixture)
            defer { host.attachAgentSessionLinkBridge() }
            let lane = try await createLinkedLane(
                fixture: fixture, overseer: linked,
                name: "Presented lane", idempotencyKey: "presented-lane-retirement", omitWorkspaceSelector: true
            )
            let prompt = fixture.window.promptManager
            let manager = fixture.window.workspaceManager
            let presentation = try XCTUnwrap(fixture.window.domainWorkspacePresentationBridgeForTesting)
            let refreshed = await presentation.refreshForAgentAdmission()
            XCTAssertTrue(refreshed)
            let foreground = try XCTUnwrap(prompt.activeComposeTabID)
            XCTAssertNotEqual(foreground, lane.tabID)
            let activity = host.workspaceActivityCoordinator
            let workspaceID = fixture.workspaceID
            do {
                let claim = try XCTUnwrap(activity.claimLaneRetirement(workspaceID: workspaceID))
                defer { activity.releaseLaneRetirement(workspaceID: workspaceID, claimID: claim) }
                XCTAssertTrue(activity.fenceLaneRetirementPresentation(workspaceID: workspaceID, tabIDs: [lane.tabID]))
                XCTAssertTrue(manager.canPresentComposeTab(workspaceID: workspaceID, tabID: foreground))
                XCTAssertFalse(manager.updateActiveComposeTabSelection(workspaceID: workspaceID, activeComposeTabID: lane.tabID))
                var saved = try XCTUnwrap(manager.activeWorkspace)
                saved.activeComposeTabID = lane.tabID
                XCTAssertNotEqual(manager.resolvePresentableComposeTabSelection(in: saved), lane.tabID)
                await prompt.switchComposeTab(lane.tabID)
                XCTAssertEqual(prompt.activeComposeTabID, foreground)
            }
            let publishedTab = try XCTUnwrap(manager.modelRoutingTab(workspaceID: workspaceID, tabID: lane.tabID))
            var pendingTab = publishedTab
            pendingTab.promptText = "Unpublished lane editor snapshot"
            XCTAssertTrue(manager.updateStoredComposeTabSnapshot(pendingTab, workspaceID: workspaceID))
            let pending = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID)
            XCTAssertEqual(pending, .notRetired(sessionID: lane.sessionID, reason: .laneBusy))
            XCTAssertEqual(manager.modelRoutingTab(workspaceID: workspaceID, tabID: lane.tabID)?.promptText, pendingTab.promptText)
            let pendingLink = await linked.authority.links(forTarget: lane.sessionID)
            XCTAssertEqual(pendingLink.items.count, 1)
            XCTAssertTrue(manager.updateStoredComposeTabSnapshot(publishedTab, workspaceID: workspaceID))
            XCTAssertTrue(activity.archiveTabsMatchPublishedEdits(workspaceID: workspaceID, tabs: [lane.tabID: publishedTab]))

            await prompt.switchComposeTab(lane.tabID)
            XCTAssertEqual(prompt.activeComposeTabID, lane.tabID)
            let candidates = host.agentSessionLinkCandidates(forSessionIDs: [lane.sessionID], includeLocation: false)
            let endpoint = try XCTUnwrap(candidates[lane.sessionID]?.first).domainEndpoint
            let linkHost = host.agentSessionLinksHost
            let isQuiescent = try await AgentSessionActor.run {
                let command = try XCTUnwrap(linkHost.independentLinkRuntime(for: endpoint)?.admit(endpoint: endpoint))
                return AgentSessionLaneRetirement.isQuiescent(command.writer.session, in: command.writer.scope)
            }
            XCTAssertTrue(isQuiescent)
            XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, endpoint.workspaceID)

            let result = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID)

            XCTAssertEqual(result, .notRetired(sessionID: lane.sessionID, reason: .laneInUse))
            let inbound = await linked.authority.links(forTarget: lane.sessionID)
            XCTAssertEqual(inbound.items.count, 1)
            let runtime = try XCTUnwrap(fixture.runtime)
            let snapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(endpoint.workspaceID)
            let document = try XCTUnwrap(snapshot?.document)
            let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: document.documentBytes)
            XCTAssertTrue(canonical.composeTabs.contains { $0.id == lane.tabID && $0.activeAgentSessionID == lane.sessionID })

            fixture.window.beginClose()
            XCTAssertTrue(activity.hasPresentedComposeTab(workspaceID: workspaceID, tabIDs: [lane.tabID]))
            await manager.awaitOwnSavesForWindowClose()
            XCTAssertFalse(activity.hasPresentedComposeTab(workspaceID: workspaceID, tabIDs: [lane.tabID]))
        }
    }

    func testClosingForegroundCreatesBlankBeforeAReservedCarrierIsArchived() async throws {
        try await withFixture { fixture in
            let workspaceID = fixture.workspaceID
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let foreground = try XCTUnwrap(prompt.activeComposeTabID)
            let original = try XCTUnwrap(manager.activeWorkspace)
            let reserved = ComposeTabState(name: "Reserved carrier")
            let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == workspaceID })
            manager.workspaces[index].composeTabs.append(reserved)
            let withReserved = try XCTUnwrap(manager.activeWorkspace)
            prompt.refreshComposeTabsFromWorkspace(withReserved)
            let activity = manager.workspaceActivityCoordinator
            let claim = try XCTUnwrap(activity.claimLaneRetirement(workspaceID: workspaceID))
            defer { activity.releaseLaneRetirement(workspaceID: workspaceID, claimID: claim) }
            XCTAssertTrue(activity.fenceLaneRetirementPresentation(workspaceID: workspaceID, tabIDs: [reserved.id]))

            let closed = await prompt.closeComposeTabs(withIDs: [foreground])
            XCTAssertEqual(closed.removedComposeTabIDs, [foreground])
            let blank = try XCTUnwrap(prompt.activeComposeTabID)
            XCTAssertNotEqual(blank, foreground)
            XCTAssertNotEqual(blank, reserved.id)
            XCTAssertTrue(manager.activeWorkspace?.composeTabs.contains { $0.id == reserved.id } == true)

            let archived = StashedTab(tab: reserved)
            manager.projectCommittedLaneArchive(canonical: original, archived: [archived], revision: 1)
            XCTAssertEqual(manager.activeWorkspace?.composeTabs.map(\.id), [blank])
            XCTAssertTrue(manager.activeWorkspace?.stashedTabs.contains { $0.tab.id == reserved.id } == true)
            XCTAssertEqual(prompt.activeComposeTabID, blank)
            XCTAssertTrue(prompt.promptText.isEmpty)
        }
    }

    private actor SavedPhaseInterposition {
        private var claimed = false

        func claim() -> Bool {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    func testPartiallyCommittedLaneUsesRecoveryWithoutAdmissionReplay() async throws {
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        try await withFixture(ephemeral: false, runtimeBacked: true) { fixture in
            let runtime = try XCTUnwrap(fixture.runtime)
            let manager = fixture.window.workspaceManager
            let bridge = try XCTUnwrap(fixture.window.domainWorkspacePresentationBridgeForTesting)
            let agent = fixture.window.agentModeViewModel
            let prompt = fixture.window.promptManager
            // Settle foreground setup before establishing the baseline for the injected conflict.
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            guard await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: fixture.workspaceID) else {
                return XCTFail("The fixture did not adopt its Agent host")
            }
            try prompt.loadComposeTabsFromWorkspace(XCTUnwrap(manager.activeWorkspace), syncPromptText: true)
            // The reload synchronously queues or coalesces the dirty-badge callback.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let initialSave = await manager.pollAndSaveStateWithOutcomeAsync(workspaceID: fixture.workspaceID)
            guard initialSave.acceptedForLifecycleAdmission else {
                return XCTFail("The fixture could not establish its durable baseline. \(initialSave)")
            }
            var convergenceRefreshes = 0
            manager.installDomainCatalogRefresh(
                request: { [weak bridge] in bridge?.requestCatalogRefresh(isRetry: $0) },
                cancel: { [weak bridge] in bridge?.cancelCatalogRefresh() },
                awaitRefresh: { [weak bridge] in
                    convergenceRefreshes += 1
                    return await bridge?.refreshForAgentAdmission() ?? false
                }
            )
            var admissionReceipt: AgentAdmissionPersistenceReceipt?
            prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { _, receipt in
                admissionReceipt = receipt
                XCTAssertEqual(convergenceRefreshes, 0, "A partial canonical commit must bypass the pre-commit replay path")
            }
            defer { prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting(nil) }
            let interposition = SavedPhaseInterposition()
            let admissionWorkspaceID = fixture.workspaceID
            await runtime.workspaceStore.testSetBeforeSavedPersistence { workspaceID in
                guard workspaceID == admissionWorkspaceID else { return }
                do {
                    let currentValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                    let current = try XCTUnwrap(currentValue)
                    var peer = try JSONDecoder().decode(WorkspaceModel.self, from: current.document.documentBytes)
                    guard peer.composeTabs.contains(where: { $0.name == "Partial lane" }),
                          await interposition.claim()
                    else { return }
                    peer.name = "Peer working revision"
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .sortedKeys
                    let document = try DomainWorkspaceDocument.decode(
                        documentBytes: encoder.encode(peer), fileURL: current.document.fileURL
                    )
                    let outcome = await runtime.workspaceStore.execute(.init(
                        operationID: UUID(), expectedWorkspaceRevision: current.revisions.workingRevision,
                        conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: -991),
                        command: .replaceWorkingDocument(document)
                    ))
                    XCTAssertEqual(outcome.disposition, .applied)
                } catch {
                    XCTFail("Could not interpose the real working commit: \(error)")
                }
            }
            do {
                _ = try await agent.mcpCreateOversightLane(
                    creatorSessionID: UUID(), sessionName: "Partial lane", selection: fixture.selection,
                    expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("The lost save phase must not publish a successful lane")
            } catch let AgentSessionLaneDestinationFailure.admissionRejected(failure) {
                XCTAssertTrue(failure.workingCommitted, "\(failure)")
            } catch {
                await runtime.workspaceStore.testSetBeforeSavedPersistence(nil)
                throw error
            }
            await runtime.workspaceStore.testSetBeforeSavedPersistence(nil)
            let receipt = try XCTUnwrap(admissionReceipt)
            XCTAssertTrue(receipt.outcome.workingCommitted)
            XCTAssertEqual(receipt.outcome.domainErrorCode, .stateConflict)
            XCTAssertEqual(receipt.outcome.domainDiagnostic, "durable_save_revision_mismatch")
            guard case .canonicalWorking = receipt.commitEvidence else {
                return XCTFail("The exact provisional identity must be routed through canonical recovery")
            }
        }
    }

    func testCancelledLaneRetainsSavedIdentityWhenRecoveryIsBlocked() async throws {
        let previousFullAccess = OverseerGlobalAutoApprove.isEnabled
        OverseerGlobalAutoApprove.isEnabled = { true }
        defer { OverseerGlobalAutoApprove.isEnabled = previousFullAccess }
        try await withFixture(ephemeral: false, runtimeBacked: true) { fixture in
            let runtime = try XCTUnwrap(fixture.runtime)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            var capturedIdentity: AgentProvisionalAdmissionIdentity?
            prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { identity, receipt in
                capturedIdentity = identity
                guard case .saved = receipt.commitEvidence else {
                    return XCTFail("Cancellation must occur after the real durable binding save")
                }
                // Cancel the creation task itself at the real persistence boundary. The test
                // task remains live to inspect the result and explicitly complete recovery.
                withUnsafeCurrentTask { $0?.cancel() }
            }
            manager.setAgentAdmissionRecoveryFailureCategoryHandlerForTesting { _ in .authorityReadOnly }
            let cleanup: @MainActor () async -> Void = {
                prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting(nil)
                manager.setAgentAdmissionRecoveryFailureCategoryHandlerForTesting(nil)
                if let identity = capturedIdentity {
                    _ = await manager.retryRetainedProvisionalAgentAdmissionRecovery(recoveryID: identity.recoveryID)
                }
            }
            do {
                let creation = Task { @MainActor in
                    try await fixture.window.agentModeViewModel.mcpCreateOversightLane(
                        creatorSessionID: UUID(), sessionName: "Retained cancelled lane",
                        selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
                    )
                }
                var admissionFailure: AgentSessionLaneAdmissionFailure?
                do {
                    _ = try await creation.value
                    XCTFail("A retained cancelled admission cannot publish a usable lane")
                } catch let AgentSessionLaneDestinationFailure.admissionRejected(failure) {
                    admissionFailure = failure
                } catch {
                    XCTFail("Cancellation lost the retained admission evidence: \(error)")
                }
                let failure = try XCTUnwrap(admissionFailure)
                let retained = try XCTUnwrap(failure.retainedAdmission)
                let identity = try XCTUnwrap(capturedIdentity)
                XCTAssertEqual(retained.identity, identity)
                XCTAssertEqual(retained.recovery, .blockedManual(WorkspacePersistenceFailureCategory.authorityReadOnly.rawValue))
                XCTAssertTrue(failure.workingCommitted)
                XCTAssertEqual(WorkspaceAgentAdmissionCoordinator.shared.activeCount(for: fixture.workspaceID), 0)
                XCTAssertTrue(manager.debugAgentAdmissionRecoveryOwns(identity))

                let snapshotValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
                let snapshot = try XCTUnwrap(snapshotValue)
                let canonical = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
                let disk = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: snapshot.document.fileURL))
                for workspace in [canonical, disk] {
                    XCTAssertEqual(workspace.composeTabs.filter { $0.activeAgentSessionID == identity.sessionID }.map(\.id), [identity.tabID])
                }
                let session = try XCTUnwrap(fixture.window.agentModeViewModel.sessions[identity.tabID])
                let (activeSessionID, runID, itemsEmpty) = await AgentSessionActor.run {
                    (session.activeAgentSessionID, session.runID, session.items.isEmpty)
                }
                XCTAssertEqual(activeSessionID, identity.sessionID)
                XCTAssertNil(runID)
                XCTAssertTrue(itemsEmpty)
            } catch {
                await cleanup()
                throw error
            }
            await cleanup()
            if let identity = capturedIdentity {
                XCTAssertFalse(manager.debugAgentAdmissionRecoveryOwns(identity))
            }
        }
    }

    private func exerciseActivatedFirstLaneFromAnotherWindow(toolbar: Bool) async throws {
        try await withFixture(ephemeral: false) { fixture in
            let host = WindowStatesManager.shared
            let creatorOutcome = try await host.agentSessionLinkCreateLane(destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID, creatorSessionID: UUID(), sessionName: "Ordinary creator", selection: fixture.selection)
            guard case let .created(creatorID, creatorTabID, _) = creatorOutcome else { return XCTFail("creator seed must save") }
            let creator = try XCTUnwrap(fixture.window.agentModeViewModel.sessions[creatorTabID])
            await AgentSessionActor.run { creator.createdByOverseerSessionID = nil }
            let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == creatorID }).domainEndpoint
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()))
            let bridge = await makeBridge(
                authority: authority, host: host,
                intentStoreURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: fixture.root.appendingPathComponent("Backups")
            )
            let viewModel = fixture.window.agentModeViewModel
            viewModel.test_setCurrentTabIDOverride(creatorTabID)
            defer { viewModel.test_setCurrentTabIDOverride(nil) }
            let before = viewModel.currentMonitorPillProps()
            let expected = try XCTUnwrap(before.overseerBootstrapState)
            XCTAssertNil(expected.activation)
            let denied = await bridge.laneCreationCallerPreflight(endpoint)
            XCTAssertEqual(denied, .denied, "zero links alone do not authorize creation")
            let activated: Bool = if toolbar {
                await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
            } else {
                await bridge.becomeOverseer(endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() }) != nil
            }
            XCTAssertTrue(activated)
            let enabled = viewModel.ui.statusPills.snapshot.monitor
            XCTAssertNotNil(enabled.overseerBootstrapState?.activation, "commit publishes the dashboard immediately")
            XCTAssertFalse(enabled.isOverseer, "activation is not an outbound role badge")
            XCTAssertNil(enabled.dashboardOutboundCount)
            XCTAssertNil(enabled.dashboardInboundCount)
            let creatorPendingAutoWake = await AgentSessionActor.run { creator.oversight.pendingAutoWake }
            XCTAssertNil(creatorPendingAutoWake, "consent cannot start a turn")
            let noLinks = await authority.links(forObserver: creatorID)
            XCTAssertTrue(noLinks.items.isEmpty, "consent manufactures no grants")
            AgentModelCatalogRuntime.shared.record([
                AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
            ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
            defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
            try await withSecondRegisteredWindow { destinationWindow in
                // Wait for initial stored-data load so it cannot overwrite the simulated CLI flag.
                try await AsyncTestWait.waitUntil("fixture destination stored data load") {
                    destinationWindow.apiSettingsViewModel.hasLoadedStoredData
                        && !destinationWindow.apiSettingsViewModel.isLoadingStoredData
                }
                // Simulate only the destination's published CLI-availability input; never run a provider.
                destinationWindow.apiSettingsViewModel.isClaudeCodeConnected = true
                destinationWindow.apiSettingsViewModel.refreshAgentAvailability()
                try await AsyncTestWait.waitUntil("fixture destination model availability") {
                    destinationWindow.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
                }
                let workspace = destinationWindow.workspaceManager.createWorkspace(name: "Other destination", repoPaths: [fixture.root.path], ephemeral: false)
                await destinationWindow.workspaceManager.switchWorkspace(to: workspace, saveState: false, reason: "activatedFirstLaneTest")
                let destinationWindowID = destinationWindow.windowID
                let request = AgentSessionLaneCreateRequest(idempotencyKey: "real-first-lane", role: nil, modelID: "claudeCode:sonnet:high", sessionName: "Activated first lane", workspaceSelector: workspace.id.uuidString, message: nil, workflowReference: nil)
                let receipt = await bridge.createLane(observerEndpoint: endpoint, request: request, resolveDestination: { .available(.init(windowID: destinationWindowID, workspaceID: workspace.id, workspaceName: workspace.name)) })
                XCTAssertEqual(receipt.result, .created, "\(receipt)")
                XCTAssertTrue(receipt.linked)
                let laneID = try XCTUnwrap(receipt.sessionID)
                let lane = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == laneID })
                XCTAssertEqual(lane.windowID, destinationWindow.windowID)
                XCTAssertEqual(lane.workspaceID, workspace.id)
                XCTAssertTrue(lane.restorationReadiness.isAuthoritative)
                // Creation returns before the manager adopts the saved document.
                let destination = try XCTUnwrap(destinationWindow.workspaceManager.activeWorkspace)
                XCTAssertEqual(destination.id, workspace.id)
                let payload = try await AgentSessionDataService.shared.loadAgentSession(id: laneID, for: destination)
                XCTAssertEqual(payload?.createdByOverseerSessionID, creatorID)
                let inventory = await authority.links(forObserver: creatorID)
                XCTAssertEqual(inventory.items.map(\.targetSessionID), [laneID])
                XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, fixture.workspaceID, "creation never switches the creator workspace")
            }
        }
    }

    func testFailedRouteRetiresZeroLinkActivationPresentationAndAdvertisement() async throws {
        try await exerciseFailedRouteSettlement(activated: true)
    }

    func testFailedRouteRefreshesNeverActivatedZeroLinkPillEndpoint() async throws {
        try await exerciseFailedRouteSettlement(activated: false)
    }

    private func exerciseFailedRouteSettlement(activated: Bool) async throws {
        try await withFixture(ephemeral: false) { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            let seed = try await host.agentSessionLinkCreateLane(
                destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                creatorSessionID: UUID(), sessionName: "Failed route consent", selection: fixture.selection
            )
            guard case let .created(sessionID, tabID, _) = seed else { return XCTFail("seed must save") }
            let session = try XCTUnwrap(viewModel.sessions[tabID])
            await AgentSessionActor.run { session.createdByOverseerSessionID = nil }
            viewModel.test_setCurrentTabIDOverride(tabID)
            defer { viewModel.test_setCurrentTabIDOverride(nil) }
            let endpoint = try await makeEndpoint(viewModel, tabID: tabID)
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let invalidated = AdvertisementRecorder()
            let bridge = await makeBridge(
                authority: authority, host: host,
                toolAdvertisementInvalidator: { invalidated.record($0) },
                attach: true
            )
            defer { host.attachAgentSessionLinkBridge() }
            if activated {
                let rawExpected = await AgentSessionActor.run {
                    viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)
                }
                let expected = try XCTUnwrap(rawExpected)
                let enabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                XCTAssertTrue(enabled)
                XCTAssertNotNil(viewModel.ui.statusPills.snapshot.monitor.overseerBootstrapState?.activation)
                invalidated.sessionIDs.removeAll()
            } else {
                viewModel.ui.statusPills.update(viewModel.makeStatusPillsSnapshot())
                XCTAssertEqual(viewModel.ui.statusPills.snapshot.monitor.endpoint, endpoint)
            }
            // Counted for this session only: the fresh authority holds no links, so no revocation or
            // readiness reconciliation should notify anything else, but those are not under test here.
            let retirements = { invalidated.sessionIDs.count { $0 == sessionID } }
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let result = await viewModel.activateRoutedAgentSession(tabID: tabID, sessionID: UUID(), workspace: workspace)
            XCTAssertEqual(result, .sessionNotFound)
            let (
                activeSessionID, bindingTransitionInProgress, permitsBoundOperationAndSave,
                operationAdmissionFailureMessage, overseerActivation, selectedAgent
            ) = await AgentSessionActor.run {
                (
                    session.activeAgentSessionID, session.bindingTransitionInProgress,
                    session.permitsBoundOperationAndSave, session.operationAdmissionFailureMessage,
                    session.oversight.overseerActivation, session.selectedAgent
                )
            }
            XCTAssertEqual(activeSessionID, sessionID, "failed route leaves the same session on screen")
            XCTAssertFalse(bindingTransitionInProgress)
            XCTAssertTrue(permitsBoundOperationAndSave, "The failed route must leave the original saved session usable.")
            XCTAssertNil(operationAdmissionFailureMessage)
            XCTAssertNil(overseerActivation)
            let saveResult = await Self.runAsyncOnSessionActor {
                await viewModel.test_persistence.flushSaveRequired(for: tabID, workspaceID: fixture.workspaceID)
            }
            guard case .success = saveResult else { return XCTFail("The unchanged session must remain saveable: \(saveResult)") }
            if activated {
                try await AsyncTestWait.waitUntil("retired advertisement", timeout: 10) { retirements() == 1 }
            }
            let currentEndpoint = try await makeEndpoint(viewModel, tabID: tabID)
            XCTAssertNotEqual(currentEndpoint, endpoint)
            let settledBootstrapState = AgentSessionOverseerBootstrapState(
                sessionIdentity: ObjectIdentifier(session), provider: selectedAgent, activation: nil
            )
            // The settlement repaint is deferred past the enclosing mutation. A mid-transition
            // repaint can already show the new endpoint without a bootstrap state, so wait for both.
            try await AsyncTestWait.waitUntil("settled pill endpoint and bootstrap state", timeout: 10) {
                let monitor = viewModel.ui.statusPills.snapshot.monitor
                return monitor.endpoint == currentEndpoint && monitor.overseerBootstrapState == settledBootstrapState
            }
            XCTAssertEqual(retirements(), activated ? 1 : 0, "one retirement per activation, never a settlement replay")
            let monitor = viewModel.ui.statusPills.snapshot.monitor
            XCTAssertFalse(monitor.isOverseer)
            XCTAssertTrue(monitor.outbound.isEmpty)
            let pendingAutoWake = await AgentSessionActor.run { session.oversight.pendingAutoWake }
            XCTAssertNil(pendingAutoWake)
            let inventory = await authority.links(forObserver: sessionID)
            XCTAssertTrue(inventory.items.isEmpty)
            let staleCall = await bridge.laneCreationCallerPreflight(endpoint)
            let freshCall = await bridge.laneCreationCallerPreflight(currentEndpoint)
            XCTAssertEqual(staleCall, .denied)
            XCTAssertEqual(freshCall, .denied, "authority already failed closed before this publication repair")
        }
    }

    func testToolbarActivationRejectsAlreadyLinkedIncarnationDespiteStaleDashboard() async throws {
        for inbound in [false, true] {
            try await withFixture(ephemeral: false) { fixture in
                let host = WindowStatesManager.shared
                let viewModel = fixture.window.agentModeViewModel
                var seedIDs: [UUID] = []
                for _ in 0 ..< 2 {
                    let seed = try await host.agentSessionLinkCreateLane(
                        destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                        creatorSessionID: UUID(), sessionName: "Linked consent", selection: fixture.selection
                    )
                    guard case let .created(sessionID, tabID, _) = seed else { return XCTFail("seed must save") }
                    await AgentSessionActor.run { viewModel.test_session(for: tabID)?.createdByOverseerSessionID = nil }
                    seedIDs.append(sessionID)
                }
                let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == seedIDs[0] }).domainEndpoint
                let rawExpected = await AgentSessionActor.run {
                    viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)
                }
                let expected = try XCTUnwrap(rawExpected)
                let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
                ))
                let invalidated = AdvertisementRecorder()
                let bridge = await makeBridge(
                    authority: authority, host: host,
                    toolAdvertisementInvalidator: { invalidated.record($0) },
                    intentStoreURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                    backupsDirectoryURL: fixture.root.appendingPathComponent("Backups")
                )
                let pair = AgentSessionOversightIntent(
                    observerSessionID: seedIDs[inbound ? 1 : 0], targetSessionID: seedIDs[inbound ? 0 : 1]
                )
                guard case .added = await bridge.addMonitorLink(pair: pair) else { return XCTFail("real link must activate") }
                invalidated.sessionIDs.removeAll()
                let enabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                XCTAssertFalse(enabled, "a lagging dashboard cannot opt in an already linked incarnation")
                let bootstrapActivation = await AgentSessionActor.run {
                    viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)?.activation
                }
                XCTAssertNil(bootstrapActivation)
                XCTAssertTrue(invalidated.sessionIDs.isEmpty)
            }
        }
    }

    func testObserveDoesNotSuppressIndependentToolbarActivationAtEitherEndpoint() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            var candidates: [AgentSessionLinkEndpointCandidate] = []
            for _ in 0 ..< 2 {
                let seed = try await host.agentSessionLinkCreateLane(
                    destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    creatorSessionID: UUID(), sessionName: "Independent consent", selection: fixture.selection
                )
                guard case let .created(sessionID, tabID, _) = seed else { return XCTFail("seed must save") }
                await AgentSessionActor.run { viewModel.test_session(for: tabID)?.createdByOverseerSessionID = nil }
                try candidates.append(XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == sessionID }))
            }
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = await makeBridge(authority: authority, host: host)
            let a = candidates[0].domainEndpoint, b = candidates[1].domainEndpoint
            await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
            let state = await authority.pairState(between: a, and: b)
            let linkHost = host.agentSessionLinksHost
            let targetCandidate = candidates[1]
            let snapshot = await AgentSessionActor.run {
                linkHost.agentSessionLinkObservationSnapshot(for: targetCandidate)
            }
            let seed = DomainAgentSessionLinkObservationSeed(
                endpoint: b, snapshot: snapshot, sourcePublicationSequence: 1
            )
            _ = try await authority.applyPairEdit(expected: XCTUnwrap(state), edit: .restore(level: .observe), seedsByTarget: [b: seed])
            for endpoint in [a, b] {
                let before = await bridge.laneCreationCallerPreflight(endpoint)
                XCTAssertEqual(before, .denied)
                let rawExpected = await AgentSessionActor.run {
                    viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)
                }
                let expected = try XCTUnwrap(rawExpected)
                let enabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                XCTAssertTrue(enabled)
                let after = await bridge.laneCreationCallerPreflight(endpoint)
                XCTAssertNil(after)
            }
        }
    }

    func testToolbarActivationRejectsDisabledStaleAndIneligibleIncarnations() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let retired = AdvertisementRecorder()
            let previousRetiredSink = await self.installLocalRetirementSink(retired)
            do {
                let host = WindowStatesManager.shared
                let viewModel = fixture.window.agentModeViewModel
                let seed = try await host.agentSessionLinkCreateLane(
                    destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    creatorSessionID: UUID(), sessionName: "Toolbar consent", selection: fixture.selection
                )
                guard case let .created(sessionID, tabID, _) = seed else {
                    await self.restoreLocalRetirementSink(previousRetiredSink)
                    return XCTFail("seed must save")
                }
                // The seed keeps its lane creator stamp, so each exclusion below is tested on a lane.
                let session = try XCTUnwrap(viewModel.sessions[tabID])
                let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == sessionID }).domainEndpoint
                let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
                ))
                let invalidated = AdvertisementRecorder()
                let bridge = await makeBridge(
                    authority: authority, host: host,
                    toolAdvertisementInvalidator: { invalidated.record($0) }
                )
                let rawExpected = await AgentSessionActor.run {
                    viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)
                }
                let expected = try XCTUnwrap(rawExpected)
                let disabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { false })
                XCTAssertFalse(disabled)
                let disabledActivation = await AgentSessionActor.run { session.oversight.overseerActivation }
                XCTAssertNil(disabledActivation)
                XCTAssertTrue(invalidated.sessionIDs.isEmpty)
                for exclusion in ["mcp-origin", "child", "mcp-control"] {
                    if exclusion == "mcp-control" {
                        await self.installDeniedRoleControlFixture(on: session, sessionID: sessionID)
                    } else {
                        await AgentSessionActor.run {
                            switch exclusion {
                            case "mcp-origin": session.isMCPOriginated = true
                            default: session.parentSessionID = UUID()
                            }
                        }
                    }
                    let refused = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                    XCTAssertFalse(refused, exclusion)
                    let (refusedActivation, hasControlContext) = await AgentSessionActor.run {
                        XCTAssertNotNil(session.createdByOverseerSessionID, exclusion)
                        let refusal = viewModel.test_linkExecution.agentSessionLinkBootstrapRefusal(for: endpoint)
                        XCTAssertEqual(refusal?.isPermanent, true, exclusion)
                        let activation = session.oversight.overseerActivation
                        session.isMCPOriginated = false
                        session.parentSessionID = nil
                        return (activation, session.mcpControlContext != nil)
                    }
                    XCTAssertNil(refusedActivation, exclusion)
                    if hasControlContext {
                        await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
                    }
                }
                let enabled = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                XCTAssertTrue(enabled)
                XCTAssertEqual(invalidated.sessionIDs, [sessionID])
                let rawActivation = await AgentSessionActor.run { session.oversight.overseerActivation }
                let activation = try XCTUnwrap(rawActivation)
                let stale = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                XCTAssertFalse(stale, "displayed pre-activation state is a CAS, not reusable consent")
                let currentActivation = await AgentSessionActor.run { session.oversight.overseerActivation }
                XCTAssertEqual(currentActivation, activation)
                XCTAssertEqual(invalidated.sessionIDs, [sessionID])
                XCTAssertTrue(retired.sessionIDs.isEmpty, "refusals and a live activation retire nothing")
                await AgentSessionActor.run { _ = session.beginPersistentBindingTransition() }
                XCTAssertEqual(retired.sessionIDs, [sessionID], "rebind retires the activation once, synchronously")
                let rebound = await bridge.enableOverseerFromToolbar(endpoint: endpoint, expected: expected, isEnabled: { true })
                XCTAssertFalse(rebound)
                let reboundActivation = await AgentSessionActor.run { session.oversight.overseerActivation }
                XCTAssertNil(reboundActivation)
                XCTAssertEqual(invalidated.sessionIDs, [sessionID])
                XCTAssertEqual(retired.sessionIDs, [sessionID])
                let inventory = await authority.links(forObserver: sessionID)
                XCTAssertTrue(inventory.items.isEmpty)
            } catch {
                await self.restoreLocalRetirementSink(previousRetiredSink)
                throw error
            }
            await self.restoreLocalRetirementSink(previousRetiredSink)
        }
    }

    func testPendingActivatedFirstLaneCannotAuthorizeNestedLaneAfterControlRelease() async throws {
        try await exerciseNestedCreationAfterControlRelease(independentDirection: nil)
    }

    func testPendingFirstLaneRollbackPreservesIndependentExactInboundAndOutboundGrants() async throws {
        for direction in ["inbound", "outbound"] {
            try await exerciseNestedCreationAfterControlRelease(independentDirection: direction)
        }
    }

    func testIndependentGrantSampleRejectsRolledBackBootstrapGeneration() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            let seed = try await host.agentSessionLinkCreateLane(
                destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                creatorSessionID: UUID(), sessionName: "ABA caller", selection: fixture.selection
            )
            guard case let .created(creatorID, creatorTabID, _) = seed else { return XCTFail("creator seed must save") }
            let creator = try XCTUnwrap(viewModel.sessions[creatorTabID])
            await AgentSessionActor.run { creator.createdByOverseerSessionID = nil }
            let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == creatorID }).domainEndpoint
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = await makeBridge(authority: authority, host: host, attach: true)
            let store = AgentSessionOversightIntentStore(
                fileURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: fixture.root.appendingPathComponent("Backups"), mode: .enabled
            )
            do {
                await bridge.bootstrapIntentStore(store)
                await bridge.test_settleLaunchReconciliation()
                AgentModelCatalogRuntime.shared.record([
                    AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
                ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                try await AsyncTestWait.waitUntil("ABA creation model availability") {
                    fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
                }
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let windowID = fixture.window.windowID
                let workspaceID = workspace.id
                let workspaceName = workspace.name
                try await Self.runAsyncOnSessionActor {
                    let start: @AgentSessionActor (String) -> Task<AgentSessionLaneCreateReceipt, Never> = { key in
                        Task { @AgentSessionActor in
                            await bridge.createLane(
                                observerEndpoint: endpoint,
                                request: AgentSessionLaneCreateRequest(idempotencyKey: key, role: nil, modelID: "claudeCode:sonnet:high", sessionName: key, workspaceSelector: workspaceID.uuidString, message: nil, workflowReference: nil),
                                resolveDestination: { .available(.init(windowID: windowID, workspaceID: workspaceID, workspaceName: workspaceName)) }
                            )
                        }
                    }
                    let consumeActivation: @AgentSessionActor () async throws -> Void = {
                        await self.installDeniedRoleControlFixture(on: creator, sessionID: creatorID)
                        XCTAssertNil(creator.oversight.overseerActivation)
                        await bridge.test_auditObserverEligibility()
                        await bridge.test_settleLaunchReconciliation()
                        await viewModel.mcpDeactivateControlContext(sessionID: creatorID, cleanupSessionStore: true)
                        let returned = try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                        XCTAssertNil(returned.activation, "real role release cannot restore an old opt-in")
                    }
                    let optIn: @AgentSessionActor () async throws -> AgentSessionOverseerActivation = {
                        let noLink = await authority.hasActiveLink(endpoint: endpoint)
                        XCTAssertFalse(noLink, "each explicit opt-in must occur after all prior relationships are gone")
                        let result = await bridge.becomeOverseer(endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() })
                        XCTAssertNotNil(result, "use the real bootstrap eligibility/authority gates, not a stored-state assignment")
                        return try XCTUnwrap(creator.oversight.overseerActivation)
                    }
                    let parked = (0 ..< 3).map { XCTestExpectation(description: "activation-backed A\($0) is indexed and parked") }
                    var pairs: [AgentSessionOversightIntent] = []
                    var releases: [Int: CheckedContinuation<Void, Never>] = [:]
                    var tasks: [Task<AgentSessionLaneCreateReceipt, Never>] = []
                    bridge.test_afterActivationBeforeDeletionFence = { pair in
                        guard pairs.count < 3 else { return }
                        let index = pairs.count
                        pairs.append(pair)
                        await withCheckedContinuation { continuation in
                            releases[index] = continuation
                            parked[index].fulfill()
                        }
                    }
                    var releaseInvocation: CheckedContinuation<Void, Never>?
                    var releaseResponse: CheckedContinuation<Void, Never>?
                    let invocationParked = XCTestExpectation(description: "B captured A0's exclusion set before actor execution")
                    let responseParked = XCTestExpectation(description: "real authority sample returned A1 before B consumes it")
                    var sampled: DomainAgentSessionLinkGrant?
                    bridge.test_beforeLaneCreationIndependentGrantSample = { excluded in
                        bridge.test_beforeLaneCreationIndependentGrantSample = nil
                        XCTAssertEqual(excluded.count, 1)
                        XCTAssertEqual(excluded.first?.sessionID, pairs.first?.targetSessionID)
                        await withCheckedContinuation { continuation in
                            releaseInvocation = continuation
                            invocationParked.fulfill()
                        }
                    }
                    bridge.test_afterLaneCreationIndependentGrantSample = { grant in
                        bridge.test_afterLaneCreationIndependentGrantSample = nil
                        sampled = grant
                        await withCheckedContinuation { continuation in
                            releaseResponse = continuation
                            responseParked.fulfill()
                        }
                    }
                    do {
                        var activations = try await [optIn()]
                        let a0 = start("ABA-A0")
                        tasks.append(a0)
                        await self.fulfillment(of: [parked[0]], timeout: 10)
                        try await consumeActivation()
                        let b = start("ABA-B")
                        tasks.append(b)
                        await self.fulfillment(of: [invocationParked], timeout: 10)
                        releases.removeValue(forKey: 0)?.resume()
                        let receipt0 = await a0.value
                        XCTAssertFalse(receipt0.linked)
                        XCTAssertEqual(receipt0.reason, .addFailed)
                        try await activations.append(optIn())
                        let a1 = start("ABA-A1")
                        tasks.append(a1)
                        await self.fulfillment(of: [parked[1]], timeout: 10)
                        try await consumeActivation()
                        let illegalOptIn = await bridge.becomeOverseer(endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() })
                        XCTAssertNil(illegalOptIn, "a new opt-in is correctly refused while provisional A1 is still indexed")
                        releaseInvocation?.resume()
                        releaseInvocation = nil
                        await self.fulfillment(of: [responseParked], timeout: 10)
                        let sample = try XCTUnwrap(sampled)
                        XCTAssertEqual(sample.target.sessionID, pairs[1].targetSessionID, "actual domain sample is provisional A1, not a fabricated independent grant")
                        XCTAssertEqual(sample.observer, endpoint)
                        releases.removeValue(forKey: 1)?.resume()
                        let receipt1 = await a1.value
                        XCTAssertFalse(receipt1.linked)
                        XCTAssertEqual(receipt1.reason, .addFailed)
                        let staleSample = await authority.activeGrant(for: DomainAgentSessionLinkReference(linkID: sample.id, generation: sample.generation))
                        XCTAssertNil(staleSample, "A1's sampled exact generation is revoked before B resumes")
                        try await activations.append(optIn())
                        XCTAssertEqual(Set(activations.map(\.token)).count, 3)
                        XCTAssertTrue(activations.allSatisfy { $0.endpoint == endpoint }, "the ABA uses the same session incarnation")
                        let a2 = start("ABA-A2")
                        tasks.append(a2)
                        await self.fulfillment(of: [parked[2]], timeout: 10)
                        try await consumeActivation()
                        let beforeB = await authority.links(forObserverEndpoint: endpoint)
                        XCTAssertEqual(beforeB.items.map(\.targetSessionID), [pairs[2].targetSessionID], "only unsettled A2 exists; there was never a settled independent grant")
                        let freshSettlement = XCTestExpectation(description: "B resamples and waits for current A2 instead of promoting stale A1")
                        freshSettlement.assertForOverFulfill = true
                        bridge.test_beforeLaneCreationBootstrapSettlement = { freshSettlement.fulfill() }
                        releaseResponse?.resume()
                        releaseResponse = nil
                        await self.fulfillment(of: [freshSettlement], timeout: 10)
                        let whileBWaits = await authority.links(forObserverEndpoint: endpoint)
                        XCTAssertEqual(whileBWaits.items.map(\.targetSessionID), [pairs[2].targetSessionID], "B cannot allocate/index while its only current basis is unsettled A2")
                        releases.removeValue(forKey: 2)?.resume()
                        let receipt2 = await a2.value
                        XCTAssertFalse(receipt2.linked)
                        XCTAssertEqual(receipt2.reason, .addFailed)
                        let receiptB = await b.value
                        XCTAssertEqual(receiptB.result, .refused)
                        XCTAssertEqual(receiptB.reason, .denied)
                        XCTAssertFalse(receiptB.linked)
                        XCTAssertNil(receiptB.sessionID, "no lane may be allocated from stale A1 or provisional A2")
                        let afterRollback = await authority.links(forObserverEndpoint: endpoint)
                        XCTAssertTrue(afterRollback.items.isEmpty)
                        for pair in pairs {
                            let token = await store.token(for: pair)
                            XCTAssertNil(token)
                        }
                        print("P1_ABA_REGRESSION: real opt-ins=3; sampled A1 stale=true; B result=\(receiptB.result) reason=\(String(describing: receiptB.reason)) linked=\(receiptB.linked); A0/A1/A2 addFailed; final relationships=\(afterRollback.items.count); B allocated=\(receiptB.sessionID != nil)")
                    } catch {
                        bridge.test_beforeLaneCreationIndependentGrantSample = nil
                        bridge.test_afterLaneCreationIndependentGrantSample = nil
                        bridge.test_afterActivationBeforeDeletionFence = nil
                        bridge.test_beforeLaneCreationBootstrapSettlement = nil
                        releaseInvocation?.resume()
                        releaseResponse?.resume()
                        for release in releases.values {
                            release.resume()
                        }
                        for task in tasks {
                            _ = await task.value
                        }
                        throw error
                    }
                    bridge.test_beforeLaneCreationIndependentGrantSample = nil
                    bridge.test_afterLaneCreationIndependentGrantSample = nil
                    bridge.test_afterActivationBeforeDeletionFence = nil
                    bridge.test_beforeLaneCreationBootstrapSettlement = nil
                }
            } catch {
                await detachAndRestoreSharedBridge(bridge, host: host)
                throw error
            }
            await detachAndRestoreSharedBridge(bridge, host: host)
        }
    }

    func testIndependentGrantSampleResamplesAcrossActivationBackedEntryMutations() async throws {
        for inserting in [true, false] {
            try await withFixture(ephemeral: false) { fixture in
                let host = WindowStatesManager.shared
                let viewModel = fixture.window.agentModeViewModel
                let seed = try await host.agentSessionLinkCreateLane(
                    destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    creatorSessionID: UUID(), sessionName: "Lifecycle caller", selection: fixture.selection
                )
                guard case let .created(creatorID, creatorTabID, _) = seed else { return XCTFail("creator seed must save") }
                let creator = try XCTUnwrap(viewModel.sessions[creatorTabID])
                await AgentSessionActor.run { creator.createdByOverseerSessionID = nil }
                let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == creatorID }).domainEndpoint
                let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                    runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
                ))
                let bridge = await makeBridge(authority: authority, host: host, attach: true)
                let store = AgentSessionOversightIntentStore(
                    fileURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                    backupsDirectoryURL: fixture.root.appendingPathComponent("Backups"), mode: .enabled
                )
                do {
                    await bridge.bootstrapIntentStore(store)
                    await bridge.test_settleLaunchReconciliation()
                    AgentModelCatalogRuntime.shared.record([
                        AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
                    ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                    defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                    fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                    try await AsyncTestWait.waitUntil("entry lifecycle model availability") {
                        fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
                    }
                    let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                    let windowID = fixture.window.windowID
                    let workspaceID = workspace.id
                    let workspaceName = workspace.name
                    let independentSeed = try await host.agentSessionLinkCreateLane(
                        destinationWindowID: windowID, workspaceID: fixture.workspaceID,
                        creatorSessionID: UUID(), sessionName: "Independent stable lane", selection: fixture.selection
                    )
                    guard case let .created(independentID, _, _) = independentSeed else {
                        await detachAndRestoreSharedBridge(bridge, host: host)
                        return XCTFail("independent seed must save")
                    }
                    try await Self.runAsyncOnSessionActor {
                        let optIn = await bridge.becomeOverseer(endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() })
                        XCTAssertNotNil(optIn, "one real no-link activation backs both owned creations")
                        let start: @AgentSessionActor (String) -> Task<AgentSessionLaneCreateReceipt, Never> = { key in
                            Task { @AgentSessionActor in
                                await bridge.createLane(
                                    observerEndpoint: endpoint,
                                    request: AgentSessionLaneCreateRequest(idempotencyKey: key, role: nil, modelID: "claudeCode:sonnet:high", sessionName: key, workspaceSelector: workspaceID.uuidString, message: nil, workflowReference: nil),
                                    resolveDestination: { .available(.init(windowID: windowID, workspaceID: workspaceID, workspaceName: workspaceName)) }
                                )
                            }
                        }
                        let parked = XCTestExpectation(description: "A0 indexed before sample")
                        let otherParked = XCTestExpectation(description: inserting ? "A1 assigned and saved before entry insertion" : "A1 indexed before sample")
                        var firstPair: AgentSessionOversightIntent?
                        var otherPair: AgentSessionOversightIntent?
                        var releaseFirst: CheckedContinuation<Void, Never>?
                        var releaseOther: CheckedContinuation<Void, Never>?
                        var releaseMutation: CheckedContinuation<Void, Never>?
                        var releaseSample: CheckedContinuation<Void, Never>?
                        bridge.test_afterActivationBeforeDeletionFence = { pair in
                            if firstPair == nil {
                                firstPair = pair
                                await withCheckedContinuation { releaseFirst = $0
                                    parked.fulfill()
                                }
                            } else if !inserting, otherPair == nil {
                                otherPair = pair
                                await withCheckedContinuation { releaseOther = $0
                                    otherParked.fulfill()
                                }
                            }
                        }
                        let a0 = start("Lifecycle-A0")
                        var tasks = [a0]
                        var preflight: Task<AgentSessionLaneCreateReceipt.Reason?, Never>?
                        @AgentSessionActor func releaseAll() {
                            bridge.test_afterActivationBeforeDeletionFence = nil
                            bridge.test_afterAddInsertionBeforeEstablishment = nil
                            bridge.test_afterActivationBackedEstablishmentMutation = nil
                            bridge.test_afterLaneCreationIndependentGrantSample = nil
                            releaseFirst?.resume()
                            releaseFirst = nil
                            releaseOther?.resume()
                            releaseOther = nil
                            releaseMutation?.resume()
                            releaseMutation = nil
                            releaseSample?.resume()
                            releaseSample = nil
                        }
                        do {
                            await self.fulfillment(of: [parked], timeout: 10)
                            if inserting {
                                bridge.test_afterAddInsertionBeforeEstablishment = { pair in
                                    bridge.test_afterAddInsertionBeforeEstablishment = nil
                                    otherPair = pair
                                    await withCheckedContinuation { releaseOther = $0
                                        otherParked.fulfill()
                                    }
                                }
                            }
                            let a1 = start("Lifecycle-A1")
                            tasks.append(a1)
                            await self.fulfillment(of: [otherParked], timeout: 10)
                            await self.installDeniedRoleControlFixture(on: creator, sessionID: creatorID)
                            XCTAssertNil(creator.oversight.overseerActivation)
                            await viewModel.mcpDeactivateControlContext(sessionID: creatorID, cleanupSessionStore: true)
                            XCTAssertNil(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)?.activation)
                            let mutationParked = XCTestExpectation(description: "exact entry owner paused before cap release")
                            let mutatedPair = try XCTUnwrap(inserting ? otherPair : firstPair)
                            bridge.test_afterActivationBackedEstablishmentMutation = { pair, inserted in
                                guard pair == mutatedPair, inserted == inserting else { return }
                                bridge.test_afterActivationBackedEstablishmentMutation = nil
                                await withCheckedContinuation { releaseMutation = $0
                                    mutationParked.fulfill()
                                }
                            }
                            let sampleParked = XCTestExpectation(description: "real nil authority sample held across entry mutation")
                            let freshSample = XCTestExpectation(description: "fresh sample observes independent grant without waiting for A")
                            var sampleCount = 0
                            var stableGrant: DomainAgentSessionLinkGrant?
                            bridge.test_afterLaneCreationIndependentGrantSample = { grant in
                                sampleCount += 1
                                if sampleCount == 1 {
                                    XCTAssertNil(grant, "all real links at the original sample belong to captured bootstrap entries")
                                    await withCheckedContinuation { releaseSample = $0
                                        sampleParked.fulfill()
                                    }
                                } else {
                                    stableGrant = grant
                                    freshSample.fulfill()
                                }
                            }
                            let completed = XCTestExpectation(description: "independent preflight finishes while entry owner remains paused")
                            var didComplete = false
                            preflight = Task { @AgentSessionActor in
                                let result = await bridge.laneCreationCallerPreflight(endpoint)
                                didComplete = true
                                completed.fulfill()
                                return result
                            }
                            await self.fulfillment(of: [sampleParked], timeout: 10)
                            if inserting {
                                releaseOther?.resume()
                                releaseOther = nil
                            } else {
                                releaseFirst?.resume()
                                releaseFirst = nil
                            }
                            await self.fulfillment(of: [mutationParked], timeout: 10)
                            // The fresh exact independent grant changes authority, not creator reservations.
                            // The entry owner remains parked, so neither compensation nor its cap defer ran.
                            let stablePair = AgentSessionOversightIntent(observerSessionID: creatorID, targetSessionID: independentID)
                            let added = await bridge.addMonitorLink(pair: stablePair)
                            guard case .added = added else { throw NSError(domain: "EntryLifecycleTest", code: 1) }
                            releaseSample?.resume()
                            releaseSample = nil
                            await self.fulfillment(of: [freshSample, completed], timeout: 10)
                            let bypassBeforeRelease = didComplete
                            XCTAssertTrue(bypassBeforeRelease, "fresh independent authority must bypass still-unsettled pair owners")
                            XCTAssertEqual(sampleCount, 2, "one invalidated sample, then one stable sample; no unbounded retry")
                            XCTAssertEqual(stableGrant?.observer, endpoint)
                            XCTAssertEqual(stableGrant?.target.sessionID, independentID)
                            let duringMutation = await authority.links(forObserverEndpoint: endpoint)
                            XCTAssertFalse(duringMutation.items.contains { $0.targetSessionID == mutatedPair.targetSessionID }, "consumed activation cannot index the pre-entry lane; a removed entry has already revoked its grant")
                            releaseAll()
                            for task in tasks {
                                let receipt = await task.value
                                XCTAssertFalse(receipt.linked)
                                XCTAssertEqual(receipt.reason, .addFailed, "consumed activation cannot re-enter successfully")
                            }
                            let result = await preflight?.value
                            XCTAssertNil(result ?? nil)
                            let remaining = await authority.links(forObserverEndpoint: endpoint)
                            XCTAssertEqual(remaining.items.map(\.targetSessionID), [independentID])
                            print("P1_ENTRY_LIFECYCLE: inserting=\(inserting); real samples=\(sampleCount); independent bypass before cap release=\(bypassBeforeRelease); surviving grants=\(remaining.items.count)")
                        } catch {
                            releaseAll()
                            for task in tasks {
                                _ = await task.value
                            }
                            _ = await preflight?.value
                            throw error
                        }
                    }
                } catch {
                    await detachAndRestoreSharedBridge(bridge, host: host)
                    throw error
                }
                await detachAndRestoreSharedBridge(bridge, host: host)
            }
        }
    }

    private func exerciseNestedCreationAfterControlRelease(independentDirection: String?) async throws {
        try await withFixture(ephemeral: false) { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            let seed = try await host.agentSessionLinkCreateLane(
                destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                creatorSessionID: UUID(), sessionName: "Nested creation caller", selection: fixture.selection
            )
            guard case let .created(creatorID, creatorTabID, _) = seed else {
                return XCTFail("creator seed must save")
            }
            let creator = try XCTUnwrap(viewModel.sessions[creatorTabID])
            await AgentSessionActor.run { creator.createdByOverseerSessionID = nil }
            let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == creatorID }).domainEndpoint
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = await makeBridge(authority: authority, host: host, attach: true)
            let store = AgentSessionOversightIntentStore(
                fileURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: fixture.root.appendingPathComponent("Backups"), mode: .enabled
            )
            do {
                await bridge.bootstrapIntentStore(store)
                await bridge.test_settleLaunchReconciliation()
                let activated = await bridge.becomeOverseer(
                    endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() }
                )
                XCTAssertNotNil(activated)
                AgentModelCatalogRuntime.shared.record([
                    AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
                ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
                defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
                fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
                try await AsyncTestWait.waitUntil("nested creation model availability") {
                    fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
                }
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let windowID = fixture.window.windowID
                let workspaceID = workspace.id
                let workspaceName = workspace.name
                try await Self.runAsyncOnSessionActor {
                    let request: @Sendable (String) -> AgentSessionLaneCreateRequest = { key in
                        AgentSessionLaneCreateRequest(
                            idempotencyKey: key, role: nil, modelID: "claudeCode:sonnet:high",
                            sessionName: key, workspaceSelector: workspaceID.uuidString,
                            message: nil, workflowReference: nil
                        )
                    }
                    let resolveDestination: @AgentSessionActor () -> AgentSessionLaneDestinationResolution = {
                        .available(.init(windowID: windowID, workspaceID: workspaceID, workspaceName: workspaceName))
                    }
                    let firstParked = XCTestExpectation(description: "A has activated and published inventory")
                    var firstPair: AgentSessionOversightIntent?
                    var resumeFirst: CheckedContinuation<Void, Never>?
                    bridge.test_afterActivationBeforeDeletionFence = { pair in
                        guard firstPair == nil else { return }
                        firstPair = pair
                        await withCheckedContinuation { continuation in
                            resumeFirst = continuation
                            firstParked.fulfill()
                        }
                    }
                    let first = Task { @AgentSessionActor in
                        await bridge.createLane(observerEndpoint: endpoint, request: request("nested-A"), resolveDestination: resolveDestination)
                    }
                    await self.fulfillment(of: [firstParked], timeout: 10)
                    // Always release and join A before the fixture tears down, including assertion failures.
                    do {
                        let pairA = try XCTUnwrap(firstPair)
                        let beforeControl = await authority.links(forObserver: creatorID)
                        XCTAssertEqual(beforeControl.items.map(\.targetSessionID), [pairA.targetSessionID])
                        XCTAssertNotNil(creator.oversight.overseerActivation)
                        await self.installDeniedRoleControlFixture(on: creator, sessionID: creatorID)
                        XCTAssertNil(creator.oversight.overseerActivation)
                        XCTAssertNil(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                        await bridge.test_auditObserverEligibility()
                        await bridge.test_settleLaunchReconciliation()
                        let duringControl = await authority.hasActiveLink(endpoint: endpoint)
                        XCTAssertTrue(duringControl, "the pending A grant is not yet in the completed-observer audit set")
                        await viewModel.mcpDeactivateControlContext(sessionID: creatorID, cleanupSessionStore: true)
                        let ordinaryAgain = try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                        XCTAssertNil(ordinaryAgain.activation, "real control release must not restore opt-in")
                        await bridge.test_auditObserverEligibility()
                        await bridge.test_settleLaunchReconciliation()
                        var stableReference: DomainAgentSessionLinkReference?
                        var stablePair: AgentSessionOversightIntent?
                        if let independentDirection {
                            let independentSeed = try await host.agentSessionLinkCreateLane(
                                destinationWindowID: windowID, workspaceID: fixture.workspaceID,
                                creatorSessionID: UUID(), sessionName: "Independent \(independentDirection)", selection: fixture.selection
                            )
                            guard case let .created(independentID, _, _) = independentSeed else {
                                throw NSError(domain: "NestedLaneTest", code: 1)
                            }
                            let pair = AgentSessionOversightIntent(
                                observerSessionID: independentDirection == "inbound" ? independentID : creatorID,
                                targetSessionID: independentDirection == "inbound" ? creatorID : independentID
                            )
                            let added = await bridge.addMonitorLink(pair: pair)
                            guard case .added = added else { throw NSError(domain: "NestedLaneTest", code: 2) }
                            let inventory = await authority.links(forObserver: pair.observerSessionID)
                            let item = try XCTUnwrap(inventory.items.first { $0.targetSessionID == pair.targetSessionID })
                            stableReference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
                            stablePair = pair
                        }
                        let gateEntered = XCTestExpectation(description: "preflight and claimed B wait for A's transaction")
                        gateEntered.expectedFulfillmentCount = 3
                        gateEntered.assertForOverFulfill = true
                        bridge.test_beforeLaneCreationBootstrapSettlement = {
                            if independentDirection == nil {
                                gateEntered.fulfill()
                            } else {
                                XCTFail("an independent exact grant must bypass A's settlement wait")
                            }
                        }
                        let secondCompleted = XCTestExpectation(description: "independently authorized B completes while A remains parked")
                        var completedSecond: AgentSessionLaneCreateReceipt?
                        let preflight = Task { @AgentSessionActor in await bridge.laneCreationCallerPreflight(endpoint) }
                        let cancelledPreflightCompleted = XCTestExpectation(description: "cancelled preflight exits without settling or cancelling A")
                        let cancelledPreflight: Task<AgentSessionLaneCreateReceipt.Reason?, Never>? = independentDirection == nil ? Task { @AgentSessionActor in
                            let result = await bridge.laneCreationCallerPreflight(endpoint)
                            cancelledPreflightCompleted.fulfill()
                            return result
                        } : nil
                        let second = Task { @AgentSessionActor in
                            let receipt = await bridge.createLane(observerEndpoint: endpoint, request: request("nested-B"), resolveDestination: resolveDestination)
                            completedSecond = receipt
                            if independentDirection != nil { secondCompleted.fulfill() }
                            return receipt
                        }
                        if independentDirection == nil {
                            await self.fulfillment(of: [gateEntered], timeout: 10)
                            XCTAssertNil(completedSecond, "sole-basis B remains parked without allocating")
                            cancelledPreflight?.cancel()
                            await self.fulfillment(of: [cancelledPreflightCompleted], timeout: 10)
                            if let cancelledPreflight {
                                let cancelledResult = await cancelledPreflight.value
                                XCTAssertEqual(cancelledResult, .denied, "cancellation exits the wait while A remains paused")
                            }
                        } else {
                            await self.fulfillment(of: [secondCompleted], timeout: 10)
                            XCTAssertEqual(completedSecond?.result, .created)
                            XCTAssertEqual(completedSecond?.linked, true, "independent B must finish before A resumes")
                        }
                        let replayClaimed = XCTestExpectation(description: "same-key replay joins B before settlement waits")
                        bridge.test_afterLaneCreationClaim = { XCTFail("same-key replay must not claim or wait again") }
                        let replay = Task { @AgentSessionActor in
                            let admission = await bridge.laneCreationCallerPreflight(endpoint, idempotencyKey: "nested-B")
                            XCTAssertNil(admission, "the service preflight must let an existing exact claim reach its digest-checked replay join")
                            replayClaimed.fulfill()
                            return await bridge.createLane(observerEndpoint: endpoint, request: request("nested-B"), resolveDestination: resolveDestination)
                        }
                        await self.fulfillment(of: [replayClaimed], timeout: 10)
                        second.cancel() // Owned creation continues; cancellation must not cancel A or duplicate B.
                        let beforeRollback = await authority.links(forObserver: creatorID)
                        if independentDirection == nil {
                            XCTAssertEqual(beforeRollback.items.map(\.targetSessionID), [pairA.targetSessionID], "sole-basis B has not allocated/indexed a relationship")
                        } else {
                            XCTAssertTrue(beforeRollback.items.contains { $0.targetSessionID == completedSecond?.sessionID })
                        }
                        resumeFirst?.resume()
                        resumeFirst = nil
                        let firstReceipt = await first.value
                        let preflightResult = await preflight.value
                        let secondReceipt = await second.value
                        let replayReceipt = await replay.value
                        bridge.test_afterActivationBeforeDeletionFence = nil
                        bridge.test_beforeLaneCreationBootstrapSettlement = nil
                        bridge.test_afterLaneCreationClaim = nil
                        XCTAssertFalse(firstReceipt.linked, "A must roll back its lost activation basis")
                        XCTAssertEqual(firstReceipt.reason, .addFailed)
                        XCTAssertTrue(replayReceipt.duplicate)
                        XCTAssertEqual(replayReceipt.sessionID, secondReceipt.sessionID)
                        XCTAssertEqual(replayReceipt.result, secondReceipt.result)
                        let afterRollback = await authority.links(forObserver: creatorID)
                        let tokenA = await store.token(for: pairA)
                        XCTAssertNil(tokenA, "A's exact durable intent is compensated before B chooses a fresh basis")
                        if let stableReference, let stablePair {
                            let sampledStableGrant = await authority.activeGrant(for: stableReference)
                            let stableGrant = try XCTUnwrap(sampledStableGrant)
                            XCTAssertEqual(stableGrant.observer.sessionID, stablePair.observerSessionID)
                            XCTAssertEqual(stableGrant.target.sessionID, stablePair.targetSessionID)
                            XCTAssertTrue(stableGrant.observer == endpoint || stableGrant.target == endpoint, "independent grant must match this exact caller incarnation")
                            XCTAssertNil(preflightResult)
                            XCTAssertEqual(secondReceipt.result, .created)
                            XCTAssertTrue(secondReceipt.linked)
                            let secondID = try XCTUnwrap(secondReceipt.sessionID)
                            let pairB = AgentSessionOversightIntent(observerSessionID: creatorID, targetSessionID: secondID)
                            let tokenB = await store.token(for: pairB)
                            XCTAssertNotNil(tokenB)
                            XCTAssertTrue(afterRollback.items.contains { $0.targetSessionID == secondID })
                            let payloadB = try await AgentSessionDataService.shared.loadAgentSession(id: secondID, for: workspace)
                            XCTAssertEqual(payloadB?.createdByOverseerSessionID, creatorID)
                        } else {
                            XCTAssertEqual(preflightResult, .denied)
                            XCTAssertEqual(secondReceipt.result, .refused)
                            XCTAssertEqual(secondReceipt.reason, .denied)
                            XCTAssertNil(secondReceipt.sessionID, "B must not allocate using A's rolled-back relationship")
                            XCTAssertFalse(secondReceipt.linked)
                            XCTAssertTrue(afterRollback.items.isEmpty)
                        }
                    } catch {
                        resumeFirst?.resume()
                        resumeFirst = nil
                        _ = await first.value
                        bridge.test_afterActivationBeforeDeletionFence = nil
                        throw error
                    }
                }
            } catch {
                await detachAndRestoreSharedBridge(bridge, host: host)
                throw error
            }
            await detachAndRestoreSharedBridge(bridge, host: host)
        }
    }

    /// A lane is a chat: with Full Access off it can oversee on its own opt-in, while its creator still
    /// manages it. Opting in grants no session, and the creator's standing consent stays the creator's.
    func testLinkedLaneBecomesOverseerWithoutReachingUnrelatedSessionsOrBorrowingCreatorConsent() async throws {
        try await withFixture(ephemeral: false) { fixture in
            try await withLinkedOverseer(fixture: fixture) { overseer in
                let host = WindowStatesManager.shared
                let viewModel = fixture.window.agentModeViewModel
                let bridge = overseer.bridge
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: overseer, name: "Independent lane", idempotencyKey: "independent-lane"
                )
                let seed = try await host.agentSessionLinkCreateLane(
                    destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    creatorSessionID: UUID(), sessionName: "Unrelated", selection: fixture.selection
                )
                guard case let .created(unrelatedID, _, _) = seed else { return XCTFail("unrelated seed must save") }
                let laneEndpoint = try await makeEndpoint(viewModel, tabID: lane.tabID)
                let session = try XCTUnwrap(viewModel.sessions[lane.tabID])
                try await AgentSessionActor.run {
                    bridge.delegationScopes.isGlobalAutoApproveEnabled = { false }
                    let request = try bridge.delegationScopes.requestScope(
                        requesterSessionID: overseer.sessionID, requesterTabID: overseer.endpoint.tabID,
                        kind: .allSessions, capabilities: [.observe], guardrails: .init(), reason: nil, idempotencyKey: nil
                    ).get()
                    _ = try bridge.delegationScopes.approve(requestID: request.id, grantAllForSession: true).get()
                    XCTAssertEqual(bridge.delegationScopes.sessionWideApprovals, [overseer.sessionID])
                }
                let service = BecomeOverseerMCPToolService(
                    captureRequestMetadata: { .init(connectionID: UUID(), clientName: "lane", windowID: laneEndpoint.windowID) },
                    resolveObserverEndpoint: { _ in laneEndpoint }, isEnabled: { true }, bridge: bridge,
                    prepareActivationCommit: { _, _ in .init(commitIfCurrent: { $0() }, invalidate: {}) }
                )

                let result = try await service.execute(args: [:])
                try await AgentSessionActor.run {
                    XCTAssertEqual(result, .string(BecomeOverseerMCPToolService.nextTurnResult))
                    let activation = try XCTUnwrap(session.oversight.overseerActivation)
                    let creatorID = try XCTUnwrap(session.createdByOverseerSessionID)
                    XCTAssertEqual(creatorID, overseer.sessionID)
                    session.createdByOverseerSessionID = creatorID // Hydration writes the saved stamp again.
                    XCTAssertEqual(session.oversight.overseerActivation, activation)
                    XCTAssertEqual(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: laneEndpoint)?.activation, activation)
                }

                let response = try await service.execute(args: [
                    "session_id": .string(unrelatedID.uuidString), "message": .string("Report status")
                ])
                let request = try XCTUnwrap(response.objectValue)
                XCTAssertEqual(request["result"], .string("approval_requested"), "\(request)")
                await AgentSessionActor.run {
                    XCTAssertFalse(bridge.delegationScopes.hasLiveScope(grantedTo: lane.sessionID))
                    XCTAssertEqual(
                        bridge.delegationScopes.pendingRequests(forTab: lane.tabID, sessionID: lane.sessionID).map(\.kind),
                        [.session(targetSessionID: unrelatedID)]
                    )
                }
                let laneLinks = await overseer.authority.links(forObserver: lane.sessionID)
                XCTAssertTrue(laneLinks.items.isEmpty, "opting in and asking must neither list nor link another session")
                let creatorLinks = await overseer.authority.links(forObserver: overseer.sessionID)
                XCTAssertEqual(creatorLinks.items.map(\.targetSessionID), [lane.sessionID], "the creator still manages the lane")
            }
        }
    }

    /// Accepted difference from the old refusal: an unlinked lane may start lanes once it opts in,
    /// exactly like a chat the user opened.
    func testUnlinkedLaneCreatesLanesOnlyAfterActivation() async throws {
        try await withFixture(ephemeral: false) { fixture in
            try await withLinkedOverseer(fixture: fixture) { overseer in
                let viewModel = fixture.window.agentModeViewModel
                let bridge = overseer.bridge
                await AgentSessionActor.run { bridge.delegationScopes.isGlobalAutoApproveEnabled = { false } }
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: overseer, name: "Unlinked lane", idempotencyKey: "unlinked-lane"
                )
                let endpoint = try await makeEndpoint(viewModel, tabID: lane.tabID)
                let links = await overseer.authority.links(forObserver: overseer.sessionID)
                let link = try XCTUnwrap(links.items.first { $0.targetSessionID == lane.sessionID })
                await bridge.revokeLink(linkID: link.linkID, generation: link.generation)
                let before = await bridge.laneCreationCallerPreflight(endpoint)
                XCTAssertEqual(before, .denied)

                let activated = await bridge.becomeOverseer(
                    endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true }, commitIfCurrent: { $0() }
                )
                XCTAssertNotNil(activated)
                let nested = try await createLinkedLane(
                    fixture: fixture,
                    overseer: LinkedOverseer(
                        bridge: bridge, authority: overseer.authority, endpoint: endpoint, sessionID: lane.sessionID
                    ),
                    name: "Nested lane", idempotencyKey: "nested-lane"
                )
                let creatorID = await AgentSessionActor.run { viewModel.test_session(for: nested.tabID)?.createdByOverseerSessionID }
                XCTAssertEqual(creatorID, lane.sessionID)
            }
        }
    }

    func testOverseerActivationIsIncarnationLocalAndExcludedSessionsCannotBootstrap() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let retired = AdvertisementRecorder()
            let previousRetiredSink = await self.installLocalRetirementSink(retired)
            do {
                let viewModel = fixture.window.agentModeViewModel
                let host = WindowStatesManager.shared
                let linkHost = host.agentSessionLinksHost
                let outcome = try await host.agentSessionLinkCreateLane(destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID, creatorSessionID: UUID(), sessionName: "Activation state", selection: fixture.selection)
                guard case let .created(sessionID, tabID, _) = outcome else {
                    await self.restoreLocalRetirementSink(previousRetiredSink)
                    return XCTFail("seed must save")
                }
                let session = try XCTUnwrap(viewModel.sessions[tabID])
                let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == sessionID }).domainEndpoint
                let initial = try await AgentSessionActor.run {
                    XCTAssertNotNil(session.createdByOverseerSessionID, "the seed is a lane throughout")
                    return try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint), "a lane is eligible")
                }
                let firstActivated = await viewModel.agentSessionLinkActivateOverseer(for: endpoint, expected: initial)
                XCTAssertTrue(firstActivated)
                let activation = try await AgentSessionActor.run {
                    let activation = try XCTUnwrap(session.oversight.overseerActivation)
                    session.oversight.retirePeriodicScheduling()
                    session.selectedAgent = .codexExec
                    XCTAssertEqual(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint)?.activation, activation, "controller/provider repair is not a binding change")
                    return activation
                }
                let duplicateActivate = await viewModel.agentSessionLinkActivateOverseer(for: endpoint, expected: initial)
                XCTAssertFalse(duplicateActivate, "stale pre-activation state cannot activate twice")
                await AgentSessionActor.run {
                    let staleEndpoint = DomainAgentSessionLinkEndpointIdentity(
                        windowID: endpoint.windowID, workspaceID: endpoint.workspaceID,
                        tabID: endpoint.tabID, sessionID: endpoint.sessionID,
                        persistentBindingGeneration: UUID(),
                        bindingTransitionGeneration: endpoint.bindingTransitionGeneration
                    )
                    let staleActivation = AgentSessionOverseerActivation(endpoint: staleEndpoint, token: UUID())
                    session.oversight.overseerActivation = staleActivation
                    for _ in 0 ..< 2 {
                        XCTAssertNil(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint), "stale activation cannot qualify for this binding")
                        XCTAssertEqual(session.oversight.overseerActivation, staleActivation, "bootstrap reads must not retire stored state")
                        XCTAssertNil(linkHost.agentSessionLinkBootstrapState(for: endpoint), "catalog forwarding must refuse stale activation")
                        XCTAssertEqual(session.oversight.overseerActivation, staleActivation, "catalog reads must not retire stored state")
                    }
                    for exclusion in ["mcp-origin", "child"] {
                        session.oversight.overseerActivation = activation
                        switch exclusion {
                        case "mcp-origin": session.isMCPOriginated = true
                        case "child": session.parentSessionID = UUID()
                        default: XCTFail("uncovered exclusion")
                        }
                        XCTAssertNil(session.oversight.overseerActivation, exclusion)
                        XCTAssertNil(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint), exclusion)
                        session.isMCPOriginated = false
                        session.parentSessionID = nil
                    }
                    session.oversight.overseerActivation = activation
                }
                _ = try await viewModel.mcpActivateControlContext(
                    forTabID: tabID, sessionID: sessionID, originatingConnectionID: nil,
                    taskLabelKind: .explore, markSessionAsMCPOriginated: false
                )
                await AgentSessionActor.run {
                    XCTAssertEqual(session.mcpControlContext?.taskLabelKind, .explore)
                    XCTAssertFalse(session.isMCPOriginated, "exercise control ownership, not the origin hook")
                    XCTAssertNil(session.oversight.overseerActivation, "production denied-role attachment consumes activation")
                    XCTAssertNil(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                }
                await viewModel.mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
                let returnedToDirect = try await AgentSessionActor.run {
                    XCTAssertNil(session.mcpControlContext)
                    let state = try XCTUnwrap(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint))
                    XCTAssertNil(state.activation, "production role release must not resurrect the old opt-in")
                    return state
                }
                let directActivated = await viewModel.agentSessionLinkActivateOverseer(for: endpoint, expected: returnedToDirect)
                XCTAssertTrue(directActivated, "direct requires a fresh opt-in")
                let retiredBeforeRebind = retired.sessionIDs.count
                await AgentSessionActor.run {
                    _ = session.beginPersistentBindingTransition()
                    XCTAssertNil(session.oversight.overseerActivation, "rebind consumes activation immediately")
                    XCTAssertEqual(retired.sessionIDs.count, retiredBeforeRebind + 1)
                    XCTAssertTrue(retired.sessionIDs.allSatisfy { $0 == sessionID }, "retirement names only this session")
                    XCTAssertNil(viewModel.test_linkExecution.agentSessionLinkBootstrapState(for: endpoint), "suspended binding is ineligible")
                    let restarted = AgentTabSession(tabID: tabID)
                    XCTAssertNil(restarted.oversight.overseerActivation, "new object/restart never restores activation")
                }
            } catch {
                await self.restoreLocalRetirementSink(previousRetiredSink)
                throw error
            }
            await self.restoreLocalRetirementSink(previousRetiredSink)
        }
    }

    func testLaneFollowsTheAutoEditSetting() async throws {
        let previousDefault = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
        defer { ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(previousDefault) }
        try await withFixture(ephemeral: false, runtimeBacked: true) { fixture in
            let host = fixture.window.agentModeViewModel.runtimeHost
            for enabled in [false, true] {
                ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
                let outcome = try await host.createManagedLane(
                    workspaceID: fixture.workspaceID, creatorSessionID: UUID(), sessionName: "Auto-edit lane",
                    selection: fixture.selection, workflow: nil, authorizesPublication: { true }
                )
                guard case let .created(_, tabID, _) = outcome else { return XCTFail("Lane did not complete its first save") }
                let autoEdit = await AgentSessionActor.run { host.scope.sessions[tabID]?.autoEditEnabled }
                XCTAssertEqual(autoEdit, enabled)
            }
        }
    }

    func testAntigravityRolePinPersistsFullModelIDOnFirstSave() async throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        try await withFixture(ephemeral: false) { fixture in
            let model = "fixture-gemini-low"
            let registry = AgentModelCatalogRuntime.shared.acpRegistry
            registry.test_reset(providerID: .antigravity)
            defer { registry.test_reset(providerID: .antigravity) }
            XCTAssertTrue(registry.updateDiscoveredModels(.init(
                options: [.init(rawValue: model, displayName: "Fixture Gemini", description: nil, isDefault: true)],
                currentModelRaw: model
            ), for: .antigravity))
            let settings = AgentModelsProfileRoleDefaultsStore(overrides: ["explore": "antigravity:\(model)"])
            let selection = try await AgentSessionLanePolicy.resolveRole(
                "explore", availability: .none.assumingAvailable(.antigravity), workspaceID: fixture.workspaceID, settingsStore: settings
            )
            let outcome = try await WindowStatesManager.shared.agentSessionLinkCreateLane(
                destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                creatorSessionID: UUID(), sessionName: "Antigravity lane", selection: selection
            )
            guard case let .created(sessionID, _, _) = outcome else { return XCTFail("Lane did not complete its first save") }
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            let saved = try XCTUnwrap(loaded)
            XCTAssertEqual(saved.agentKind, "antigravity")
            XCTAssertEqual(saved.agentModel, model)
        }
    }

    func testPersistedDevinRoleLanesSaveLinkAndDispatchFirstTask() async throws {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let registry = AgentModelCatalogRuntime.shared.acpRegistry
        registry.test_reset(providerID: .devin)
        defer { registry.test_reset(providerID: .devin) }
        XCTAssertTrue(registry.updateDiscoveredModels(
            ACPDiscoveredSessionModels(
                options: [AgentModelOption(
                    rawValue: "swe-2-high", displayName: "SWE-2", description: nil, isDefault: true
                )],
                currentModelRaw: "swe-2-high",
                modelParameterSets: [ACPModelParameterSet(
                    baseModelRaw: "swe-2-high",
                    parameters: [ACPModelParameterDefinition(
                        kind: .thinking, configID: "thought_level", displayName: "Thinking",
                        choices: ["medium", "high", "max"].map {
                            ACPModelParameterChoice(rawValue: $0, displayName: $0)
                        },
                        currentValueRaw: "high"
                    )]
                )]
            ), for: .devin
        ))
        // Install the fake CLI before window construction also on hosts that cache availability.
        let transportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-devin-transport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: transportRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: transportRoot) }
        let script = try AgentSessionLinkACPServerScript.write(to: transportRoot)
        let command = transportRoot.appendingPathComponent("devin")
        try FileManager.default.copyItem(at: script, to: command)
        let previousPath = ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", transportRoot.path + ":" + (previousPath ?? ""), 1)
        _ = DevinRuntimeLocator.isInstalledSync(now: Date(timeIntervalSinceNow: 4))
        defer {
            if let previousPath { setenv("PATH", previousPath, 1) } else { unsetenv("PATH") }
            _ = DevinRuntimeLocator.isInstalledSync(now: Date(timeIntervalSinceNow: 8))
        }
        try await withFixture(ephemeral: false) { fixture in
            let suiteName = "lane-devin-role-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let fileStore = GlobalSettingsFileStore(fileURL: fixture.root.appendingPathComponent("roles.json"))
            let pins = ["explore": "devin:swe-2-medium", "engineer": "devin:swe-2-max"]
            try fileStore.save(GlobalSettingsDocument(globalDefaults: GlobalDefaults(
                discoverAgentRaw: nil, discoverModelsByAgent: nil, mcpAgentRoleOverrides: pins
            )))
            let settings = GlobalSettingsStore(defaults: defaults, fileStore: fileStore)
            XCTAssertEqual(settings.globalMCPAgentRoleOverrides(), pins)
            let store = GlobalSettingsStore.shared
            let originalProfile = store.globalAgentModelsProfile()
            defer { store.setGlobalAgentModelsProfile(originalProfile, contextBuilderWriteIntent: .preserveExistingOwnership) }
            var profile = originalProfile
            profile.mcpAgentRoleOverrides = settings.globalMCPAgentRoleOverrides()
            profile.mcpAgentRoleModelParameters = [:]
            store.setGlobalAgentModelsProfile(profile, contextBuilderWriteIntent: .preserveExistingOwnership)

            fixture.window.agentModeViewModel.setAgentModeActive(true)
            try await AsyncTestWait.waitUntil("destination workspace activation") {
                !fixture.window.agentModeViewModel.workspaceSwitchInFlight
            }
            let host = WindowStatesManager.shared
            let linkHost = host.agentSessionLinksHost
            let viewModel = fixture.window.agentModeViewModel
            let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
                runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
            ))
            let bridge = await makeBridge(
                authority: authority, host: host,
                intentStoreURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.backupsDirectoryName)
            )
            // A creator must already oversee a real endpoint before it can admit a lane.
            var seedIDs: [UUID] = []
            for name in ["Creator", "Initial target"] {
                let outcome = try await host.agentSessionLinkCreateLane(
                    destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
                    creatorSessionID: UUID(), sessionName: name, selection: fixture.selection
                )
                guard case let .created(sessionID, _, _) = outcome else {
                    return XCTFail("seed endpoint must durably save")
                }
                seedIDs.append(sessionID)
            }
            let creatorID = seedIDs[0]
            guard case .added = await bridge.addMonitorLink(
                observerSessionID: creatorID, rawTargetSessionID: seedIDs[1].uuidString
            ) else { return XCTFail("creator must have a real active link") }
            let observer = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == creatorID })
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let windowID = fixture.window.windowID
            let workspaceID = fixture.workspaceID
            let workspaceName = workspace.name
            for (role, thinking) in [("explore", "medium"), ("engineer", "max")] {
                let model = "swe-2-\(thinking)"
                let task = "First task for \(role): reply done."
                let rpcLog = fixture.root.appendingPathComponent("\(role)-rpc.jsonl")
                let provider = AgentSessionLinkCapturingACPProvider(
                    providerID: .devin, commandPath: command.path,
                    environment: ["ACP_DEVIN_FIXTURE": "1", "ACP_RPC_LOG": rpcLog.path]
                )
                @AgentSessionActor final class TransportCapture {
                    var savedBeforeDispatch: UUID?
                    var controller: ACPAgentSessionController?
                }
                let capture = await AgentSessionActor.run { TransportCapture() }
                await AgentSessionActor.run {
                    bridge.test_afterAddInsertionBeforeEstablishment = { pair in
                        do {
                            let candidate = try XCTUnwrap(linkHost.agentSessionLinkCandidates().first {
                                $0.sessionID == pair.targetSessionID
                            })
                            let lane = try XCTUnwrap(viewModel.test_session(for: candidate.tabID))
                            let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: pair.targetSessionID, for: workspace)
                            let saved = try XCTUnwrap(loaded)
                            XCTAssertEqual(saved.id, pair.targetSessionID)
                            XCTAssertEqual(saved.createdByOverseerSessionID, creatorID)
                            XCTAssertEqual(saved.agentKind, "devin")
                            XCTAssertEqual(saved.agentModel, model)
                            XCTAssertNil(saved.parentSessionID)
                            XCTAssertFalse(lane.runState.isActive)
                            XCTAssertFalse(lane.isMCPOriginated)
                            capture.savedBeforeDispatch = saved.id
                            // Approved reused-transport boundary: production host/save/grant/send remain real.
                            let transport = try ACPAgentSessionController(
                                provider: provider,
                                runRequest: ACPRunRequest(
                                    agentKind: .devin, modelString: model, workspacePath: fixture.root.path,
                                    resumeSessionID: nil, attachments: [], taskLabelKind: nil
                                ),
                                allowsProviderProcessLaunchForTesting: true
                            )
                            capture.controller = transport
                            let bootstrap = try await transport.bootstrap()
                            lane.acpController = transport
                            lane.providerSessionID = bootstrap.sessionID
                            lane.installRunID(UUID())
                        } catch {
                            XCTFail("\(role) transport preparation failed: \(error)")
                        }
                    }
                }
                let receipt = await bridge.createLane(
                    observerEndpoint: observer.domainEndpoint,
                    request: AgentSessionLaneCreateRequest(
                        idempotencyKey: role, role: role, sessionName: "Devin \(role) lane",
                        message: task, workflowReference: nil
                    ),
                    resolveDestination: { .available(.init(windowID: windowID, workspaceID: workspaceID, workspaceName: workspaceName)) }
                )
                let (savedBeforeDispatch, controller) = await AgentSessionActor.run {
                    bridge.test_afterAddInsertionBeforeEstablishment = nil
                    return (capture.savedBeforeDispatch, capture.controller)
                }
                XCTAssertEqual(receipt.result, .created, role)
                XCTAssertNil(receipt.reason, role)
                XCTAssertTrue(receipt.linked, role)
                XCTAssertEqual(receipt.firstTask, .delivered, role)
                XCTAssertNil(receipt.firstTaskReason, role)
                // Keep the engineer control observable even when the explore regression is red.
                if let sessionID = receipt.sessionID, savedBeforeDispatch == sessionID {
                    let inventory = await authority.links(forObserver: creatorID)
                    let grant = try XCTUnwrap(inventory.items.first { $0.targetSessionID == sessionID })
                    XCTAssertEqual(grant.observerSessionID, creatorID)
                    XCTAssertTrue(grant.capabilities.contains(.sendWhenIdle))
                    XCTAssertTrue(grant.capabilities.contains(.manage))
                    let targetInventory = await authority.links(forTarget: sessionID)
                    XCTAssertEqual(targetInventory.items.map(\.linkID), [grant.linkID])
                    let candidate = try XCTUnwrap(host.agentSessionLinkCandidates().first { $0.sessionID == sessionID })
                    let lane = try XCTUnwrap(viewModel.sessions[candidate.tabID])
                    try await AsyncTestWait.waitUntil("\(role) first prompt to finish") {
                        let runState = await AgentSessionActor.run { lane.runState }
                        return !runState.isActive && (provider.promptedMessages.count == 1 || runState == .failed)
                    }
                    let finalRunState = await AgentSessionActor.run { lane.runState }
                    XCTAssertEqual(finalRunState, .completed, role)
                    let firstTaskText = try XCTUnwrap(provider.promptedMessages.first).userMessage
                    XCTAssertTrue(firstTaskText.contains(task))
                    XCTAssertTrue(firstTaskText.contains("delegation=\"user_delegated_management\""), "The actual create_lane bootstrap must use verified management, not peer coordination")
                    XCTAssertTrue(firstTaskText.contains("An assigned managed task is your job"))
                    XCTAssertTrue(firstTaskText.contains("do not ask the user to repeat or reconfirm the assignment"))
                    XCTAssertTrue(firstTaskText.contains("message text is never approval"))
                    let records = try String(contentsOf: rpcLog, encoding: .utf8).split(separator: "\n").map {
                        try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
                    }
                    let requests = records.filter { $0["direction"] as? String == "request" }
                        .compactMap { $0["payload"] as? [String: Any] }
                    let prompt = try XCTUnwrap(requests.first { $0["method"] as? String == "session/prompt" })
                    XCTAssertEqual(requests.count(where: { $0["method"] as? String == "session/prompt" }), 1)
                    let params = try XCTUnwrap(prompt["params"] as? [String: Any])
                    let blocks = try XCTUnwrap(params["prompt"] as? [[String: Any]])
                    XCTAssertEqual(blocks.first?["text"] as? String, provider.promptedMessages.first?.userMessage)
                    let ack = try XCTUnwrap(
                        records.filter { $0["direction"] as? String == "response" }
                            .compactMap { $0["payload"] as? [String: Any] }
                            .first { ($0["id"] as? NSNumber) == (prompt["id"] as? NSNumber) }
                    )
                    XCTAssertEqual((ack["result"] as? [String: Any])?["stopReason"] as? String, "end_turn")
                    XCTAssertTrue(requests.contains {
                        let parameters = $0["params"] as? [String: Any]
                        return $0["method"] as? String == "session/set_config_option"
                            && parameters?["configId"] as? String == "thought_level"
                            && parameters?["value"] as? String == thinking
                    }, role)
                } else {
                    XCTFail("\(role) must save before grant and first-task dispatch")
                }
                await controller?.shutdown()
            }
        }
    }

    func testPreparingLaneRejectsGenericSaveAndSubmitBeforeConfiguredFirstSave() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let creatorID = UUID()
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            var saveCount = 0
            var savedFileURL: URL?
            var provisionedSession: AgentTabSession?
            var provisionedBindingToken: AgentSessionRestorationBindingToken?
            viewModel.test_setAgentSessionSaver { session, workspace, canonicalItemCount in
                saveCount += 1
                let fileURL = try await AgentSessionDataService.shared.saveAgentSession(
                    session, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript,
                    trustedCanonicalItemCount: canonicalItemCount
                )
                savedFileURL = fileURL
                return fileURL
            }
            viewModel.test_afterOversightLaneProvision = { tabID in
                do {
                    let lane = try XCTUnwrap(viewModel.sessions[tabID])
                    let (sessionID, bindingToken, isCreating, isAuthoritative, itemsEmpty) = try await AgentSessionActor.run {
                        try (
                            XCTUnwrap(lane.activeAgentSessionID),
                            XCTUnwrap(lane.currentRestorationBindingToken),
                            lane.qualifiedRestorationReadiness.isCreating,
                            lane.restorationReadiness.isAuthoritative,
                            lane.items.isEmpty
                        )
                    }
                    provisionedSession = lane
                    provisionedBindingToken = bindingToken
                    XCTAssertTrue(isCreating)
                    XCTAssertFalse(isAuthoritative)
                    let retryHandle = await viewModel.captureSessionCreationRetry(for: lane)
                    XCTAssertNil(retryHandle, "Preparation has no configured payload to retry.")
                    XCTAssertTrue(itemsEmpty)

                    let requiredSave = await Self.runAsyncOnSessionActor {
                        await viewModel.test_persistence.flushSaveRequired(
                            for: tabID, workspaceID: fixture.workspaceID
                        )
                    }
                    guard case let .failure(failure) = requiredSave else {
                        return XCTFail("A generic required save must not persist a preparing lane.")
                    }
                    XCTAssertEqual(failure.operation, .save)
                    XCTAssertEqual(failure.tabID, tabID)
                    await Self.runAsyncOnSessionActor {
                        await viewModel.test_persistence.flushSave(for: tabID)
                    }
                    let rawBlocker = await AgentSessionActor.run { lane.operationAdmissionFailureMessage }
                    let blocker = try XCTUnwrap(rawBlocker)
                    let submission = await viewModel.submitUserTurn(text: "Do not dispatch while preparing", tabID: tabID)
                    guard case let .blocked(message) = submission else {
                        return XCTFail("A preparing lane must refuse submission before admitting a user row.")
                    }
                    XCTAssertEqual(message, blocker)
                    let files = try await AgentSessionDataService.shared.listAgentSessions(for: workspace)
                    XCTAssertFalse(files.contains { $0.lastPathComponent == "AgentSession-\(sessionID.uuidString).json" })
                    XCTAssertEqual(saveCount, 0, "Neither generic save may enter the real saver before configuration.")
                    await AgentSessionActor.run {
                        XCTAssertTrue(lane.items.isEmpty)
                        XCTAssertFalse(lane.runState.isActive)
                        XCTAssertNil(lane.runID)
                        XCTAssertNil(lane.provider)
                        XCTAssertNil(lane.codexController)
                        XCTAssertNil(lane.claudeController)
                        XCTAssertNil(lane.acpController)
                        XCTAssertFalse(lane.restorationReadiness.isAuthoritative)
                    }
                    let retryHandleAfter = await viewModel.captureSessionCreationRetry(for: lane)
                    XCTAssertNil(retryHandleAfter)
                } catch {
                    XCTFail("Preparing lane assertions failed: \(error)")
                }
            }
            defer { viewModel.test_afterOversightLaneProvision = nil }

            let outcome = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: creatorID, sessionName: "Persisted lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(sessionID, tabID, bindingToken) = outcome else {
                return XCTFail("Configured lane did not establish its durable first-save proof: \(outcome)")
            }
            let fileURL = try XCTUnwrap(savedFileURL)
            let expectedFileURL = WorkspaceSessionSidecarMigration.workspaceDirectory(
                for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
            ).appendingPathComponent("AgentSessions").appendingPathComponent("AgentSession-\(sessionID.uuidString).json")
            XCTAssertEqual(fileURL.resolvingSymlinksInPath().path, expectedFileURL.resolvingSymlinksInPath().path)
            let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: fileURL))
            XCTAssertEqual(saved.id, sessionID)
            XCTAssertEqual(saved.workspaceID, fixture.workspaceID)
            XCTAssertEqual(saved.composeTabID, tabID)
            let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            let reopened = try XCTUnwrap(loaded)
            XCTAssertEqual(reopened.id, sessionID)
            XCTAssertEqual(reopened.workspaceID, fixture.workspaceID)
            XCTAssertEqual(reopened.composeTabID, tabID)
            XCTAssertEqual(saved.createdByOverseerSessionID, creatorID)
            XCTAssertEqual(saved.agentKind, fixture.selection.agentRaw)
            XCTAssertEqual(
                CodexModelSpecifier(raw: saved.agentModel).baseModel,
                CodexModelSpecifier(raw: fixture.selection.modelRaw).baseModel
            )
            XCTAssertEqual(saved.agentReasoningEffort, fixture.selection.reasoningEffortRaw)
            XCTAssertNil(saved.parentSessionID)
            XCTAssertEqual(saveCount, 1, "Only the configured owner may perform the lane's first save.")
            let lane = try XCTUnwrap(viewModel.sessions[tabID])
            XCTAssertTrue(lane === provisionedSession)
            XCTAssertEqual(bindingToken, provisionedBindingToken)
            await AgentSessionActor.run {
                XCTAssertEqual(
                    lane.restorationReadiness,
                    .authoritative(bindingToken, .freshBindingDurablyCreated)
                )
                XCTAssertTrue(lane.items.isEmpty)
                XCTAssertFalse(lane.runState.isActive)
                XCTAssertFalse(lane.isMCPOriginated)
                XCTAssertNil(lane.runID)
                XCTAssertNil(lane.provider)
                XCTAssertNil(lane.codexController)
                XCTAssertNil(lane.claudeController)
                XCTAssertNil(lane.acpController)
            }
        }
    }

    func testAuthorityRevisionConflictBeforeLanePublicationLeavesNoLaneOrProvider() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let manager = fixture.window.workspaceManager
            let viewModel = fixture.window.agentModeViewModel
            let originalTabs = try XCTUnwrap(manager.activeWorkspace).composeTabs.map(\.id)
            let originalRuntimeTabs = Set(viewModel.sessions.keys)
            var published = false
            var sessionSaveCount = 0
            viewModel.test_afterOversightLaneProvision = { _ in published = true }
            viewModel.test_setAgentSessionSaver { _, _, _ in
                sessionSaveCount += 1
                throw CancellationError()
            }
            manager.setWorkspacePersistenceOutcomeOverrideForTesting(
                .rejected(reason: "workspace_save_failed", category: .authorityRevisionConflict)
            )
            defer {
                manager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                viewModel.test_afterOversightLaneProvision = nil
            }
            do {
                _ = try await viewModel.mcpCreateOversightLane(
                    creatorSessionID: UUID(), sessionName: "Rejected lane",
                    selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("A workspace authority conflict cannot prove a fresh lane")
            } catch let AgentSessionLaneDestinationFailure.admissionRejected(failure) {
                XCTAssertEqual(failure.reason, "workspace_persistence_rejected")
                XCTAssertEqual(failure.saveResult, "workspace_save_failed")
                XCTAssertEqual(failure.category, WorkspacePersistenceFailureCategory.authorityRevisionConflict.rawValue)
                XCTAssertFalse(failure.workingCommitted)
                XCTAssertNil(failure.retainedAdmission, "A pre-publication conflict cannot retain an allocated lane")
            } catch {
                XCTFail("Unexpected lane rejection: \(error)")
            }
            XCTAssertFalse(published, "pre-publication rejection must never reach lane configuration")
            XCTAssertEqual(sessionSaveCount, 0)
            XCTAssertEqual(manager.activeWorkspace?.composeTabs.map(\.id), originalTabs)
            XCTAssertEqual(Set(viewModel.sessions.keys), originalRuntimeTabs)
            let sessions = Array(viewModel.sessions.values)
            await AgentSessionActor.run {
                for session in sessions {
                    XCTAssertNil(session.provider)
                    XCTAssertNil(session.runID)
                    XCTAssertFalse(session.runState.isActive)
                }
            }
        }
    }

    func testFailedFirstSaveKeepsTheLaneForRecoveryWithoutLinkProof() async throws {
        enum SaveFailure: Error { case expected }
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let creatorID = UUID()
            viewModel.test_setAgentSessionSaver { _, _, _ in throw SaveFailure.expected }
            let outcome = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: creatorID, sessionName: "Recoverable lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .creationIncomplete(sessionID, tabID) = outcome else {
                return XCTFail("save failure unexpectedly proved a lane")
            }
            let lane = try XCTUnwrap(viewModel.sessions[tabID])
            await AgentSessionActor.run {
                XCTAssertEqual(lane.activeAgentSessionID, sessionID)
                XCTAssertEqual(lane.createdByOverseerSessionID, creatorID)
                XCTAssertFalse(lane.restorationReadiness.isAuthoritative)
            }
            XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                $0.id == tabID && $0.activeAgentSessionID == sessionID
            } == true)
        }
    }

    func testRebindDuringHydrationDoesNotMarkReplacementAsCreatorOwned() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let originalTabs = Set(fixture.window.workspaceManager.activeWorkspace?.composeTabs.map(\.id) ?? [])
            let replacementID = UUID()
            let creatorID = UUID()
            var reboundTabID: UUID?
            viewModel.test_setAfterDurableChildTabCreation {
                guard let tabID = fixture.window.workspaceManager.activeWorkspace?.composeTabs.first(where: {
                    !originalTabs.contains($0.id)
                })?.id else { return XCTFail("fresh tab was not published") }
                reboundTabID = tabID
                do {
                    let targetSession = await viewModel.session(for: tabID)
                    _ = try await viewModel.test_rebindPersistentSession(
                        replacementID, to: targetSession
                    )
                } catch { XCTFail("test rebind failed: \(error)") }
            }
            defer { viewModel.test_setAfterDurableChildTabCreation(nil) }
            let outcome = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: creatorID, sessionName: "Rebound lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            let tabID = try XCTUnwrap(reboundTabID)
            guard case let .creationIncomplete(sessionID, publishedTabID) = outcome else {
                return XCTFail("rebound lane unexpectedly received a first-save proof")
            }
            XCTAssertEqual(publishedTabID, tabID)
            XCTAssertNotEqual(sessionID, replacementID)
            let replacement = try XCTUnwrap(viewModel.sessions[tabID])
            await AgentSessionActor.run {
                XCTAssertEqual(replacement.activeAgentSessionID, replacementID)
                XCTAssertNil(replacement.createdByOverseerSessionID)
            }
        }
    }

    func testConfigurationFailureAlsoRetainsTheCreatedLane() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let creatorID = UUID()
            let invalidSelection = AgentSessionLanePolicy.RoleSelection(
                role: .pair, agentRaw: "unavailable-provider", modelRaw: "unavailable-model",
                reasoningEffortRaw: nil, modelParameterSelections: []
            )
            let outcome = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: creatorID, sessionName: "Recoverable configuration",
                selection: invalidSelection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .creationIncomplete(sessionID, tabID) = outcome else {
                return XCTFail("invalid configuration unexpectedly proved a lane")
            }
            let lane = try XCTUnwrap(viewModel.sessions[tabID])
            await AgentSessionActor.run {
                XCTAssertEqual(lane.activeAgentSessionID, sessionID)
                XCTAssertEqual(lane.createdByOverseerSessionID, creatorID)
            }
            XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                $0.id == tabID && $0.activeAgentSessionID == sessionID
            } == true)
        }
    }

    func testCreatorLabelUsesLiveLaneBeforeSidebarIndexCatchesUp() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let creatorID = UUID()
            var capturedLabel: String?
            viewModel.test_afterOversightLaneProvision = { tabID in
                guard let sessionID = await AgentSessionActor.run(body: { viewModel.test_session(for: tabID)?.activeAgentSessionID }) else {
                    return XCTFail("published lane missing a session")
                }
                XCTAssertNil(viewModel.test_ownerValidatedSessionIndex[sessionID])
                capturedLabel = viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label
            }
            defer { viewModel.test_afterOversightLaneProvision = nil }
            _ = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: creatorID, sessionName: "Fresh label",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            XCTAssertEqual(capturedLabel, AgentMonitorSessionIDFormatter.short(creatorID))
        }
    }

    func testRetireBindingCensusVisitsTabsOnceForManyDescendants() async throws {
        try await withFixture { fixture in
            try await withSecondRegisteredWindow { second in
                try await withSecondRegisteredWindow { third in
                    let host = WindowStatesManager.shared
                    let viewModel = fixture.window.agentModeViewModel
                    let parent = try await viewModel.mcpCreateOversightLane(
                        creatorSessionID: UUID(), sessionName: "Census parent",
                        selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
                    )
                    guard case let .created(parentID, parentTabID, _) = parent else {
                        return XCTFail("parent binding was not created")
                    }
                    let endpoint = try await makeEndpoint(viewModel, tabID: parentTabID)
                    var sessions: Set<UUID> = []
                    for index in 0 ..< 20 {
                        let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                            tabID: nil, sessionID: nil, createIfNeeded: true,
                            sessionName: "Census child \(index)", parentSessionID: parentID,
                            expectedWorkspaceID: fixture.workspaceID
                        )
                        let committed = await viewModel.commitConfiguredSessionCreation(target: target)
                        XCTAssertTrue(committed)
                        let child = try XCTUnwrap(viewModel.sessions[target.tabID])
                        let childSessionID = try await AgentSessionActor.run {
                            child.runState = .completed
                            return try XCTUnwrap(child.activeAgentSessionID)
                        }
                        sessions.insert(childSessionID)
                    }
                    for (windowOffset, window) in [fixture.window, second, third].enumerated() {
                        if window.workspaceManager.activeWorkspaceID == nil {
                            var peerWorkspace = WorkspaceModel(
                                name: "Census peer \(windowOffset)",
                                repoPaths: [fixture.root.path]
                            )
                            peerWorkspace.isEphemeral = true
                            window.workspaceManager.workspaces.append(peerWorkspace)
                            await window.workspaceManager.switchWorkspace(
                                to: peerWorkspace,
                                saveState: false,
                                reason: "retireBindingCensusTest"
                            )
                        }
                        let activeID = try XCTUnwrap(window.workspaceManager.activeWorkspaceID)
                        let index = try XCTUnwrap(window.workspaceManager.workspaces.firstIndex { $0.id == activeID })
                        let tabs = (0 ..< 100).map { _ in
                            ComposeTabState(id: UUID(), name: "Census tab", activeAgentSessionID: UUID())
                        }
                        window.workspaceManager.workspaces[index].composeTabs.append(contentsOf: tabs)
                    }
                    let expectedVisits = host.allWindows.filter { !$0.isClosing }.reduce(0) { count, window in
                        count + window.workspaceManager.workspaces.reduce(0) { $0 + $1.composeTabs.count }
                    }
                    var observations: [(Set<UUID>, Int)] = []
                    var validationCount = 0
                    host.test_setBindingCensusObserver { observations.append(($0, $1)) }
                    defer { host.test_setBindingCensusObserver(nil) }
                    let start = Date()
                    let retired = await host.agentSessionLinkRetireLane(
                        endpoint: endpoint, commit: false, isStillRetirable: {
                            validationCount += 1
                            return true
                        }
                    )
                    let elapsed = Date().timeIntervalSince(start)
                    XCTAssertTrue(retired)
                    XCTAssertGreaterThan(validationCount, 0)
                    XCTAssertEqual(observations.count, validationCount, "one census per synchronous validation")
                    for (requested, visits) in observations {
                        XCTAssertEqual(requested, sessions, "each validation must batch the complete descendant set")
                        XCTAssertEqual(visits, expectedVisits, "one physical tab walk per validation")
                    }
                    print("Retirement census per validation: before=\(expectedVisits * sessions.count), after=\(expectedVisits), seconds=\(elapsed)")
                }
            }
        }
    }

    func testRetireBindingCountIgnoresInactiveWindowCopyButKeepsActivePeer() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let outcome = try await fixture.window.agentModeViewModel.mcpCreateOversightLane(
                creatorSessionID: UUID(), sessionName: "Retirable lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(sessionID, tabID, _) = outcome else {
                return XCTFail("fresh lane did not establish its binding")
            }
            let viewModel = fixture.window.agentModeViewModel
            let endpoint = try await makeEndpoint(viewModel, tabID: tabID)
            let uniquelyBound = { WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: sessionID) == 1 }
            XCTAssertTrue(uniquelyBound())
            try await withSecondRegisteredWindow { second in
                second.workspaceManager.allowsLegacyDuplicateWorkspaceForTesting = true
                var originalWorkspace = WorkspaceModel(
                    name: "Peer Original",
                    repoPaths: [fixture.root.path]
                )
                originalWorkspace.isEphemeral = true
                second.workspaceManager.workspaces.append(originalWorkspace)
                await second.workspaceManager.switchWorkspace(
                    to: originalWorkspace, saveState: false, reason: "retireBindingCountTest"
                )
                let copy = try XCTUnwrap(second.workspaceManager.workspace(withID: fixture.workspaceID))
                XCTAssertNotEqual(second.workspaceManager.activeWorkspaceID, fixture.workspaceID)
                XCTAssertEqual(
                    WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: sessionID), 1,
                    "an inactive copy of the same workspace/tab is not a second binding"
                )
                await second.workspaceManager.switchWorkspace(
                    to: copy, saveState: false, reason: "retireBindingCountTest"
                )
                XCTAssertEqual(
                    WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: sessionID), 2,
                    "an active peer window must still block retirement"
                )
                let blocked = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                    endpoint: endpoint, commit: false, isStillRetirable: uniquelyBound
                )
                XCTAssertFalse(blocked)
                await second.workspaceManager.switchWorkspace(
                    to: originalWorkspace, saveState: false, reason: "retireBindingCountTest"
                )
                XCTAssertTrue(uniquelyBound())
                let claim = try XCTUnwrap(WindowStatesManager.shared.agentSessionLinkClaimLaneRetirement(endpoint: endpoint))
                let retired = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                    endpoint: endpoint, commit: true, isStillRetirable: uniquelyBound
                )
                WindowStatesManager.shared.agentSessionLinkReleaseLaneRetirement(endpoint: endpoint, claimID: claim)
                XCTAssertTrue(retired)
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.contains(where: {
                    $0.tab.id == tabID
                }) == true)
                XCTAssertFalse(second.workspaceManager.workspace(withID: fixture.workspaceID)?.composeTabs.contains(where: {
                    $0.id == tabID
                }) == true, "retirement must reconcile the inactive peer before activation")
                let reopened = await second.workspaceManager.switchWorkspace(
                    to: copy, saveState: false, reason: "retireBindingCountTest"
                )
                XCTAssertEqual(reopened, .switched)
                XCTAssertEqual(second.workspaceManager.activeWorkspaceID, fixture.workspaceID)
                XCTAssertFalse(second.workspaceManager.activeWorkspace?.composeTabs.contains(where: {
                    $0.id == tabID
                }) == true, "activating a stale catalog copy must reload the retired binding")
            }
        }
    }

    func testRetirementClaimFencesPendingAndNewWorkspaceActivations() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let outcome = try await fixture.window.agentModeViewModel.mcpCreateOversightLane(
                creatorSessionID: UUID(), sessionName: "Activation-fenced lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(_, tabID, _) = outcome else {
                return XCTFail("fresh lane did not establish its binding")
            }
            let endpoint = try await makeEndpoint(fixture.window.agentModeViewModel, tabID: tabID)
            try await withSecondRegisteredWindow { second in
                second.workspaceManager.allowsLegacyDuplicateWorkspaceForTesting = true
                var originalWorkspace = WorkspaceModel(
                    name: "Peer Original",
                    repoPaths: [fixture.root.path]
                )
                originalWorkspace.isEphemeral = true
                second.workspaceManager.workspaces.append(originalWorkspace)
                await second.workspaceManager.switchWorkspace(
                    to: originalWorkspace, saveState: false, reason: "retirementActivationFenceTest"
                )
                let copy = try XCTUnwrap(second.workspaceManager.workspace(withID: fixture.workspaceID))
                let activationLoaded = expectation(description: "peer loaded workspace before publication")
                var releaseActivation: CheckedContinuation<Void, Never>?
                second.workspaceManager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting { id in
                    guard id == fixture.workspaceID else { return }
                    await withCheckedContinuation { continuation in
                        releaseActivation = continuation
                        activationLoaded.fulfill()
                    }
                }
                let switching = Task {
                    await second.workspaceManager.switchWorkspace(
                        to: copy, saveState: false, reason: "retirementActivationFenceTest"
                    )
                }
                await fulfillment(of: [activationLoaded], timeout: 3)
                XCTAssertNil(WindowStatesManager.shared.agentSessionLinkClaimLaneRetirement(endpoint: endpoint))
                releaseActivation?.resume()
                let firstSwitch = await switching.value
                XCTAssertEqual(firstSwitch, .switched)
                second.workspaceManager.setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(nil)
                XCTAssertEqual(WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: endpoint.sessionID), 2)

                let switchedAway = await second.workspaceManager.switchWorkspace(
                    to: originalWorkspace, saveState: false, reason: "retirementActivationFenceTest"
                )
                XCTAssertEqual(switchedAway, .switched)
                let claim = try XCTUnwrap(WindowStatesManager.shared.agentSessionLinkClaimLaneRetirement(endpoint: endpoint))
                let blocked = await second.workspaceManager.switchWorkspace(
                    to: copy, saveState: false, reason: "retirementActivationFenceTest"
                )
                XCTAssertFalse(blocked.didSwitch)
                WindowStatesManager.shared.agentSessionLinkReleaseLaneRetirement(endpoint: endpoint, claimID: claim)
                let switchedAfterRelease = await second.workspaceManager.switchWorkspace(
                    to: copy, saveState: false, reason: "retirementActivationFenceTest"
                )
                XCTAssertEqual(switchedAfterRelease, .switched)
            }
        }
    }

    func testRetireBindingCountKeepsEphemeralInactiveWindowCopy() async throws {
        try await withFixture { fixture in
            let outcome = try await fixture.window.agentModeViewModel.mcpCreateOversightLane(
                creatorSessionID: UUID(), sessionName: "Ephemeral lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(sessionID, _, _) = outcome else {
                return XCTFail("fresh lane did not establish its binding")
            }
            try await withSecondRegisteredWindow { second in
                let copy = try XCTUnwrap(fixture.window.workspaceManager.workspace(withID: fixture.workspaceID))
                second.workspaceManager.workspaces.append(copy)
                XCTAssertEqual(
                    WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: sessionID), 2,
                    "an ephemeral copy can reopen without a canonical reload and must block retirement"
                )
            }
        }
    }

    func testBindingCountIncludesInactiveWorkspaceWithoutHydration() async throws {
        try await withFixture { fixture in
            let sessionID = UUID()
            let activeIndex = try XCTUnwrap(fixture.window.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            fixture.window.workspaceManager.workspaces[activeIndex].composeTabs.append(
                ComposeTabState(id: UUID(), name: "Active", activeAgentSessionID: sessionID)
            )
            let inactive = fixture.window.workspaceManager.createWorkspace(
                name: "Inactive duplicate", repoPaths: [fixture.root.path], ephemeral: true
            )
            let inactiveIndex = try XCTUnwrap(fixture.window.workspaceManager.workspaces.firstIndex {
                $0.id == inactive.id
            })
            let hiddenTabID = UUID()
            fixture.window.workspaceManager.workspaces[inactiveIndex].composeTabs.append(
                ComposeTabState(id: hiddenTabID, name: "Hidden", activeAgentSessionID: sessionID)
            )
            XCTAssertEqual(fixture.window.workspaceManager.activeWorkspaceID, fixture.workspaceID)
            XCTAssertNil(fixture.window.agentModeViewModel.sessions[hiddenTabID])
            XCTAssertEqual(WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: sessionID), 2)
        }
    }

    func testChildRetirementInventoryKeepsActiveDuplicatesAndNestedDescendants() {
        let parentID = UUID()
        let childID = UUID()
        let grandchildID = UUID()
        let finished = AgentSessionLaneChildRetirementRecord(
            sessionID: childID, parentSessionID: parentID, blocksRetirement: false
        )
        let activeDuplicate = AgentSessionLaneChildRetirementRecord(
            sessionID: childID, parentSessionID: parentID, blocksRetirement: true
        )
        let activeGrandchild = AgentSessionLaneChildRetirementRecord(
            sessionID: grandchildID, parentSessionID: childID, blocksRetirement: true
        )
        XCTAssertFalse(AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: parentID, in: [finished]))
        for records in [[finished, activeDuplicate], [activeDuplicate, finished], [finished, activeGrandchild]] {
            XCTAssertTrue(AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: parentID, in: records))
        }
    }

    func testCreatedLaneRetirementStashesFinishedChildrenAndRefusesRunningChild() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let created = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: UUID(), sessionName: "Parent lane",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(parentID, parentTabID, _) = created else {
                return XCTFail("fresh lane did not establish its binding")
            }
            let childTarget = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Child",
                parentSessionID: parentID, expectedWorkspaceID: fixture.workspaceID
            )
            let committedChildTarget = await viewModel.commitConfiguredSessionCreation(target: childTarget)
            XCTAssertTrue(committedChildTarget, "The descendant fixture must finish its real first payload save.")
            let child = try XCTUnwrap(viewModel.sessions[childTarget.tabID])
            let rawChildID = await AgentSessionActor.run { child.activeAgentSessionID }
            let childID = try XCTUnwrap(rawChildID)
            let endpoint = try await makeEndpoint(viewModel, tabID: parentTabID)
            let childrenSettled = {
                !WindowStatesManager.shared.agentSessionLinkHasActiveChildSessions(parentSessionID: parentID)
            }

            await AgentSessionActor.run { child.runState = .running }
            XCTAssertFalse(childrenSettled())
            let blocked = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                endpoint: endpoint, commit: true, isStillRetirable: childrenSettled
            )
            XCTAssertFalse(blocked)
            XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                $0.id == parentTabID
            } == true)

            await Self.runAsyncOnSessionActor {
                child.runState = .completed
                child.isDirty = true
                await viewModel.test_persistence.flushSave(for: child.tabID)
            }
            let grandchildTarget = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Grandchild",
                parentSessionID: childID, expectedWorkspaceID: fixture.workspaceID
            )
            let committedGrandchildTarget = await viewModel.commitConfiguredSessionCreation(target: grandchildTarget)
            XCTAssertTrue(committedGrandchildTarget, "The descendant fixture must finish its real first payload save.")
            let grandchild = try XCTUnwrap(viewModel.sessions[grandchildTarget.tabID])
            await AgentSessionActor.run { grandchild.runState = .waitingForApproval }
            XCTAssertFalse(childrenSettled(), "an active grandchild must also block the stash cascade")
            await Self.runAsyncOnSessionActor {
                grandchild.runState = .completed
                grandchild.isDirty = true
                await viewModel.test_persistence.flushSave(for: grandchild.tabID)
            }
            XCTAssertTrue(childrenSettled(), "finished children must not block retirement")
            let persistedBlocker = await WindowStatesManager.shared.agentSessionLinkHasPersistedActiveChildSessions(
                parentSessionID: parentID
            )
            XCTAssertFalse(persistedBlocker)
            let retired = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                endpoint: endpoint, commit: true, isStillRetirable: childrenSettled
            )
            XCTAssertTrue(retired)
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let (childTabID, grandchildTabID) = await AgentSessionActor.run { (child.tabID, grandchild.tabID) }
            XCTAssertTrue(workspace.stashedTabs.contains { $0.tab.id == parentTabID })
            XCTAssertTrue(workspace.stashedTabs.contains { $0.tab.id == childTabID })
            XCTAssertTrue(workspace.stashedTabs.contains { $0.tab.id == grandchildTabID })
            XCTAssertFalse(workspace.composeTabs.contains { $0.id == childTabID || $0.id == grandchildTabID })
            let savedChild = try await AgentSessionDataService.shared.loadAgentSession(id: childID, for: workspace)
            let persistedChild = try XCTUnwrap(savedChild)
            XCTAssertEqual(persistedChild.id, childID)
            XCTAssertEqual(persistedChild.parentSessionID, parentID)
        }
    }

    func testRetirementJoinsDiskOnlyAncestryWithLiveGrandchildState() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let created = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: UUID(), sessionName: "Mixed lineage",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(parentID, parentTabID, _) = created else {
                return XCTFail("parent creation failed")
            }
            let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            var diskOnlyChild = AgentSession(id: UUID(), name: "Disk-only connector", savedAt: Date())
            diskOnlyChild.parentSessionID = parentID
            diskOnlyChild.lastRunState = AgentSessionRunState.completed.rawValue
            _ = try await AgentSessionDataService.shared.saveAgentSession(diskOnlyChild, for: workspace)
            let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Live grandchild",
                parentSessionID: diskOnlyChild.id, expectedWorkspaceID: fixture.workspaceID
            )
            let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
            XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
            let grandchild = try XCTUnwrap(viewModel.sessions[target.tabID])
            await Self.runAsyncOnSessionActor {
                grandchild.runState = .completed
                grandchild.isDirty = true
                await viewModel.test_persistence.flushSave(for: target.tabID)
            }
            XCTAssertNil(viewModel.test_ownerValidatedSessionIndex[diskOnlyChild.id])
            let endpoint = try await makeEndpoint(viewModel, tabID: parentTabID)
            await AgentSessionActor.run { grandchild.runState = .running } // Disk still says completed.
            let blocked = await WindowStatesManager.shared.agentSessionLinkHasPersistedActiveChildSessions(
                parentSessionID: parentID
            )
            XCTAssertTrue(blocked)
            let refused = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                endpoint: endpoint, commit: true, isStillRetirable: { true }
            )
            XCTAssertFalse(refused)
            await AgentSessionActor.run { grandchild.runState = .completed }
            let retired = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                endpoint: endpoint, commit: true, isStillRetirable: { true }
            )
            XCTAssertTrue(retired)
            XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.contains {
                $0.tab.id == target.tabID
            } == true, "disk-only connector must also connect the stash cascade")
        }
    }

    func testRetirementRefusesFinishedDescendantBoundInActivePeerWithoutParent() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let created = try await viewModel.mcpCreateOversightLane(
                creatorSessionID: UUID(), sessionName: "Parent",
                selection: fixture.selection, expectedWorkspaceID: fixture.workspaceID
            )
            guard case let .created(parentID, parentTabID, _) = created else { return XCTFail("parent creation failed") }
            let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                tabID: nil, sessionID: nil, createIfNeeded: true, sessionName: "Finished child",
                parentSessionID: parentID, expectedWorkspaceID: fixture.workspaceID
            )
            let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
            XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
            let child = try XCTUnwrap(viewModel.sessions[target.tabID])
            await Self.runAsyncOnSessionActor {
                child.runState = .completed
                child.isDirty = true
                await viewModel.test_persistence.flushSave(for: target.tabID)
            }
            _ = await fixture.window.workspaceManager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceID, source: WorkspaceSaveSource("retireChildTest")
            )
            let endpoint = try await makeEndpoint(viewModel, tabID: parentTabID)
            try await withSecondRegisteredWindow { peer in
                peer.workspaceManager.allowsLegacyDuplicateWorkspaceForTesting = true
                let copy = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
                _ = await peer.workspaceManager.switchWorkspace(to: copy, saveState: false, reason: "retireChildTest")
                var projected = peer.workspaceManager.workspaces
                let index = try XCTUnwrap(projected.firstIndex { $0.id == fixture.workspaceID })
                projected[index].composeTabs.removeAll { $0.id == parentTabID }
                peer.workspaceManager.workspaces = projected
                XCTAssertEqual(WindowStatesManager.shared.agentSessionLinkBindingCount(sessionID: parentID), 1)
                let retired = await WindowStatesManager.shared.agentSessionLinkRetireLane(
                    endpoint: endpoint, commit: true, isStillRetirable: { true }
                )
                XCTAssertFalse(retired)
                XCTAssertTrue(peer.workspaceManager.activeWorkspace?.composeTabs.contains { $0.id == target.tabID } == true)
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains { $0.id == parentTabID } == true)
            }
        }
    }

    func testRetirementUsesDiskLineageDespiteIncompatibleRestoreMetadata() async throws {
        try await withFixture { fixture in
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked, name: "Disk lineage", idempotencyKey: "disk-lineage"
                )
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                let folder = await AgentSessionDataService.shared.resolvedWorkspaceFolderURL(for: workspace)
                    .appendingPathComponent("AgentSessions")
                let id = UUID()
                let file = folder.appendingPathComponent("AgentSession-\(id.uuidString).json")
                defer { try? FileManager.default.removeItem(at: file) }
                /// Bypass the sidebar index. Only the parent changes between retirement attempts.
                func writeRunningSession(parent: String) throws {
                    let payload: [String: Any] = [
                        "id": id.uuidString, "parentSessionID": parent, "lastRunState": AgentSessionRunState.running.rawValue,
                        "name": "Disk only", "savedAt": 0, "autoEditEnabled": true, "worktreeBindings": "incompatible"
                    ]
                    try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
                }
                for parent in ["invalid", lane.sessionID.uuidString] {
                    try writeRunningSession(parent: parent)
                    let blocked = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID)
                    XCTAssertEqual(blocked, .notRetired(sessionID: lane.sessionID, reason: .laneInUseDiskChild))
                }
                try writeRunningSession(parent: UUID().uuidString)
                let retired = await linked.bridge.retireLane(observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID)
                XCTAssertEqual(retired, .retired(sessionID: lane.sessionID))
            }
        }
    }

    func testPersistedActiveChildAbsentFromLiveSessionsAndSidebarIndexStillBlocksRetirement() async throws {
        try await withFixture { fixture in
            let dataService = AgentSessionDataService.shared
            await dataService.test_setWorkspaceRootOverride(fixture.root)
            do {
                let parentID = UUID()
                var child = AgentSession(id: UUID(), name: "Unindexed child", savedAt: Date())
                child.parentSessionID = parentID
                child.lastRunState = AgentSessionRunState.running.rawValue
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                _ = try await dataService.saveAgentSession(child, for: workspace)
                let viewModel = fixture.window.agentModeViewModel
                let hasLiveChild = await AgentSessionActor.run {
                    viewModel.test_sessions.values.contains {
                        $0.parentSessionID == parentID
                    }
                }
                XCTAssertFalse(hasLiveChild)
                XCTAssertFalse(fixture.window.agentModeViewModel.test_ownerValidatedSessionIndex.values.contains {
                    $0.parentSessionID == parentID
                })
                let hasPersistedChild = await WindowStatesManager.shared.agentSessionLinkHasPersistedActiveChildSessions(
                    parentSessionID: parentID
                )
                XCTAssertTrue(hasPersistedChild)
            } catch {
                await dataService.test_setWorkspaceRootOverride(nil)
                throw error
            }
            await dataService.test_setWorkspaceRootOverride(nil)
        }
    }

    func testUnreadablePersistedChildAncestorCannotProveRetirementSafe() async throws {
        for ephemeral in [true, false] {
            try await withFixture(ephemeral: ephemeral) { fixture in
                let dataService = AgentSessionDataService.shared
                let protectedRoot = fixture.root.appendingPathComponent("protected", isDirectory: true)
                try FileManager.default.createDirectory(at: protectedRoot, withIntermediateDirectories: true)
                await dataService.test_setWorkspaceRootOverride(protectedRoot)
                do {
                    let parentID = UUID()
                    var child = AgentSession(id: UUID(), name: "Unindexed child", savedAt: Date())
                    child.parentSessionID = parentID
                    child.lastRunState = AgentSessionRunState.running.rawValue
                    let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                    let saved = try await dataService.saveAgentSession(child, for: workspace)
                    let sessions = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: protectedRoot)
                        .appendingPathComponent("AgentSessions", isDirectory: true)
                    XCTAssertEqual(
                        saved.deletingLastPathComponent().resolvingSymlinksInPath(),
                        sessions.resolvingSymlinksInPath()
                    )
                    XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
                    let insideFixtureRoot = sessions.resolvingSymlinksInPath().pathComponents.starts(
                        with: fixture.root.resolvingSymlinksInPath().pathComponents
                    )
                    XCTAssertEqual(insideFixtureRoot, !ephemeral, "Exercise both temporary and durable placement")
                    let readable = try await dataService.persistedChildRetirementRecords(workspace: workspace)
                    XCTAssertTrue(readable.contains {
                        $0.sessionID == child.id && $0.parentSessionID == parentID && $0.blocksRetirement
                    })
                    // Ephemeral sidecars deliberately ignore the profile/custom-root override.
                    // Protect the actual inventory ancestor, never the shared process scratch root.
                    let ancestor = sessions.deletingLastPathComponent()
                    defer {
                        try? FileManager.default.setAttributes(
                            [.posixPermissions: 0o700], ofItemAtPath: ancestor.path
                        )
                    }
                    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: ancestor.path)
                    XCTAssertThrowsError(try FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil))
                    do {
                        _ = try await dataService.persistedChildRetirementRecords(workspace: workspace)
                        XCTFail("inaccessible inventory was treated as child-free")
                    } catch {}
                    let retirementBlocked = await WindowStatesManager.shared.agentSessionLinkHasPersistedActiveChildSessions(
                        parentSessionID: parentID
                    )
                    XCTAssertTrue(retirementBlocked)
                } catch {
                    await dataService.test_setWorkspaceRootOverride(nil)
                    throw error
                }
                await dataService.test_setWorkspaceRootOverride(nil)
            }
        }
    }

    // MARK: - retire_lane preflight ordering

    /// The real-host wiring the MCP `retire_lane` call uses: a seeded overseer session, a real
    /// authority, an attached bridge with a durable intent store, and an activated observer grant.
    private struct LinkedOverseer {
        let bridge: AgentSessionLinkRuntimeBridge
        let authority: DomainAgentSessionLinkAuthority
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let sessionID: UUID
    }

    private func withLinkedOverseer(
        fixture: Fixture,
        _ body: (LinkedOverseer) async throws -> Void
    ) async throws {
        let linked = try await makeLinkedOverseer(fixture: fixture)
        do {
            try await body(linked)
        } catch {
            await detachAndRestoreSharedBridge(linked.bridge, host: WindowStatesManager.shared)
            throw error
        }
        await detachAndRestoreSharedBridge(linked.bridge, host: WindowStatesManager.shared)
    }

    private func makeLinkedOverseer(fixture: Fixture) async throws -> LinkedOverseer {
        let host = WindowStatesManager.shared
        let viewModel = fixture.window.agentModeViewModel
        let seed = try await host.agentSessionLinkCreateLane(
            destinationWindowID: fixture.window.windowID, workspaceID: fixture.workspaceID,
            creatorSessionID: UUID(), sessionName: "Retire overseer", selection: fixture.selection
        )
        guard case let .created(overseerID, overseerTabID, _) = seed else {
            XCTFail("overseer seed must save")
            throw CancellationError()
        }
        let overseer = try XCTUnwrap(viewModel.sessions[overseerTabID])
        await AgentSessionActor.run { overseer.createdByOverseerSessionID = nil }
        let endpoint = try XCTUnwrap(host.agentSessionLinkCandidates().first {
            $0.sessionID == overseerID
        }).domainEndpoint
        let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
            runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date()
        ))
        let bridge = await makeBridge(
            authority: authority, host: host,
            intentStoreURL: fixture.root.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: fixture.root.appendingPathComponent("Backups"),
            attach: true
        )
        let activated = await bridge.becomeOverseer(
            endpoint: endpoint, isEnabled: { true }, revalidateRoute: { true },
            commitIfCurrent: { $0() }
        )
        XCTAssertNotNil(activated)
        return LinkedOverseer(
            bridge: bridge, authority: authority, endpoint: endpoint, sessionID: overseerID
        )
    }

    /// Runs the real claimed-creation path — caller preflight, model resolution, durable publish —
    /// and leaves the observer->lane link `retireLane` later consumes.
    private func createLinkedLane(
        fixture: Fixture,
        overseer: LinkedOverseer,
        name: String,
        idempotencyKey: String,
        omitWorkspaceSelector: Bool = false
    ) async throws -> (sessionID: UUID, tabID: UUID) {
        let catalog = AgentModelCatalogRuntime.shared
        catalog.record([
            AgentModelOption(
                rawValue: "sonnet:high", displayName: "Fixture model", description: nil,
                isPlaceholderDefault: false, isProviderDefault: false
            )
        ], for: .claudeCode, generation: catalog.productionGeneration(for: .claudeCode))
        defer { catalog.invalidate(.claudeCode) }
        fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
        try await AsyncTestWait.waitUntil("retire fixture model availability") {
            fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
        }
        let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        let windowID = fixture.window.windowID
        let workspaceID = workspace.id
        let receipt = await overseer.bridge.createLane(
            observerEndpoint: overseer.endpoint,
            request: AgentSessionLaneCreateRequest(
                idempotencyKey: idempotencyKey, role: nil, modelID: "claudeCode:sonnet:high",
                sessionName: name, workspaceSelector: omitWorkspaceSelector ? nil : workspaceID.uuidString,
                message: nil, workflowReference: nil
            ),
            resolveDestination: {
                AgentSessionLaneMCPToolService.resolveDestination(
                    workspaceSelector: omitWorkspaceSelector ? nil : workspaceID.uuidString,
                    callerWindowID: windowID, callerWorkspaceID: workspaceID
                )
            }
        )
        guard receipt.result == .created, receipt.linked, let sessionID = receipt.sessionID else {
            XCTFail("linked lane creation refused: \(String(describing: receipt.reason)) detail=\(String(describing: receipt.refusalDetail)) destination=\(String(describing: receipt.destinationFailure))")
            throw CancellationError()
        }
        let viewModel = fixture.window.agentModeViewModel
        let rawTabID = await AgentSessionActor.run {
            viewModel.test_sessions.first { $0.value.activeAgentSessionID == sessionID }?.key
        }
        let tabID = try XCTUnwrap(rawTabID)
        return (sessionID, tabID)
    }

    /// The settle save must land while the observer link is still live; only then may retire unlink.
    func testCodexLaneRetiresAfterCompactSettleFlushBeforeUnlink() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Codex compact lane", idempotencyKey: "codex-compact-retire"
                )
                let laneSession = try XCTUnwrap(viewModel.sessions[lane.tabID])
                var compact = AgentSelfCompactState()
                _ = compact.reserve(
                    note: "Continue after compaction.", idempotencyKey: "compact-\(lane.sessionID)",
                    maximumNoteUTF8Bytes: AgentSessionSelfCompactNotePolicy.fallbackMaximumUTF8Bytes
                )
                compact.active?.phase = .acpSettling
                let midCompactState = compact
                await AgentSessionActor.run {
                    laneSession.selectedAgent = .codexExec
                    laneSession.selfCompactState = midCompactState
                    laneSession.runState = .running
                    laneSession.isDirty = true
                }
                let midCompact = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(midCompact, .notRetired(sessionID: lane.sessionID, reason: .laneBusy))
                var inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "a mid-compact refusal must keep the link")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == lane.tabID
                } == true, "a mid-compact refusal must keep the tab bound")

                // The compact settled but the settle save has not landed; the required flush inside the
                // preflight carries it. Parking the saver proves the write happens before unlinking.
                compact.settle(.noteAccepted, noteDelivery: .accepted, completionVerified: true)
                let settledCompactState = compact
                await AgentSessionActor.run {
                    laneSession.selfCompactState = settledCompactState
                    laneSession.runState = .completed
                    laneSession.isDirty = true
                }
                let flushReached = expectation(description: "settle flush runs while the link is live")
                var flushParked = false
                var releaseFlush: CheckedContinuation<Void, Never>?
                viewModel.test_setAgentSessionSaver { session, workspace, canonicalItemCount in
                    if session.id == lane.sessionID, !flushParked {
                        flushParked = true
                        flushReached.fulfill()
                        await withCheckedContinuation { releaseFlush = $0 }
                    }
                    return try await AgentSessionDataService.shared.saveAgentSession(
                        session, for: AgentSessionWorkspaceDescriptor(workspace),
                        preparation: .alreadyCanonicalTranscript,
                        trustedCanonicalItemCount: canonicalItemCount
                    )
                }
                defer {
                    viewModel.test_setAgentSessionSaver { session, workspace, canonicalItemCount in
                        try await AgentSessionDataService.shared.saveAgentSession(
                            session, for: AgentSessionWorkspaceDescriptor(workspace),
                            preparation: .alreadyCanonicalTranscript,
                            trustedCanonicalItemCount: canonicalItemCount
                        )
                    }
                }
                let retireDone = expectation(description: "retire finishes after the gated flush")
                var outcome: AgentSessionLaneRetireOutcome?
                Task { @MainActor in
                    outcome = await linked.bridge.retireLane(
                        observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                    )
                    retireDone.fulfill()
                }
                await fulfillment(of: [flushReached], timeout: 10)
                inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "the settle save must land while the link is live")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == lane.tabID
                } == true, "the lane tab must still be bound while the flush is parked")
                releaseFlush?.resume()
                await fulfillment(of: [retireDone], timeout: 10)
                XCTAssertEqual(outcome, .retired(sessionID: lane.sessionID))
                inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertTrue(inbound.items.isEmpty)
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertTrue(workspace.stashedTabs.contains { $0.tab.id == lane.tabID })
                let savedRecord = try await AgentSessionDataService.shared.loadAgentSession(
                    id: lane.sessionID, for: workspace
                )
                let saved = try XCTUnwrap(savedRecord)
                XCTAssertEqual(saved.lastRunState, AgentSessionRunState.completed.rawValue)
                XCTAssertEqual(saved.selfCompactState?.latest?.outcome, .noteAccepted)
            }
        }
    }

    /// Stale persisted `running` headers must not survive the preflight flush: finished children
    /// retire with the lane and their disk records show the settled state.
    func testFinishedSubagentsRetireAfterPreflightFlushFreshensHeaders() async throws {
        try await withFixture { fixture in
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Retire parent", idempotencyKey: "finished-subagents-retire"
                )
                var children: [(sessionID: UUID, tabID: UUID)] = []
                for index in 0 ..< 2 {
                    let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                        tabID: nil, sessionID: nil, createIfNeeded: true,
                        sessionName: "Finished child \(index)", parentSessionID: lane.sessionID,
                        expectedWorkspaceID: fixture.workspaceID
                    )
                    let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
                    XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
                    let child = try XCTUnwrap(viewModel.sessions[target.tabID])
                    let childSessionID = try await Self.runAsyncOnSessionActor {
                        let id = try XCTUnwrap(child.activeAgentSessionID)
                        child.runState = .running
                        child.isDirty = true
                        await viewModel.test_persistence.flushSave(for: target.tabID)
                        child.runState = .completed
                        child.isDirty = true
                        return id
                    }
                    children.append((childSessionID, target.tabID))
                }
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                // The persisted-child scan reads raw headers; the loaded-session reader normalizes
                // active states to idle, so staleness must be proven at the header layer.
                let rawRecords = try await AgentSessionDataService.shared.persistedChildRetirementRecords(
                    workspace: workspace
                )
                for child in children {
                    let staleHeader = try XCTUnwrap(rawRecords.first { $0.sessionID == child.sessionID })
                    XCTAssertTrue(
                        staleHeader.blocksRetirement,
                        "precondition: the persisted header still reports an active run"
                    )
                }
                let outcome = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(outcome, .retired(sessionID: lane.sessionID))
                let inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertTrue(inbound.items.isEmpty)
                let settledWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertTrue(settledWorkspace.stashedTabs.contains { $0.tab.id == lane.tabID })
                for child in children {
                    XCTAssertTrue(settledWorkspace.stashedTabs.contains { $0.tab.id == child.tabID })
                    let settledRecord = try await AgentSessionDataService.shared.loadAgentSession(
                        id: child.sessionID, for: settledWorkspace
                    )
                    let settled = try XCTUnwrap(settledRecord)
                    XCTAssertEqual(settled.lastRunState, AgentSessionRunState.completed.rawValue)
                }
            }
        }
    }

    /// A refusal raised inside the preflight leaves the grant and the tab retryably intact.
    func testInjectedPreflightRefusalKeepsLinkAndTab() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let viewModel = fixture.window.agentModeViewModel
            let promptManager = try XCTUnwrap(viewModel.promptManager)
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Preflight refusal lane", idempotencyKey: "preflight-refusal-retire"
                )

                // The required-session flush refuses inside the validate-only pass.
                let abortToken = promptManager.setComposeTabsRemovalPreflight { _, _, _ in
                    .abort(.init(
                        stage: .requiredSessionFlush, tabID: nil,
                        message: "injected retirement preflight refusal"
                    ))
                }
                let refused = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(refused, .notRetired(sessionID: lane.sessionID, reason: .laneBusy))
                var inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "a preflight refusal must keep the link")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == lane.tabID
                } == true, "a preflight refusal must keep the tab bound")
                XCTAssertFalse(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.contains {
                    $0.tab.id == lane.tabID
                } == true)

                // The save-admission probe refuses the same way, still without unlinking.
                promptManager.removeComposeTabsRemovalPreflight(abortToken)
                _ = promptManager.setComposeTabsRemovalPreflight { [weak viewModel] tabIDs, reason, workspaceID in
                    guard let viewModel else { return .proceed }
                    return await viewModel.preflightComposeTabsRemoval(
                        tabIDs, reason: reason, workspaceID: workspaceID
                    )
                }
                fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(
                    .rejected(reason: "injected workspace save refusal")
                )
                defer {
                    fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                }
                let saveRefused = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(saveRefused, .notRetired(sessionID: lane.sessionID, reason: .laneBusy))
                inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "a save-admission refusal must keep the link")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == lane.tabID
                } == true)

                // With the injection cleared, the identical call retires the lane.
                fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                let retired = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(retired, .retired(sessionID: lane.sessionID))
                inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertTrue(inbound.items.isEmpty)
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.contains {
                    $0.tab.id == lane.tabID
                } == true)
            }
        }
    }

    /// A workspace-save refusal raised after the stash has committed does not un-retire the lane:
    /// the link is gone, the tab and its settled children already sit in `stashedTabs`, and the
    /// outcome is `retired` — the normal save cadence persists the mutation later.
    func testWorkspaceSaveRefusalAfterCommittedStashStillReportsRetired() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Post-stash save refusal lane", idempotencyKey: "post-stash-save-refusal"
                )
                let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                    tabID: nil, sessionID: nil, createIfNeeded: true,
                    sessionName: "Settled child", parentSessionID: lane.sessionID,
                    expectedWorkspaceID: fixture.workspaceID
                )
                let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
                XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
                let child = try XCTUnwrap(viewModel.sessions[target.tabID])
                await Self.runAsyncOnSessionActor {
                    child.runState = .idle
                    child.isDirty = true
                    await viewModel.test_persistence.flushSave(for: target.tabID)
                    // Arm the refusal inside the stop admission hook: the preflight probe has already
                    // passed, so the rejection can only land on the post-unlink workspace save — which no
                    // longer gates the outcome once the stash has committed.
                    linked.bridge.test_afterStopAdmission = {
                        linked.bridge.test_afterStopAdmission = nil
                        await MainActor.run {
                            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(
                                .rejected(reason: "injected post-stash save refusal")
                            )
                        }
                    }
                }
                defer {
                    fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
                }
                let outcome = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(outcome, .retired(sessionID: lane.sessionID))
                let inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertTrue(inbound.items.isEmpty, "the link was honestly removed before the refusal")
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertTrue(workspace.stashedTabs.contains { $0.tab.id == lane.tabID })
                XCTAssertTrue(
                    workspace.stashedTabs.contains { $0.tab.id == target.tabID },
                    "the settled child must ride the same committed stash"
                )
                XCTAssertFalse(workspace.composeTabs.contains { $0.id == lane.tabID })
            }
        }
    }

    /// `unlinked_not_stashed` is reserved for the genuine case: the link is gone but the stash
    /// itself never committed. A quiescence flip injected after the unlink makes the commit-time
    /// CAS refuse before any projection mutation, so the tab stays live and the outcome is honest.
    func testPostUnlinkUncommittedStashStillReportsUnlinkedNotStashed() async throws {
        try await withFixture(ephemeral: false) { fixture in
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Uncommitted stash lane", idempotencyKey: "uncommitted-stash-retire"
                )
                // Flip the lane's live session to active inside the stop admission hook: the commit-time
                // revalidation then refuses before the stash mutates anything — the honest residual.
                await AgentSessionActor.run {
                    linked.bridge.test_afterStopAdmission = {
                        linked.bridge.test_afterStopAdmission = nil
                        viewModel.test_session(for: lane.tabID)?.runState = .running
                    }
                }
                let outcome = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(outcome, .unlinkedNotStashed(sessionID: lane.sessionID))
                let inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertTrue(inbound.items.isEmpty, "the link was honestly removed before the refusal")
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertFalse(
                    workspace.stashedTabs.contains { $0.tab.id == lane.tabID },
                    "an uncommitted stash must leave the tab live"
                )
                XCTAssertTrue(workspace.composeTabs.contains { $0.id == lane.tabID })
            }
        }
    }

    /// A lazily-bound child whose state has not hydrated looks quiescent on defaults alone, so its
    /// live record must never shadow the persisted header's fail-closed signal. The flushed index
    /// stays non-blocking so only the merged disk scan can refuse.
    private func seedUnhydratedBoundChild(
        fixture: Fixture, viewModel: AgentModeViewModel, laneSessionID: UUID,
        persistedRunState: String?
    ) async throws -> (sessionID: UUID, tabID: UUID) {
        let target = try await viewModel.mcpResolveOrCreateSessionTarget(
            tabID: nil, sessionID: nil, createIfNeeded: true,
            sessionName: "Mid-hydration child", parentSessionID: laneSessionID,
            expectedWorkspaceID: fixture.workspaceID
        )
        let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
        XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
        let child = try XCTUnwrap(viewModel.sessions[target.tabID])
        let childSessionID = try await Self.runAsyncOnSessionActor {
            let id = try XCTUnwrap(child.activeAgentSessionID)
            child.runState = .idle
            child.isDirty = true
            await viewModel.test_persistence.flushSave(for: target.tabID)
            child.hasLoadedPersistedState = false
            return id
        }
        var persisted = AgentSession(id: childSessionID, name: "Mid-hydration child", savedAt: Date())
        persisted.parentSessionID = laneSessionID
        persisted.lastRunState = persistedRunState
        let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
        return (childSessionID, target.tabID)
    }

    /// Both a persisted `running` header and a header missing `lastRunState` must fail closed under
    /// an unhydrated idle-looking stub, keeping the link and the tab retryably intact.
    func testUnhydratedChildStubKeepsPersistedOrMissingHeaderBlocking() async throws {
        let cases: [(label: String, idempotencyKey: String, persistedRunState: String?)] = [
            ("persisted active header", "unhydrated-stub-blocks", AgentSessionRunState.running.rawValue),
            ("missing header state", "unhydrated-missing-blocks", nil)
        ]

        for scenario in cases {
            try await withFixture { fixture in
                let host = WindowStatesManager.shared
                let viewModel = fixture.window.agentModeViewModel
                try await withLinkedOverseer(fixture: fixture) { linked in
                    let lane = try await createLinkedLane(
                        fixture: fixture, overseer: linked,
                        name: "Unhydrated-stub parent", idempotencyKey: scenario.idempotencyKey
                    )
                    let child = try await seedUnhydratedBoundChild(
                        fixture: fixture, viewModel: viewModel, laneSessionID: lane.sessionID,
                        persistedRunState: scenario.persistedRunState
                    )
                    let blocked = await host.agentSessionLinkHasPersistedActiveChildSessions(
                        parentSessionID: lane.sessionID
                    )
                    XCTAssertTrue(blocked, "\(scenario.label): unhydrated stub must not clear the persisted block")
                    let outcome = await linked.bridge.retireLane(
                        observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                    )
                    XCTAssertEqual(outcome, .notRetired(sessionID: lane.sessionID, reason: .laneInUseDiskChild), scenario.label)
                    let inbound = await linked.authority.links(forTarget: lane.sessionID)
                    XCTAssertEqual(inbound.items.count, 1, "\(scenario.label): pre-unlink refusal must keep the link")
                    XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                        $0.id == lane.tabID
                    } == true, "\(scenario.label): pre-unlink refusal must keep the tab")
                    XCTAssertFalse(fixture.window.workspaceManager.activeWorkspace?.stashedTabs.contains {
                        $0.tab.id == lane.tabID || $0.tab.id == child.tabID
                    } == true, scenario.label)
                }
            }
        }
    }

    /// Ambiguous lineage across provenance tiers fails closed: conflicting non-nil parents, or a
    /// hydrated "no parent" vote against a claimed edge, keep every edge and force the block. Only
    /// coherent lineage lets hydrated quiescence shadow a stale persisted or index block.
    func testChildRetirementMergeFailsClosedOnAmbiguousLineage() {
        let sessionID = UUID()
        let parentA = UUID()
        let parentB = UUID()
        let parentC = UUID()
        func record(
            _ source: AgentSessionLaneChildRetirementRecord.Source,
            parent: UUID? = parentA, blocks: Bool
        ) -> AgentSessionLaneChildRetirementRecord {
            .init(sessionID: sessionID, parentSessionID: parent, blocksRetirement: blocks, source: source)
        }
        let blockingPersisted = record(.persisted, blocks: true)
        // Conflicting session-derived parents keep both edges and force the block.
        let conflicted = AgentSessionLaneChildRetirementRecord.merging(
            sessionID: sessionID,
            live: [
                record(.hydratedSession, parent: parentA, blocks: true),
                record(.hydratedSession, parent: parentB, blocks: true)
            ],
            persisted: [blockingPersisted]
        )
        XCTAssertEqual(Set(conflicted.map(\.parentSessionID)), [parentA, parentB])
        XCTAssertTrue(conflicted.allSatisfy(\.blocksRetirement))
        XCTAssertTrue(AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: parentA, in: conflicted))
        XCTAssertTrue(AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: parentB, in: conflicted))
        // Cross-tier disagreement keeps every claimed edge and blocks even with quiescent records.
        let crossTier = AgentSessionLaneChildRetirementRecord.merging(
            sessionID: sessionID,
            live: [
                record(.unhydratedSession, parent: parentB, blocks: false),
                record(.sessionIndex, parent: parentC, blocks: false)
            ],
            persisted: [blockingPersisted]
        )
        XCTAssertEqual(Set(crossTier.map(\.parentSessionID)), [parentA, parentB, parentC])
        XCTAssertTrue(crossTier.allSatisfy(\.blocksRetirement))
        // Persisted rows that disagree with each other get the same ambiguous-lineage treatment.
        let persistedConflict = AgentSessionLaneChildRetirementRecord.merging(
            sessionID: sessionID,
            live: [],
            persisted: [blockingPersisted, record(.persisted, parent: parentB, blocks: false)]
        )
        XCTAssertEqual(Set(persistedConflict.map(\.parentSessionID)), [parentA, parentB])
        XCTAssertTrue(persistedConflict.allSatisfy(\.blocksRetirement))
        // A hydrated "no parent" vote against a claimed edge is a conflict, not absent evidence:
        // the edge survives and blocks.
        for live in [
            [record(.hydratedSession, parent: nil, blocks: false)],
            [record(.hydratedSession, parent: nil, blocks: false), record(.sessionIndex, blocks: false)]
        ] {
            let merged = AgentSessionLaneChildRetirementRecord.merging(
                sessionID: sessionID, live: live, persisted: [blockingPersisted]
            )
            XCTAssertEqual(merged.map(\.parentSessionID), [parentA])
            XCTAssertTrue(merged.allSatisfy(\.blocksRetirement))
        }
        // A decoded disk header's nil is a complete-lineage "no parent" claim too: persisted-nil
        // against any claimed edge is ambiguous and forces the block.
        for persisted in [
            [record(.persisted, parent: nil, blocks: true)],
            [record(.persisted, parent: nil, blocks: false), record(.persisted, blocks: false)]
        ] {
            let merged = AgentSessionLaneChildRetirementRecord.merging(
                sessionID: sessionID,
                live: [record(.hydratedSession, blocks: false)],
                persisted: persisted
            )
            XCTAssertEqual(merged.map(\.parentSessionID), [parentA])
            XCTAssertTrue(merged.allSatisfy(\.blocksRetirement))
        }
        // Index and unhydrated nils stay non-authoritative: they can neither conflict nor erase.
        let unknownNil = AgentSessionLaneChildRetirementRecord.merging(
            sessionID: sessionID,
            live: [
                record(.unhydratedSession, parent: nil, blocks: false),
                record(.sessionIndex, parent: nil, blocks: false)
            ],
            persisted: [blockingPersisted]
        )
        XCTAssertEqual(unknownNil.map(\.parentSessionID), [parentA])
        XCTAssertTrue(unknownNil.allSatisfy(\.blocksRetirement))
        // Coherent lineage keeps the single agreed edge and the hydration gate on blocking.
        for live in [
            [record(.unhydratedSession, blocks: false)],
            [record(.sessionIndex, blocks: false)],
            [record(.unhydratedSession, blocks: false), record(.sessionIndex, blocks: false)]
        ] {
            let merged = AgentSessionLaneChildRetirementRecord.merging(
                sessionID: sessionID, live: live, persisted: [blockingPersisted]
            )
            XCTAssertEqual(merged.map(\.parentSessionID), [parentA])
            XCTAssertTrue(merged.allSatisfy(\.blocksRetirement))
        }
        for (live, expectBlocks) in [
            ([record(.hydratedSession, blocks: false)], false),
            ([record(.hydratedSession, blocks: false), record(.sessionIndex, blocks: true)], false),
            ([record(.hydratedSession, blocks: true)], true),
            ([record(.hydratedSession, blocks: false), record(.unhydratedSession, blocks: true)], true)
        ] {
            let merged = AgentSessionLaneChildRetirementRecord.merging(
                sessionID: sessionID, live: live, persisted: [blockingPersisted]
            )
            XCTAssertEqual(merged.map(\.blocksRetirement), [expectBlocks])
        }
        // Nil-only evidence yields a single nil-parent record — agreeing "no parent" votes are
        // coherent, not a conflict.
        for persisted in [
            [record(.persisted, parent: nil, blocks: false)],
            [record(.persisted, parent: nil, blocks: true)],
            []
        ] {
            let topLevel = AgentSessionLaneChildRetirementRecord.merging(
                sessionID: sessionID,
                live: [record(.hydratedSession, parent: nil, blocks: false)],
                persisted: persisted
            )
            XCTAssertEqual(topLevel.map(\.parentSessionID), [nil])
            XCTAssertFalse(topLevel[0].blocksRetirement)
        }
    }

    /// Persisted `X -> lane running` plus a hydrated `X -> otherParent idle` is ambiguous lineage:
    /// the persisted edge must survive and force the block, so retiring the lane refuses with the
    /// link and both tabs intact.
    func testCrossTierParentConflictKeepsPersistedEdgeBlocking() async throws {
        try await withFixture { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Persisted parent", idempotencyKey: "cross-tier-conflict-blocks"
                )
                let otherTarget = try await viewModel.mcpResolveOrCreateSessionTarget(
                    tabID: nil, sessionID: nil, createIfNeeded: true,
                    sessionName: "Unrelated parent", parentSessionID: nil,
                    expectedWorkspaceID: fixture.workspaceID
                )
                let committedOtherTarget = await viewModel.commitConfiguredSessionCreation(target: otherTarget)
                XCTAssertTrue(committedOtherTarget, "The descendant fixture must finish its real first payload save.")
                let otherParent = try XCTUnwrap(viewModel.sessions[otherTarget.tabID])
                let rawOtherParentSessionID = await AgentSessionActor.run { otherParent.activeAgentSessionID }
                let otherParentSessionID = try XCTUnwrap(rawOtherParentSessionID)
                let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                    tabID: nil, sessionID: nil, createIfNeeded: true,
                    sessionName: "Cross-tier child", parentSessionID: otherParentSessionID,
                    expectedWorkspaceID: fixture.workspaceID
                )
                let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
                XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
                let child = try XCTUnwrap(viewModel.sessions[target.tabID])
                let childSessionID = try await Self.runAsyncOnSessionActor {
                    let id = try XCTUnwrap(child.activeAgentSessionID)
                    child.runState = .idle
                    child.isDirty = true
                    await viewModel.test_persistence.flushSave(for: target.tabID)
                    return id
                }
                // The disk row disagrees with live lineage: it claims the lane as parent and is active.
                var persisted = AgentSession(id: childSessionID, name: "Cross-tier child", savedAt: Date())
                persisted.parentSessionID = lane.sessionID
                persisted.lastRunState = AgentSessionRunState.running.rawValue
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
                let blocked = await host.agentSessionLinkHasPersistedActiveChildSessions(
                    parentSessionID: lane.sessionID
                )
                XCTAssertTrue(blocked, "the dropped persisted edge must still reach the lane's subtree")
                let outcome = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(outcome, .notRetired(sessionID: lane.sessionID, reason: .laneInUseDiskChild))
                let inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "a pre-unlink refusal must keep the link")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == lane.tabID
                } == true, "a pre-unlink refusal must keep the tab")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == target.tabID
                } == true, "the ambiguous-lineage child must not be stashed")
            }
        }
    }

    /// A persisted header's nil parent is a complete top-level lineage claim, so `X -> nil` active
    /// on disk plus a hydrated `X -> lane idle` is ambiguous: the live edge survives and forces
    /// the block, and retiring the lane refuses with link and child tab intact.
    func testPersistedNilParentConflictKeepsLiveEdgeBlocking() async throws {
        try await withFixture { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Persisted nil parent", idempotencyKey: "persisted-nil-conflict-blocks"
                )
                let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                    tabID: nil, sessionID: nil, createIfNeeded: true,
                    sessionName: "Disk-orphaned child", parentSessionID: lane.sessionID,
                    expectedWorkspaceID: fixture.workspaceID
                )
                let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
                XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
                let child = try XCTUnwrap(viewModel.sessions[target.tabID])
                let childSessionID = try await Self.runAsyncOnSessionActor {
                    let id = try XCTUnwrap(child.activeAgentSessionID)
                    child.runState = .idle
                    child.isDirty = true
                    await viewModel.test_persistence.flushSave(for: target.tabID)
                    return id
                }
                // The disk row disagrees completely: it claims no parent edge and still says running.
                var persisted = AgentSession(id: childSessionID, name: "Disk-orphaned child", savedAt: Date())
                persisted.parentSessionID = nil
                persisted.lastRunState = AgentSessionRunState.running.rawValue
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
                let blocked = await host.agentSessionLinkHasPersistedActiveChildSessions(
                    parentSessionID: lane.sessionID
                )
                XCTAssertTrue(blocked, "a persisted no-parent claim must not erase the live lane edge")
                let outcome = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(outcome, .notRetired(sessionID: lane.sessionID, reason: .laneInUseDiskChild))
                let inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "a pre-unlink refusal must keep the link")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == lane.tabID
                } == true, "a pre-unlink refusal must keep the tab")
                XCTAssertTrue(fixture.window.workspaceManager.activeWorkspace?.composeTabs.contains {
                    $0.id == target.tabID
                } == true, "the disk-orphaned child must not be stashed")
            }
        }
    }

    /// A hydrated "no parent" vote against the persisted edge is a lineage conflict, not absent
    /// evidence: the edge survives and forces the block, so the lane refuses and the child is
    /// never stashed into it.
    func testHydratedNilParentConflictKeepsPersistedEdgeBlocking() async throws {
        try await withFixture { fixture in
            let host = WindowStatesManager.shared
            let viewModel = fixture.window.agentModeViewModel
            try await withLinkedOverseer(fixture: fixture) { linked in
                let lane = try await createLinkedLane(
                    fixture: fixture, overseer: linked,
                    name: "Persisted parent", idempotencyKey: "hydrated-nil-conflict-blocks"
                )
                let target = try await viewModel.mcpResolveOrCreateSessionTarget(
                    tabID: nil, sessionID: nil, createIfNeeded: true,
                    sessionName: "Repudiated child", parentSessionID: lane.sessionID,
                    expectedWorkspaceID: fixture.workspaceID
                )
                let committedTarget = await viewModel.commitConfiguredSessionCreation(target: target)
                XCTAssertTrue(committedTarget, "The descendant fixture must finish its real first payload save.")
                let child = try XCTUnwrap(viewModel.sessions[target.tabID])
                await Self.runAsyncOnSessionActor {
                    child.runState = .idle
                    child.isDirty = true
                    await viewModel.test_persistence.flushSave(for: target.tabID)
                    // The loaded session now reports itself top-level while disk still claims the edge.
                    child.parentSessionID = nil
                }
                let blocked = await host.agentSessionLinkHasPersistedActiveChildSessions(
                    parentSessionID: lane.sessionID
                )
                XCTAssertTrue(blocked, "a hydrated no-parent vote must not silently erase the disk edge")
                let outcome = await linked.bridge.retireLane(
                    observerEndpoint: linked.endpoint, targetSessionID: lane.sessionID
                )
                XCTAssertEqual(outcome, .notRetired(sessionID: lane.sessionID, reason: .laneInUseDiskChild))
                let inbound = await linked.authority.links(forTarget: lane.sessionID)
                XCTAssertEqual(inbound.items.count, 1, "a pre-unlink refusal must keep the link")
                let workspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertTrue(workspace.composeTabs.contains { $0.id == lane.tabID })
                XCTAssertFalse(workspace.stashedTabs.contains {
                    $0.tab.id == lane.tabID || $0.tab.id == target.tabID
                }, "the conflicted child must never be stashed into a disputed subtree")
            }
        }
    }

    // MARK: - agent_run startup worktree selection and inheritance (#1431 characterization)

    // Startup is not part of the default repository election: explicit/create startup stays declared-PRIMARY-only
    // and inheritance copies the parent's complete binding set. These tests characterize those rules through the
    // real `agent_run` starter and must pass unchanged before and after the election lands.

    func testStartupWorktreeSelectionKeepsDeclaredPrimaryAndRefusesSecondaryUnderReversedActorOrder() async throws {
        try await withStartupRepositories { fixture, repos in
            let created = await startObservingBindings(fixture, arguments: [
                "worktree_create": .bool(true), "worktree_branch": .string("e2e/startup-primary")
            ])
            XCTAssertTrue(Self.isStartupSentinel(created.error), "\(String(describing: created.error))")
            let binding = try XCTUnwrap(created.bindings.first, "no binding reached the starter")
            XCTAssertEqual(created.bindings.count, 1)
            XCTAssertEqual(Self.canonical(binding.logicalRootPath), Self.canonical(repos.alpha.path), "declared PRIMARY despite actor order")
            XCTAssertEqual(binding.repositoryID, repos.repositoryID(repos.alpha))

            let secondaryBefore = try repos.registrations(repos.beta)
            let secondary = await startObservingBindings(fixture, arguments: [
                "worktree_create": .bool(true), "worktree_repo_root": .string(repos.beta.path),
                "worktree_branch": .string("e2e/startup-secondary")
            ])
            XCTAssertFalse(secondary.reachedStarter)
            XCTAssertTrue(Self.text(secondary.error).contains("supports the primary workspace root only"), Self.text(secondary.error))
            XCTAssertEqual(try repos.registrations(repos.beta), secondaryBefore, "refused before creating a secondary checkout")

            // An identifying selector for a secondary checkout is searched only in PRIMARY, never bound under it.
            let sibling = try await startObservingBindings(fixture, arguments: [
                "worktree": .string("@id:\(repos.worktreeID(repos.betaPrime))")
            ])
            XCTAssertFalse(sibling.reachedStarter)
            XCTAssertTrue(Self.text(sibling.error).contains("No worktree found for id"), Self.text(sibling.error))
        }
    }

    func testStartupInheritanceCopiesFullParentSetUnlessExplicitOrDisabledAndKeepsAlreadyBoundTarget() async throws {
        try await withStartupRepositories { fixture, repos in
            let parentBindings = try [
                repos.binding(logical: repos.alpha, worktree: repos.alphaPrime),
                repos.binding(logical: repos.beta, worktree: repos.betaPrime)
            ]
            let parent = try await installStartupSession(fixture, name: "Startup parent", bindings: parentBindings)

            let inherited = await startObservingBindings(fixture, parentSessionID: parent.sessionID, arguments: [:])
            XCTAssertTrue(Self.isStartupSentinel(inherited.error), "\(String(describing: inherited.error))")
            XCTAssertEqual(
                Set(inherited.bindings.map(\.worktreeID)), Set(parentBindings.map(\.worktreeID)),
                "ordinary inheritance copies every parent binding, secondary root included"
            )
            XCTAssertEqual(
                Set(inherited.bindings.map { Self.canonical($0.logicalRootPath) }),
                Set([repos.alpha, repos.beta].map { Self.canonical($0.path) })
            )

            let explicit = await startObservingBindings(fixture, parentSessionID: parent.sessionID, arguments: [
                "worktree_create": .bool(true), "worktree_branch": .string("e2e/startup-explicit")
            ])
            XCTAssertTrue(Self.isStartupSentinel(explicit.error), "\(String(describing: explicit.error))")
            XCTAssertEqual(explicit.bindings.count, 1, "explicit arguments suppress inheritance")
            XCTAssertEqual(explicit.bindings.first.map { Self.canonical($0.logicalRootPath) }, Self.canonical(repos.alpha.path))
            XCTAssertFalse(parentBindings.map(\.worktreeID).contains(explicit.bindings.first?.worktreeID ?? ""))

            let skipped = await startObservingBindings(fixture, parentSessionID: parent.sessionID, arguments: [
                "inherit_worktree": .bool(false)
            ])
            XCTAssertTrue(Self.isStartupSentinel(skipped.error), "\(String(describing: skipped.error))")
            XCTAssertTrue(skipped.reachedStarter)
            XCTAssertEqual(skipped.bindings, [], "inherit_worktree=false skips copying")

            // An already-bound target keeps its own bindings under inherit_worktree=false and survives the failed
            // start, unlike the discarded fresh targets above.
            let targetBindings = try [repos.binding(logical: repos.beta, worktree: repos.betaPrime)]
            let existing = try await installStartupSession(fixture, name: "Already bound target", bindings: targetBindings)
            let existingTabID = await AgentSessionActor.run { existing.session.tabID }
            let retained = await startObservingBindings(
                fixture, parentSessionID: parent.sessionID, requestedTabID: existingTabID,
                arguments: ["inherit_worktree": .bool(false)]
            )
            XCTAssertTrue(Self.isStartupSentinel(retained.error), "\(String(describing: retained.error))")
            XCTAssertEqual(retained.targetSessionID, existing.sessionID)
            XCTAssertEqual(retained.bindings, targetBindings, "inherit_worktree=false does not clear an already-bound target")
            let viewModel = fixture.window.agentModeViewModel
            XCTAssertTrue(viewModel.sessions[existingTabID] === existing.session, "a preexisting target is retained")
            let existingBindings = await AgentSessionActor.run { existing.session.worktreeBindings }
            XCTAssertEqual(existingBindings, targetBindings)
            for fresh in [inherited, explicit, skipped] {
                let tabID = try XCTUnwrap(fresh.targetTabID)
                let freshSessionID = await AgentSessionActor.run { viewModel.test_session(for: tabID)?.activeAgentSessionID }
                XCTAssertNil(freshSessionID, "a fresh target is discarded after the failed start")
            }
            let finalParentBindings = await AgentSessionActor.run { parent.session.worktreeBindings }
            XCTAssertEqual(finalParentBindings, parentBindings)
        }
    }

    private static let startupSentinel = "STARTUP_WORKTREE_CHARACTERIZATION_REACHED_STARTER"

    private struct StartupRepositories {
        let git: ReviewGitRepositoryFixture
        let alpha: URL
        let beta: URL
        let alphaPrime: URL
        let betaPrime: URL

        func binding(logical: URL, worktree: URL) throws -> AgentSessionWorktreeBinding {
            let identity = try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: worktree))
            return AgentSessionWorktreeBinding(
                id: UUID().uuidString, repositoryID: identity.repository.repositoryID, repoKey: identity.repository.repoKey,
                logicalRootPath: logical.path, logicalRootName: logical.lastPathComponent,
                worktreeID: identity.worktreeID, worktreeRootPath: worktree.path,
                commonGitDir: identity.repository.commonGitDir, isMainWorktree: identity.isMain, source: "test"
            )
        }

        func worktreeID(_ root: URL) throws -> String {
            try XCTUnwrap(GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: root)).worktreeID
        }

        func repositoryID(_ root: URL) -> String? {
            GitWorktreeIdentityResolver.resolve(atWorkTreeRoot: root)?.repository.repositoryID
        }

        func registrations(_ root: URL) throws -> String {
            try git.runGit(["worktree", "list", "--porcelain"], at: root)
        }
    }

    private struct StartupObservation {
        var reachedStarter = false
        var targetTabID: UUID?
        var targetSessionID: UUID?
        var bindings: [AgentSessionWorktreeBinding] = []
        var error: Error?
    }

    /// Declared [alpha, beta] installed [beta, alpha], each with one linked checkout, plus an available model.
    private func withStartupRepositories(_ body: (Fixture, StartupRepositories) async throws -> Void) async throws {
        let git = try ReviewGitRepositoryFixture(
            name: "StartupWorktreeCharacterization",
            parentDirectory: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        )
        defer { git.cleanup() }
        let alpha = try git.makeRepository(named: "alpha", files: ["alpha.txt": "alpha\n"])
        let beta = try git.makeRepository(named: "beta", files: ["beta.txt": "beta\n"])
        func linked(_ name: String, from root: URL) throws -> URL {
            let path = git.sandbox.appendingPathComponent(name, isDirectory: true)
            try git.runGit(["worktree", "add", "-b", "e2e/\(name)", path.path, "HEAD"], at: root)
            return path
        }
        let repos = try StartupRepositories(
            git: git, alpha: alpha, beta: beta,
            alphaPrime: linked("alpha-wt", from: alpha), betaPrime: linked("beta-wt", from: beta)
        )
        try await withFixture(ephemeral: false, repoPaths: [alpha.path, beta.path]) { fixture in
            let store = fixture.window.promptManager.workspaceFileContextStore
            let declared = Set([alpha.path, beta.path])
            for root in await store.roots() where declared.contains(root.standardizedFullPath) {
                await store.unloadRoot(id: root.id)
            }
            for root in [beta, alpha] {
                _ = try await store.loadRoot(path: root.path)
            }
            let actor = await store.roots().filter { $0.kind == .primaryWorkspace }.map(\.standardizedFullPath)
            XCTAssertEqual(actor, [beta.path, alpha.path], "actor install order must be reversed")
            AgentModelCatalogRuntime.shared.record([
                AgentModelOption(rawValue: "sonnet:high", displayName: "Fixture model", description: nil, isPlaceholderDefault: false, isProviderDefault: false)
            ], for: .claudeCode, generation: AgentModelCatalogRuntime.shared.productionGeneration(for: .claudeCode))
            defer { AgentModelCatalogRuntime.shared.invalidate(.claudeCode) }
            fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
            try await AsyncTestWait.waitUntil("startup model availability") {
                fixture.window.apiSettingsViewModel.agentAvailability.claudeCodeAvailable
            }
            try await body(fixture, repos)
        }
    }

    private func installStartupSession(
        _ fixture: Fixture, name: String, bindings: [AgentSessionWorktreeBinding]
    ) async throws -> (sessionID: UUID, session: AgentTabSession) {
        let manager = fixture.window.workspaceManager
        let index = try XCTUnwrap(manager.workspaces.firstIndex { $0.id == fixture.workspaceID })
        let sessionID = UUID()
        let tab = ComposeTabState(name: name, activeAgentSessionID: sessionID)
        manager.workspaces[index].composeTabs.append(tab)
        fixture.window.promptManager.loadComposeTabsFromWorkspace(manager.workspaces[index], syncPromptText: false)
        let viewModel = fixture.window.agentModeViewModel
        let session = await viewModel.session(for: tab.id)
        let binding = await viewModel.test_installPersistentSessionBinding(sessionID: sessionID, on: session)
        _ = try XCTUnwrap(binding)
        await AgentSessionActor.run {
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.worktreeBindings = bindings
        }
        XCTAssertTrue(try viewModel.authoritativeLiveSession(for: sessionID) === session)
        return (sessionID, session)
    }

    /// Runs the real `agent_run` start through worktree preparation and records the target bindings at the
    /// injected starter, which then stops before any provider work.
    private func startObservingBindings(
        _ fixture: Fixture,
        parentSessionID: UUID? = nil,
        requestedTabID: UUID? = nil,
        arguments: [String: Value]
    ) async -> StartupObservation {
        var observation = StartupObservation()
        let launchTabID = fixture.window.workspaceManager.activeWorkspace?.activeComposeTabID ?? UUID()
        var start = AgentRunMCPToolService(
            toolName: MCPWindowToolName.agentRun,
            captureRequestMetadata: { .init(connectionID: UUID(), clientName: "startup-worktree-characterization", windowID: fixture.window.windowID) },
            requireTargetWindow: { fixture.window }, resolveRequestedTabID: { _ in requestedTabID },
            resolveSpawnParentSourceTabID: { _ in nil }, resolveSpawnParentSessionID: { _, _ in parentSessionID },
            withHeartbeat: { _, _, _, _, operation in try await operation() },
            startRun: { target, _, _, viewModel, _, _, _, _, _, _, _ in
                observation.reachedStarter = true
                observation.targetTabID = target.tabID
                observation.targetSessionID = target.sessionID
                observation.bindings = target.sessionID.map { viewModel.worktreeBindings(forAgentSessionID: $0) } ?? []
                throw MCPError.internalError(Self.startupSentinel)
            }
        )
        start.resolveOracleReviewLaunchSource = { _, _ in
            let snapshot = AgentRunOracleReviewLaunchSnapshot(
                route: .explicitWindowActiveCompose, windowID: fixture.window.windowID,
                workspaceID: fixture.workspaceID, tabID: launchTabID, selectionRevision: 0,
                promptText: "", selection: StoredSelection(), sourceAgentSessionID: nil, routedRunID: nil
            )
            return ResolvedAgentRunOracleReviewLaunchSource(snapshot: snapshot, source: .unavailable(.init(
                delegationID: UUID(), sourceTabID: launchTabID, workspaceID: fixture.workspaceID,
                sourceAgentSessionID: nil, sourceAgentRunID: nil, reason: .sourceCaptureFailed("Startup characterization fixture")
            )))
        }
        var args = arguments
        args["op"] = .string("start")
        args["model_id"] = .string("claudeCode:sonnet:high")
        args["message"] = .string("Startup worktree characterization")
        do {
            _ = try await start.execute(args: args)
        } catch {
            observation.error = error
        }
        return observation
    }

    private static func isStartupSentinel(_ error: Error?) -> Bool {
        text(error).contains(startupSentinel)
    }

    private static func text(_ error: Error?) -> String {
        error.map { "\($0) \($0.localizedDescription)" } ?? "no error"
    }

    private static func canonical(_ path: String) -> String {
        GitRepoRootAuthorization.canonicalPath(path)
    }
}
