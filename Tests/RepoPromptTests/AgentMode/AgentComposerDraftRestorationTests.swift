import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import UniformTypeIdentifiers
import XCTest

/// Another window's composer: an open one takes its text back, a closed one refuses it.
@AgentSessionActor
final class StubPeerComposerInput: AgentPeerComposerInput {
    let id = UUID()
    let text: String
    private let isOpen: Bool
    private(set) var returned = 0

    init(_ text: String, isOpen: Bool = true) {
        self.text = text
        self.isOpen = isOpen
    }

    func isCurrent(for _: AgentTabSession) -> Bool {
        isOpen
    }

    func accepted() {}

    func restore() -> Bool {
        returned += 1
        return isOpen
    }
}

@MainActor
final class AgentComposerDraftRestorationTests: XCTestCase {
    func testCoalescedManualAndQueuedRecoveriesRestoreEachFragmentOnce() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        await storeDraft(on: viewModel, tabID: tabID, "D")

        await viewModel.restoreRejectedManualSubmissionComposerState(
            tabID: tabID,
            session: session,
            draftText: "B",
            attachments: [],
            taggedFiles: [],
            selectedWorkflow: nil,
            selectedWorkflowMutationGeneration: nil,
            message: "Failed start"
        )
        await drainPresentation(of: viewModel)
        await restoreDraft(
            on: viewModel,
            tabID: tabID,
            text: "C",
            message: "Stopped queued work",
            strategy: .prependAlways
        )

        let finalEvent = try XCTUnwrap(viewModel.draftRestorationEvent)
        let operation = try XCTUnwrap(finalEvent.operation)
        let storedText = await AgentSessionActor.run { viewModel.test_drafts.text(for: tabID) }
        XCTAssertEqual(storedText, "C\nB\nD")
        XCTAssertEqual(
            AgentComposerDraftRestorationReducer.apply(
                operation,
                to: "D",
                acknowledgedSequence: 0
            ),
            "C\nB\nD"
        )
    }

    func testConsumedRecoveryAndNewerTypingAreNotDuplicated() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        await storeDraft(on: viewModel, tabID: tabID, "D")
        await restoreDraft(
            on: viewModel,
            tabID: tabID,
            text: "B",
            message: "Failed start",
            strategy: .prependAlways
        )
        let firstOperation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        let firstEditorText = AgentComposerDraftRestorationReducer.apply(
            firstOperation,
            to: "D",
            acknowledgedSequence: 0
        )
        XCTAssertEqual(firstEditorText, "B\nD")

        let editedText = firstEditorText + "\nnew typing"
        await storeDraft(
            on: viewModel,
            tabID: tabID,
            editedText,
            acknowledgingThrough: firstOperation.fragments.last?.sequence ?? 0
        )
        await restoreDraft(
            on: viewModel,
            tabID: tabID,
            text: "C",
            message: "Stopped queued work",
            strategy: .prependAlways
        )
        let finalOperation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        XCTAssertEqual(
            AgentComposerDraftRestorationReducer.apply(
                finalOperation,
                to: editedText,
                acknowledgedSequence: firstOperation.fragments.last?.sequence ?? 0
            ),
            "C\nB\nD\nnew typing"
        )
    }

    func testSkippedIntermediateRecoveryStillAppliesOnlyMissingFragments() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        await storeDraft(on: viewModel, tabID: tabID, "D")
        await restoreDraft(on: viewModel, tabID: tabID, text: "A", message: "", strategy: .prependAlways)
        let firstOperation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        let firstEditorText = AgentComposerDraftRestorationReducer.apply(
            firstOperation,
            to: "D",
            acknowledgedSequence: 0
        )
        await restoreDraft(on: viewModel, tabID: tabID, text: "B", message: "", strategy: .prependAlways)
        await restoreDraft(on: viewModel, tabID: tabID, text: "C", message: "", strategy: .prependAlways)

        let finalOperation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        XCTAssertEqual(
            AgentComposerDraftRestorationReducer.apply(
                finalOperation,
                to: firstEditorText,
                acknowledgedSequence: firstOperation.fragments.last?.sequence ?? 0
            ),
            "C\nB\nA\nD"
        )
    }

    func testInterleavedTabsRetainEachTabsUnconsumedFragments() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let otherTabID = UUID()
        await storeDraft(on: viewModel, tabID: tabID, "D")

        await restoreDraft(on: viewModel, tabID: tabID, text: "A", message: "", strategy: .prependAlways)
        await restoreDraft(on: viewModel, tabID: otherTabID, text: "X", message: "", strategy: .prependAlways)
        await restoreDraft(on: viewModel, tabID: tabID, text: "B", message: "", strategy: .prependAlways)

        let operation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        XCTAssertEqual(operation.fragments.map(\.text), ["A", "B"])
        let editorText = AgentComposerDraftRestorationReducer.apply(
            operation,
            to: "D",
            acknowledgedSequence: 0
        )
        XCTAssertEqual(editorText, "B\nA\nD")
        await storeDraft(
            on: viewModel,
            tabID: tabID,
            editorText,
            acknowledgingThrough: operation.fragments.last?.sequence ?? 0
        )
        let (storedText, pendingIsEmpty, otherPending) = await AgentSessionActor.run {
            (
                viewModel.test_drafts.text(for: tabID),
                viewModel.test_drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty == true,
                viewModel.test_drafts.ledger.tabs[otherTabID]?.pendingFragments.map(\.text)
            )
        }
        XCTAssertEqual(storedText, "B\nA\nD")
        XCTAssertTrue(pendingIsEmpty)
        XCTAssertEqual(otherPending, ["X"])
    }

    func testReloadBeforeDraftDrainOnlyAcknowledgesVisibleReturns() async throws {
        let vm = await makeViewModel()
        let tab = UUID()
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
        await restoreDraft(on: vm, tabID: tab, text: "Returned", message: "", strategy: .prependAlways)
        let operation = try XCTUnwrap(vm.draftRestorationEvent?.operation)

        // Reserve the drain so the remount sees the editor write before it reaches the writer.
        await vm.w25_drainPendingDraftWrites()
        vm.runtimeHost.w25SnapshotCache.withLock { $0.isDraftDrainScheduled = true }
        actions.storeDraft(tab, "Typing", 0)
        let loaded = actions.loadDraft(tab)
        XCTAssertEqual(loaded.text, "Typing")
        XCTAssertEqual(loaded.restorationSequence, 0)
        await vm.w25_drainPendingDraftWrites()
        actions.storeDraft(tab, loaded.text, loaded.restorationSequence)
        await vm.w25_drainPendingDraftWrites()
        XCTAssertEqual(vm.runtimeHost.w25CachedDraftText(for: tab), "Returned\nTyping")

        let displayed = AgentComposerDraftRestorationReducer.apply(
            operation, to: loaded.text, acknowledgedSequence: loaded.restorationSequence
        )
        try actions.storeDraft(tab, displayed, XCTUnwrap(operation.fragments.last?.sequence))
        await vm.w25_drainPendingDraftWrites()
        XCTAssertEqual(actions.loadDraft(tab).text, "Returned\nTyping")
    }

    func testWorkspaceMoveTakesAttachmentOnlyDraftOnceWithoutTouchingOtherTabs() async throws {
        let oldWindow = await makeViewModel(), newWindow = await makeViewModel()
        defer { withExtendedLifetime((oldWindow, newWindow)) {} }
        let old = oldWindow.runtimeHost, new = newWindow.runtimeHost
        let tab = UUID(), other = UUID()
        let image = AgentFileAttachment(source: .url("https://example.invalid/unsent.png"))
        let file = AgentTaggedFileAttachment(relativePath: "note.txt", displayName: "note.txt")
        await AgentSessionActor.run {
            old.scope.drafts.attach([image], tags: [file], tabID: tab)
            old.scope.drafts.attach([image], tabID: other)
            new.w25MoveDrafts([:], of: [tab], from: old)
            new.w25MoveDrafts([:], of: [tab], from: old)
            XCTAssertNil(old.scope.drafts.pendingTabDrafts[tab])
            XCTAssertEqual(old.scope.drafts.pendingTabDrafts[other]?.attachments, [image])
            XCTAssertEqual(new.scope.drafts.pendingTabDrafts[tab]?.attachments, [image])
            XCTAssertEqual(new.scope.drafts.pendingTabDrafts[tab]?.tags, [file])
            XCTAssertEqual(new.scope.drafts.text(for: tab), "")
        }
    }

    func testReplacingMovedInputWithASharedPrefixPreservesTheUnseenDraft() async throws {
        let oldWindow = await makeViewModel(), newWindow = await makeViewModel()
        defer { withExtendedLifetime((oldWindow, newWindow)) {} }
        let old = oldWindow.runtimeHost, new = newWindow.runtimeHost
        let tab = UUID()
        await AgentSessionActor.run {
            new.scope.drafts.store(tabID: tab, text: "abc")
            old.scope.drafts.store(tabID: tab, text: "abcd")
            new.w25MoveDrafts([tab: "abcd"], of: [tab], from: old)
        }
        new.w25ReplaceMovedText("abcd", with: "z", tabID: tab)
        XCTAssertEqual(new.w25CachedDraftText(for: tab), "abc\nz")
        await AgentSessionActor.run {
            new.w25DrainPendingDraftOps()
            XCTAssertEqual(new.scope.drafts.text(for: tab), "abc\nz")
        }
        XCTAssertGreaterThan(new.w25CachedDraftState(for: tab).replacementSequence, 0)
    }

    func testNewHostContinuesTheCountTheEditorHasSeen() async throws {
        let tab = UUID()
        // A new window's first host drops its drafts before they are moved.
        for dropsDrafts in [false, true] {
            let oldWindow = await makeViewModel(), newWindow = await makeViewModel()
            defer { withExtendedLifetime((oldWindow, newWindow)) {} }
            let old = oldWindow.runtimeHost, new = newWindow.runtimeHost
            let (seen, returned) = await AgentSessionActor.run {
                old.scope.drafts.restore(tabID: tab, text: "Seen", message: "", strategy: .prependAlways)
                let seen = old.scope.drafts.loadSnapshot(tabID: tab).restorationSequence
                if dropsDrafts { old.scope.drafts.ledger.removeAll() }
                new.w25MoveDrafts([:], of: [tab], from: old)
                return (seen, new.scope.drafts.restore(tabID: tab, text: "X", message: "", strategy: .prependAlways).operation)
            }
            XCTAssertEqual(new.w25CachedDraftState(for: tab).replacementSequence, 0, "Typing must not be refused")
            let operation = try XCTUnwrap(returned)
            let shown = AgentComposerDraftRestorationReducer.apply(operation, to: "", acknowledgedSequence: seen)
            XCTAssertEqual(shown, "X")
            let last = try XCTUnwrap(operation.fragments.last?.sequence)
            let stored = await AgentSessionActor.run {
                new.scope.drafts.store(tabID: tab, text: shown, acknowledgingThrough: max(seen, last))
                return new.scope.drafts.text(for: tab)
            }
            XCTAssertEqual(stored, "X")
        }
    }

    func testTabThatOutlivesItsChatContinuesTheCountTheEditorHasSeen() async throws {
        let viewModel = await makeViewModel()
        defer { withExtendedLifetime(viewModel) {} }
        let host = viewModel.runtimeHost, tab = UUID()
        let (seen, isFinished, returned) = await AgentSessionActor.run {
            host.scope.drafts.restore(tabID: tab, text: "Seen", message: "", strategy: .prependAlways)
            let seen = host.scope.drafts.loadSnapshot(tabID: tab).restorationSequence
            host.scope.drafts.store(tabID: tab, text: "", acknowledgingThrough: seen)
            let isFinished = host.w25FinishDeletedSessionDraft(tabID: tab, session: nil)
            return (seen, isFinished, host.scope.drafts.restore(tabID: tab, text: "X", message: "", strategy: .prependAlways).operation)
        }
        XCTAssertTrue(isFinished)
        let operation = try XCTUnwrap(returned)
        XCTAssertEqual(AgentComposerDraftRestorationReducer.apply(operation, to: "", acknowledgedSequence: seen), "X")
    }

    func testLoadingDraftBetweenTwoRefusalsPreservesBothRecoverySequences() async throws {
        let vm = await makeViewModel()
        let tab = UUID(), other = UUID()
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
        await restoreDraft(on: vm, tabID: tab, text: "First", message: "", strategy: .prependAlways)
        await restoreDraft(on: vm, tabID: other, text: "Other tab", message: "", strategy: .prependAlways)
        let loaded = actions.loadDraft(tab)
        XCTAssertEqual(loaded.text, "First")
        XCTAssertGreaterThan(loaded.restorationSequence, 0)
        await vm.w25_drainPendingDraftWrites()

        await restoreDraft(on: vm, tabID: tab, text: "Second", message: "", strategy: .prependAlways)
        let operation = try XCTUnwrap(vm.draftRestorationEvent?.operation)
        // The editor has only seen the first return. Its next save must keep the second one.
        actions.storeDraft(tab, "Still typing", loaded.restorationSequence)
        await vm.w25_drainPendingDraftWrites()
        let (stored, remaining) = await AgentSessionActor.run {
            (vm.test_drafts.text(for: tab), vm.test_drafts.ledger.tabs[other]?.pendingFragments.map(\.text))
        }
        XCTAssertEqual(operation.fragments.map(\.sequence), [loaded.restorationSequence + 1])
        XCTAssertEqual(stored, "Second\nStill typing")
        XCTAssertEqual(remaining, ["Other tab"])
    }

    func testStaleEditorStorePreservesRecoveryPendingAtTabSwitch() async {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        await storeDraft(on: viewModel, tabID: tabID, "D")
        await restoreDraft(on: viewModel, tabID: tabID, text: "A", message: "", strategy: .prependAlways)

        // The old editor value is stored as the tab changes before it sees A.
        await storeDraft(on: viewModel, tabID: tabID, "D", acknowledgingThrough: 0)
        let (storedText, snapshotText, pendingIsEmpty) = await AgentSessionActor.run {
            let text = viewModel.test_drafts.text(for: tabID)
            let snapshot = viewModel.test_drafts.loadSnapshot(tabID: tabID)
            return (
                text,
                snapshot.text,
                viewModel.test_drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty == true
            )
        }
        XCTAssertEqual(storedText, "A\nD")
        XCTAssertEqual(snapshotText, "A\nD")
        XCTAssertTrue(pendingIsEmpty)
    }

    func testLoadedSnapshotAndDeletionDoNotResurrectAcknowledgedRecovery() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        await restoreDraft(on: viewModel, tabID: tabID, text: "A", message: "", strategy: .prependAlways)
        let oldOperation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        let (snapshot, firstPendingEmpty) = await AgentSessionActor.run {
            let snapshot = viewModel.test_drafts.loadSnapshot(tabID: tabID)
            return (
                snapshot,
                viewModel.test_drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty == true
            )
        }
        XCTAssertEqual(snapshot.text, "A")
        XCTAssertTrue(firstPendingEmpty)

        await storeDraft(on: viewModel, tabID: tabID, "", acknowledgingThrough: snapshot.restorationSequence)
        XCTAssertEqual(
            AgentComposerDraftRestorationReducer.apply(
                oldOperation,
                to: "",
                acknowledgedSequence: snapshot.restorationSequence
            ),
            ""
        )
        await restoreDraft(on: viewModel, tabID: tabID, text: "B", message: "", strategy: .prependAlways)
        await restoreDraft(on: viewModel, tabID: tabID, text: "C", message: "", strategy: .prependAlways)

        let operation = try XCTUnwrap(viewModel.draftRestorationEvent?.operation)
        XCTAssertEqual(operation.fragments.map(\.text), ["B", "C"])
        let editorText = AgentComposerDraftRestorationReducer.apply(
            operation,
            to: "",
            acknowledgedSequence: snapshot.restorationSequence
        )
        XCTAssertEqual(editorText, "C\nB")
        await storeDraft(
            on: viewModel,
            tabID: tabID,
            editorText,
            acknowledgingThrough: operation.fragments.last?.sequence ?? 0
        )
        let (finalText, finalPendingEmpty) = await AgentSessionActor.run {
            (
                viewModel.test_drafts.text(for: tabID),
                viewModel.test_drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty == true
            )
        }
        XCTAssertEqual(finalText, "C\nB")
        XCTAssertTrue(finalPendingEmpty)
    }

    @AgentSessionActor
    func testRuntimeRecoveryWithoutPresentationPreservesUnacknowledgedFragments() async throws {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        scope.drafts.store(tabID: session.tabID, text: "new typing")
        let hooks = scope.drafts.makeRunHooks()
        hooks.restoreDraftText(session, "first", "Stopped", .prependAlways)
        hooks.restoreDraftText(session, "second", "Stopped", .prependAlways)
        XCTAssertEqual(session.draftText, "second\nfirst\nnew typing")

        // An editor that has not received either event cannot overwrite recovered work.
        scope.drafts.store(tabID: session.tabID, text: "new typing")
        let snapshot = scope.drafts.loadSnapshot(tabID: session.tabID)
        XCTAssertEqual(snapshot.text, "second\nfirst\nnew typing")
        XCTAssertEqual(snapshot.restorationSequence, 2)
        XCTAssertTrue(try XCTUnwrap(scope.drafts.ledger.tabs[session.tabID]).pendingFragments.isEmpty)
        scope.drafts.store(tabID: session.tabID, text: "edited", acknowledgingThrough: snapshot.restorationSequence)
        XCTAssertEqual(session.draftText, "edited")
    }

    @AgentSessionActor
    func testRuntimeRecoveryRejectsRecycledObjectButContinuesAfterPresentationDetaches() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let original = AgentTabSession(tabID: UUID())
        scope.replaceSessions([original.tabID: original])
        var delivered = 0
        let attachment = scope.presentation.attach(original, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in },
            draftRestored: { _, _ in delivered += 1 }
        ))
        let hooks = scope.drafts.makeRunHooks()
        scope.presentation.detach(attachment)
        hooks.restoreDraftText(original, "retained without UI", "Stopped", .prependAlways)
        XCTAssertEqual(original.draftText, "retained without UI")
        XCTAssertEqual(delivered, 0)
        let sequence = scope.drafts.ledger.tabs[original.tabID]?.storedDraftSequence

        let replacement = AgentTabSession(tabID: original.tabID)
        replacement.draftText = "successor typing"
        scope.replaceSessions([replacement.tabID: replacement])
        hooks.restoreDraftText(original, "late old work", "Stopped", .prependAlways)
        XCTAssertEqual(replacement.draftText, "successor typing")
        XCTAssertEqual(original.draftText, "retained without UI")
        XCTAssertEqual(scope.drafts.ledger.tabs[original.tabID]?.storedDraftSequence, sequence)
    }

    @AgentSessionActor
    func testRestorationEventCannotCrossAReentrantPresentationReplacement() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let original = AgentTabSession(tabID: UUID())
        let replacement = AgentTabSession(tabID: original.tabID)
        replacement.draftText = "replacement typing"
        scope.replaceSessions([original.tabID: original])
        var restoredEvents = 0
        _ = scope.presentation.attach(original, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in },
            draftChanged: { [weak scope] _, _ in
                scope?.replaceSessions([replacement.tabID: replacement])
            },
            draftRestored: { _, _ in restoredEvents += 1 }
        ))
        _ = scope.presentation.attach(replacement, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in },
            draftRestored: { _, _ in restoredEvents += 1 }
        ))
        scope.drafts.makeRunHooks().restoreDraftText(original, "originating work", "Stopped", .prependAlways)
        XCTAssertEqual(original.draftText, "originating work")
        XCTAssertEqual(replacement.draftText, "replacement typing")
        XCTAssertEqual(restoredEvents, 0, "Neither detached nor replacement presentation receives the old event")
    }

    @AgentSessionActor
    func testRuntimeRecoveryAfterStashDetachesTheObjectPreservesPendingTabDraft() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        let hooks = scope.drafts.makeRunHooks()
        // The real compose-tab removal path detaches before joining cancellation;
        // stash keeps the recovered pending draft for the next composer attachment.
        scope.replaceSessions([:])
        hooks.restoreDraftText(session, "queued before stash", "Stopped", .prependAlways)
        XCTAssertEqual(scope.drafts.pendingTabDrafts[session.tabID]?.text, "queued before stash")
        XCTAssertEqual(scope.drafts.loadSnapshot(tabID: session.tabID).text, "queued before stash")
        scope.beginRetirement()
        XCTAssertTrue(scope.releaseWriterClaimsAfterDrain())
        hooks.restoreDraftText(session, "late after final drain", "Stopped", .prependAlways)
        XCTAssertEqual(scope.drafts.pendingTabDrafts[session.tabID]?.text, "queued before stash")
    }

    func testUnmaterializedExplicitCarrierAdoptsPendingDraftAndAcknowledgementOnce() async throws {
        let window = WindowState()
        addTeardownBlock { @MainActor in await window.tearDown() }
        await window.workspaceManager.awaitInitialized()
        let tab = ComposeTabState(name: "Saved draft", activeAgentSessionID: UUID())
        let workspace = WorkspaceModel(
            name: "Draft adoption",
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [tab],
            activeComposeTabID: tab.id
        )
        window.workspaceManager.workspaces = [workspace]
        window.workspaceManager.activeWorkspace = workspace
        window.promptManager.loadComposeTabsFromWorkspace(workspace)
        let host = window.agentModeViewModel
        await host.test_ensureRuntimeBootstrapped()
        host.test_removeSession(tabID: tab.id)
        await host.test_runtimeHost.w25_removeSession(tabID: tab.id)
        await storeDraft(on: host, tabID: tab.id, "typed without a runtime")
        await restoreDraft(on: host, tabID: tab.id, text: "queued", message: "Recovered", strategy: .prependAlways)
        XCTAssertNil(host.sessions[tab.id], "Draft reads and edits must not hydrate or elect a writer")
        let pendingBeforeAdoption = await AgentSessionActor.run { host.test_drafts.pendingTabDrafts[tab.id]?.text }
        XCTAssertEqual(pendingBeforeAdoption, "queued\ntyped without a runtime")
        let maybeSession = await host.session(for: tab.id, createIfNeeded: false)
        let session = try XCTUnwrap(maybeSession)
        let (sessionID, adoptedText, pendingAfterAdoption, snapshot) = await AgentSessionActor.run {
            (
                session.activeAgentSessionID,
                session.draftText,
                host.test_drafts.pendingTabDrafts[tab.id],
                host.test_drafts.loadSnapshot(tabID: tab.id)
            )
        }
        XCTAssertEqual(sessionID, tab.activeAgentSessionID)
        XCTAssertEqual(adoptedText, "queued\ntyped without a runtime")
        XCTAssertNil(pendingAfterAdoption, "Adoption consumes the fallback rather than leaving a stale copy")
        XCTAssertEqual(snapshot.restorationSequence, 1)
        await storeDraft(on: host, tabID: tab.id, "edited", acknowledgingThrough: snapshot.restorationSequence)
        let (finalText, finalPending) = try await AgentSessionActor.run {
            try (
                host.test_drafts.text(for: tab.id),
                XCTUnwrap(host.test_drafts.ledger.tabs[tab.id]).pendingFragments.isEmpty
            )
        }
        XCTAssertEqual(finalText, "edited")
        XCTAssertTrue(finalPending)
    }

    #if DEBUG
        func testDuplicatePendingDraftSkipsSlashProjectionButStillAcknowledgesRecovery() async throws {
            let host = await makeViewModel()
            let tabID = UUID()
            await storeDraft(on: host, tabID: tabID, "typed")
            let beforeDuplicate = host.test_stagedSlashCommandPropsCallCount
            await storeDraft(on: host, tabID: tabID, "typed")
            XCTAssertEqual(host.test_stagedSlashCommandPropsCallCount, beforeDuplicate)

            await restoreDraft(on: host, tabID: tabID, text: "queued", message: "Recovered", strategy: .prependAlways)
            let sequence = try XCTUnwrap(host.draftRestorationEvent?.operation?.fragments.last?.sequence)
            let beforeAck = host.test_stagedSlashCommandPropsCallCount
            await storeDraft(on: host, tabID: tabID, "queued\ntyped", acknowledgingThrough: sequence)
            XCTAssertEqual(host.test_stagedSlashCommandPropsCallCount, beforeAck)
            let (pendingEmpty, pendingDraftText) = try await AgentSessionActor.run {
                try (
                    XCTUnwrap(host.test_drafts.ledger.tabs[tabID]).pendingFragments.isEmpty,
                    host.test_drafts.pendingTabDrafts[tabID]?.text
                )
            }
            XCTAssertTrue(pendingEmpty)
            XCTAssertEqual(pendingDraftText, "queued\ntyped")
            XCTAssertNil(host.sessions[tabID])
        }

        func testDuplicateLiveDraftSkipsSlashProjectionButPreservesTransitions() async {
            CodexGoalSupport.setEnabledForTesting(true)
            defer { CodexGoalSupport.setEnabledForTesting(nil) }
            let host = await makeViewModel()
            let tabID = UUID()
            let session = await host.session(for: tabID)
            host.test_currentTabIDOverride = tabID
            await AgentSessionActor.run { session.selectedAgent = .codexExec }
            let goal = "/goal ship it"
            await storeDraft(on: host, tabID: tabID, goal)
            XCTAssertEqual(host.ui.statusPills.snapshot.stagedSlashCommand?.kind, .codexGoal)

            let calls = host.test_stagedSlashCommandPropsCallCount
            let syncs = host.test_syncComposerCallCount
            await storeDraft(on: host, tabID: tabID, goal)
            XCTAssertEqual(host.test_stagedSlashCommandPropsCallCount, calls)
            XCTAssertEqual(host.test_syncComposerCallCount, syncs)

            await storeDraft(on: host, tabID: tabID, "plain")
            XCTAssertNil(host.ui.statusPills.snapshot.stagedSlashCommand)
            XCTAssertGreaterThan(host.test_syncComposerCallCount, syncs)
        }
    #endif

    func testReaderCloseAfterOpenCheckRefusesReturnToClaimedDraft() async throws {
        let workspaceID = UUID(), tabID = UUID(), sessionID = UUID()
        let reader = AgentWindowSessionStore()
        reader.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID).text = "Typing"
        // Freeze the open check, then close and claim the draft before the enqueue.
        let gate = AgentW25MainSelectionGate(
            isCurrentOnMain: true, isClosedOrTerminating: reader.isClosedSnapshot,
            onRestore: { text in
                reader.enqueuePeerInputRestore(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, text: text)
            }
        )
        reader.closeForWindow()
        let next = AgentWindowSessionStore()
        let claimed = next.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        try await AgentSessionActor.run {
            let scope = AgentSessionRuntimeStore().makeScope()
            let session = AgentTabSession(tabID: tabID)
            session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
            scope.replaceSessions([tabID: session])
            let identity = try AgentSessionRuntimeStore.WriterIdentity(
                scopeID: UUID(), incarnationID: UUID(), workspaceID: workspaceID,
                restoration: XCTUnwrap(session.currentRestorationBindingToken)
            )
            let receipt = AgentWindowSessionPeerInput(
                identity: identity, tabID: tabID, text: "Returned", turn: AgentSharedTurnTarget(session), gate: gate
            )
            receipt.accepted()
            scope.drafts.returnToPeer(receipt, for: session)
            XCTAssertEqual(session.draftText, "Returned")
        }
        reader.closeForWindow()
        XCTAssertEqual(claimed.text, "Typing")
        let other = AgentWindowSessionStore()
        XCTAssertEqual(other.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID).text, "")
    }

    func testPeerRestoreSurvivesReaderCloseOnEitherSideOfDelivery() async throws {
        for closeBeforeDelivery in [true, false] {
            let workspaceID = UUID(), tabID = UUID(), sessionID = UUID()
            let reader = AgentWindowSessionStore()
            let draft = reader.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
            draft.text = "Newer typing"
            reader.enqueuePeerInputRestore(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, text: "Returned message")
            if !closeBeforeDelivery {
                try await AsyncTestWait.waitUntil("reader received the returned message") {
                    draft.text == "Returned message\nNewer typing"
                }
            }
            reader.closeForWindow()

            let next = AgentWindowSessionStore()
            let reopened = next.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
            XCTAssertEqual(reopened.text, "Returned message\nNewer typing")
            let other = AgentWindowSessionStore()
            XCTAssertEqual(other.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID).text, "")
        }
    }

    /// Quits with a returned message still queued for the window, or already in its field.
    func testReturnToASecondWindowSurvivesQuittingOnce() async throws {
        for isDelivered in [false, true] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QuitReturn-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let workspaceID = UUID(), tabID = UUID(), sessionID = UUID()
            func openStore() async -> AgentUnsentTextStore {
                let store = AgentUnsentTextStore()
                store.open(workspaceID) {
                    WorkspaceSessionLocation(
                        AgentSessionWorkspaceDescriptor(id: workspaceID, name: "Quit", customStoragePath: folder), root: folder
                    )
                }
                await store.synchronize(workspaceID)
                return store
            }
            let saved = await openStore()
            let reader = AgentWindowSessionStore()
            reader.unsentTextStore = saved
            let draft = reader.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
            draft.text = "Typing"
            XCTAssertTrue(reader.enqueuePeerInputRestore(
                workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, text: "Returned"
            ))
            if isDelivered {
                try await AsyncTestWait.waitUntil("the message is back in the field") { draft.text == "Returned\nTyping" }
            }
            WindowStatesManager.shared.setTerminatingForTesting(true)
            defer { WindowStatesManager.shared.setTerminatingForTesting(false) }
            reader.saveDrafts()
            reader.closeForWindow()
            await saved.flushAll()

            let reopened = await openStore()
            for expected in ["Returned\nTyping", ""] {
                let next = AgentWindowSessionStore()
                next.unsentTextStore = reopened
                XCTAssertEqual(next.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID).text, expected)
            }
        }
    }

    @AgentSessionActor
    func testClosedWindowTextKeepsItsPlaceAmongReturnedMessages() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        session.draftText = "newer draft"
        let closed = StubPeerComposerInput("A", isOpen: false)
        let open = StubPeerComposerInput("C")
        let hooks = scope.drafts.makeRunHooks()

        let drafts = hooks.takeLocalDrafts(session, [
            (draft: .init(text: "A", tags: [], workflow: nil), peer: .init(input: closed)),
            (draft: .init(text: "B", tags: [], workflow: nil), peer: nil),
            (draft: .init(text: "C", tags: [], workflow: nil), peer: .init(input: open))
        ])
        XCTAssertEqual(drafts, ["A", "B"])
        hooks.restoreDraftText(session, drafts.joined(separator: "\n"), "Restored", .prependAlways)

        XCTAssertEqual(session.draftText, "A\nB\nnewer draft")
        XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), ["A\nB\nnewer draft"], "the closed window's text is saved")
        XCTAssertEqual([closed.returned, open.returned], [1, 1])
    }

    @AgentSessionActor
    func testRefusedSlashSkillMessageReturnsToItsSenderOnce() async {
        let skill = AgentWorkflowDefinition(customID: UUID(), displayName: "Review", template: "$ARGUMENTS")
        for isOpen in [true, false] {
            let scope = AgentSessionRuntimeStore().makeScope()
            let session = AgentTabSession(tabID: UUID())
            let window = StubPeerComposerInput("/review this change", isOpen: isOpen)
            let row = AgentChatItem.user(window.text, workflow: skill)
            session.items = [row, AgentChatItem(kind: .error, text: "route refused")]
            scope.replaceSessions([session.tabID: session])
            let hooks = scope.drafts.makeRunHooks()
            withExtendedLifetime(scope) {
                for _ in 0 ..< 2 {
                    hooks.restoreRouteRefusedUnsentTurn(session, row.id, "Restored", .init(peer: .init(input: window)))
                }
            }
            XCTAssertEqual(window.returned, 1)
            XCTAssertEqual(session.items.map(\.kind), [.error], "the unsent row leaves the history")
            XCTAssertEqual(session.draftText, isOpen ? "" : window.text, "a closed window's text comes back here, as typed")
        }
    }

    @AgentSessionActor
    func testRuntimeRouteRefusalRestoresOnlyTheOriginatingUserTurnOnceWithoutUI() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        let user = AgentChatItem.user(
            "unsent",
            attachments: [AgentFileAttachment(source: .url("https://example.invalid/unsent.png"), title: "unsent")],
            taggedFileAttachments: [AgentTaggedFileAttachment(relativePath: "unsent.txt", displayName: "unsent.txt")]
        )
        session.items = [user, AgentChatItem(kind: .error, text: "route refused")]
        scope.replaceSessions([session.tabID: session])
        let hooks = scope.drafts.makeRunHooks()
        hooks.restoreRouteRefusedUnsentTurn(session, user.id, "Restored", .init())
        XCTAssertEqual(session.draftText, "unsent")
        XCTAssertEqual(session.pendingFileAttachments, user.attachments)
        XCTAssertEqual(session.pendingTaggedFileAttachments, user.taggedFileAttachments)
        XCTAssertEqual(session.items.map(\.kind), [.error])
        XCTAssertTrue(session.isDirty)
        hooks.restoreRouteRefusedUnsentTurn(session, user.id, "Duplicate refusal", .init())
        XCTAssertEqual(session.draftText, "unsent")
        XCTAssertEqual(scope.drafts.ledger.tabs[session.tabID]?.storedDraftSequence, 1)

        let successor = AgentTabSession(tabID: session.tabID)
        successor.items = [user]
        scope.replaceSessions([successor.tabID: successor])
        hooks.restoreRouteRefusedUnsentTurn(session, user.id, "Stale refusal", .init())
        XCTAssertEqual(successor.items.count, 1)
        XCTAssertTrue(successor.draftText.isEmpty)
        XCTAssertTrue(successor.pendingFileAttachments.isEmpty)
    }

    /// The row leaves out a skill's command, and stands in for files sent without text.
    @AgentSessionActor
    func testRefusedMessageReturnsWhatWasTypedNotWhatItsRowShows() async throws {
        let skill = AgentWorkflowDefinition(customID: UUID(), displayName: "/review")
        let image = AgentFileAttachment(source: .url("https://example.invalid/unsent.png"))
        for (shown, files, workflow, typed) in [
            ("this change", [], skill, "/review this change"), ("Sent 1 attachment", [image], nil, "")
        ] as [(String, [AgentFileAttachment], AgentWorkflowDefinition?, String)] {
            let fixture = try await AgentComposerTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            let session = fixture.session
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let claim = try await fixture.claim(text: typed)
            let row = AgentChatItem.user(shown, attachments: files, workflow: workflow)
            session.appendItem(row)
            claim.cancellation.recordOptimisticInput(row.id, typedText: typed, on: session)
            let opening = try XCTUnwrap(AgentRunOpeningInput(rowID: row.id, session: session, startOutcome: nil))
            // The send lets go of its claim long before a slow start is refused.
            _ = await fixture.viewModel.releaseComposerSubmitClaim(claim)

            fixture.viewModel.test_drafts.makeRunHooks().restoreRouteRefusedUnsentTurn(
                session, opening.rowID, "Restored", .init(typedText: opening.typedText)
            )
            XCTAssertEqual(session.draftText, typed)
            XCTAssertEqual(session.pendingFileAttachments, files)
            XCTAssertFalse(session.items.contains { $0.id == row.id })
        }
    }

    /// A refused message left in the history would look sent, so newer input never keeps it there.
    @AgentSessionActor
    func testRefusedTurnReturnsAboveNewerInput() async {
        let review = AgentWorkflowDefinition(customID: UUID(), displayName: "Review", template: "$ARGUMENTS")
        let slashSkill = AgentWorkflowDefinition(customID: UUID(), displayName: "/review")
        let unsentImage = AgentFileAttachment(source: .url("https://example.invalid/unsent.png"))
        let unsentFile = AgentTaggedFileAttachment(relativePath: "unsent.txt", displayName: "unsent.txt")
        let newerImage = AgentFileAttachment(source: .url("https://example.invalid/newer.png"))
        let newerFile = AgentTaggedFileAttachment(relativePath: "newer.txt", displayName: "newer.txt")
        for (text, workflow, returned) in [
            ("unsent", nil, "unsent\n"), ("", nil, ""), ("unsent", review, "Workflow “Review”\nunsent\n"),
            ("/review unsent", slashSkill, "/review unsent\n")
        ] as [(String, AgentWorkflowDefinition?, String)] {
            for hasNewerInput in [true, false] {
                let label = "\(returned) newer input: \(hasNewerInput)"
                let scope = AgentSessionRuntimeStore().makeScope()
                let session = AgentTabSession(tabID: UUID())
                let row = AgentChatItem.user(
                    text, attachments: [unsentImage], taggedFileAttachments: [unsentFile], workflow: workflow
                )
                session.items = [row, AgentChatItem(kind: .error, text: "route refused")]
                scope.replaceSessions([session.tabID: session])
                if hasNewerInput {
                    session.draftText = "newer draft"
                    session.pendingFileAttachments = [newerImage]
                    session.pendingTaggedFileAttachments = [newerFile]
                }
                let intake = hasNewerInput ? session.beginDraftAttachmentIntake() : nil
                withExtendedLifetime((scope, intake)) {
                    scope.drafts.makeRunHooks().restoreRouteRefusedUnsentTurn(session, row.id, "Restored", .init())
                }

                XCTAssertEqual(session.items.map(\.kind), [.error], label)
                XCTAssertEqual(
                    session.draftText,
                    hasNewerInput ? returned + "newer draft" : returned.trimmingCharacters(in: .newlines), label
                )
                XCTAssertEqual(session.pendingFileAttachments, hasNewerInput ? [unsentImage, newerImage] : [unsentImage], label)
                XCTAssertEqual(session.pendingTaggedFileAttachments, hasNewerInput ? [unsentFile, newerFile] : [unsentFile], label)
            }
        }
    }

    private func makeViewModel() async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Draft restoration tests must not start Codex")
            },
            headlessProviderFactory: { _, _ in
                UnsupportedHeadlessAgentProvider(reason: "draft restoration test")
            }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }

    private func drainPresentation(of viewModel: AgentModeViewModel) async {
        let dispatcher = await AgentSessionActor.run {
            viewModel.test_runtimeHost.w25PresentationDispatcher
        }
        await withCheckedContinuation { continuation in
            dispatcher.enqueue {
                continuation.resume()
            }
        }
    }

    private func storeDraft(
        on viewModel: AgentModeViewModel,
        tabID: UUID,
        _ text: String,
        acknowledgingThrough sequence: UInt64 = 0
    ) async {
        let published = await AgentSessionActor.run { () -> (UUID, String)? in
            let outcome = viewModel.test_drafts.performStoreDraft(
                tabID: tabID,
                text: text,
                acknowledgingThrough: sequence
            )
            return outcome.hadRuntime ? nil : (tabID, outcome.previousText)
        }
        if let (publishedTabID, previousText) = published {
            viewModel.publishDraftTextChange(tabID: publishedTabID, previousText: previousText, session: nil)
        }
        await drainPresentation(of: viewModel)
    }

    private func restoreDraft(
        on viewModel: AgentModeViewModel,
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentModeRunService.DraftRestorationStrategy
    ) async {
        let published = await AgentSessionActor.run { () -> (UUID, String, AgentComposerDraftRestorationEvent)? in
            let outcome = viewModel.test_drafts.performRestoreDraft(
                tabID: tabID,
                text: text,
                message: message,
                strategy: .init(strategy),
                operation: nil
            )
            return outcome.draft.hadRuntime ? nil : (tabID, outcome.draft.previousText, outcome.event)
        }
        if let (publishedTabID, previousText, event) = published {
            viewModel.publishDraftTextChange(tabID: publishedTabID, previousText: previousText, session: nil)
            viewModel.publishDraftRestoration(event)
        }
        await drainPresentation(of: viewModel)
    }
}

final class AgentFileAttachmentLegacyDecodingTests: XCTestCase {
    func testLegacyAgentAttachmentDecodesAsAnImageWithItsTitleAsTheName() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","source":{"localFile":{"path":"/tmp/x.png"}},"title":"shot.png","createdAt":0}
        """
        let decoded = try JSONDecoder().decode(AgentFileAttachment.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.kind, .image)
        XCTAssertEqual(decoded.facts.fileName, "shot.png")
        XCTAssertEqual(decoded.byteCount, 0)
    }
}

@MainActor
final class AgentAttachmentIntakeTests: XCTestCase {
    private var root: URL!
    private var workspaceDirectory: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentAttachmentIntakeTests-\(UUID().uuidString)", isDirectory: true)
        workspaceDirectory = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: root.appendingPathComponent("big.bin").path
        )
        try? FileManager.default.removeItem(at: root)
    }

    func testOversizeFileIsRefusedFromItsSizeAloneBeforeAnythingIsReadOrCopied() async throws {
        let limit = OracleAttachmentLimits.production.maxBytesPerFile
        let big = root.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(limit + 1))
        try handle.close()
        // Unreadable: any attempt to hash, probe or copy would fail differently than the size refusal.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: big.path)

        let viewModel = await makeViewModel()
        let tabID = UUID()
        await viewModel.attachFiles(tabID: tabID, urls: [big]).value

        let session = await viewModel.session(for: tabID)
        let (pendingEmpty, refusalText) = await AgentSessionActor.run {
            (session.pendingFileAttachments.isEmpty, session.items.last { $0.kind == .error }?.text)
        }
        XCTAssertTrue(pendingEmpty)
        let storageRoot = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: storageRoot.path)) ?? [], [])
        let refusal = try XCTUnwrap(refusalText)
        XCTAssertTrue(refusal.contains("big.bin"), refusal)
        XCTAssertTrue(refusal.contains("the file is 20.1 MiB, over the 20.0 MiB attachment limit"), refusal)
    }

    func testStoreAdmitsFromDirectoryEntryAndRefusesOversizeBeforeCopy() throws {
        let limits = OracleAttachmentLimits(
            maxCount: 10,
            maxBytesPerFile: 4,
            maxTotalBytes: 100,
            maxTitleLength: 100,
            maxInlineTextBytes: 4
        )
        let store = AgentAttachmentStore(limits: limits)
        let small = root.appendingPathComponent("small.txt")
        let large = root.appendingPathComponent("large.txt")
        try Data("abcd".utf8).write(to: small)
        try Data("abcde".utf8).write(to: large)

        XCTAssertEqual(try store.admit(sourceURL: small).byteCount, 4)
        XCTAssertThrowsError(try store.admit(sourceURL: large)) { error in
            XCTAssertEqual(error as? AgentAttachmentStore.Error, .tooLarge(byteCount: 5, limit: 4))
        }
        XCTAssertThrowsError(try store.importFile(sourceURL: large, workspaceDirectory: workspaceDirectory))
        let storageRoot = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storageRoot.path))
    }

    func testDifferentFilesWithIdenticalBytesBothAttach() async throws {
        let dev = root.appendingPathComponent("config.dev.json")
        let prod = root.appendingPathComponent("config.prod.json")
        try Data("{}".utf8).write(to: dev)
        try Data("{}".utf8).write(to: prod)

        let viewModel = await makeViewModel()
        let tabID = UUID()
        await viewModel.attachFiles(tabID: tabID, urls: [dev, prod]).value

        let session = await viewModel.session(for: tabID)
        let names = await AgentSessionActor.run { session.pendingFileAttachments.map(\.fileName) }
        XCTAssertEqual(names, ["config.dev.json", "config.prod.json"])
    }

    func testReattachingTheSameFileSaysSoInsteadOfVanishing() async throws {
        let file = root.appendingPathComponent("table.csv")
        try Data("a,b\n1,2\n".utf8).write(to: file)

        let viewModel = await makeViewModel()
        let tabID = UUID()
        await viewModel.attachFiles(tabID: tabID, urls: [file]).value
        await viewModel.attachFiles(tabID: tabID, urls: [file]).value

        let session = await viewModel.session(for: tabID)
        let (names, notices) = await AgentSessionActor.run {
            (
                session.pendingFileAttachments.map(\.fileName),
                session.items.filter { $0.kind == .error }.map(\.text)
            )
        }
        XCTAssertEqual(names, ["table.csv"])
        XCTAssertEqual(notices, ["Failed to attach table.csv: it is already attached."])
    }

    func testDelayedIntakeRechecksComposerAdmissionBeforePublishingAndCleansRejectedCopies() async throws {
        for change in ["unchanged", "cleared selection", "different selection", "replaced session", "rebound session", "cycled binding"] {
            let file = root.appendingPathComponent("delayed.txt")
            let data = Data("attachment content".utf8)
            try data.write(to: file)
            let viewModel = await makeViewModel()
            let tabID = UUID()
            let session = await viewModel.session(for: tabID)
            let gate = AttachmentIntakePublicationGate()
            gate.selectedTabID = tabID
            let storageRoot = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory)
            let filesBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: storageRoot.path)) ?? [])
            AgentModeViewModel.attachmentIntakeDidImportForTesting = { importedTabID in
                guard importedTabID == tabID else { return }
                await gate.wait()
            }
            let task = viewModel.attachFiles(tabID: tabID, urls: [file, root], admission: {
                gate.selectedTabID == tabID
            })
            addTeardownBlock { @MainActor in
                gate.release()
                await task.value
                AgentModeViewModel.attachmentIntakeDidImportForTesting = nil
            }
            try await AsyncTestWait.waitUntil("attachment copied before \(change)", timeout: 3) { gate.entered }
            let filesAfterCopy = try Set(FileManager.default.contentsOfDirectory(atPath: storageRoot.path))
            let importedCopies = filesAfterCopy.subtracting(filesBefore)
            XCTAssertEqual(importedCopies.count, 1, change)
            let (pendingBeforeRelease, itemsBeforeRelease) = await AgentSessionActor.run {
                (session.pendingFileAttachments.isEmpty, session.items.isEmpty)
            }
            XCTAssertTrue(pendingBeforeRelease, change)
            XCTAssertTrue(itemsBeforeRelease, change)

            switch change {
            case "cleared selection": gate.selectedTabID = nil
            case "different selection": gate.selectedTabID = UUID()
            case "replaced session":
                viewModel.test_removeSession(tabID: tabID)
                await viewModel.test_runtimeHost.w25_removeSession(tabID: tabID)
                _ = await viewModel.session(for: tabID)
            case "rebound session":
                await AgentSessionActor.run { session.testInstallPersistentSessionBinding(sessionID: UUID()) }
            case "cycled binding":
                await AgentSessionActor.run { session.testInstallPersistentSessionBinding(sessionID: nil) }
            default: break
            }
            gate.release()
            await task.value
            AgentModeViewModel.attachmentIntakeDidImportForTesting = nil

            let admitted = change == "unchanged"
            let (pendingNames, errorTexts) = await AgentSessionActor.run {
                (
                    session.pendingFileAttachments.map(\.fileName),
                    session.items.filter { $0.kind == .error }.map(\.text)
                )
            }
            XCTAssertEqual(pendingNames, admitted ? ["delayed.txt"] : [], change)
            XCTAssertEqual(
                errorTexts,
                admitted ? ["Failed to attach \(root.lastPathComponent): Only files can be attached, not folders."] : [],
                change
            )
            XCTAssertEqual(
                try Set(FileManager.default.contentsOfDirectory(atPath: storageRoot.path)),
                admitted ? filesAfterCopy : filesBefore,
                change
            )
            XCTAssertEqual(try Data(contentsOf: file), data, "\(change): the original source belongs to the user")
            if change == "replaced session" {
                let replacement = await viewModel.session(for: tabID)
                let (replacementPendingEmpty, replacementItemsEmpty) = await AgentSessionActor.run {
                    (replacement.pendingFileAttachments.isEmpty, replacement.items.isEmpty)
                }
                XCTAssertTrue(replacementPendingEmpty)
                XCTAssertTrue(replacementItemsEmpty)
            }
        }
    }

    func testDroppedFolderIsRefusedWithAReadableReason() async throws {
        let folder = root.appendingPathComponent("Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let provider = NSItemProvider(item: folder as NSURL, typeIdentifier: UTType.fileURL.identifier)

        let intake = AgentAttachmentIntake(temporaryRoot: root.appendingPathComponent("tmp", isDirectory: true))
        let result = await withCheckedContinuation { continuation in
            let accepted = intake.loadPreparedAttachments(from: [provider]) { prepared, failures in
                continuation.resume(returning: (prepared, failures))
            }
            XCTAssertTrue(accepted)
        }

        XCTAssertTrue(result.0.isEmpty)
        XCTAssertEqual(
            result.1,
            [AgentAttachmentFailure(fileName: "Reports", reason: "Only files can be attached, not folders.")]
        )

        let viewModel = await makeViewModel()
        let tabID = UUID()
        viewModel.reportAttachmentFailures(tabID: tabID, result.1)
        var message: String?
        try await AsyncTestWait.waitUntil("attachment failure reported") {
            let session = await viewModel.session(for: tabID)
            message = await AgentSessionActor.run { session.items.last { $0.kind == .error }?.text }
            return message != nil
        }
        XCTAssertEqual(message, "Failed to attach Reports: Only files can be attached, not folders.")
    }

    private func makeViewModel() async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspaceDirectory: workspaceDirectory,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Attachment intake tests must not start Codex")
            },
            headlessProviderFactory: { _, _ in
                UnsupportedHeadlessAgentProvider(reason: "attachment intake test")
            }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }
}

@MainActor
private final class AttachmentIntakePublicationGate {
    var selectedTabID: UUID?
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
