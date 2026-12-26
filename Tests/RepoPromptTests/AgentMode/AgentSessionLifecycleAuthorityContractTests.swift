import AppKit
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

@AgentSessionActor
final class AgentSessionLifecycleAuthorityContractTests: XCTestCase {
    #if DEBUG
        func testProviderSwitchRequiresOwnedTeardownAndAcceptedWorkToSettle() async throws {
            let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
            let session = harness.makeSession(agent: .openCode)
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            let runID = UUID()
            session.installRunID(runID)
            session.runState = .running
            let ownership = session.beginRunAttempt(source: "provider-switch-terminal-test")
            let release = AgentSessionLinkStopSignal<Void>()
            defer { release.finish(()) }
            session.installRunAttemptTerminalResources(ownership: ownership) { _ in { await release.value() } }
            XCTAssertFalse(harness.service.providerSwitchTerminalIsSettled(session))
            let cancellation = Task { await harness.service.cancelRun(tabID: session.tabID, session: session, completion: .terminalTeardownCompleted) }
            try await AsyncTestWait.waitUntil("terminal published before owned teardown") {
                session.runState == .cancelled && !session.terminalCommitInProgress
            }
            XCTAssertNil(session.activeRunOwnership)
            XCTAssertFalse(harness.service.providerSwitchTerminalIsSettled(session), "Terminal publication does not prove teardown settled")
            release.finish(())
            await cancellation.value
            XCTAssertTrue(harness.service.providerSwitchTerminalIsSettled(session))
            session.mcpFollowUpRunPending = true
            XCTAssertFalse(harness.service.providerSwitchTerminalIsSettled(session))
            session.mcpFollowUpRunPending = false
            XCTAssertTrue(harness.service.providerSwitchTerminalIsSettled(session))
        }
    #endif

    func testCanonicalPresenceRearmsMissingWorkspaceRepair() async {
        let authority = AgentSessionLifecycleAuthority()
        let tab = ComposeTabState(isPinned: true)
        let workspace = WorkspaceModel(name: "Protected", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        let claim = AgentSessionLifecycleAuthority.ProtectionClaim(
            identity: .init(workspaceID: workspace.id, tabID: tab.id, sessionID: nil, persistentBindingGeneration: nil, bindingTransitionGeneration: 0),
            tab: tab, isLive: false, isActive: true, isPinned: true, hasActiveRun: false
        )
        func reconcile(_ projected: [WorkspaceModel], baseline: AgentSessionLifecycleAuthority.ProjectionRepairBaseline) -> AgentSessionLifecycleAuthority.ProjectionOutcome {
            authority.reconcileProjection(projectedWorkspaces: projected, currentWorkspaces: [workspace], claims: [claim], repairBaselines: [workspace.id: baseline])
        }
        XCTAssertEqual(reconcile([], baseline: .absent).newlyRequiredRepairWorkspaceIDs, [workspace.id])
        XCTAssertTrue(reconcile([], baseline: .absent).newlyRequiredRepairWorkspaceIDs.isEmpty)
        XCTAssertTrue(reconcile([workspace], baseline: .working(revision: 1, digest: "restored")).newlyRequiredRepairWorkspaceIDs.isEmpty)
        XCTAssertEqual(reconcile([], baseline: .absent).newlyRequiredRepairWorkspaceIDs, [workspace.id])
    }

    func testAlreadySavedWorkspaceIsAdmittedWhenBindingIsCurrent() async {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .notRequired(workspaceID: workspaceID),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: true
            ),
            .commit
        )
    }

    func testPersistedTargetWorkspaceIsAdmittedWhenBindingIsCurrent() async {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .persisted(
                    workspaceID: workspaceID,
                    stateVersion: 7
                ),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: true
            ),
            .commit
        )
    }

    func testRejectedPersistenceRollsBack() async {
        let authority = AgentSessionLifecycleAuthority()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .rejected(reason: "save rejected"),
                targetWorkspaceID: UUID(),
                bindingStillCurrent: true
            ),
            .rollback(.workspacePersistenceRejected)
        )
    }

    func testStaleBindingRollsBackAfterAcceptedPersistence() async {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .notRequired(workspaceID: workspaceID),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: false
            ),
            .rollback(.sessionIdentityChanged)
        )
    }

    func testPersistedDifferentWorkspaceRollsBack() async {
        let authority = AgentSessionLifecycleAuthority()
        let workspaceID = UUID()

        XCTAssertEqual(
            authority.decideAdmission(
                persistence: .persisted(
                    workspaceID: UUID(),
                    stateVersion: 7
                ),
                targetWorkspaceID: workspaceID,
                bindingStillCurrent: true
            ),
            .rollback(.workspaceChanged)
        )
    }
}

#if DEBUG
    @MainActor
    final class AgentProjectionRepairIdempotenceTests: XCTestCase {
        func testUnrelatedProjectionsNotifyAndDirtyOnlyChangedRepairs() {
            var canonical = catalog(count: 2)
            let manager = makeManager(canonical, windowID: -701)
            var events = 0
            protect(manager, count: 1) { _ in events += 1 }
            let protectedID = canonical[0].id
            let initialVersion = manager.debugStateVersionForWorkspace(protectedID)
            project(canonical, to: manager, sequence: 1)
            XCTAssertEqual(events, 1)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(protectedID), initialVersion + 1)
            let firstRepair = manager.workspaces[0].composeTabs
            for sequence in 2 ... 6 {
                canonical[1].name = "Unrelated \(sequence)"
                project(canonical, to: manager, sequence: UInt64(sequence))
            }
            XCTAssertEqual(manager.workspaces[0].composeTabs, firstRepair)
            XCTAssertEqual(events, 1, "Identical outstanding repairs must not log again")
            XCTAssertEqual(manager.debugStateVersionForWorkspace(protectedID), initialVersion + 1)

            manager.workspaces[0].composeTabs[0].promptText = "Changed protected payload"
            project(canonical, to: manager, sequence: 7)
            XCTAssertEqual(events, 2)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(protectedID), initialVersion + 2)
            project(canonical, to: manager, sequence: 8)
            XCTAssertEqual(events, 2)

            // Higher canonical revision must re-arm even when damaged bytes repeat.
            project(canonical, to: manager, sequence: 9, protectedRevision: 2)
            XCTAssertEqual(events, 3)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(protectedID), initialVersion + 3)
        }

        func testUnpinExpiresProtectionWithoutResurrectingOverlay() {
            let canonical = catalog(count: 2)
            let manager = makeManager(canonical, windowID: -702)
            protect(manager, count: 1)
            let protectedID = canonical[0].id
            project(canonical, to: manager, sequence: 1)
            let repairedVersion = manager.debugStateVersionForWorkspace(protectedID)
            manager.workspaces[0].composeTabs[0].isPinned = false
            project(canonical, to: manager, sequence: 2)
            XCTAssertEqual(manager.workspaces[0].composeTabs, canonical[0].composeTabs)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(protectedID), repairedVersion)
            // Reacquiring a claim starts a new protection lifetime at the same baseline.
            manager.workspaces[0].composeTabs[0].isPinned = true
            project(canonical, to: manager, sequence: 3)
            XCTAssertEqual(manager.debugStateVersionForWorkspace(protectedID), repairedVersion + 1)
        }

        func testRepeatedProjectionAtThreeWindowScaleStaysWithinBudget() {
            var canonical = catalog(count: 300)
            let managers = (0 ..< 3).map { makeManager(canonical, windowID: -710 - $0) }
            var events = 0
            var recordEvents = false
            for manager in managers {
                protect(manager, count: 25, liveCount: 5) { _ in
                    if recordEvents { events += 1 }
                }
                project(canonical, to: manager, sequence: 1)
            }
            let versions = managers.map { manager in
                canonical.prefix(25).map { manager.debugStateVersionForWorkspace($0.id) }
            }
            recordEvents = true
            let clock = ContinuousClock()
            let start = clock.now
            for sequence in 2 ... 21 {
                canonical[299].name = "Unrelated \(sequence)"
                for manager in managers {
                    project(canonical, to: manager, sequence: UInt64(sequence))
                }
            }
            let elapsed = start.duration(to: clock.now)
            let bumps = managers.enumerated().reduce(0) { total, item in
                total + canonical.prefix(25).enumerated().reduce(0) { subtotal, workspace in
                    subtotal + item.element.debugStateVersionForWorkspace(workspace.element.id) - versions[item.offset][workspace.offset]
                }
            }
            print("PROJECTION_SCALE windows=3 chats=300 protectedPerWindow=25 passes=60 elapsed=\(elapsed) diagnostics=\(events) dirtyBumps=\(bumps)")
            XCTAssertEqual(events, 0)
            XCTAssertEqual(bumps, 0)
            XCTAssertLessThan(elapsed, .seconds(5))
            for manager in managers {
                XCTAssertTrue(manager.workspaces.prefix(25).allSatisfy { $0.composeTabs[0].isPinned })
            }
        }

        func testRunningSessionProjectionPreservesUnsavedForegroundDraftTabAndTypedMessage() async throws {
            let runningSessionID = UUID()
            let runningTab = ComposeTabState(
                name: "t113",
                activeAgentSessionID: runningSessionID
            )
            let workspace = WorkspaceModel(
                name: "Active",
                repoPaths: [],
                composeTabs: [runningTab],
                activeComposeTabID: runningTab.id
            )
            let manager = makeManager([workspace], windowID: -720)
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.attachWorkspaceManager(manager)
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)

            let agentVM = AgentModeViewModel(
                testWindowID: -720,
                codexControllerFactory: { _, _, _, _, _, _ in
                    preconditionFailure("Projection tests must not launch a Codex session")
                },
                testPromptManager: prompt,
                testWorkspaceManager: manager
            )
            agentVM.setupObservers()
            agentVM.setAgentModeActive(true)
            await agentVM.test_ensureRuntimeBootstrapped()
            let runningSession = await agentVM.session(for: runningTab.id)
            await AgentSessionActor.run {
                runningSession.testInstallPersistentSessionBinding(sessionID: runningSessionID)
                runningSession.runState = .running
            }

            // User opens a new unsaved foreground draft session and starts typing a message.
            let creationResult = await prompt.createBlankComposeTab(
                schedulesWorkspaceSave: false,
                onAgentDraftCreated: { tab in
                    let draft = await agentVM.makeSession(for: tab.id)
                    await AgentSessionActor.run {
                        draft.initializeUnboundConversation(isForegroundDraft: true)
                    }
                    await agentVM.installRuntimeSessionAsync(draft)
                    return true
                }
            )
            guard case let .created(draftTab) = creationResult else {
                return XCTFail("Expected blank foreground draft tab creation to succeed")
            }
            XCTAssertEqual(prompt.activeComposeTabID, draftTab.id)
            XCTAssertEqual(agentVM.currentTabID, draftTab.id)

            let typedMessage = "Please fix the interference bug without losing this message"
            agentVM.storeDraftText(for: draftTab.id, typedMessage)
            let storedDraftText = await AgentSessionActor.run { agentVM.test_drafts.text(for: draftTab.id) }
            XCTAssertEqual(storedDraftText, typedMessage)

            // Meanwhile, the running session (t113) commits a canonical workspace update (e.g.
            // MCP read_file auto-selection + spawned subagent tab) that does NOT include draftTab.
            var canonicalAfterRunningMutation = workspace
            let subagentTab = ComposeTabState(
                name: "t113 explore",
                activeAgentSessionID: UUID()
            )
            canonicalAfterRunningMutation.composeTabs = [runningTab, subagentTab]
            canonicalAfterRunningMutation.activeComposeTabID = runningTab.id

            let repairEvents = OSAllocatedUnfairLock(initialState: 0)
            await AgentSessionActor.run {
                AgentSessionLifecycleAuthority.setEventObserverForTesting { _ in
                    repairEvents.withLock { $0 += 1 }
                }
            }
            defer {
                Task { @AgentSessionActor in
                    AgentSessionLifecycleAuthority.setEventObserverForTesting(nil)
                }
            }

            project([canonicalAfterRunningMutation], to: manager, sequence: 1)
            await AgentSessionActor.run {}

            // The unsaved foreground draft tab and its active selection must survive projection.
            let projectedWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            XCTAssertTrue(projectedWorkspace.composeTabs.contains(where: { $0.id == draftTab.id }))
            XCTAssertTrue(projectedWorkspace.composeTabs.contains(where: { $0.id == subagentTab.id }))
            XCTAssertEqual(projectedWorkspace.activeComposeTabID, draftTab.id)
            XCTAssertEqual(repairEvents.withLock { $0 }, 0, "Preserving an unsaved local draft must not emit a stale-projection repair warning")

            // Simulate periodic poll/save or background refresh syncing compose tabs into PromptViewModel.
            prompt.refreshComposeTabsFromWorkspace(projectedWorkspace)
            XCTAssertEqual(prompt.activeComposeTabID, draftTab.id, "Active tab must not be jerked back to the running session")
            XCTAssertEqual(agentVM.currentTabID, draftTab.id)
            let draftAfterRefresh = await AgentSessionActor.run { agentVM.test_drafts.text(for: draftTab.id) }
            XCTAssertEqual(draftAfterRefresh, typedMessage)
            XCTAssertNotNil(manager.composeTab(with: draftTab.id))

            // Even after unpublished-tab tracking is cleared (e.g. post-save), the active
            // foreground-draft predicate still protects the draft while the user is typing in it.
            manager.localUnpublishedComposeTabIDs.removeAll()
            project([canonicalAfterRunningMutation], to: manager, sequence: 2)
            let predicateProtectedWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            XCTAssertTrue(predicateProtectedWorkspace.composeTabs.contains(where: { $0.id == draftTab.id }))
            XCTAssertEqual(predicateProtectedWorkspace.activeComposeTabID, draftTab.id)

            // Once first send publishes draftTab with a bound Agent session ID into canonical storage,
            // projection adopts canonical's bound carrier instead of overwriting it back to nil.
            let boundSessionID = UUID()
            var boundDraftTab = draftTab
            boundDraftTab.activeAgentSessionID = boundSessionID
            var canonicalAfterFirstSend = canonicalAfterRunningMutation
            canonicalAfterFirstSend.composeTabs.append(boundDraftTab)
            canonicalAfterFirstSend.activeComposeTabID = draftTab.id

            project([canonicalAfterFirstSend], to: manager, sequence: 3)
            let boundWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            XCTAssertEqual(
                boundWorkspace.composeTabs.first(where: { $0.id == draftTab.id })?.activeAgentSessionID,
                boundSessionID
            )
            XCTAssertEqual(boundWorkspace.activeComposeTabID, draftTab.id)
            await agentVM.prepareForWindowClose()
        }

        func testExplicitlyClosedForegroundDraftTabIsNotResurrectedBySubsequentProjection() async throws {
            let runningTab = ComposeTabState(
                name: "t113",
                activeAgentSessionID: UUID()
            )
            let workspace = WorkspaceModel(
                name: "Active",
                repoPaths: [],
                composeTabs: [runningTab],
                activeComposeTabID: runningTab.id
            )
            let manager = makeManager([workspace], windowID: -721)
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.attachWorkspaceManager(manager)
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)

            let agentVM = AgentModeViewModel(
                testWindowID: -721,
                codexControllerFactory: { _, _, _, _, _, _ in
                    preconditionFailure("Projection tests must not launch a Codex session")
                },
                testPromptManager: prompt,
                testWorkspaceManager: manager
            )
            agentVM.setupObservers()
            agentVM.setAgentModeActive(true)
            await agentVM.test_ensureRuntimeBootstrapped()

            let creationResult = await prompt.createBlankComposeTab(
                schedulesWorkspaceSave: false,
                onAgentDraftCreated: { tab in
                    let draft = await agentVM.makeSession(for: tab.id)
                    await AgentSessionActor.run {
                        draft.initializeUnboundConversation(isForegroundDraft: true)
                    }
                    await agentVM.installRuntimeSessionAsync(draft)
                    return true
                }
            )
            guard case let .created(draftTab) = creationResult else {
                return XCTFail("Expected blank foreground draft tab creation to succeed")
            }

            _ = await prompt.closeComposeTab(draftTab.id)
            XCTAssertEqual(prompt.activeComposeTabID, runningTab.id)
            let draftSessionAfterClose = await AgentSessionActor.run { agentVM.test_session(for: draftTab.id) }
            XCTAssertNil(draftSessionAfterClose)

            project([workspace], to: manager, sequence: 1)
            let projectedWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            XCTAssertFalse(projectedWorkspace.composeTabs.contains(where: { $0.id == draftTab.id }))
            XCTAssertEqual(projectedWorkspace.activeComposeTabID, runningTab.id)
            await agentVM.prepareForWindowClose()
        }

        func testPinnedUnsentForegroundDraftSurvivesRunningProjectionAndAcceptsFirstSendBinding() async throws {
            let runningSessionID = UUID()
            let runningTab = ComposeTabState(
                name: "Running Session",
                activeAgentSessionID: runningSessionID,
                promptText: "Running prompt"
            )
            let workspace = WorkspaceModel(
                name: "Shared Workspace",
                repoPaths: [],
                composeTabs: [runningTab],
                activeComposeTabID: runningTab.id
            )

            let windowID = WindowState.reserveWindowIDForTesting()
            let manager = makeManager([workspace], windowID: windowID)
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.attachWorkspaceManager(manager)
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)

            let agentVM = AgentModeViewModel(
                testWindowID: windowID,
                codexControllerFactory: { _, _, _, _, _, _ in
                    preconditionFailure("Projection tests must not launch a Codex session")
                },
                testPromptManager: prompt,
                testWorkspaceManager: manager
            )
            agentVM.setupObservers()
            agentVM.setAgentModeActive(true)
            await agentVM.test_ensureRuntimeBootstrapped()

            let creationResult = await prompt.createBlankComposeTab(
                schedulesWorkspaceSave: false,
                onAgentDraftCreated: { tab in
                    let draft = await agentVM.makeSession(for: tab.id)
                    await AgentSessionActor.run {
                        draft.initializeUnboundConversation(isForegroundDraft: true)
                    }
                    await agentVM.installRuntimeSessionAsync(draft)
                    return true
                }
            )
            guard case let .created(draftTab) = creationResult else {
                return XCTFail("Expected blank foreground draft tab creation to succeed")
            }

            // Pin the unsent draft before sending a message.
            prompt.setComposeTabPinned(true, for: draftTab.id)
            XCTAssertEqual(manager.composeTab(with: draftTab.id)?.isPinned, true)

            // A canonical projection from another running session that lacks the draft preserves it + its pin.
            var canonicalWithoutDraft = workspace
            canonicalWithoutDraft.composeTabs[0].promptText = "Updated by running session"
            project([canonicalWithoutDraft], to: manager, sequence: 1)

            let preservedWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let preservedDraft = try XCTUnwrap(preservedWorkspace.composeTabs.first { $0.id == draftTab.id })
            XCTAssertTrue(preservedDraft.isPinned)
            XCTAssertNil(preservedDraft.activeAgentSessionID)
            XCTAssertEqual(preservedWorkspace.activeComposeTabID, draftTab.id)

            // A delayed full-document save must not overwrite presentation edits.
            // The running session still owns unrelated canonical content.
            prompt.renameComposeTab(draftTab.id, to: "Pinned draft")

            // The sidebar withholds draft rows until this workspace owns the session index.
            let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
            agentVM.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: preservedWorkspace)
            let before = agentVM.sidebarSessions(for: prompt.currentComposeTabs)
            let original = try XCTUnwrap(before.first { $0.tabID == draftTab.id })
            XCTAssertTrue(original.isPinned)
            XCTAssertNil(original.color)
            XCTAssertTrue(before.contains { $0.tabID == runningTab.id })
            let modified = manager.composeTab(with: draftTab.id)?.lastModified
            XCTAssertTrue(agentVM.setSidebarSessionColor(
                .blue, workspaceID: workspace.id, tabID: draftTab.id, expectedSessionID: nil
            ))
            let after = agentVM.sidebarSessions(for: prompt.currentComposeTabs)
            XCTAssertEqual(after.map(\.tabID), before.map(\.tabID))
            XCTAssertEqual(prompt.currentComposeTabs.first { $0.id == draftTab.id }?.color, "blue")
            let colored = try XCTUnwrap(after.first { $0.tabID == draftTab.id })
            XCTAssertEqual(colored.color, .blue)
            XCTAssertEqual(manager.composeTab(with: draftTab.id)?.lastModified, modified)
            var oldTab = draftTab
            oldTab.promptText = "canonical prompt"
            var older = canonicalWithoutDraft
            older.composeTabs.append(oldTab)
            project([older], to: manager, sequence: 2)
            let edited = try XCTUnwrap(manager.composeTab(with: draftTab.id))
            XCTAssertTrue(edited.isPinned)
            XCTAssertEqual(edited.name, "Pinned draft")
            XCTAssertEqual(edited.color, "blue")
            XCTAssertEqual(edited.promptText, "canonical prompt")

            // The first-send carrier can still predate these presentation edits.
            let firstSendSessionID = UUID()
            var boundCanonicalTab = oldTab
            boundCanonicalTab.activeAgentSessionID = firstSendSessionID
            var canonicalWithBoundDraft = canonicalWithoutDraft
            canonicalWithBoundDraft.composeTabs.append(boundCanonicalTab)
            project([canonicalWithBoundDraft], to: manager, sequence: 3)

            let boundWorkspace = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let boundTab = try XCTUnwrap(boundWorkspace.composeTabs.first { $0.id == draftTab.id })
            XCTAssertTrue(boundTab.isPinned)
            XCTAssertEqual(boundTab.activeAgentSessionID, firstSendSessionID)
            XCTAssertEqual(boundTab.name, "Pinned draft")
            XCTAssertFalse(boundTab.isForegroundAgentDraft)
            XCTAssertEqual(boundTab.promptText, "canonical prompt")
            XCTAssertEqual(boundTab.color, "blue")
            XCTAssertFalse(agentVM.setSidebarSessionColor(
                .red, workspaceID: workspace.id, tabID: draftTab.id, expectedSessionID: nil
            ), "An unbound row menu cannot recolour a newly bound session")
            XCTAssertEqual(manager.composeTab(with: draftTab.id)?.color, "blue")
            await agentVM.prepareForWindowClose()
        }

        func testClearingDraftColorSurvivesOlderProjectionWithoutMaskingOtherFields() throws {
            var draft = ComposeTabState(name: "Draft", color: "teal")
            draft.isForegroundAgentDraft = true
            var workspace = WorkspaceModel(name: "Drafts", repoPaths: [], composeTabs: [draft], activeComposeTabID: draft.id)
            let manager = makeManager([workspace], windowID: WindowState.reserveWindowIDForTesting())
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.attachWorkspaceManager(manager)
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
            prompt.promptText = "Unsaved local text"
            XCTAssertTrue(prompt.setComposeTabColor(nil, for: draft.id))
            XCTAssertEqual(prompt.promptText, "Unsaved local text")
            workspace.composeTabs[0].name = "Canonical name"
            project([workspace], to: manager, sequence: 1)
            let applied = try XCTUnwrap(manager.composeTab(with: draft.id))
            XCTAssertNil(applied.color)
            XCTAssertEqual(applied.name, "Canonical name")
        }

        func testSavedForegroundDraftReopensAndCanUnpinWithoutExposingPlainComposeTabs() async throws {
            var draft = ComposeTabState(name: "Draft", isPinned: true)
            draft.isForegroundAgentDraft = true
            let plain = ComposeTabState(name: "Plain")
            let original = WorkspaceModel(name: "Reopen", repoPaths: [], composeTabs: [draft, plain], activeComposeTabID: plain.id)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: JSONEncoder().encode(original))
            let windowID = WindowState.reserveWindowIDForTesting()
            let manager = makeManager([workspace], windowID: windowID)
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.attachWorkspaceManager(manager)
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
            let vm = AgentModeViewModel(
                testWindowID: windowID,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Unexpected provider launch") },
                testPromptManager: prompt,
                testWorkspaceManager: manager
            )
            vm.setupObservers()
            vm.setAgentModeActive(true)
            let draftID = draft.id
            await vm.handleWorkspaceSwitch(workspace)
            let beforeProjectSession = await AgentSessionActor.run { vm.test_session(for: draftID) }
            XCTAssertNil(beforeProjectSession)
            var missing = workspace
            missing.composeTabs.removeAll { $0.id == draftID }
            project([missing], to: manager, sequence: 1)
            XCTAssertEqual(manager.composeTab(with: draftID)?.isPinned, true)
            XCTAssertEqual(manager.activeWorkspace?.activeComposeTabID, plain.id)
            let afterProjectSession = await AgentSessionActor.run { vm.test_session(for: draftID) }
            XCTAssertNil(afterProjectSession)
            let draftSession = await vm.session(for: draftID)
            let plainSession = await vm.session(for: plain.id)
            let (draftIsUnsent, plainIsUnsent) = await AgentSessionActor.run {
                (draftSession.isUnsentForegroundComposer, plainSession.isUnsentForegroundComposer)
            }
            XCTAssertTrue(draftIsUnsent)
            XCTAssertFalse(plainIsUnsent)
            XCTAssertEqual(vm.sidebarSessions(for: workspace.composeTabs).map(\.tabID), [draft.id])
            prompt.setComposeTabPinned(false, for: draft.id)
            XCTAssertEqual(manager.composeTab(with: draft.id)?.isPinned, false)
            project([workspace], to: manager, sequence: 2)
            XCTAssertEqual(manager.composeTab(with: draft.id)?.isPinned, false)
            await vm.prepareForWindowClose()
        }

        func testBackgroundForkDoesNotInheritForegroundDraftProtectionDuringRollback() async throws {
            var draft = ComposeTabState(name: "Source")
            draft.isForegroundAgentDraft = true
            let workspace = WorkspaceModel(name: "Fork", repoPaths: [], composeTabs: [draft], activeComposeTabID: draft.id)
            let manager = makeManager([workspace], windowID: WindowState.reserveWindowIDForTesting())
            manager.activeWorkspace = workspace
            let prompt = manager.promptViewModel
            prompt.attachWorkspaceManager(manager)
            prompt.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
            let fork = await prompt.createBackgroundForkComposeTab(sourceTabID: draft.id, schedulesWorkspaceSave: false)
            let provisional = try XCTUnwrap(fork)
            XCTAssertFalse(provisional.isForegroundAgentDraft)
            XCTAssertFalse(manager.localUnpublishedComposeTabIDs[workspace.id]?.contains(provisional.id) == true)
            project([workspace], to: manager, sequence: 1)
            XCTAssertNil(manager.composeTab(with: provisional.id))
            project([workspace], to: manager, sequence: 2)
            XCTAssertNil(manager.composeTab(with: provisional.id))
            XCTAssertTrue(manager.composeTab(with: draft.id)?.isForegroundAgentDraft == true)
        }

        private func catalog(count: Int) -> [WorkspaceModel] {
            (0 ..< count).map { index in
                var workspace = WorkspaceModel(name: "Workspace \(index)", repoPaths: [])
                let tab = ComposeTabState(
                    lastModified: Date(timeIntervalSince1970: 100),
                    activeChatSessionID: UUID(),
                    activeAgentSessionID: UUID(),
                    promptText: String(repeating: "Fixture prompt ", count: 20)
                )
                workspace.composeTabs = [tab, ComposeTabState(lastModified: tab.lastModified)]
                workspace.activeComposeTabID = tab.id
                return workspace
            }
        }

        private func protect(
            _ manager: WorkspaceManagerViewModel,
            count: Int,
            liveCount: Int = 0,
            onEvent: ((AgentSessionLifecycleAuthority.Event) -> Void)? = nil
        ) {
            for index in 0 ..< count {
                manager.workspaces[index].composeTabs[0].isPinned = true
                manager.workspaces[index].composeTabs[0].lastModified = Date(timeIntervalSince1970: 200)
            }
            let reconciler = MainActorLifecycleProjectionReconciler()
            let liveIDs = Set(manager.workspaces.prefix(liveCount).map(\.id))
            manager.setAgentSessionProjectionReconciler { projected, current, repairBaselines in
                let claims = current.flatMap { workspace in
                    workspace.composeTabs.map { tab in
                        AgentSessionLifecycleAuthority.ProtectionClaim(
                            identity: .init(workspaceID: workspace.id, tabID: tab.id, sessionID: tab.activeAgentSessionID, persistentBindingGeneration: nil, bindingTransitionGeneration: 0),
                            tab: tab,
                            isLive: liveIDs.contains(workspace.id) && tab.id == workspace.activeComposeTabID,
                            isActive: tab.id == workspace.activeComposeTabID,
                            isPinned: tab.isPinned,
                            hasActiveRun: false
                        )
                    }
                }
                return reconciler.reconcileProjection(
                    projectedWorkspaces: projected,
                    currentWorkspaces: current,
                    claims: claims,
                    repairBaselines: repairBaselines,
                    recordEvent: { event in onEvent?(event) }
                )
            }
        }

        private func project(_ canonical: [WorkspaceModel], to manager: WorkspaceManagerViewModel, sequence: UInt64, protectedRevision: UInt64 = 1) {
            manager.applyDomainWorkspaceProjection(
                canonical,
                fileURLsByWorkspaceID: [:],
                revisionsByWorkspaceID: Dictionary(uniqueKeysWithValues: canonical.enumerated().map { index, workspace in
                    (workspace.id, DomainRevisionState(workingRevision: index == canonical.count - 1 ? sequence : protectedRevision, savedRevision: 0, dirtyRevision: 1))
                }),
                digestsByWorkspaceID: Dictionary(uniqueKeysWithValues: canonical.enumerated().map { index, workspace in
                    (workspace.id, index == canonical.count - 1 ? "unrelated-\(sequence)" : "protected-\(protectedRevision)")
                }),
                healthByWorkspaceID: [:],
                catalogRevision: sequence,
                preferredActiveWorkspaceID: nil,
                publicationSequence: sequence
            )
        }

        private func makeManager(_ workspaces: [WorkspaceModel], windowID: Int) -> WorkspaceManagerViewModel {
            let files = WorkspaceFilesViewModel()
            let keyManager = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keyManager), keyManager: keyManager, loadStoredDataOnInit: false)
            let prompt = PromptViewModel(fileManager: files, apiSettingsViewModel: settings, windowID: windowID, settingsManager: WindowSettingsManager(windowID: windowID))
            let manager = WorkspaceManagerViewModel(fileManager: files, promptViewModel: prompt, performInitialWorkspaceActivation: false)
            manager.workspaces = workspaces
            return manager
        }
    }
#endif

/// Ported from b9b950516: attempt-local indexes must retain sequential repair semantics.
@AgentSessionActor
final class AgentProjectionTabIndexTests: XCTestCase {
    func testCarrierIndexesFollowReplacementAndInsertionBeforeLaterClaims() async throws {
        let sessionA = UUID(), sessionB = UUID(), sessionC = UUID()
        let a = ComposeTabState(activeAgentSessionID: sessionA)
        let b = ComposeTabState(activeAgentSessionID: sessionB)
        let c = ComposeTabState(activeAgentSessionID: sessionC)
        let current = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [a, b, c], activeComposeTabID: b.id)
        var staleA = a
        staleA.activeAgentSessionID = sessionB
        var staleB = b
        staleB.activeAgentSessionID = sessionA
        let duplicateCarrier = ComposeTabState(activeAgentSessionID: sessionA)
        var projected = current
        projected.composeTabs = [staleA, duplicateCarrier, staleB]
        projected.stashedTabs = [StashedTab(tab: b)]
        projected.activeComposeTabID = a.id

        let result = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current],
            claims: [a, c, b].map { claim($0, in: current) }
        )
        let repaired = try XCTUnwrap(result.workspaces.first)
        var clearedCarrier = duplicateCarrier
        clearedCarrier.activeAgentSessionID = nil
        XCTAssertEqual(repaired.composeTabs, [a, clearedCarrier, c, b])
        XCTAssertTrue(repaired.stashedTabs.isEmpty)
        XCTAssertEqual(repaired.activeComposeTabID, a.id, "Carrier repair does not resolve the window's selection")
        XCTAssertEqual(result.protectedClaimCount, 3)
        XCTAssertEqual(result.protectedWorkspaceIDs, [current.id])
    }

    func testLaterClaimClearsAFormerCarrierAndDuplicateTabIDsKeepFirstMatch() async throws {
        let session = UUID()
        var first = ComposeTabState(activeAgentSessionID: session)
        first.name = "Protected first"
        let second = ComposeTabState(activeAgentSessionID: session)
        var duplicate = first
        duplicate.name = "Damaged duplicate"
        let current = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [first, second])
        var projected = current
        projected.composeTabs = [first, duplicate, second]
        let firstOnly = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current],
            claims: [claim(first, in: current)]
        )
        var clearedSecond = second
        clearedSecond.activeAgentSessionID = nil
        XCTAssertEqual(try XCTUnwrap(firstOnly.workspaces.first).composeTabs, [first, duplicate, clearedSecond], "Same-ID duplicates keep their carrier until a different tab claims the session")
        let result = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current],
            claims: [first, second].map { claim($0, in: current) }
        )
        var clearedFirst = first
        clearedFirst.activeAgentSessionID = nil
        duplicate.activeAgentSessionID = nil
        XCTAssertEqual(try XCTUnwrap(result.workspaces.first).composeTabs, [clearedFirst, duplicate, second])
    }

    func testLargeSidebarOverlayKeepsAllProtectedPayloadsAndUnrelatedStashedTabs() async throws {
        let tabs = (0 ..< 1500).map { index in
            ComposeTabState(name: "Protected \(index)", isPinned: true, activeAgentSessionID: UUID(), promptText: "Local payload \(index)")
        }
        let current = WorkspaceModel(name: "Large", repoPaths: [], composeTabs: tabs, activeComposeTabID: tabs.last?.id)
        var projected = current
        projected.composeTabs = tabs.map { tab in
            var stale = tab
            stale.promptText = "Stale payload"
            return stale
        }
        projected.stashedTabs = (0 ..< 1500).map { index in
            StashedTab(tab: ComposeTabState(name: "Unrelated archived \(index)"))
        }
        let authority = AgentSessionLifecycleAuthority()
        let claims = tabs.map { claim($0, in: current) }
        let result = authority.reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current], claims: claims
        )
        let repaired = try XCTUnwrap(result.workspaces.first)
        XCTAssertEqual(repaired.composeTabs, tabs)
        XCTAssertEqual(repaired.stashedTabs, projected.stashedTabs)
        XCTAssertEqual(result.protectedClaimCount, tabs.count)
        XCTAssertEqual(repaired.activeComposeTabID, current.activeComposeTabID)
        #if DEBUG
            XCTAssertEqual(authority.test_projectionTabIndexVisits, 6000, "Three tab passes and one stash pass, never a pass per claim")
            XCTAssertEqual(authority.test_projectionCarrierVisits, 1500, "Only the exact session carriers are visited")
        #endif
        let unchanged = authority.reconcileProjection(
            projectedWorkspaces: result.workspaces, currentWorkspaces: [current], claims: claims
        )
        XCTAssertEqual(unchanged.workspaces, result.workspaces)
        XCTAssertEqual(unchanged.protectedClaimCount, 0)
        #if DEBUG
            XCTAssertEqual(authority.test_projectionTabIndexVisits, 6000)
            XCTAssertEqual(authority.test_projectionCarrierVisits, 1500)
        #endif
    }

    func testHostContextCommitProjectsThroughOnlyWhenCanonicalShowsExactlyThatCommit() async throws {
        let session = UUID()
        let local = ComposeTabState(name: "Manual title", activeAgentSessionID: session, promptText: "Window payload")
        let current = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [local], activeComposeTabID: local.id)
        var hostCommitted = local
        hostCommitted.name = "Review PR"
        hostCommitted.promptText = "Discovery prompt"
        hostCommitted.selection = StoredSelection(selectedPaths: ["/repo/Discovered.swift"])
        let commit = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: local, committedTab: hostCommitted)
        var writes = AgentSessionLifecycleAuthority.HostContextWrites()
        XCTAssertTrue(writes.begin(commit))
        writes.finish(commit.id, succeeded: true)
        var projected = current
        projected.composeTabs = [hostCommitted]

        var committedClaim = claim(local, in: current)
        committedClaim.hostContextWrites = writes
        let adopted = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current], claims: [committedClaim]
        )
        XCTAssertEqual(try XCTUnwrap(adopted.workspaces.first).composeTabs, [hostCommitted])
        XCTAssertEqual(adopted.adoptedHostContextCommitIDs, [commit.id])
        XCTAssertEqual(adopted.protectedClaimCount, 0, "Adopting the host's own commit is not a repair")
        XCTAssertTrue(adopted.newlyRequiredRepairWorkspaceIDs.isEmpty)

        // Older or foreign canonical bytes remain damage to the live carrier.
        var stale = hostCommitted
        stale.promptText = "Older canonical prompt"
        projected.composeTabs = [stale]
        let repaired = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current], claims: [committedClaim]
        )
        XCTAssertEqual(try XCTUnwrap(repaired.workspaces.first).composeTabs, [local])
        XCTAssertTrue(repaired.adoptedHostContextCommitIDs.isEmpty)

        // A commit made for another session binding never projects through.
        var otherSession = hostCommitted
        otherSession.activeAgentSessionID = UUID()
        let foreign = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: otherSession, committedTab: otherSession)
        var foreignWrites = AgentSessionLifecycleAuthority.HostContextWrites()
        XCTAssertTrue(foreignWrites.begin(foreign))
        var foreignClaim = claim(local, in: current)
        foreignClaim.hostContextWrites = foreignWrites
        projected.composeTabs = [hostCommitted]
        let rejected = AgentSessionLifecycleAuthority().reconcileProjection(
            projectedWorkspaces: [projected], currentWorkspaces: [current], claims: [foreignClaim]
        )
        XCTAssertEqual(try XCTUnwrap(rejected.workspaces.first).composeTabs, [local])
        XCTAssertTrue(rejected.adoptedHostContextCommitIDs.isEmpty)
    }

    func testHostSelectionAndDefaultRenameCanBeProjectedTogetherInEitherOrder() async throws {
        let local = ComposeTabState(name: "T1", activeAgentSessionID: UUID())
        let selection = StoredSelection(selectedPaths: ["/repo/Discovery.swift"])
        for renamedFirst in [true, false] {
            var before = local
            if renamedFirst { before.name = "Review" }
            var after = before
            after.selection = selection
            let commit = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: before, committedTab: after)
            var writes = AgentSessionLifecycleAuthority.HostContextWrites()
            XCTAssertTrue(writes.begin(commit))
            writes.finish(commit.id, succeeded: true)
            var canonical = after
            canonical.name = "Review"

            for title in ["T1", "My manual title"] {
                var window = local
                window.name = title
                let current = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [window], activeComposeTabID: window.id)
                var projected = current
                projected.composeTabs = [canonical]
                var live = claim(window, in: current)
                live.hostContextWrites = writes
                let result = AgentSessionLifecycleAuthority().reconcileProjection(
                    projectedWorkspaces: [projected], currentWorkspaces: [current], claims: [live]
                )
                let tab = try XCTUnwrap(result.workspaces.first?.composeTabs.first)
                XCTAssertEqual(tab.name, window.hasDefaultName ? canonical.name : title)
                XCTAssertEqual(tab.selection, selection)
                XCTAssertEqual(result.adoptedHostContextCommitIDs, [commit.id])
            }
            var unrelated = canonical
            unrelated.promptText = "Unrelated payload"
            XCTAssertNil(writes.matching(unrelated))
        }
    }

    nonisolated func testHostContextAdoptsOnlyFieldsTheWindowHasNotChanged() {
        let original = ComposeTabState(activeAgentSessionID: UUID(), promptText: "Original")
        var updated = original
        updated.selection = StoredSelection(selectedPaths: ["/repo/Host.swift"])
        updated.promptText = "Host"
        updated.name = "Generated title"
        var local = original
        local.promptText = "Window edit"
        local.name = "Manual title"
        local.contextOverrides.overridePromptText = "Local override"
        let commit = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: original, committedTab: updated)
        let merged = commit.applying(to: local)
        local.selection = updated.selection
        XCTAssertEqual(merged, local)

        local = original
        local.selection = StoredSelection(selectedPaths: ["/repo/Window.swift"])
        let promptOnly = commit.applying(to: local)
        updated.selection = local.selection
        XCTAssertEqual(promptOnly, updated)
    }

    nonisolated func testRejectedOverlappingHostWriteCannotRetireASuccessfulCommit() {
        let original = ComposeTabState(activeAgentSessionID: UUID(), promptText: "Original")
        var saved = original
        saved.promptText = "Saved"
        var rejected = saved
        rejected.promptText = "Rejected"
        let first = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: original, committedTab: saved)
        let second = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: saved, committedTab: rejected)
        var writes = AgentSessionLifecycleAuthority.HostContextWrites()
        XCTAssertTrue(writes.begin(first))
        XCTAssertFalse(writes.begin(second))
        writes.finish(second.id, succeeded: false)
        XCTAssertEqual(writes.matching(saved)?.id, first.id)
        writes.finish(first.id, succeeded: true)

        // A second attempt can now run. Even while it is pending the prior
        // publication remains recognizable, including after a failed compare-and-swap.
        XCTAssertTrue(writes.begin(second))
        XCTAssertEqual(writes.matching(saved)?.id, first.id)
        writes.finish(second.id, succeeded: false)
        XCTAssertNil(writes.matching(rejected))
        XCTAssertEqual(writes.matching(saved)?.id, first.id)
        writes.settle([first.id])
        XCTAssertTrue(writes.isEmpty)
    }

    nonisolated func testConsecutiveHostProjectionsCanArriveBeforeOrAfterCompletion() throws {
        let original = ComposeTabState(activeAgentSessionID: UUID(), promptText: "Original")
        var first = original
        first.promptText = "First"
        var second = first
        second.selection = StoredSelection(selectedPaths: ["/repo/Second.swift"])
        let a = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: original, committedTab: first)
        let b = AgentSessionLifecycleAuthority.HostContextCommit(previousTab: first, committedTab: second)
        var writes = AgentSessionLifecycleAuthority.HostContextWrites()
        XCTAssertTrue(writes.begin(a))
        writes.finish(a.id, succeeded: true)
        XCTAssertTrue(writes.begin(b))

        var separate = writes
        separate.settle([a.id])
        XCTAssertNil(separate.matching(first))
        XCTAssertEqual(try XCTUnwrap(separate.matching(second)).applying(to: first), second)
        separate.settle([b.id])
        separate.finish(b.id, succeeded: true)
        XCTAssertTrue(separate.isEmpty, "A late completion must not revive an adopted write")

        XCTAssertEqual(try XCTUnwrap(writes.matching(second)).applying(to: original), second)
        writes.finish(b.id, succeeded: true)
        XCTAssertEqual(try XCTUnwrap(writes.matching(second)).applying(to: original), second)
        XCTAssertNil(writes.matching(first))
        writes.settle([b.id])
        XCTAssertTrue(writes.isEmpty)
    }

    private func claim(_ tab: ComposeTabState, in workspace: WorkspaceModel) -> AgentSessionLifecycleAuthority.ProtectionClaim {
        .init(
            identity: .init(workspaceID: workspace.id, tabID: tab.id, sessionID: tab.activeAgentSessionID, persistentBindingGeneration: nil, bindingTransitionGeneration: 0),
            tab: tab, isLive: true, isActive: tab.id == workspace.activeComposeTabID, isPinned: tab.isPinned, hasActiveRun: false
        )
    }
}

/// The per-session sidebar colour stored on `ComposeTabState.color`.
@MainActor
final class AgentSessionColorTests: XCTestCase {
    func testColorRoundTripsAndIsOmittedWhenNone() throws {
        let colored = ComposeTabState(name: "Colored", color: "teal", activeAgentSessionID: UUID())
        let encoded = try JSONEncoder().encode(colored)
        let decoded = try JSONDecoder().decode(ComposeTabState.self, from: encoded)
        XCTAssertEqual(decoded.color, "teal")
        XCTAssertEqual(decoded.sessionColor, .teal)

        let plain = try JSONEncoder().encode(ComposeTabState(name: "Plain", activeAgentSessionID: UUID()))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        XCTAssertNil(object["color"], "None is written as an absent key")
    }

    func testLegacyMalformedAndUnknownColorsDecodeSafely() throws {
        let base = try JSONEncoder().encode(ComposeTabState(name: "Legacy", activeAgentSessionID: UUID()))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: base) as? [String: Any])

        object["color"] = 7
        var tab = try JSONDecoder().decode(ComposeTabState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(tab.color, "a malformed value decodes as None")

        object["color"] = "  VIOLET "
        tab = try JSONDecoder().decode(ComposeTabState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(tab.color, "violet", "ids are trimmed and lowercased like workspace colours")
        XCTAssertEqual(tab.sessionColor, .violet)

        object["color"] = "future-color"
        tab = try JSONDecoder().decode(ComposeTabState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(tab.sessionColor)
        let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(tab)) as? [String: Any])
        XCTAssertEqual(reencoded["color"] as? String, "future-color", "an id from a newer build survives a re-save")
    }

    func testTitlebarChatOptionsOfferWindowColorOnlyWithSetter() throws {
        let target = AgentChatOptionsMenuTarget(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), agentSessionID: UUID(), tabName: "Chat"
        )
        let snapshot = AgentChatOptionsMenuSnapshot(target: target, isPinned: false)
        func actions(setWindowColor: ((WorkspaceColor?) -> Void)?) -> AgentChatOptionsMenuActions {
            AgentChatOptionsMenuActions(
                togglePin: { _ in }, rename: { _ in }, stash: { _ in },
                copyHandoffPrompt: { _ in }, copySessionID: { _ in }, delete: { _ in },
                windowColorMenu: { workspaceID in
                    guard workspaceID == target.workspaceID, let setWindowColor else { return nil }
                    return .init(current: .teal, select: setWindowColor)
                }
            )
        }

        let without = AgentChatOptionsMenuPresenter.makeMenu(snapshot: snapshot, actions: actions(setWindowColor: nil))
        XCTAssertFalse(without.items.map(\.title).contains("Window Color"))

        var chosen: [WorkspaceColor?] = []
        let menu = AgentChatOptionsMenuPresenter.makeMenu(snapshot: snapshot, actions: actions(setWindowColor: { chosen.append($0) }))
        XCTAssertEqual(Array(menu.items.map(\.title).prefix(3)), ["Pin", "Rename", "Window Color"])
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(
            submenu.items.filter { !$0.isSeparatorItem }.map(\.title),
            ["None"] + WorkspaceColor.pickerColors().map(\.displayName)
        )
        XCTAssertEqual(submenu.items.filter { $0.state == .on }.map(\.title), ["Teal"])

        for title in ["Pink", "None"] {
            let item = try XCTUnwrap(submenu.items.first { $0.title == title })
            XCTAssertTrue(try NSApplication.shared.sendAction(XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(chosen, [.pink, nil])
    }

    func testColorPresentationLeavesModificationDateAlone() {
        var tab = ComposeTabState(name: "Chat", activeAgentSessionID: UUID())
        var presentation = WorkspaceManagerViewModel.ComposeTabPresentation(tab)
        presentation.color = WorkspaceColor.pink.rawValue
        let modified = tab.lastModified
        presentation.apply(to: &tab)
        XCTAssertEqual(tab.sessionColor, .pink)
        XCTAssertEqual(tab.lastModified, modified, "colouring a chat must not reorder the sidebar")
    }
}
