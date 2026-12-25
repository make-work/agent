import AppKit
import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import SwiftUI
import XCTest

@MainActor
final class AgentComposerQueueTests: XCTestCase {
    func testBusyFilesStayEditableAndRefusalRestoresSiblingsInOrder() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .waitingForApproval
        let vm = fixture.viewModel
        let tab = session.tabID
        let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("\(UUID()).txt")
        try Data("contents".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = AgentFileAttachment(source: .localFile(path: url.path))
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        session.pendingFileAttachments = [file]
        session.pendingTaggedFileAttachments = [tag]
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
        let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: tab, session: session))
        actions.storeDraft(tab, "first", 0)
        XCTAssertEqual(actions.queueMessage(target, "first", .steerWhenReady), .queued)
        let row = try XCTUnwrap(session.userQueuedComposerMessages(canPromote: { vm.canPromoteQueuedComposerMessage($0, for: session) }).first)
        XCTAssertFalse(row.canPromoteNow)
        XCTAssertEqual(row.attachmentCount, 1)
        XCTAssertEqual(row.taggedFileCount, 1)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tab, id: row.id))
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        let restored = actions.loadDraft(tab)
        XCTAssertEqual(restored.text, "first")
        actions.storeDraft(tab, restored.text, restored.restorationSequence)
        XCTAssertEqual(actions.queueMessage(target, restored.text, .afterTurn), .queued)
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tab, rawDraftSnapshot: "second"), .queued)
        vm.storeDraftText(for: tab, "newer")
        let head = session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        var launched = false
        await vm.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: head,
            launch: .init { target, input, outcome in
                launched = true
                XCTAssertEqual(target.items.last?.attachments, [file])
                XCTAssertEqual(input.followUpAttachments, [file])
                outcome.recordStartFailure(message: "refused")
            }
        )
        XCTAssertTrue(launched)
        XCTAssertEqual(session.draftText.split(separator: "\n"), ["first", "second", "newer"])
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertEqual(session.composerState.recoveredQueue.flatMap(\.attachments), [file])
    }

    /// A restored Claude session whose agent is waiting for an approval.
    private func makeBusyFixture() throws -> AgentComposerTestFixture {
        let fixture = try AgentComposerTestFixture()
        try fixture.installPersistentWriter()
        fixture.session.hasLoadedPersistedState = true
        fixture.session.recordRestorationAuthoritative(.persistedPayloadApplied)
        fixture.session.installRunID(UUID())
        fixture.session.runState = .waitingForApproval
        return fixture
    }

    private func enqueue(
        _ text: String, _ delivery: AgentQueuedComposerTurn.Delivery, files: [AgentFileAttachment] = [],
        tags: [AgentTaggedFileAttachment] = [], in fixture: AgentComposerTestFixture
    ) -> AgentModeViewModel.QueueComposerMessageResult {
        fixture.session.pendingFileAttachments = files
        fixture.session.pendingTaggedFileAttachments = tags
        return fixture.viewModel.enqueueComposerMessage(tabID: fixture.session.tabID, rawDraftSnapshot: text, delivery: delivery)
    }

    private let unreadableTag = AgentTaggedFileAttachment(relativePath: "Unavailable.swift", displayName: "Unavailable.swift")

    func testReturnWaitsAheadOfAfterTurnMessages() async throws {
        let fixture = try makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let rows = session.items
        XCTAssertEqual(enqueue("after", .afterTurn, in: fixture), .queued)
        XCTAssertEqual(enqueue("first", .steerWhenReady, in: fixture), .queued)
        XCTAssertEqual(enqueue("second", .steerWhenReady, in: fixture), .queued)
        XCTAssertEqual(session.pendingInstructions.map { $0.queuedTurn?.displayText }, ["first", "second", "after"])
        XCTAssertEqual(session.items, rows, "A waiting message has no transcript row")
    }

    func testReplyToWaitingAgentNeverQueuesBehindOlderMessage() async throws {
        let fixture = try makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        XCTAssertEqual(enqueue("older", .steerWhenReady, in: fixture), .queued)
        var reply: AgentModeViewModel.QueueComposerMessageResult?
        let wait = Task { @MainActor in
            try await withCheckedThrowingContinuation {
                installInstructionWaitForTest(session: session, runtime: fixture.viewModel.linkExecutionRuntime, continuation: $0)
                session.runState = .waitingForUser
                reply = enqueue("reply", .steerWhenReady, in: fixture)
            }
        }
        defer {
            if let continuation = session.instructionContinuation {
                session.instructionWait = nil
                continuation.resume(throwing: CancellationError())
            }
        }
        // The question is also the first safe opening, so the older message answers it when the user has not.
        try await AsyncTestWait.waitUntil("the older message leaves the queue") { reply != nil && session.pendingInstructions.isEmpty }
        XCTAssertEqual(reply, .notEligible, "The reply goes straight to the waiting agent")
        try await AsyncTestWait.waitUntil("the wait is answered") { session.instructionContinuation == nil }
        let answer = try await wait.value
        XCTAssertTrue(answer.text?.contains("older") == true)
    }

    func testReservedSuccessorRefusesNewQueueEntries() async throws {
        let fixture = try makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        XCTAssertEqual(enqueue("head", .steerWhenReady, in: fixture), .queued)
        let reserved = session.pendingInstructions
        session.mcpFollowUpRunPending = true
        XCTAssertEqual(enqueue("text", .steerWhenReady, in: fixture), .notEligible)
        let file = AgentFileAttachment(source: .localFile(path: "/late.png"))
        guard case .refused = enqueue("with a file", .steerWhenReady, files: [file], in: fixture) else {
            return XCTFail("A file must not fall through to the ordinary send path")
        }
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingInstructions, reserved)
    }

    func testRefusedPromotionHoldsLaterWaitingMessages() async throws {
        let fixture = try makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let vm = fixture.viewModel
        XCTAssertEqual(enqueue("read this", .steerWhenReady, tags: [unreadableTag], in: fixture), .queued)
        XCTAssertEqual(enqueue("then fix it", .steerWhenReady, in: fixture), .queued)
        session.runState = .running
        vm.sendReadyMessages(in: session, mayInterrupt: true)
        XCTAssertEqual(session.pendingInstructions.map { $0.queuedTurn?.displayText }, ["then fix it"])
        try await AsyncTestWait.waitUntil("the refused message returns") {
            session.draftText == "read this" && session.activeComposerSubmitAttempt == nil
        }
        XCTAssertEqual(session.pendingTaggedFileAttachments, [unreadableTag])
        XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), ["read this"])

        vm.sendReadyMessages(in: session, mayInterrupt: true)
        let held = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn)
        XCTAssertEqual(held.displayText, "then fix it")
        XCTAssertEqual(held.delivery, .afterTurn)
        XCTAssertTrue(vm.canPromoteQueuedComposerMessage(held, for: session), "The user can still send it")
        XCTAssertFalse(session.items.contains { $0.text == "then fix it" })
    }

    func testBlockedPromotionLeavesTurnQueued() async throws {
        let fixture = try makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let vm = fixture.viewModel
        XCTAssertEqual(enqueue("waiting", .steerWhenReady, in: fixture), .queued)
        session.runState = .running
        let claim = try fixture.claim(text: "another send")
        defer { vm.releaseComposerSubmitClaim(claim) }
        let queued = session.pendingInstructions
        let id = try XCTUnwrap(queued.first?.queuedTurn?.id)
        guard case .blocked = vm.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: id) else {
            return XCTFail("One composer submission at a time")
        }
        vm.sendReadyMessages(in: session, mayInterrupt: true)
        XCTAssertEqual(session.pendingInstructions, queued)
        XCTAssertTrue(session.composerState.dispatchingFiles.isEmpty)
    }

    func testStopReturnsWaitingMessagesWithFilesInOrder() async throws {
        let fixture = try makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let files = ["one", "two", "three"].map { AgentFileAttachment(source: .localFile(path: "/\($0).png")) }
        XCTAssertEqual(enqueue("third", .afterTurn, files: [files[2]], in: fixture), .queued)
        XCTAssertEqual(enqueue("first", .steerWhenReady, files: [files[0]], in: fixture), .queued)
        XCTAssertEqual(enqueue("second", .steerWhenReady, files: [files[1]], in: fixture), .queued)
        fixture.viewModel.runService.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.draftText.split(separator: "\n"), ["first", "second", "third"])
        XCTAssertEqual(session.pendingFileAttachments, files)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    /// Counts the text the two files hold after each step. A force-quit then brings back just that.
    func testReturnedMessagesAreSavedExactlyOnce() async throws {
        enum Return: CaseIterable { case edit, stop, stopSteering }
        for way in Return.allCases {
            let fixture = try makeBusyFixture()
            defer { fixture.cleanUp() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ReturnedText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = fixture.session, vm = fixture.viewModel, tabID = session.tabID
            let drafts = vm.draftRuntime
            let workspaceID = UUID()
            drafts.unsentTextStore = AgentUnsentTextStore()
            await drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: workspaceID, name: "Returned", customStoragePath: folder), root: folder
                )
            })?.value
            func savedLines() async throws -> [String] {
                var chat = AgentSession(name: "Chat")
                AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: chat.name, payload: &chat)
                chat = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(chat))
                drafts.chatSaved(chat, for: session)
                await drafts.unsentTextStore.flushAll()
                let file = folder.appendingPathComponent(AgentUnsentTextStore.filename)
                let entries = FileManager.default.fileExists(atPath: file.path)
                    ? try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: file)) : [:]
                let texts = (chat.pendingComposerQueueRecovery ?? []).map(\.text) + entries.values.joined().map(\.text)
                return texts.flatMap { $0.split(separator: "\n").map(String.init) }
            }

            if way == .stopSteering {
                session.pendingClaudeSteeringInstructions = [.init(
                    id: UUID(), targetRunID: session.runID, targetRunAttemptID: session.activeRunAttemptID,
                    providerText: "waiting", attachments: [], taggedFileAttachments: [], draftText: "waiting",
                    optimisticUserItemID: nil, createdAt: Date()
                )]
            } else {
                XCTAssertEqual(enqueue("waiting", .afterTurn, in: fixture), .queued)
            }
            vm.storeDraftText(for: tabID, "beside")
            var lines = try await savedLines()
            XCTAssertEqual(lines, way == .stopSteering ? ["beside"] : ["waiting", "beside"], "\(way)")

            if way == .edit {
                let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
                XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
            } else {
                vm.runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            }
            XCTAssertEqual(session.draftText, "waiting\nbeside", "\(way)")
            lines = try await savedLines()
            XCTAssertEqual(lines, ["waiting", "beside"], "\(way)")

            let shown = drafts.loadSnapshot(tabID: tabID)
            vm.storeDraftText(for: tabID, shown.text + " and more", acknowledgingThrough: shown.restorationSequence)
            lines = try await savedLines()
            XCTAssertEqual(lines, ["waiting", "beside and more"], "\(way)")

            vm.storeDraftText(for: tabID, "")
            lines = try await savedLines()
            XCTAssertEqual(lines, [], "\(way)")
        }
    }

    /// The chat's own file has the returned message only after its next save.
    func testAMessageReturnedByHandSurvivesAForceQuitUntilTheUserClearsIt() async throws {
        for (tags, typed) in [([], ""), ([unreadableTag], ""), ([unreadableTag], "beside")] {
            let fixture = try makeBusyFixture()
            defer { fixture.cleanUp() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HandReturned-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = fixture.session, vm = fixture.viewModel, tabID = session.tabID
            let workspaceID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: workspaceID, name: "Returned", customStoragePath: folder), root: folder
                )
            }
            vm.persistenceRuntime.saver = { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }
            vm.draftRuntime.unsentTextStore = AgentUnsentTextStore()
            await vm.draftRuntime.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: locate)?.value
            func afterRestart() async -> [AgentQueuedDraft] {
                await vm.draftRuntime.unsentTextStore.flushAll()
                let store = AgentUnsentTextStore()
                store.open(workspaceID, locate: locate)
                await store.synchronize(workspaceID)
                return store.claim(tabID, in: workspaceID, for: nil) { _ in true }.map(\.draft)
            }

            XCTAssertEqual(enqueue("waiting", .afterTurn, tags: tags, in: fixture), .queued)
            vm.storeDraftText(for: tabID, typed)
            let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
            XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
            var saved = await afterRestart()
            XCTAssertEqual(saved.filter { $0.text == "waiting" }.map(\.tags), [tags])

            let shown = vm.draftRuntime.loadSnapshot(tabID: tabID)
            vm.storeDraftText(for: tabID, "", acknowledgingThrough: shown.restorationSequence)
            session.pendingTaggedFileAttachments = []
            saved = await afterRestart()
            XCTAssertEqual(saved, [], "Cleared text must not come back")
        }
    }

    func testAcceptedClaudeTaskRestoresUnwrittenQueuedTagsOnlyOnce() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .completed
        let tag = AgentTaggedFileAttachment(relativePath: "Input.swift", displayName: "Input.swift")
        let turn = AgentQueuedComposerTurn(displayText: "review", tags: [tag], workflow: nil, workflowGeneration: 0)
        let input = AgentRunPendingInstruction(
            providerText: "expanded", localDraftText: "review", stopFence: AgentRunStartStopFence(session: session), queuedTurn: turn
        )
        var delivery: ((Bool) -> Void)?
        await fixture.viewModel.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: input,
            launch: .init { _, _, outcome in
                delivery = outcome.installQueuedClaudeDelivery()
                outcome.recordAccepted()
            }
        )
        XCTAssertEqual(session.items.last?.id, turn.id)
        let receipt = try XCTUnwrap(delivery)
        receipt(false)
        receipt(false)
        XCTAssertFalse(session.items.contains { $0.id == turn.id })
        XCTAssertEqual(session.draftText, "review")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.first?.tags, [tag])
    }

    func testComposerQueueRetainsTextDuringAttachmentImport() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .running
        let vm = fixture.viewModel
        vm.storeDraftText(for: session.tabID, "see attachment")
        let intake = session.beginDraftAttachmentIntake()
        defer { intake.cancel() }
        guard case .refused = vm.enqueueComposerMessage(tabID: session.tabID) else {
            return XCTFail("A deferred paste must keep its draft until its file is available")
        }
        XCTAssertEqual(session.draftText, "see attachment")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    func testComposerQueueSeparatesIdenticalDraftsFromOrdinaryFollowUps() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        let tabID = session.tabID
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "idle"), .notEligible)
        session.runState = .running
        session.pendingInstructions = [.providerOnly("other")]
        let original = session.items
        for _ in 0 ..< 2 {
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "same"), .queued)
        }
        let rows = session.userQueuedComposerMessages(canPromote: { _ in true })
        XCTAssertEqual(rows.map(\.displayText), ["same", "same"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(session.items, original)
        let id = try XCTUnwrap(rows.last?.id)
        session.mcpFollowUpRunPending = true
        XCTAssertFalse(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
        guard case .blocked = vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id) else {
            return XCTFail("Send now must not race a reserved follow-up")
        }
        session.mcpFollowUpRunPending = false
        vm.storeDraftText(for: tabID, "new draft")
        XCTAssertTrue(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
        XCTAssertFalse(vm.cancelQueuedComposerMessage(tabID: tabID, id: id))
        XCTAssertTrue(session.draftText.hasPrefix("same"))
        XCTAssertTrue(session.draftText.hasSuffix("new draft"))
        XCTAssertEqual(session.pendingInstructions.first, .providerOnly("other"))
        XCTAssertEqual(session.pendingInstructions.last?.queuedTurn?.id, rows.first?.id)
    }

    private struct QueueComposerHost: View {
        let vm: AgentModeViewModel
        let tab: UUID
        // A subsequent draft publication would independently reload the editor and mask a missed clear.
        let props: AgentComposerProps
        @State private var reset = false
        @FocusState private var focused: Bool

        var body: some View {
            AgentComposerView(
                props: props, placeholderText: "Send a message...",
                actions: .make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1),
                promptManager: nil, workspaceSearchService: nil, selectionCoordinator: nil,
                windowID: 1, currentTabID: tab, subject: .tab(tab),
                pendingSubmissionStore: vm.ui.composer, resetTextFieldTrigger: $reset,
                composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0),
                bubbleTopOverflow: .constant(0), isFocused: _focused
            )
        }
    }

    func testQueueClearsFocusedComposerTextStorage() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        session.runState = .running
        let vm = fixture.viewModel
        let tab = session.tabID
        let draft = "what's this about?"
        vm.storeDraftText(for: tab, draft)
        let composer = QueueComposerHost(vm: vm, tab: tab, props: AgentComposerProjection.props(vm: vm, subject: .tab(tab)))
        let host = NSHostingView(rootView: composer.frame(width: 640, height: 300))
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 300), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? AttachmentAwareTextView }.first)
        try await AsyncTestWait.waitUntil("composer restores draft") { editor.string == draft }
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        editor.setSelectedRange(NSRange(location: draft.utf16.count, length: 0))
        let queueReturn = try XCTUnwrap(editor.queueReturnHandler)
        XCTAssertTrue(queueReturn())
        let instruction = try XCTUnwrap(session.pendingInstructions.first)
        XCTAssertEqual(AgentQueuedDraft(instruction)?.text, draft)
        try await AsyncTestWait.waitUntil("focused composer clears queued draft") {
            host.layoutSubtreeIfNeeded()
            return editor.string.isEmpty
        }
        XCTAssertEqual(session.draftText, "")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.textStorage?.length, 0)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
    }

    func testUnsentTextSurvivesLeavingATabAndReturning() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        let vm = fixture.viewModel
        let tab = fixture.session.tabID, other = vm.session(for: UUID()).tabID
        func composer(_ tab: UUID) -> some View {
            QueueComposerHost(vm: vm, tab: tab, props: AgentComposerProjection.props(vm: vm, subject: .tab(tab)))
                .frame(width: 640, height: 300)
        }
        vm.storeDraftText(for: other, "other draft")
        let host = NSHostingView(rootView: composer(tab))
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 640, height: 300), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        func editor() throws -> AttachmentAwareTextView {
            func descendants(_ view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap { descendants($0) }
            }
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(descendants(host).compactMap { $0 as? AttachmentAwareTextView }.first)
        }
        XCTAssertTrue(try window.makeFirstResponder(editor()))
        try editor().insertText("unsent words", replacementRange: NSRange(location: 0, length: 0))

        host.rootView = composer(other)
        try await AsyncTestWait.waitUntil("the other tab shows its own draft") { (try? editor().string) == "other draft" }
        XCTAssertEqual(vm.draftRuntime.text(for: tab), "unsent words")

        host.rootView = composer(tab)
        try await AsyncTestWait.waitUntil("the typed text returns") { (try? editor().string) == "unsent words" }
        XCTAssertEqual(vm.draftRuntime.text(for: other), "other draft")
    }

    func testComposerQueueCreatesRowOnlyAtLaunchAndRollsBackRefusal() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "  later  "), .queued)
        let instruction = try XCTUnwrap(session.pendingInstructions.first)
        let turn = try XCTUnwrap(instruction.queuedTurn)
        let data = try JSONEncoder().encode(XCTUnwrap(AgentQueuedDraft(instruction)))
        XCTAssertEqual(try JSONDecoder().decode(AgentQueuedDraft.self, from: data).text, "  later  ")
        session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        var launched = false
        await vm.runtimeSessionStore.continuation.startFollowUp(
            session: session, instruction: instruction,
            launch: .init { target, input, outcome in
                launched = true
                XCTAssertEqual(target.items.last?.id, turn.id)
                XCTAssertEqual(target.items.last?.text, "later")
                XCTAssertEqual(input.followUpOptions.initialUserItemID, turn.id)
                outcome.recordStartFailure(message: "refused")
            }
        )
        XCTAssertTrue(launched)
        XCTAssertFalse(session.items.contains { $0.id == turn.id })
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertTrue(session.draftText.contains("later"))
        XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), [session.draftText])
    }

    func testShutdownPreservesOnlyLocalComposerInputForManualRecovery() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        let tag = AgentTaggedFileAttachment(relativePath: "Input.swift", displayName: "Input.swift")
        session.pendingTaggedFileAttachments = [tag]
        let file = AgentFileAttachment(source: .localFile(path: "/queued.png"))
        session.selectedAgent = .claudeCode
        session.pendingFileAttachments = [file]
        session.pendingInstructions = [.providerOnly("private provider input")]
        XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "review"), .queued)
        await vm.runService.cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown, completion: .terminalTeardownCompleted
        )
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        var payload = AgentSession(name: "Recovery")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: "Recovery", payload: &payload)
        let saved = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(saved.pendingComposerQueueRecovery, [.init(text: "review", attachments: [file], tags: [tag], workflow: nil)])
    }

    func testRetirementRestoresAnUnstartedDequeuedTurnBeforeItsSiblings() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        for text in ["one", "two"] {
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: text), .queued)
        }
        let first = try XCTUnwrap(session.pendingInstructions.first)
        session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        let scope = vm.runtimeSessionStore
        scope.beginRetirement()
        await scope.continuation.startFollowUp(session: session, instruction: first, launch: nil)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["one", "two"])
    }

    func testOnlyEditsToRecoveredTextDirtyTheSessionIncludingRemoval() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        vm.storeDraftText(for: session.tabID, "before")
        session.composerState.recoveredQueue = [.init(text: "before", tags: [], workflow: nil)]
        session.isDirty = false
        vm.storeDraftText(for: session.tabID, "edited")
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(session.composerState.recoveredQueue.first?.text, "edited")
        session.isDirty = false
        vm.storeDraftText(for: session.tabID, "")
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        session.isDirty = false
        vm.storeDraftText(for: session.tabID, "ordinary text")
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
    }

    func testReplacingBindingClearsOnlyItsRecoveredComposerInput() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let vm = fixture.viewModel
        let tabID = session.tabID
        let actions = AgentComposerActions.make(vm: vm, subject: .tab(tabID), composerUI: vm.ui.composer, windowID: 1)
        XCTAssertTrue(vm.draftRuntime.restoreRejectedSubmission(
            session: session, draftText: "private A", attachments: [], taggedFiles: [tag], workflow: workflow,
            workflowMutationGeneration: session.userWorkflowSelectionMutationGeneration, message: ""
        ))
        let previous = try XCTUnwrap(vm.draftRuntime.ledger.tabs[tabID]?.pendingFragments.last?.sequence)
        session.composerState.recoveredQueue = [.init(text: "private A", tags: [tag], workflow: workflow)]
        session.installPersistentSessionBinding(binding)
        XCTAssertEqual(session.draftText, "private A")
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: binding.workspaceID))
        XCTAssertTrue(session.draftText.isEmpty)
        XCTAssertNil(session.selectedWorkflow)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        XCTAssertTrue(vm.draftRuntime.ledger.tabs[tabID]?.pendingFragments.isEmpty == true)
        let replacement = AgentComposerProjection.props(vm: vm, subject: .tab(tabID)).draftReplacementSequence
        XCTAssertGreaterThan(replacement, previous)
        actions.storeDraft(tabID, "private A", previous)
        XCTAssertTrue(session.draftText.isEmpty)
        vm.storeDraftText(for: tabID, "new B")
        XCTAssertEqual(session.draftText, "new B")
        let snapshot = actions.loadDraft(tabID)
        XCTAssertEqual(snapshot.restorationSequence, replacement)
        actions.storeDraft(tabID, "ordinary tab draft", snapshot.restorationSequence)
        session.installPersistentSessionBinding(binding)
        XCTAssertEqual(session.draftText, "ordinary tab draft")
    }

    func testRecoveredQueueKeepsWorkflowOnlyEntriesAndSubsequentTagEdits() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let tag = AgentTaggedFileAttachment(relativePath: "One.swift", displayName: "One.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let entry = AgentQueuedDraft(text: "", tags: [tag], workflow: workflow)
        XCTAssertEqual(entry.reviewText(selecting: nil), "Workflow “Inspect”")
        XCTAssertEqual(entry.reviewText(selecting: workflow.id), "")
        session.selectedWorkflow = workflow
        session.pendingTaggedFileAttachments = [tag]
        session.composerState.recoveredQueue = [entry]
        session.pendingTaggedFileAttachments.removeAll()
        var payload = AgentSession(name: "Edited recovery")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: payload.name, payload: &payload)
        let data = try JSONEncoder().encode(payload)
        let saved = try JSONDecoder().decode(AgentSession.self, from: data)
        let draft = try XCTUnwrap(saved.pendingComposerQueueRecovery?.first)
        XCTAssertTrue(draft.tags.isEmpty)
        XCTAssertEqual(draft.workflowID, workflow.id)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private template"))
        session.selectedWorkflow = nil
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: payload.name, payload: &payload)
        XCTAssertNil(payload.pendingComposerQueueRecovery)
    }

    func testStopRestoresQueuedWorkflowAndTagsWithoutRecoveringProviderSyntax() async throws {
        let fixture = try AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let tag = AgentTaggedFileAttachment(relativePath: "One.swift", displayName: "One.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let file = AgentFileAttachment(source: .localFile(path: "/queued.png"))
        let turn = AgentQueuedComposerTurn(
            displayText: "inspect", attachments: [file], tags: [tag], workflow: workflow, workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
        session.pendingInstructions = [.init(
            providerText: "provider-only", localDraftText: "inspect", stopFence: AgentRunStartStopFence(session: session),
            queuedTurn: turn
        )]
        fixture.viewModel.runService.withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(session.selectedWorkflow?.id, workflow.id)
        XCTAssertEqual(session.draftText, "inspect")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.first?.attachments, [file])
        session.pendingFileAttachments.removeAll()
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.first?.attachments, [])
    }

    #if DEBUG
        func testRefusedPromotionReleasesItsFilesEvenAfterTheTabIsRebound() async throws {
            for rebinds in [false, true] {
                let fixture = try makeBusyFixture()
                defer { fixture.cleanUp() }
                let session = fixture.session
                let vm = fixture.viewModel
                let file = AgentFileAttachment(source: .localFile(path: "/queued.png"))
                XCTAssertEqual(enqueue("read this", .steerWhenReady, files: [file], tags: [unreadableTag], in: fixture), .queued)
                let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
                let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
                vm.test_beforeProviderSwitchScheduledAdmission = { session in
                    if rebinds {
                        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: binding.workspaceID))
                    }
                }
                session.runState = .running
                XCTAssertEqual(vm.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: id), .submitted)
                XCTAssertEqual(session.composerState.dispatchingFiles, [file], "The files are held while the message is prepared")
                try await AsyncTestWait.waitUntil("the hold is released") { session.composerState.dispatchingFiles.isEmpty }
                XCTAssertEqual(session.draftText, rebinds ? "" : "read this")
                XCTAssertEqual(session.pendingFileAttachments, rebinds ? [] : [file])
                XCTAssertEqual(session.pendingTaggedFileAttachments, rebinds ? [] : [unreadableTag])
                XCTAssertTrue(session.pendingInstructions.isEmpty)
            }
        }

        func testQueuedTurnRefusesUnavailableFileBeforeProviderDispatch() async throws {
            let fixture = try AgentComposerTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            let session = fixture.session
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let vm = fixture.viewModel
            session.runState = .running
            let tag = AgentTaggedFileAttachment(relativePath: "Unavailable.swift", displayName: "Unavailable.swift")
            session.pendingTaggedFileAttachments = [tag]
            XCTAssertEqual(vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "inspect"), .queued)
            let instruction = try XCTUnwrap(session.pendingInstructions.first)
            let turn = try XCTUnwrap(instruction.queuedTurn)
            session.pendingInstructions.removeFirst()
            session.runState = .completed
            session.mcpFollowUpRunPending = true
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            var environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { nil }, prepareSession: { _ in }, availabilityFailure: { _ in nil },
                bindSession: { _ in .init(sessionID: sessionID, creation: nil) },
                providerSwitchRefusal: { _ in "Unexpected switch" }, input: vm.providerInputRuntime,
                workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
                composition: { preconditionFailure("A missing file must prevent dispatch") }
            )
            environment.test_startOverride = { _, _, _ in
                XCTFail("A queued turn with an unreadable file reached the provider")
                return true
            }
            var refusal: String?
            await vm.runtimeSessionStore.continuation.startFollowUp(
                session: session, instruction: instruction,
                launch: .init { target, input, outcome in
                    _ = await vm.runtimeSessionStore.startup.start(
                        session: target, initialMessage: input.providerText, taggedFileAttachments: input.queuedTurn?.tags ?? [],
                        directStartOptions: input.followUpOptions, startOutcome: outcome, claudeCoordinator: vm.claudeCoordinator,
                        links: vm.linkExecutionRuntime, environment: environment
                    )
                    if case let .startFailed(message) = outcome.outcome { refusal = message }
                }
            )
            XCTAssertTrue(try XCTUnwrap(refusal).contains(tag.relativePath))
            XCTAssertFalse(session.items.contains { $0.id == turn.id })
            XCTAssertFalse(session.mcpFollowUpRunPending)
            XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
            XCTAssertEqual(session.draftText, "inspect")
        }
    #endif
}

/// One restorable session in a window without a workspace manager. No provider can start.
@AgentSessionActor
final class AgentComposerTestFixture {
    let startGate = AgentComposerTestGate()
    let viewModel: AgentModeViewModel
    let session: AgentModeViewModel.TabSession
    private let root: URL

    init() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let gate = startGate
        let rootPath = root.path
        let tabID = UUID()
        let viewModel: AgentModeViewModel = await MainActor.run {
            let viewModel = AgentModeViewModel(
                testWorkspacePath: rootPath,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Composer tests must not start Codex") },
                headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") },
                mcpServerEnabler: { await gate.wait() }
            )
            viewModel.test_setCurrentTabIDOverride(tabID)
            return viewModel
        }
        await viewModel.test_ensureRuntimeBootstrapped()
        let session = await viewModel.session(for: tabID)
        self.viewModel = viewModel
        self.session = session
        session.selectedAgent = .claudeCode
    }

    /// Qualifies the restored runtime identity; callers still establish payload restoration themselves.
    func installPersistentWriter() throws {
        let sessionID = UUID()
        XCTAssertNil(viewModel.w25_currentRuntimeScope.bindingRejection(sessionID, on: session))
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID) else {
            throw NSError(domain: "AgentComposerTestFixture.writer", code: 1)
        }
        XCTAssertTrue(writer.session === session)
        XCTAssertTrue(writer.isCurrent)
    }

    func claim(text: String) async throws -> AgentModeViewModel.AgentComposerSubmitClaim {
        let maybeTarget = await viewModel.makeComposerSubmitTargetAsync(tabID: session.tabID, session: session)
        let target = try XCTUnwrap(maybeTarget)
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: text)
        guard case let .claimed(claim) = await viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        else { throw CancellationError() }
        return claim
    }

    func cleanUp() {
        for session in viewModel.w25_currentRuntimeScope.sessions.values {
            session.agentTask?.cancel()
            session.saveDebounceTask?.cancel()
            session.derivedTranscriptRefreshTask?.cancel()
        }
        Task { [startGate] in await startGate.release() }
        try? FileManager.default.removeItem(at: root)
    }
}

/// Holds an async step until the test releases it; the waiter then receives `false`.
actor AgentComposerTestGate {
    private var released = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func wait() async -> Bool {
        if released { return false }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let waiters = waiters
        self.waiters.removeAll()
        waiters.forEach { $0.resume(returning: false) }
    }
}
