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

@AgentSessionActor
final class AgentComposerQueueTests: XCTestCase {
    private func storeDraft(_ vm: AgentModeViewModel, tabID: UUID, _ text: String, acknowledgingThrough sequence: UInt64 = 0) {
        vm.test_runtimeHost.w25StoreDraftText(tabID: tabID, text: text, acknowledgingThrough: sequence, publish: { _, _ in })
    }

    func testBusyFilesStayEditableAndRefusalRestoresSiblingsInOrder() async throws {
        let fixture = try await AgentComposerTestFixture()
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
        let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
        let firstQueued = await Task { @MainActor in
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
            actions.storeDraft(tab, "first", 0)
            return await Self.outcome(of: Self.queue(vm, target, "first", delivery: .steerWhenReady))
        }.value
        XCTAssertEqual(firstQueued, .queued)
        let row = try XCTUnwrap(session.userQueuedComposerMessages(canPromote: { vm.test_runtimeHost.w25CanPromoteQueuedComposerMessage($0, for: session) }).first)
        XCTAssertFalse(row.canPromoteNow)
        XCTAssertEqual(row.attachmentCount, 1)
        XCTAssertEqual(row.taggedFileCount, 1)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        let cancelled = await vm.cancelQueuedComposerMessage(tabID: tab, id: row.id)
        XCTAssertTrue(cancelled)
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        let (restoredText, reQueued) = await Task { @MainActor in
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
            let restored = actions.loadDraft(tab)
            actions.storeDraft(tab, restored.text, restored.restorationSequence)
            let isTaken = actions.queueMessage(target, restored.text, restored.restorationSequence)
            await vm.w25_drainPendingDraftWrites()
            return (restored.text, isTaken)
        }.value
        XCTAssertEqual(restoredText, "first")
        XCTAssertTrue(reQueued)
        XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn?.displayText), ["first"])
        let secondQueued = await vm.enqueueComposerMessage(tabID: tab, rawDraftSnapshot: "second")
        XCTAssertEqual(secondQueued, .queued)
        storeDraft(vm, tabID: tab, "newer")
        let head = session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        var launched = false
        await vm.test_runtimeScope.continuation.startFollowUp(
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
    private func makeBusyFixture() async throws -> AgentComposerTestFixture {
        let fixture = try await AgentComposerTestFixture()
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
    ) async -> AgentModeViewModel.QueueComposerMessageResult {
        fixture.session.pendingFileAttachments = files
        fixture.session.pendingTaggedFileAttachments = tags
        return await fixture.viewModel.enqueueComposerMessage(tabID: fixture.session.tabID, rawDraftSnapshot: text, delivery: delivery)
    }

    private let unreadableTag = AgentTaggedFileAttachment(relativePath: "Unavailable.swift", displayName: "Unavailable.swift")

    /// Nil if the editor keeps the text.
    @MainActor
    private static func queue(
        _ vm: AgentModeViewModel, _ target: AgentComposerSubmitTarget, _ text: String,
        delivery: AgentQueuedComposerTurn.Delivery = .afterTurn
    ) -> AsyncStream<AgentModeViewModel.QueueComposerMessageResult>? {
        let (results, continuation) = AsyncStream<AgentModeViewModel.QueueComposerMessageResult>.makeStream()
        let isTaken = vm.moveComposerInputToQueue(target, text: text, acknowledgingThrough: 0, delivery: delivery) { result in
            continuation.yield(result)
            continuation.finish()
        }
        return isTaken ? results : nil
    }

    @MainActor
    private static func outcome(
        of results: AsyncStream<AgentModeViewModel.QueueComposerMessageResult>?
    ) async -> AgentModeViewModel.QueueComposerMessageResult? {
        guard let results else { return nil }
        for await result in results {
            return result
        }
        return nil
    }

    /// The next draft starts with the same words, so comparing texts could not tell the two apart.
    func testQueueTakesOnlyWhatWasThereWhenPressed() async throws {
        for delivery in [AgentQueuedComposerTurn.Delivery.afterTurn, .steerWhenReady] {
            let fixture = try await makeBusyFixture()
            defer { fixture.cleanUp() }
            let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
            let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
            let result = await Task { @MainActor in
                vm.addPendingTaggedFile(tabID: tab, relativePath: "Before.swift")
                let results = Self.queue(vm, target, "run", delivery: delivery)
                vm.addPendingTaggedFile(tabID: tab, relativePath: "After.swift")
                vm.storeDraftText(for: tab, "run tests")
                return await Self.outcome(of: results)
            }.value
            XCTAssertEqual(result, .queued)
            let queued = session.pendingInstructions.compactMap(\.queuedTurn)
            XCTAssertEqual(queued.map(\.displayText), ["run"])
            XCTAssertEqual(queued.first?.tags.map(\.relativePath), ["Before.swift"])
            XCTAssertEqual(session.draftText, "run tests")
            XCTAssertEqual(session.pendingTaggedFileAttachments.map(\.relativePath), ["After.swift"])
        }
    }

    func testRefusedQueueAndWaitingReturnGiveTheTextBackOnceAboveNewerTyping() async throws {
        // The next message can be the same words. It is still a second message.
        for (waits, newer) in [(false, "run tests"), (true, "run tests"), (false, "run"), (true, "run")] {
            let fixture = try await makeBusyFixture()
            defer { fixture.cleanUp() }
            let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
            let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
            session.pendingTaggedFileAttachments = [tag]
            let intake = session.beginDraftAttachmentIntake()
            defer { intake.cancel() }
            let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
            let wasRefused = await Task { @MainActor in
                if waits {
                    let attempt = AgentComposerSubmitAttempt(
                        id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "run"
                    )
                    guard case let .accepted(submission) = vm.enqueuePresentedComposerInput(
                        attempt, text: "run", active: false, presentationStore: vm.ui.composer, waits: true
                    ) else { return false }
                    vm.storeDraftText(for: tab, newer)
                    let result = await submission.value
                    return result == .blocked(message: "") && !vm.ui.composer.hasPendingSubmission(tabID: tab)
                }
                let results = Self.queue(vm, target, "run")
                vm.storeDraftText(for: tab, newer)
                guard case .refused = await Self.outcome(of: results) else { return false }
                return true
            }.value
            XCTAssertTrue(wasRefused)
            await vm.w25_drainPendingDraftWrites()
            XCTAssertEqual(session.draftText, "run\n\(newer)")
            try await AsyncTestWait.waitUntil("the editor hears of the return") {
                await MainActor.run { vm.draftRestorationEvent?.operation != nil }
            }
            let event = await MainActor.run { vm.draftRestorationEvent?.operation }
            let operation = try XCTUnwrap(event)
            let displayed = AgentComposerDraftRestorationReducer.apply(operation, to: newer, acknowledgedSequence: 0)
            XCTAssertEqual(displayed, "run\n\(newer)")
            let sequence = try XCTUnwrap(operation.fragments.last?.sequence)
            await MainActor.run { vm.storeDraftText(for: tab, displayed, acknowledgingThrough: sequence) }
            await vm.w25_drainPendingDraftWrites()
            XCTAssertEqual(session.draftText, "run\n\(newer)")
            XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
            XCTAssertTrue(session.pendingInstructions.isEmpty)
            XCTAssertNil(session.activeComposerSubmitAttempt)
        }
    }

    /// The editor is empty as soon as a send is accepted. The claim follows later and can still fail.
    func testSendThatCannotBeClaimedGivesTheTextBackOnceAboveNewerTyping() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
        let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
        session.composerSubmissionToken = UUID()
        let wasBlocked = await Task { @MainActor in
            vm.storeDraftText(for: tab, "run")
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "run"
            )
            guard case let .accepted(submission) = vm.enqueuePresentedComposerInput(
                attempt, text: "run", active: false, presentationStore: vm.ui.composer
            ) else { return false }
            vm.storeDraftText(for: tab, "run tests")
            let result = await submission.value
            return result == .blocked(message: "") && !vm.ui.composer.hasPendingSubmission(tabID: tab)
        }.value
        XCTAssertTrue(wasBlocked)
        XCTAssertEqual(session.draftText, "run\nrun tests")
        XCTAssertNil(session.activeComposerSubmitAttempt)
        try await AsyncTestWait.waitUntil("the reason is shown") {
            await MainActor.run { vm.draftRestorationEvent?.message == AgentModeViewModel.staleComposerSubmitTargetMessage }
        }
    }

    /// The run ends and the user looks at another chat before the waiting Return is handled.
    func testWaitingReturnIsSentFromItsOwnChatAfterTheRunEndsAndTheUserLeaves() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session, vm = fixture.viewModel, tab = session.tabID, host = vm.test_runtimeHost
        let rawTarget = await vm.makeComposerSubmitTargetAsync(tabID: tab, session: session)
        let attempt = try AgentComposerSubmitAttempt(
            id: UUID(), target: XCTUnwrap(rawTarget), inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "mine"
        )
        host.w25DrainPendingDraftOps()
        host.w25SnapshotCache.withLockUnchecked { $0.isDraftDrainScheduled = true }
        let accepted = await Task { @MainActor () -> Task<AgentModeViewModel.UserTurnSubmissionResult, Never>? in
            guard case let .accepted(submission) = vm.enqueuePresentedComposerInput(
                attempt, text: "mine", active: true, presentationStore: vm.ui.composer, waits: true
            ) else { return nil }
            vm.test_setCurrentTabIDOverride(UUID())
            return submission
        }.value
        let submission = try XCTUnwrap(accepted)
        session.runState = .completed

        host.w25DrainPendingDraftOps()
        XCTAssertEqual(session.activeComposerSubmitAttempt?.id, attempt.id)
        XCTAssertEqual(session.draftText, "")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertTrue(host.w25WithdrawPresentedComposerSubmission(id: attempt.id, sourceTabID: tab, explicitCancellation: true))
        XCTAssertEqual(session.draftText, "mine")
        _ = await submission.value
        XCTAssertEqual(session.draftText, "mine")
    }

    /// The tab gets another chat between the key press and the operation. The text waits for its own chat, on disk too.
    func testInputTakenBeforeTheTabChangesChatsStaysWithItsOwnChat() async throws {
        for sends in [false, true] {
            let fixture = try await makeBusyFixture()
            defer { fixture.cleanUp() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KeptText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = fixture.session, vm = fixture.viewModel, tab = session.tabID, host = vm.test_runtimeHost
            let workspaceID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: workspaceID, name: "Kept", customStoragePath: folder), root: folder
                )
            }
            vm.test_drafts.unsentTextStore = AgentUnsentTextStore()
            await vm.test_drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: locate)?.value
            let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
            let ownChat = try XCTUnwrap(session.activeAgentSessionID)
            host.w25DrainPendingDraftOps()
            host.w25SnapshotCache.withLockUnchecked { $0.isDraftDrainScheduled = true }
            await Task { @MainActor in
                if sends {
                    let attempt = AgentComposerSubmitAttempt(
                        id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "mine"
                    )
                    _ = vm.enqueuePresentedComposerInput(
                        attempt, text: "mine", active: false, presentationStore: vm.ui.composer
                    )
                } else {
                    _ = vm.moveComposerInputToQueue(target, text: "mine", acknowledgingThrough: 0, delivery: .afterTurn)
                }
            }.value
            session.installPersistentSessionBinding(.init(tabID: tab, sessionID: UUID(), workspaceID: workspaceID))
            session.draftText = "theirs"

            host.w25DrainPendingDraftOps()
            XCTAssertEqual(session.draftText, "theirs")
            XCTAssertTrue(session.pendingInstructions.isEmpty)
            XCTAssertNil(session.activeComposerSubmitAttempt)
            vm.test_drafts.takeUnsentText(for: session)
            XCTAssertEqual(session.draftText, "theirs")

            await vm.test_drafts.unsentTextStore.flushAll()
            let restarted = AgentSessionRuntimeStore().makeScope()
            let reopened = AgentTabSession(tabID: UUID())
            reopened.installPersistentSessionBinding(.init(tabID: reopened.tabID, sessionID: ownChat, workspaceID: workspaceID))
            reopened.hasLoadedPersistedState = true
            restarted.replaceSessions([reopened.tabID: reopened])
            restarted.drafts.unsentTextStore = AgentUnsentTextStore()
            await restarted.drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: locate)?.value
            XCTAssertEqual(reopened.draftText, "mine")
            restarted.drafts.takeUnsentText(for: reopened)
            XCTAssertEqual(reopened.draftText, "mine")
        }
    }

    /// While the tab loads another chat it still has the old chat's ID. Refused text belongs to that old chat only.
    func testTextRefusedDuringAChatSwitchWaitsForItsOwnChat() async throws {
        for input in ["Return", "Queue", "reply"] {
            for isSwitchRefused in [false, true] {
                let label = "\(input), switch refused: \(isSwitchRefused)"
                let fixture = try await makeBusyFixture()
                defer { fixture.cleanUp() }
                let session = fixture.session, vm = fixture.viewModel, tab = session.tabID, host = vm.test_runtimeHost
                vm.test_drafts.unsentTextStore = AgentUnsentTextStore()
                await vm.test_drafts.openUnsentText(in: UUID(), workflow: { _ in nil }, locate: { nil })?.value
                let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
                let ownBinding = try XCTUnwrap(session.persistentSessionBindingIdentity)
                let readiness = session.qualifiedRestorationReadiness
                let otherBinding = AgentPersistentSessionBindingIdentity(
                    tabID: tab, sessionID: UUID(), workspaceID: ownBinding.workspaceID
                )
                if input != "reply" { storeDraft(vm, tabID: tab, "mine") }

                let generation = session.beginPersistentBindingTransition()
                let transition = session.persistentBindingTransitionToken()
                if input == "reply" {
                    XCTAssertTrue(host.w25ReturnReply("mine", to: session, sessionID: ownBinding.sessionID), label)
                } else {
                    let wasRefused = await Task { @MainActor in
                        if input == "Queue" {
                            guard case .refused = await Self.outcome(of: Self.queue(vm, target, "mine")) else { return false }
                            return true
                        }
                        let attempt = AgentComposerSubmitAttempt(
                            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "mine"
                        )
                        guard case let .accepted(submission) = vm.enqueuePresentedComposerInput(
                            attempt, text: "mine", active: false, presentationStore: vm.ui.composer
                        ) else { return false }
                        return await submission.value == .blocked(message: "")
                    }.value
                    XCTAssertTrue(wasRefused, label)
                }
                XCTAssertEqual(session.draftText, "", label)
                XCTAssertTrue(session.pendingInstructions.isEmpty, label)

                if isSwitchRefused {
                    session.finishPersistentBindingTransition(generation: generation)
                    await host.w25RestoreReadinessAfterRefusedTransition(
                        readiness, session: session, expectedTransition: transition
                    )
                } else {
                    session.installPersistentSessionBinding(otherBinding)
                    vm.test_drafts.takeUnsentText(for: session)
                    XCTAssertEqual(session.draftText, "", label)
                    session.installPersistentSessionBinding(ownBinding)
                    vm.test_drafts.takeUnsentText(for: session)
                }
                XCTAssertEqual(session.draftText, "mine", label)

                // Text that is back in its chat must not follow the tab into the next one either.
                session.beginPersistentBindingTransition()
                session.installPersistentSessionBinding(otherBinding)
                vm.test_drafts.takeUnsentText(for: session)
                XCTAssertEqual(session.draftText, "", label)
                session.installPersistentSessionBinding(ownBinding)
                for _ in 0 ..< 2 {
                    vm.test_drafts.takeUnsentText(for: session)
                    XCTAssertEqual(session.draftText, "mine", label)
                }
            }
        }
    }

    func testCancelledAttachmentImportDoesNotBlockTheQueue() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
        _ = await Task { @MainActor in vm.beginDraftAttachmentIntake(tabID: tab)?.cancel() }.value
        await vm.w25_drainPendingDraftWrites()
        try await AsyncTestWait.waitUntil("the cancelled import releases the composer") { !session.hasDraftIntake }
        let result = await enqueue("ready", .afterTurn, in: fixture)
        XCTAssertEqual(result, .queued)
    }

    /// The file is read in the background, so the message can come first. What counts is the order of the key presses.
    func testMessageSentRightAfterAPasteWaitsForTheFile() async throws {
        for send in ["Queue", "waiting Return", "Return"] {
            let fixture = try await makeBusyFixture()
            defer { fixture.cleanUp() }
            let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
            let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
            let wasRefused = await Task { @MainActor in
                guard let paste = vm.beginDraftAttachmentIntake(tabID: tab) else { return false }
                defer { paste.cancel() }
                if send == "Queue" {
                    let results = Self.queue(vm, target, "look at this")
                    guard case .refused = await Self.outcome(of: results) else { return false }
                    return true
                }
                let attempt = AgentComposerSubmitAttempt(
                    id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "look at this"
                )
                guard case let .accepted(submission) = vm.enqueuePresentedComposerInput(
                    attempt, text: "look at this", active: false, presentationStore: vm.ui.composer,
                    waits: send == "waiting Return"
                ) else { return false }
                return await submission.value == .blocked(message: "")
            }.value
            XCTAssertTrue(wasRefused, send)
            XCTAssertEqual(session.draftText, "look at this", send)
            XCTAssertTrue(session.pendingInstructions.isEmpty, send)
            XCTAssertNil(session.activeComposerSubmitAttempt, send)
        }
    }

    /// The file panel uses the same action as a paste.
    func testMessageSentRightAfterChoosingAFileWaitsForIt() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
        try Data("contents".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        let wasRefused = await Task { @MainActor in
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1)
            guard let attach = actions.prepareFileAttachment(tab) else { return false }
            let fileImport = attach([file])
            let results = Self.queue(vm, target, "look at this")
            let result = await Self.outcome(of: results)
            await fileImport.value
            guard case .refused = result else { return false }
            return true
        }.value
        XCTAssertTrue(wasRefused)
        XCTAssertEqual(session.draftText, "look at this")
        XCTAssertEqual(session.pendingFileAttachments.map(\.fileName), [file.lastPathComponent])

        await vm.w25_drainPendingDraftWrites()
        try await AsyncTestWait.waitUntil("the import releases the composer") { !session.hasDraftIntake }
        let retried = await vm.enqueueComposerMessage(tabID: tab)
        XCTAssertEqual(retried, .queued)
        XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn).map(\.attachments.count), [1])
    }

    func testFilePastedRightAfterQueueBelongsToTheNextDraft() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session, vm = fixture.viewModel, tab = session.tabID
        let target = try XCTUnwrap(vm.test_linkExecution.makeComposerSubmitTarget(tabID: tab, session: session))
        let isRight = await Task { @MainActor in
            let results = Self.queue(vm, target, "first")
            let paste = vm.beginDraftAttachmentIntake(tabID: tab)
            defer { paste?.cancel() }
            let result = await Self.outcome(of: results)
            await vm.w25_drainPendingDraftWrites()
            let isImporting = await AgentSessionActor.run { session.hasDraftIntake }
            return result == .queued && isImporting
        }.value
        XCTAssertTrue(isRight)
        XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn?.displayText), ["first"])
    }

    func testReturnWaitsAheadOfAfterTurnMessages() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let rows = session.items
        let afterResult = await enqueue("after", .afterTurn, in: fixture)
        XCTAssertEqual(afterResult, .queued)
        let firstResult = await enqueue("first", .steerWhenReady, in: fixture)
        XCTAssertEqual(firstResult, .queued)
        let secondResult = await enqueue("second", .steerWhenReady, in: fixture)
        XCTAssertEqual(secondResult, .queued)
        XCTAssertEqual(session.pendingInstructions.map { $0.queuedTurn?.displayText }, ["first", "second", "after"])
        XCTAssertEqual(session.items, rows, "A waiting message has no transcript row")
    }

    func testReplyToWaitingAgentNeverQueuesBehindOlderMessage() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let olderResult = await enqueue("older", .steerWhenReady, in: fixture)
        XCTAssertEqual(olderResult, .queued)
        var reply: AgentModeViewModel.QueueComposerMessageResult?
        let wait = Task { @AgentSessionActor in
            try await withCheckedThrowingContinuation {
                installInstructionWaitForTest(session: session, runtime: fixture.viewModel.test_linkExecution, continuation: $0)
                session.runState = .waitingForUser
                Task { @AgentSessionActor in
                    reply = await enqueue("reply", .steerWhenReady, in: fixture)
                }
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
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let headResult = await enqueue("head", .steerWhenReady, in: fixture)
        XCTAssertEqual(headResult, .queued)
        let reserved = session.pendingInstructions
        session.mcpFollowUpRunPending = true
        let textResult = await enqueue("text", .steerWhenReady, in: fixture)
        XCTAssertEqual(textResult, .notEligible)
        let file = AgentFileAttachment(source: .localFile(path: "/late.png"))
        let fileResult = await enqueue("with a file", .steerWhenReady, files: [file], in: fixture)
        guard case .refused = fileResult else {
            return XCTFail("A file must not fall through to the ordinary send path")
        }
        XCTAssertEqual(session.pendingFileAttachments, [file])
        XCTAssertEqual(session.pendingInstructions, reserved)
    }

    func testRefusedPromotionHoldsLaterWaitingMessages() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let vm = fixture.viewModel
        let readResult = await enqueue("read this", .steerWhenReady, tags: [unreadableTag], in: fixture)
        XCTAssertEqual(readResult, .queued)
        let fixResult = await enqueue("then fix it", .steerWhenReady, in: fixture)
        XCTAssertEqual(fixResult, .queued)
        session.runState = .running
        await MainActor.run { vm.sendReadyMessages(tabID: session.tabID, mayInterrupt: true) }
        try await AsyncTestWait.waitUntil("the refused message returns") {
            session.draftText == "read this" && session.activeComposerSubmitAttempt == nil
        }
        XCTAssertEqual(session.pendingInstructions.map { $0.queuedTurn?.displayText }, ["then fix it"])
        XCTAssertEqual(session.pendingTaggedFileAttachments, [unreadableTag])
        XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), ["read this"])

        await MainActor.run { vm.sendReadyMessages(tabID: session.tabID, mayInterrupt: true) }
        await Task.yield()
        let held = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn)
        XCTAssertEqual(held.displayText, "then fix it")
        XCTAssertEqual(held.delivery, .afterTurn)
        XCTAssertTrue(vm.test_runtimeHost.w25CanPromoteQueuedComposerMessage(held, for: session), "The user can still send it")
        XCTAssertFalse(session.items.contains { $0.text == "then fix it" })
    }

    func testBlockedPromotionLeavesTurnQueued() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let vm = fixture.viewModel
        let waitingResult = await enqueue("waiting", .steerWhenReady, in: fixture)
        XCTAssertEqual(waitingResult, .queued)
        session.runState = .running
        let claim = try await fixture.claim(text: "another send")
        defer { vm.test_linkExecution.releaseComposerSubmitClaim(claim) }
        let queued = session.pendingInstructions
        let id = try XCTUnwrap(queued.first?.queuedTurn?.id)
        let promoted = await vm.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: id)
        guard case .blocked = promoted else {
            return XCTFail("One composer submission at a time")
        }
        await MainActor.run { vm.sendReadyMessages(tabID: session.tabID, mayInterrupt: true) }
        await Task.yield()
        XCTAssertEqual(session.pendingInstructions, queued)
        XCTAssertTrue(session.composerState.dispatchingFiles.isEmpty)
    }

    func testStopReturnsWaitingMessagesWithFilesInOrder() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        let files = ["one", "two", "three"].map { AgentFileAttachment(source: .localFile(path: "/\($0).png")) }
        let thirdResult = await enqueue("third", .afterTurn, files: [files[2]], in: fixture)
        XCTAssertEqual(thirdResult, .queued)
        let firstResult = await enqueue("first", .steerWhenReady, files: [files[0]], in: fixture)
        XCTAssertEqual(firstResult, .queued)
        let secondResult = await enqueue("second", .steerWhenReady, files: [files[1]], in: fixture)
        XCTAssertEqual(secondResult, .queued)
        try XCTUnwrap(fixture.viewModel.test_execution).withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
        XCTAssertEqual(session.draftText.split(separator: "\n"), ["first", "second", "third"])
        XCTAssertEqual(session.pendingFileAttachments, files)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    /// Counts the text the two files hold after each step. A force-quit then brings back just that.
    func testReturnedMessagesAreSavedExactlyOnce() async throws {
        enum Return: CaseIterable { case edit, stop, stopSteering }
        for way in Return.allCases {
            let fixture = try await makeBusyFixture()
            defer { fixture.cleanUp() }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ReturnedText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = fixture.session, vm = fixture.viewModel, tabID = session.tabID
            let drafts = vm.test_drafts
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
                let queued = await enqueue("waiting", .afterTurn, in: fixture)
                XCTAssertEqual(queued, .queued)
            }
            storeDraft(vm, tabID: tabID, "beside")
            var lines = try await savedLines()
            XCTAssertEqual(lines, way == .stopSteering ? ["beside"] : ["waiting", "beside"], "\(way)")

            if way == .edit {
                let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
                let cancelled = await vm.cancelQueuedComposerMessage(tabID: tabID, id: id)
                XCTAssertTrue(cancelled)
            } else {
                try XCTUnwrap(vm.test_execution).withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
            }
            XCTAssertEqual(session.draftText, "waiting\nbeside", "\(way)")
            lines = try await savedLines()
            XCTAssertEqual(lines, ["waiting", "beside"], "\(way)")

            let shown = drafts.loadSnapshot(tabID: tabID)
            storeDraft(vm, tabID: tabID, shown.text + " and more", acknowledgingThrough: shown.restorationSequence)
            lines = try await savedLines()
            XCTAssertEqual(lines, ["waiting", "beside and more"], "\(way)")

            storeDraft(vm, tabID: tabID, "")
            lines = try await savedLines()
            XCTAssertEqual(lines, [], "\(way)")
        }
    }

    /// The chat's own file has the returned message only after its next save.
    func testAMessageReturnedByHandSurvivesAForceQuitUntilTheUserClearsIt() async throws {
        for (tags, typed) in [([], ""), ([unreadableTag], ""), ([unreadableTag], "beside")] {
            let fixture = try await makeBusyFixture()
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
            vm.test_persistence.saver = { _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }
            vm.test_drafts.unsentTextStore = AgentUnsentTextStore()
            await vm.test_drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: locate)?.value
            func afterRestart() async -> [AgentQueuedDraft] {
                await vm.test_drafts.unsentTextStore.flushAll()
                let store = AgentUnsentTextStore()
                store.open(workspaceID, locate: locate)
                await store.synchronize(workspaceID)
                return store.claim(tabID, in: workspaceID, for: nil) { _ in true }.map(\.draft)
            }

            let queued = await enqueue("waiting", .afterTurn, tags: tags, in: fixture)
            XCTAssertEqual(queued, .queued)
            storeDraft(vm, tabID: tabID, typed)
            let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
            let cancelled = await vm.cancelQueuedComposerMessage(tabID: tabID, id: id)
            XCTAssertTrue(cancelled)
            var saved = await afterRestart()
            XCTAssertEqual(saved.filter { $0.text == "waiting" }.map(\.tags), [tags])

            let shown = vm.test_drafts.loadSnapshot(tabID: tabID)
            storeDraft(vm, tabID: tabID, "", acknowledgingThrough: shown.restorationSequence)
            session.pendingTaggedFileAttachments = []
            saved = await afterRestart()
            XCTAssertEqual(saved, [], "Cleared text must not come back")
        }
    }

    func testAntigravityOpenReplyToolsMoreTextAndStopAreAttemptScoped() async throws {
        let fixture = try await makeBusyFixture()
        defer { fixture.cleanUp() }
        let session = fixture.session
        session.selectedAgent = .antigravity
        session.runState = .running
        let first = session.beginRunAttempt(source: "fake prompt")
        let text = AIStreamResult(type: "content", text: "Answer")
        XCTAssertTrue(session.updateAntigravityActivity(text, owner: first, tools: .empty))
        XCTAssertEqual(session.runningStatusText, "Antigravity · reply received · turn open")
        XCTAssertTrue(session.updateAntigravityActivity(.init(type: "tool_call", text: nil), owner: first, tools: .open))
        XCTAssertEqual(session.runningStatusText, "Antigravity · tools pending")
        XCTAssertFalse(session.updateAntigravityActivity(text, owner: first, tools: .open))
        XCTAssertTrue(session.updateAntigravityActivity(.init(type: "tool_result", text: nil), owner: first, tools: .empty))
        XCTAssertEqual(session.runningStatusText, "Antigravity · reply received · turn open")
        XCTAssertTrue(session.updateAntigravityActivity(text, owner: first, tools: .empty))
        XCTAssertEqual(session.runningStatusText, "Antigravity · more text received · turn open")
        XCTAssertNotNil(fixture.viewModel.test_runtimeHost.w25ComposerRunCancelTarget(tabID: session.tabID))
        XCTAssertTrue(session.endRunAttempt(ifCurrent: first, source: "terminal"))
        session.runState = .completed
        XCTAssertNil(fixture.viewModel.test_runtimeHost.w25ComposerRunCancelTarget(tabID: session.tabID))
        session.runState = .running
        let second = session.beginRunAttempt(source: "successor")
        XCTAssertFalse(session.updateAntigravityActivity(text, owner: first, tools: .open))
        XCTAssertNil(session.runningStatusText)
        XCTAssertTrue(session.updateAntigravityActivity(text, owner: second, tools: .empty))
        XCTAssertEqual(session.runningStatusText, "Antigravity · reply received · turn open")
    }

    func testQueueProjectionBudgetFor300ChatsAnd35WindowSelections() throws {
        let chats = (0 ..< 300).map { index in
            let session = AgentTabSession(tabID: UUID())
            let turn = AgentQueuedComposerTurn(displayText: "chat \(index)", tags: [], workflow: nil, workflowGeneration: 0)
            let instruction = AgentRunPendingInstruction(providerText: "expanded", localDraftText: turn.displayText, stopFence: .init(session: session), queuedTurn: turn)
            session.composerState.dispatching = [instruction]
            session.pendingClaudeSteeringInstructions = [.init(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil, providerText: "expanded", attachments: [],
                taggedFileAttachments: [], draftText: turn.displayText, optimisticUserItemID: turn.id, createdAt: Date()
            )]
            return session
        }
        var admissions = 0
        for window in 0 ..< 35 {
            let session = chats[window * 8]
            let rows = session.userQueuedComposerMessages { _ in
                admissions += 1
                return true
            }
            XCTAssertEqual(rows.map(\.displayText), ["chat \(window * 8)"])
            XCTAssertTrue(rows.allSatisfy { $0.isSending && $0.isReserved && !$0.canPromoteNow })
        }
        XCTAssertEqual(admissions, 0, "No promotion work across 35 visible sending rows")
        for session in chats {
            let id = try XCTUnwrap(session.pendingClaudeSteeringInstructions.first?.optimisticUserItemID)
            session.composerState.endDispatch(id)
            XCTAssertEqual(session.userQueuedComposerMessages { _ in false }.map(\.id), [id])
            session.pendingClaudeSteeringInstructions.removeAll()
            XCTAssertTrue(session.userQueuedComposerMessages { _ in false }.isEmpty)
        }
    }

    func testAcceptedClaudeTaskRestoresUnwrittenQueuedTagsOnlyOnce() async throws {
        let fixture = try await AgentComposerTestFixture()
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
        await fixture.viewModel.test_runtimeScope.continuation.startFollowUp(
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
        let fixture = try await AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .running
        let vm = fixture.viewModel
        storeDraft(vm, tabID: session.tabID, "see attachment")
        let intake = session.beginDraftAttachmentIntake()
        defer { intake.cancel() }
        let result = await vm.enqueueComposerMessage(tabID: session.tabID)
        guard case .refused = result else {
            return XCTFail("A deferred paste must keep its draft until its file is available")
        }
        XCTAssertEqual(session.draftText, "see attachment")
        XCTAssertTrue(session.pendingInstructions.isEmpty)
    }

    func testComposerQueueSeparatesIdenticalDraftsFromOrdinaryFollowUps() async throws {
        let fixture = try await AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        let tabID = session.tabID
        let idleResult = await vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "idle")
        XCTAssertEqual(idleResult, .notEligible)
        session.runState = .running
        session.pendingInstructions = [.providerOnly("other")]
        let original = session.items
        for _ in 0 ..< 2 {
            let queued = await vm.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "same")
            XCTAssertEqual(queued, .queued)
        }
        let rows = session.userQueuedComposerMessages(canPromote: { _ in true })
        XCTAssertEqual(rows.map(\.displayText), ["same", "same"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(session.items, original)
        let id = try XCTUnwrap(rows.last?.id)
        session.mcpFollowUpRunPending = true
        let cancelledWhileReserved = await vm.cancelQueuedComposerMessage(tabID: tabID, id: id)
        XCTAssertFalse(cancelledWhileReserved)
        let promotedWhileReserved = await vm.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id)
        guard case .blocked = promotedWhileReserved else {
            return XCTFail("Send now must not race a reserved follow-up")
        }
        session.mcpFollowUpRunPending = false
        storeDraft(vm, tabID: tabID, "new draft")
        let cancelled = await vm.cancelQueuedComposerMessage(tabID: tabID, id: id)
        XCTAssertTrue(cancelled)
        let cancelledAgain = await vm.cancelQueuedComposerMessage(tabID: tabID, id: id)
        XCTAssertFalse(cancelledAgain)
        XCTAssertTrue(session.draftText.hasPrefix("same"))
        XCTAssertTrue(session.draftText.hasSuffix("new draft"))
        XCTAssertEqual(session.pendingInstructions.first, .providerOnly("other"))
        XCTAssertEqual(session.pendingInstructions.last?.queuedTurn?.id, rows.first?.id)
    }

    @MainActor
    private final class ResetTriggerBox: ObservableObject {
        @Published var reset = false
    }

    @MainActor
    private struct QueueComposerHost: View {
        let vm: AgentModeViewModel
        let tab: UUID
        // A subsequent draft publication would independently reload the editor and mask a missed clear.
        let props: AgentComposerProps
        @ObservedObject var resetBox: ResetTriggerBox
        @FocusState private var focused: Bool

        var body: some View {
            AgentComposerView(
                props: props, placeholderText: "Send a message...",
                actions: .make(vm: vm, subject: .tab(tab), composerUI: vm.ui.composer, windowID: 1),
                promptManager: nil, workspaceSearchService: nil, selectionCoordinator: nil,
                windowID: 1, currentTabID: tab, subject: .tab(tab),
                pendingSubmissionStore: vm.ui.composer, resetTextFieldTrigger: $resetBox.reset,
                composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0),
                bubbleTopOverflow: .constant(0), isFocused: _focused
            )
        }
    }

    @MainActor
    func testQueueClearsFocusedComposerTextStorage() async throws {
        try await exerciseFocusedQueue()
    }

    @MainActor
    func testRepeatedQueueBeforeYieldConsumesOneSnapshotAndPreservesNewTyping() async throws {
        try await exerciseFocusedQueue(repeatAndEdit: true)
    }

    @MainActor
    private func exerciseFocusedQueue(repeatAndEdit: Bool = false) async throws {
        let fixture = try await AgentComposerTestFixture()
        addTeardownBlock { await AgentSessionActor.run { fixture.cleanUp() } }
        let (vm, session, tab) = try await AgentSessionActor.run {
            try fixture.installPersistentWriter()
            let session = fixture.session
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.installRunID(UUID())
            session.runState = .running
            return (fixture.viewModel, session, session.tabID)
        }
        let draft = "what's this about?"
        vm.storeDraftText(for: tab, draft)
        let composer = QueueComposerHost(
            vm: vm, tab: tab, props: AgentComposerProjection.props(vm: vm, subject: .tab(tab)),
            resetBox: ResetTriggerBox()
        )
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
        if repeatAndEdit {
            // Stay on the same main-actor turn until both clicks and the edit have happened.
            XCTAssertFalse(queueReturn())
            editor.insertText("next", replacementRange: editor.selectedRange())
            try await AsyncTestWait.waitUntil("the original draft queues and the new draft is stored") {
                host.layoutSubtreeIfNeeded()
                guard editor.string == "next" else { return false }
                return await AgentSessionActor.run { !session.pendingInstructions.isEmpty && session.draftText == "next" }
            }
            host.layoutSubtreeIfNeeded()
            let queued = await AgentSessionActor.run { session.pendingInstructions.map(\.localDraftText) }
            XCTAssertEqual(queued, [draft])
            XCTAssertEqual(editor.string, "next")
            return
        }
        try await AsyncTestWait.waitUntil("focused composer clears queued draft") {
            host.layoutSubtreeIfNeeded()
            let hasInstruction = await AgentSessionActor.run { !session.pendingInstructions.isEmpty }
            return hasInstruction && editor.string.isEmpty
        }
        let (instruction, remainingDraft) = await AgentSessionActor.run {
            let firstInstruction: AgentTabSession.PendingInstruction? = session.pendingInstructions.first
            return (firstInstruction, session.draftText)
        }
        let unwrappedInstruction = try XCTUnwrap(instruction)
        XCTAssertEqual(AgentQueuedDraft(unwrappedInstruction)?.text, draft)
        XCTAssertEqual(remainingDraft, "")
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.textStorage?.length, 0)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
    }

    @MainActor
    func testUnsentTextSurvivesLeavingATabAndReturning() async throws {
        let fixture = try await AgentComposerTestFixture()
        addTeardownBlock { await AgentSessionActor.run { fixture.cleanUp() } }
        let (vm, tab) = await AgentSessionActor.run { (fixture.viewModel, fixture.session.tabID) }
        let other = await vm.session(for: UUID()).tabID
        let resetBox = ResetTriggerBox()
        func composer(_ tab: UUID) -> some View {
            QueueComposerHost(
                vm: vm, tab: tab, props: AgentComposerProjection.props(vm: vm, subject: .tab(tab)),
                resetBox: resetBox
            )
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
        let tabDraft = await AgentSessionActor.run { vm.test_drafts.text(for: tab) }
        XCTAssertEqual(tabDraft, "unsent words")

        host.rootView = composer(tab)
        try await AsyncTestWait.waitUntil("the typed text returns") { (try? editor().string) == "unsent words" }
        let otherDraft = await AgentSessionActor.run { vm.test_drafts.text(for: other) }
        XCTAssertEqual(otherDraft, "other draft")
    }

    /// Queue, then look at another chat whose draft starts with the same words, then come back.
    @MainActor
    func testQueueNeverTouchesTheDraftOfAnotherChat() async throws {
        for isRefused in [false, true] {
            let fixture = try await AgentComposerTestFixture()
            addTeardownBlock { await AgentSessionActor.run { fixture.cleanUp() } }
            let (vm, session, tab) = try await AgentSessionActor.run {
                try fixture.installPersistentWriter()
                let session = fixture.session
                session.hasLoadedPersistedState = true
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.installRunID(UUID())
                session.runState = .running
                return (fixture.viewModel, session, session.tabID)
            }
            let other = await vm.session(for: UUID()).tabID
            vm.storeDraftText(for: tab, "run")
            vm.storeDraftText(for: other, "run tests")
            let resetBox = ResetTriggerBox()
            func composer(_ tab: UUID) -> some View {
                QueueComposerHost(
                    vm: vm, tab: tab, props: AgentComposerProjection.props(vm: vm, subject: .tab(tab)), resetBox: resetBox
                )
                .frame(width: 640, height: 300)
            }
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
            try await AsyncTestWait.waitUntil("the first chat shows its draft") { (try? editor().string) == "run" }
            if isRefused {
                await vm.test_runtimeHost.w25_beginDraftAttachmentIntakeHold(tabID: tab, token: UUID())
            }

            let queueReturn = try XCTUnwrap(editor().queueReturnHandler)
            XCTAssertTrue(queueReturn())
            XCTAssertEqual(try editor().string, "")
            host.rootView = composer(other)
            try await AsyncTestWait.waitUntil("the other chat shows its own draft") { (try? editor().string) == "run tests" }
            let expected = isRefused ? "run" : ""
            await vm.w25_drainPendingDraftWrites()
            await AgentSessionActor.run {
                XCTAssertEqual(session.pendingInstructions.compactMap(\.queuedTurn?.displayText), isRefused ? [] : ["run"])
                XCTAssertEqual(session.draftText, expected)
            }
            XCTAssertEqual(try editor().string, "run tests")
            let otherDraft = await AgentSessionActor.run { vm.test_drafts.text(for: other) }
            XCTAssertEqual(otherDraft, "run tests")

            host.rootView = composer(tab)
            try await AsyncTestWait.waitUntil("the first chat shows what is left of its draft") { (try? editor().string) == expected }
        }
    }

    func testComposerQueueCreatesRowOnlyAtLaunchAndRollsBackRefusal() async throws {
        let fixture = try await AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        let queued = await vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "  later  ")
        XCTAssertEqual(queued, .queued)
        let instruction = try XCTUnwrap(session.pendingInstructions.first)
        let turn = try XCTUnwrap(instruction.queuedTurn)
        let data = try JSONEncoder().encode(XCTUnwrap(AgentQueuedDraft(instruction)))
        XCTAssertEqual(try JSONDecoder().decode(AgentQueuedDraft.self, from: data).text, "  later  ")
        session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        var launched = false
        await vm.test_runtimeScope.continuation.startFollowUp(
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
        let fixture = try await AgentComposerTestFixture()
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
        let queued = await vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "review")
        XCTAssertEqual(queued, .queued)
        try await XCTUnwrap(vm.test_execution).cancelRun(
            tabID: session.tabID, session: session, intent: .runtimeShutdown, completion: .terminalTeardownCompleted
        )
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        var payload = AgentSession(name: "Recovery")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: "Recovery", payload: &payload)
        let saved = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(saved.pendingComposerQueueRecovery, [.init(text: "review", attachments: [file], tags: [tag], workflow: nil)])
    }

    func testRetirementRestoresAnUnstartedDequeuedTurnBeforeItsSiblings() async throws {
        let fixture = try await AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        session.runState = .running
        for text in ["one", "two"] {
            let queued = await vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: text)
            XCTAssertEqual(queued, .queued)
        }
        let first = try XCTUnwrap(session.pendingInstructions.first)
        session.pendingInstructions.removeFirst()
        session.runState = .completed
        session.mcpFollowUpRunPending = true
        let scope = vm.test_runtimeScope
        scope.beginRetirement()
        await scope.continuation.startFollowUp(session: session, instruction: first, launch: nil)
        XCTAssertFalse(session.mcpFollowUpRunPending)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["one", "two"])
    }

    func testOnlyEditsToRecoveredTextDirtyTheSessionIncludingRemoval() async throws {
        let fixture = try await AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let vm = fixture.viewModel
        storeDraft(vm, tabID: session.tabID, "before")
        session.composerState.recoveredQueue = [.init(text: "before", tags: [], workflow: nil)]
        session.isDirty = false
        storeDraft(vm, tabID: session.tabID, "edited")
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(session.composerState.recoveredQueue.first?.text, "edited")
        session.isDirty = false
        storeDraft(vm, tabID: session.tabID, "")
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        session.isDirty = false
        storeDraft(vm, tabID: session.tabID, "ordinary text")
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
    }

    func testReplacingBindingClearsOnlyItsRecoveredComposerInput() async throws {
        let fixture = try await AgentComposerTestFixture()
        defer { fixture.cleanUp() }
        try fixture.installPersistentWriter()
        let session = fixture.session
        let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let workflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Inspect", template: "private template")
        let vm = fixture.viewModel
        let tabID = session.tabID
        XCTAssertTrue(vm.test_drafts.restoreRejectedSubmission(
            session: session, draftText: "private A", attachments: [], taggedFiles: [tag], workflow: workflow,
            workflowMutationGeneration: session.userWorkflowSelectionMutationGeneration, message: ""
        ))
        let previous = try XCTUnwrap(vm.test_drafts.ledger.tabs[tabID]?.pendingFragments.last?.sequence)
        session.composerState.recoveredQueue = [.init(text: "private A", tags: [tag], workflow: workflow)]
        session.installPersistentSessionBinding(binding)
        XCTAssertEqual(session.draftText, "private A")
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: binding.workspaceID))
        XCTAssertTrue(session.draftText.isEmpty)
        XCTAssertNil(session.selectedWorkflow)
        XCTAssertTrue(session.pendingTaggedFileAttachments.isEmpty)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        XCTAssertTrue(vm.test_drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty == true)
        let replacement = await MainActor.run {
            AgentComposerProjection.props(vm: vm, subject: .tab(tabID)).draftReplacementSequence
        }
        XCTAssertGreaterThan(replacement, previous)
        await MainActor.run {
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tabID), composerUI: vm.ui.composer, windowID: 1)
            actions.storeDraft(tabID, "private A", previous)
        }
        await Task.yield()
        XCTAssertTrue(session.draftText.isEmpty)
        storeDraft(vm, tabID: tabID, "new B")
        XCTAssertEqual(session.draftText, "new B")
        let snapshot = await MainActor.run {
            let actions = AgentComposerActions.make(vm: vm, subject: .tab(tabID), composerUI: vm.ui.composer, windowID: 1)
            return actions.loadDraft(tabID)
        }
        XCTAssertEqual(snapshot.restorationSequence, replacement)
        storeDraft(vm, tabID: tabID, "ordinary tab draft", acknowledgingThrough: snapshot.restorationSequence)
        session.installPersistentSessionBinding(binding)
        XCTAssertEqual(session.draftText, "ordinary tab draft")
    }

    func testRecoveredQueueKeepsWorkflowOnlyEntriesAndSubsequentTagEdits() async throws {
        let fixture = try await AgentComposerTestFixture()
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
        let fixture = try await AgentComposerTestFixture()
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
        try XCTUnwrap(fixture.viewModel.test_execution).withdrawQueuedWorkForManagedStop(tabID: session.tabID, session: session)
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
                let fixture = try await makeBusyFixture()
                defer { fixture.cleanUp() }
                let session = fixture.session
                let vm = fixture.viewModel
                let file = AgentFileAttachment(source: .localFile(path: "/queued.png"))
                let queued = await enqueue("read this", .steerWhenReady, files: [file], tags: [unreadableTag], in: fixture)
                XCTAssertEqual(queued, .queued)
                let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
                let binding = try XCTUnwrap(session.persistentSessionBindingIdentity)
                await MainActor.run {
                    vm.test_beforeProviderSwitchScheduledAdmission = { session in
                        if rebinds {
                            await AgentSessionActor.run {
                                session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: binding.workspaceID))
                            }
                        }
                    }
                }
                session.runState = .running
                let promoted = await vm.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: id)
                XCTAssertEqual(promoted, .submitted)
                XCTAssertEqual(session.composerState.dispatchingFiles, [file], "The files are held while the message is prepared")
                try await AsyncTestWait.waitUntil("the hold is released") { session.composerState.dispatchingFiles.isEmpty }
                XCTAssertEqual(session.draftText, rebinds ? "" : "read this")
                XCTAssertEqual(session.pendingFileAttachments, rebinds ? [] : [file])
                XCTAssertEqual(session.pendingTaggedFileAttachments, rebinds ? [] : [unreadableTag])
                XCTAssertTrue(session.pendingInstructions.isEmpty)
            }
        }

        func testQueuedTurnRefusesUnavailableFileBeforeProviderDispatch() async throws {
            let fixture = try await AgentComposerTestFixture()
            defer { fixture.cleanUp() }
            try fixture.installPersistentWriter()
            let session = fixture.session
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let vm = fixture.viewModel
            session.runState = .running
            let tag = AgentTaggedFileAttachment(relativePath: "Unavailable.swift", displayName: "Unavailable.swift")
            session.pendingTaggedFileAttachments = [tag]
            let queued = await vm.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "inspect")
            XCTAssertEqual(queued, .queued)
            let instruction = try XCTUnwrap(session.pendingInstructions.first)
            let turn = try XCTUnwrap(instruction.queuedTurn)
            session.pendingInstructions.removeFirst()
            session.runState = .completed
            session.mcpFollowUpRunPending = true
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            let (skillCatalog, perfRecorder) = await MainActor.run { (vm.skillCatalog, vm.perfRecorder) }
            let providerInput = vm.test_runtimeHost.w25ProviderInputRuntime {
                vm.test_runtimeScope.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
            }
            var environment = AgentSessionRunStartRuntime.Environment(
                currentWorkspaceID: { nil }, prepareSession: { _ in }, availabilityFailure: { _ in nil },
                bindSession: { _ in .init(sessionID: sessionID, creation: nil) },
                providerSwitchRefusal: { _ in "Unexpected switch" }, input: providerInput,
                workspacePaths: { [] }, inputWorkspace: { _ in nil }, initialThreadInput: { _ in nil },
                composition: { preconditionFailure("A missing file must prevent dispatch") }
            )
            environment.test_startOverride = { _, _, _ in
                XCTFail("A queued turn with an unreadable file reached the provider")
                return true
            }
            var refusal: String?
            await vm.test_runtimeScope.continuation.startFollowUp(
                session: session, instruction: instruction,
                launch: .init { target, input, outcome in
                    _ = await vm.test_runtimeScope.startup.start(
                        session: target, initialMessage: input.providerText, taggedFileAttachments: input.queuedTurn?.tags ?? [],
                        directStartOptions: input.followUpOptions, startOutcome: outcome, claudeCoordinator: vm.test_runtimeHost.claudeCoordinator,
                        links: vm.test_linkExecution, environment: environment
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

extension AgentModeViewModel {
    func makeComposerSubmitTargetAsync(tabID: UUID?, session: TabSession?) async -> AgentComposerSubmitTarget? {
        let activationAllowsSubmission = refusedWorkspaceActivationOwner == nil
            && (canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption)
        guard let tabID, activationAllowsSubmission else { return nil }
        let carrierSessionID = explicitActiveSessionID(for: tabID)
        let targetTabID = session?.tabID ?? tabID
        if runtimeHost.w25_cachedTabSnapshot(for: targetTabID) == nil,
           session == nil,
           isAgentModeActive || canonicalWorkspaceHostPreparation == nil,
           carrierSessionID == nil
        {
            _ = await self.session(for: tabID)
        }
        _ = await runtimeHost.w25RefreshTabSnapshot(for: targetTabID, session: session)
        return makeComposerSubmitTarget(tabID: tabID, session: session)
    }
}

/// One restorable session in a window without a workspace manager. No provider can start.
@AgentSessionActor
final class AgentComposerTestFixture {
    let startGate = AgentComposerTestGate()
    let viewModel: AgentModeViewModel
    let session: AgentModeViewModel.TabSession
    private let root: URL

    init(windowID: Int = 1, codexIdleShutdownDelayNanos: UInt64? = nil) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let gate = startGate
        let rootPath = root.path
        let tabID = UUID()
        let viewModel: AgentModeViewModel = await MainActor.run {
            let viewModel = AgentModeViewModel(
                testWindowID: windowID,
                testWorkspacePath: rootPath,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Composer tests must not start Codex") },
                headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") },
                mcpServerEnabler: { await gate.wait() },
                testCodexIdleShutdownDelayNanos: codexIdleShutdownDelayNanos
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
