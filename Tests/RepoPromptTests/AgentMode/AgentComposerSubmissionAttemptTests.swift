import AppKit
import Combine
import Foundation
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import SwiftUI
import XCTest

@MainActor
final class AgentComposerSubmissionAttemptTests: XCTestCase {
    func testComposerProductionEqualityRejectsLiveTabChangeBeforePropsCatchUp() {
        let sourceTabID = UUID()
        let destinationTabID = UUID()

        XCTAssertTrue(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: sourceTabID
            )
        )
        XCTAssertFalse(
            AgentComposerView.hasEquivalentRenderIdentity(
                lhsProps: .empty,
                lhsPlaceholderText: "Send a message...",
                lhsCurrentTabID: sourceTabID,
                rhsProps: .empty,
                rhsPlaceholderText: "Send a message...",
                rhsCurrentTabID: destinationTabID
            )
        )
    }

    @AgentSessionActor
    func testLatchSuppressesRapidSameTabCallbacksButAllowsAnotherTab() async throws {
        var latch = AgentComposerSubmissionLatch()
        let firstSession = AgentModeViewModel.TabSession(tabID: UUID())
        let secondSession = AgentModeViewModel.TabSession(tabID: UUID())
        let firstTarget = makeTarget(session: firstSession)
        let secondTarget = makeTarget(session: secondSession)

        let firstAttempt = try XCTUnwrap(latch.begin(target: firstTarget, rawDraftSnapshot: "first"))

        XCTAssertTrue(latch.isLatched(for: firstSession.tabID))
        XCTAssertEqual(latch.activeAttemptID(for: firstSession.tabID), firstAttempt.id)
        XCTAssertNil(latch.begin(target: firstTarget, rawDraftSnapshot: "duplicate"))
        XCTAssertNotNil(latch.begin(target: secondTarget, rawDraftSnapshot: "second"))
    }

    @AgentSessionActor
    func testMatchingCompletionClearsOnlyUnchangedInput() async throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertTrue(effects.shouldClearInput)
        XCTAssertNil(effects.blockedMessage)
        XCTAssertFalse(latch.isLatched(for: session.tabID))
    }

    @AgentSessionActor
    func testNewerTypingAndDraftRestorationSurviveCompletion() async throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        latch.advanceInputRevision()
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "submitted draft")
        )

        // A programmatic restoration must advance the same revision even when the
        // resulting text happens to match the submitted text.
        latch.advanceInputRevision()
        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "submitted draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    @AgentSessionActor
    func testTabSwitchPreventsOldCompletionFromClearingCurrentDraft() async throws {
        var latch = AgentComposerSubmissionLatch()
        let sourceSession = AgentModeViewModel.TabSession(tabID: UUID())
        let currentSession = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: sourceSession), rawDraftSnapshot: "same text")
        )

        let effects = latch.complete(
            attempt,
            result: .submitted,
            currentTabID: currentSession.tabID,
            currentRawDraft: "same text"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertFalse(effects.shouldClearInput)
    }

    @AgentSessionActor
    func testStaleCompletionCannotReleaseNewerAttempt() async throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let target = makeTarget(session: session)
        let oldAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "old", attemptID: UUID())
        )
        XCTAssertTrue(latch.cancel(oldAttempt))
        let newAttempt = try XCTUnwrap(
            latch.begin(target: target, rawDraftSnapshot: "new", attemptID: UUID())
        )

        let staleEffects = latch.complete(
            oldAttempt,
            result: .submitted,
            currentTabID: session.tabID,
            currentRawDraft: "new"
        )

        XCTAssertEqual(staleEffects, .stale)
        XCTAssertEqual(latch.activeAttemptID(for: session.tabID), newAttempt.id)
    }

    @AgentSessionActor
    func testBlockedCompletionCannotOverwriteNewerNotice() async throws {
        var latch = AgentComposerSubmissionLatch()
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        let attempt = try XCTUnwrap(
            latch.begin(target: makeTarget(session: session), rawDraftSnapshot: "draft")
        )
        latch.advanceNoticeRevision()

        let effects = latch.complete(
            attempt,
            result: .blocked(message: "older notice"),
            currentTabID: session.tabID,
            currentRawDraft: "draft"
        )

        XCTAssertTrue(effects.matchedAttempt)
        XCTAssertNil(effects.blockedMessage)
    }

    @AgentSessionActor
    private func makeTarget(session: AgentModeViewModel.TabSession) -> AgentComposerSubmitTarget {
        AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle,
            expectedRunID: nil,
            expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: .local
        )
    }
}

@MainActor
extension AgentComposerSubmissionAttemptTests {
    func testSentTurnUsesThePickedModelAndEffort() async throws {
        let controller = RecordingComposerCodexController()
        let viewModel = try await makeSendingViewModel(codexController: controller)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = await viewModel.session(for: tabID)
        await AgentSessionActor.run {
            session.selectedAgent = .codexExec
            session.selectedModelRaw = "gpt-6.1-sol-high"
            session.selectedReasoningEffortRaw = "high"
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        try await installRestoredWriter(viewModel: viewModel, session: session)
        let text = "Implement parser and tests"
        let claim = try await composerClaim(viewModel: viewModel, session: session, text: text)
        let shown = await AgentSessionActor.run { session.composerModelSelection }

        let result = await viewModel.submitClaimedComposerUserTurn(
            text: text, claim: claim, session: session, destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        try await AsyncTestWait.waitUntil("Codex turn dispatched or rejected", timeout: 5) {
            if !controller.submittedTurns.isEmpty { return true }
            return await AgentSessionActor.run { session.items.contains { $0.kind == .error } }
        }
        let (failures, afterShown, acceptedProviderRaw) = await AgentSessionActor.run {
            (
                session.items.map(\.text).joined(separator: "\n"),
                session.composerModelSelection,
                session.automationTurnAudit.last?.acceptedProviderRaw
            )
        }
        XCTAssertEqual(controller.submittedTurns.map(\.model), ["gpt-6.1-sol"], failures)
        XCTAssertEqual(controller.submittedTurns.map(\.effort), ["high"], failures)
        XCTAssertEqual(afterShown, shown)
        XCTAssertEqual(acceptedProviderRaw, "codexExec")
    }

    /// The fresh turn runs without managed tooling. A fake controller never opens the tool connection that a managed start waits for.
    func testCodexQueuedFileStartsNextTurnOnce() async throws {
        let controller = RecordingComposerCodexController()
        let viewModel = try await makeSendingViewModel(codexController: controller)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = await viewModel.session(for: tabID)
        try await installRestoredWriter(viewModel: viewModel, session: session)
        let first = await AgentSessionActor.run {
            session.selectedAgent = .codexExec
            session.selectedModelRaw = "gpt-6.1-sol-high"
            session.installRunID(UUID())
            let first = session.beginRunAttempt(source: "codex-first-turn")
            session.runState = .running
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            return first
        }

        // A queued file must still be in the app's own attachment folder when its turn starts.
        let attachments = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        let image = attachments.appendingPathComponent("queued-\(UUID().uuidString).png")
        try Data("queued image".utf8).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let file = AgentFileAttachment(source: .localFile(path: image.path))
        await AgentSessionActor.run {
            session.pendingFileAttachments = [file]
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let enqueueOutcome = await viewModel.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "use this next")
        XCTAssertEqual(enqueueOutcome, .queued)
        XCTAssertTrue(controller.submittedTurns.isEmpty, "The Queue button waits for the turn to end")

        // The first turn ends and its terminal barrier reserves the queued message.
        let instruction = await AgentSessionActor.run {
            session.runState = .completed
            _ = session.endRunAttempt(ifCurrent: first, source: "codex-first-turn")
            let instruction = session.pendingInstructions.removeFirst()
            session.mcpFollowUpRunPending = true
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            return instruction
        }
        await viewModel.startFollowUpRun(for: session, instruction: instruction)

        let (failures, matchedAttachments, draftText, pendingFilesEmpty, dispatchingEmpty) = await AgentSessionActor.run {
            (
                session.items.filter { $0.kind == .error }.map(\.text).joined(separator: "\n"),
                session.items.filter { $0.id == instruction.queuedTurn?.id }.map(\.attachments),
                session.draftText,
                session.pendingFileAttachments.isEmpty,
                session.composerState.dispatchingFiles.isEmpty
            )
        }
        XCTAssertEqual(controller.submittedTurns.map(\.attachments), [[file]], failures)
        XCTAssertEqual(controller.submittedTurns.map(\.expectedTurnID), [nil])
        XCTAssertTrue(controller.submittedTurns.first?.text.contains("use this next") == true)
        XCTAssertEqual(matchedAttachments, [[file]])
        XCTAssertEqual(draftText, "")
        XCTAssertTrue(pendingFilesEmpty)
        XCTAssertTrue(dispatchingEmpty)
    }

    /// Preparing the new chat suspends the send. The message belongs to that chat even if the user looks elsewhere.
    func testFirstSendStaysWithItsNewChatAfterATabSwitch() async throws {
        let send = try await makeFirstSend()
        let elsewhere = await send.viewModel.session(for: UUID())
        let elsewhereTabID = elsewhere.tabID
        let destinationTabID = send.destination.tabID
        let sourceTabID = send.source.tabID
        let result = await send.viewModel.executeComposerSubmitAttempt(text: send.text, claim: send.claim) {
            send.viewModel.test_setCurrentTabIDOverride(elsewhereTabID)
            return destinationTabID
        }

        XCTAssertEqual(result, .submitted)
        let (destUserTexts, destModelRaw, sourceModelRaw, sourceItemsEmpty, elsewhereItemsEmpty, sourceDraftText) = await AgentSessionActor.run {
            (
                send.destination.items.filter { $0.kind == .user }.map(\.text),
                send.destination.selectedModelRaw,
                send.source.selectedModelRaw,
                send.source.items.isEmpty,
                elsewhere.items.isEmpty,
                send.viewModel.test_drafts.text(for: sourceTabID)
            )
        }
        XCTAssertEqual(destUserTexts, [send.text])
        XCTAssertEqual(destModelRaw, sourceModelRaw)
        XCTAssertTrue(sourceItemsEmpty)
        XCTAssertTrue(elsewhereItemsEmpty)
        XCTAssertEqual(send.viewModel.currentTabID, elsewhereTabID)
        XCTAssertEqual(sourceDraftText, "")
    }

    func testModelChangeWhileANewChatIsPreparedKeepsTheDraft() async throws {
        let send = try await makeFirstSend()
        let sourceTabID = send.source.tabID
        let destinationTabID = send.destination.tabID
        let result = await send.viewModel.executeComposerSubmitAttempt(text: send.text, claim: send.claim) {
            await AgentSessionActor.run {
                send.source.selectedModelRaw = "gpt-6-luna-low"
                send.viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: send.source)
            }
            return destinationTabID
        }

        guard case .blocked = result else { return XCTFail("The message was sent with another model") }
        let (sourceEmpty, destEmpty, draftText) = await AgentSessionActor.run {
            (send.source.items.isEmpty, send.destination.items.isEmpty, send.viewModel.test_drafts.text(for: sourceTabID))
        }
        XCTAssertTrue(sourceEmpty)
        XCTAssertTrue(destEmpty)
        XCTAssertTrue(send.controller.submittedTurns.isEmpty)
        XCTAssertEqual(draftText, send.text)
    }

    func testRefusedSendReturnsItsTextAboveNewerTypingOnce() async throws {
        let send = try await makeFirstSend(presented: true)
        let viewModel = send.viewModel, tabID = send.source.tabID
        let (initialDraft, sourceEmpty) = await AgentSessionActor.run {
            (viewModel.test_drafts.text(for: tabID), send.source.items.isEmpty)
        }
        XCTAssertEqual(initialDraft, "", "The composer clears before any async work")
        XCTAssertEqual(viewModel.ui.composer.pendingSubmissions[send.claim.attempt.id]?.text, send.text)
        XCTAssertTrue(sourceEmpty)
        await AgentSessionActor.run {
            viewModel.test_runtimeHost.w25StoreDraftText(tabID: tabID, text: "New typing", acknowledgingThrough: 0, publish: { _, _ in })
        }

        for _ in 0 ..< 2 {
            let result = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) { nil }
            guard case .blocked = result else { return XCTFail("A send without a chat must be refused") }
            let draftAfter = await AgentSessionActor.run { viewModel.test_drafts.text(for: tabID) }
            XCTAssertEqual(draftAfter, "\(send.text)\nNew typing")
        }
        XCTAssertTrue(viewModel.ui.composer.pendingSubmissions.isEmpty)
        let activeAttempt = await AgentSessionActor.run { send.source.activeComposerSubmitAttempt }
        XCTAssertNil(activeAttempt)
        XCTAssertTrue(send.controller.submittedTurns.isEmpty)
    }

    /// From the moment the composer empties until the new chat is saved, only the unsent-text file has the message.
    func testAForceQuitDuringAFirstSendKeepsItOnce() async throws {
        enum Ending { case sent, noChat, noWorktree }
        for ending in [Ending.sent, .noChat, .noWorktree] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FirstSend-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let unsentID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: unsentID, name: "First send", customStoragePath: folder), root: folder
                )
            }
            let send = try await makeFirstSend(presented: true) { viewModel, source in
                viewModel.test_drafts.unsentTextStore = AgentUnsentTextStore()
                viewModel.test_drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)
                if ending == .noWorktree { source.pendingInitialStartLocation = .newWorktree }
            }
            let sourceTabID = send.source.tabID
            let destTabID = send.destination.tabID

            /// Reads the file as a restarted app would.
            func restart() async -> [[String]] {
                await Task { @AgentSessionActor in
                    await send.viewModel.test_drafts.unsentTextStore.flushAll()
                    let store = AgentUnsentTextStore()
                    store.open(unsentID, locate: locate)
                    await store.synchronize(unsentID)
                    return [sourceTabID, destTabID].map { tabID in
                        store.claim(tabID, in: unsentID, for: nil) { _ in true }.map(\.draft.text)
                    }
                }.value
            }

            var whilePreparing: [[String]] = []
            let result = await send.viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
                whilePreparing = await restart()
                return ending == .noChat ? nil : destTabID
            }
            XCTAssertEqual(whilePreparing, [[send.text], []], "\(ending)")
            let settled = await restart()
            guard ending == .sent else {
                XCTAssertNotEqual(result, .submitted, "\(ending)")
                XCTAssertEqual(settled, [[send.text], []], "\(ending)")
                let sourceDraft = await AgentSessionActor.run { send.viewModel.test_drafts.text(for: sourceTabID) }
                XCTAssertEqual(sourceDraft, send.text)
                continue
            }
            XCTAssertEqual(result, .submitted)
            XCTAssertEqual(settled, [[], [send.text]], "The new chat is not saved yet")
            let row = try await AgentSessionActor.run {
                let row = try XCTUnwrap(send.destination.items.first { $0.kind == .user })
                var chat = AgentSession(name: "New chat")
                chat.transcript = .init(turns: [.init(request: .init(from: row), startedAt: row.timestamp)])
                send.viewModel.test_drafts.chatSaved(chat, for: send.destination)
                return row
            }
            XCTAssertEqual(row.id, send.claim.attempt.id)
            let saved = await restart()
            XCTAssertEqual(saved, [[], []], "It would return after it was sent")
        }
    }

    func testLateExecutorOfACancelledSendKeepsTheRetrysClaim() async throws {
        let send = try await makeFirstSend(presented: true)
        let viewModel = send.viewModel, tabID = send.source.tabID
        await AgentSessionActor.run {
            viewModel.test_runtimeHost.w25StoreDraftText(tabID: tabID, text: "Next draft", acknowledgingThrough: 0, publish: { _, _ in })
        }
        viewModel.cancelPresentedComposerSubmission(id: send.claim.attempt.id)
        try await AsyncTestWait.waitUntil("cancelled composer submission withdrawn") {
            let isCurrent = await AgentSessionActor.run { viewModel.test_runtimeScope.submissions.isCurrent(send.claim) }
            return !isCurrent && !viewModel.ui.composer.hasPendingSubmission(tabID: tabID)
        }

        // The editor loads the returned text before the user can send it again.
        let returned = await AgentSessionActor.run { viewModel.test_drafts.loadSnapshot(tabID: tabID).text }
        XCTAssertEqual(returned, "\(send.text)\nNext draft")
        let retry = try await composerClaim(viewModel: viewModel, session: send.source, text: returned, presented: true)

        let late = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
            send.destination.tabID
        }
        guard case .blocked = late else { return XCTFail("A cancelled send was dispatched") }
        let stale = await viewModel.submitClaimedComposerUserTurn(
            text: send.text, claim: send.claim, session: send.source, destinationTabID: tabID
        )
        guard case .blocked = stale else { return XCTFail("A cancelled claim reached the chat") }
        let (retryCurrent, draftText, sourceEmpty, destEmpty) = await AgentSessionActor.run {
            let retryCurrent = viewModel.test_runtimeScope.submissions.isCurrent(retry)
            let draftText = viewModel.test_drafts.text(for: tabID)
            let sourceEmpty = send.source.items.isEmpty
            let destEmpty = send.destination.items.isEmpty
            viewModel.test_linkExecution.releaseComposerSubmitClaim(retry)
            return (retryCurrent, draftText, sourceEmpty, destEmpty)
        }
        XCTAssertTrue(retryCurrent, "The late executor released the retry's claim")
        XCTAssertEqual(draftText, "", "The cancelled text came back twice")
        XCTAssertEqual(viewModel.ui.composer.pendingSubmissions[retry.attempt.id]?.text, returned)
        XCTAssertTrue(sourceEmpty)
        XCTAssertTrue(destEmpty)
    }

    func testCompletedSendKeepsNewerTypingAndShowsItsPreviewInTheNewChat() async throws {
        let send = try await makeFirstSend(presented: true)
        let viewModel = send.viewModel, composer = send.viewModel.ui.composer
        let sourceTabID = send.source.tabID
        let destinationTabID = send.destination.tabID
        var previews: [UUID] = []
        let observation = composer.$pendingSubmissions.sink { previews += $0.values.map(\.destinationTabID) }
        defer { observation.cancel() }

        // A preview is not a claim, so the chat that shows it can still send.
        let other = await viewModel.session(for: UUID())
        let otherTabID = other.tabID
        viewModel.movePendingComposerSubmission(send.claim, to: otherTabID)
        XCTAssertTrue(composer.hasPendingSubmission(tabID: otherTabID))
        let secondClaim = try await composerClaim(viewModel: viewModel, session: other, text: "Second send")
        _ = await AgentSessionActor.run { viewModel.test_linkExecution.releaseComposerSubmitClaim(secondClaim) }

        let result = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
            await AgentSessionActor.run {
                viewModel.test_runtimeHost.w25StoreDraftText(tabID: sourceTabID, text: "Next message", acknowledgingThrough: 0, publish: { _, _ in })
            }
            return destinationTabID
        }

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(previews, [sourceTabID, otherTabID, destinationTabID])
        XCTAssertTrue(composer.pendingSubmissions.isEmpty)
        let (destTextsBefore, draftBefore) = await AgentSessionActor.run {
            (send.destination.items.filter { $0.kind == .user }.map(\.text), viewModel.test_drafts.text(for: sourceTabID))
        }
        XCTAssertEqual(destTextsBefore, [send.text])
        XCTAssertEqual(draftBefore, "Next message")

        // The run starts in the background and holds the claim until it has begun.
        let claimEnded = await send.claim.cancellation.awaitFinalization(timeout: 5)
        XCTAssertTrue(claimEnded)
        let (activeAttempt, destTextsAfter, draftAfter) = await AgentSessionActor.run {
            (
                send.source.activeComposerSubmitAttempt,
                send.destination.items.filter { $0.kind == .user }.map(\.text),
                viewModel.test_drafts.text(for: sourceTabID)
            )
        }
        XCTAssertNil(activeAttempt)
        XCTAssertEqual(destTextsAfter, [send.text])
        XCTAssertEqual(draftAfter, "Next message")
    }

    func testReturnAndQueueIgnoreReleasedClaimCapturedWhilePinningTranscript() async throws {
        let (vm, session, composer) = try await runningComposerWithReleasedClaim(.antigravity)
        let next = try await composerClaim(viewModel: vm, session: session, text: "Follow-up")
        XCTAssertTrue(composer.isSubmissionPending)
        _ = await vm.releaseComposerSubmitClaim(next)
    }

    private func runningComposerWithReleasedClaim(
        _ agent: AgentProviderKind, prompt: PromptViewModel? = nil
    ) async throws -> (AgentModeViewModel, AgentModeViewModel.TabSession, AgentComposerView) {
        let vm = try await makeSendingViewModel(prompt: prompt)
        let tabID = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = await vm.session(for: tabID)
        try await installRestoredWriter(viewModel: vm, session: session)
        await AgentSessionActor.run { session.selectedAgent = agent }
        let claim = try await composerClaim(viewModel: vm, session: session, text: "First message")

        // Pinning the pending message resolves the tab before the runner takes the input.
        _ = await vm.session(for: tabID)
        let captured = try XCTUnwrap(vm.w25_tabSessionSnapshotsByTabID[tabID])
        await AgentSessionActor.run {
            claim.cancellation.retainProducer()
            XCTAssertTrue(vm.test_linkExecution.releaseComposerSubmitClaim(claim))
            session.installRunID(UUID())
            _ = session.beginRunAttempt(source: "test")
            session.runState = .running
            // Keep the keyboard test's follow-up in the steering queue without a transport.
            if agent == .claudeCode { session.isMCPInstructionDispatchInProgress = true }
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        // Deliver the captured snapshot late, after the live claim has been released.
        vm.w25_applyTabSessionSnapshot(captured)
        XCTAssertEqual(vm.w25_tabSessionSnapshotsByTabID[tabID]?.activeComposerSubmitAttemptID, claim.attempt.id)
        let composer = AgentComposerView(
            props: AgentComposerProjection.props(vm: vm, subject: .tab(tabID)), placeholderText: "",
            actions: .make(vm: vm, subject: .tab(tabID), composerUI: vm.ui.composer, windowID: 1),
            promptManager: nil, workspaceSearchService: nil, selectionCoordinator: nil,
            windowID: 1, currentTabID: tabID, viewModel: vm, subject: .tab(tabID),
            pendingSubmissionStore: vm.ui.composer, resetTextFieldTrigger: .constant(false),
            composerBottomInset: .constant(0), transcriptBottomClearance: .constant(0),
            bubbleTopOverflow: .constant(0), isFocused: .init()
        )
        XCTAssertTrue(composer.props.canQueueWhileRunning)
        XCTAssertNotNil(composer.renderedSubmitTarget)
        XCTAssertFalse(composer.isSubmissionPending)
        await AgentSessionActor.run { claim.cancellation.releaseProducer() }
        vm.w25_applyTabSessionSnapshot(captured)
        return (vm, session, composer)
    }

    func testHostedReturnSubmitsOnceDespiteReleasedClaimAndPreservesPendingDraft() async throws {
        let start = ContinuousClock.now
        var phase = "setup"
        print("HOSTED_RETURN phase=\(phase)")
        // XCTest runs teardown blocks in reverse registration order.
        addTeardownBlock { print("HOSTED_RETURN fixture-teardown-end") }
        do {
            try await exerciseHostedReturn { step in
                phase = step
                print("HOSTED_RETURN phase=\(step) elapsed=\(start.duration(to: .now))")
            }
            print("HOSTED_RETURN body-complete")
        } catch {
            print("HOSTED_RETURN failed=\(phase) type=\(String(describing: type(of: error)))")
            throw error
        }
    }

    private func exerciseHostedReturn(_ mark: (String) -> Void) async throws {
        // Without a prompt manager, the composer probes the machine for installed runtimes.
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false }, antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        settings.isClaudeCodeConnected = true
        let prompt = PromptViewModel(
            fileManager: WorkspaceFilesViewModel(), apiSettingsViewModel: settings, windowID: -1934,
            settingsManager: WindowSettingsManager(windowID: -1934), refreshAvailableModelsOnInit: false
        )
        // The view model holds its prompt manager weakly.
        addTeardownBlock { @MainActor in
            prompt.cancelInitialModelRefreshForWindowClose()
            settings.prepareForWindowClose()
        }
        mark("composer-setup")
        let (vm, session, composer) = try await runningComposerWithReleasedClaim(.claudeCode, prompt: prompt)
        addTeardownBlock { print("HOSTED_RETURN fixture-teardown-start") }
        let tabID = session.tabID
        mark("editor-setup")
        let editor = try ResizableTextFieldHostingFixture(
            initialText: "", onReturn: composer.sendMessage,
            nativeEditor: composer.nativeComposerEditor, nativeEditorIdentity: tabID
        )
        defer {
            let inFlight = session.liveProjectionMirror()?.isComposerSubmissionInFlight
            print("HOSTED_RETURN editor-teardown-start pending=\(vm.ui.composer.pendingSubmissions.count) inFlight=\(String(describing: inFlight))")
            editor.tearDown()
            print("HOSTED_RETURN editor-teardown-end")
        }
        mark("first-input")
        editor.insertNativeText("Follow-up")
        XCTAssertTrue(editor.undoManager.canUndo)
        XCTAssertNotNil(vm.w25_tabSessionSnapshotsByTabID[tabID]?.activeComposerSubmitAttemptID)
        mark("released-return")
        try editor.sendReturn()
        XCTAssertEqual(editor.textView.string, "")
        XCTAssertFalse(editor.undoManager.canUndo)
        XCTAssertEqual(vm.ui.composer.pendingSubmissions.values.map(\.text), ["Follow-up"])

        // A second Return before the first handoff settles must leave new typing alone.
        mark("next-input")
        editor.insertNativeText("Next draft")
        mark("pending-return")
        try editor.sendReturn()
        XCTAssertEqual(editor.textView.string, "Next draft")
        XCTAssertTrue(editor.undoManager.canUndo)
        XCTAssertEqual(vm.ui.composer.pendingSubmissions.count, 1)

        // Observe the real handoff without running the draft queue on the test's behalf.
        let handedOff = expectation(description: "Pending submission cleared")
        let observation = vm.ui.composer.$pendingSubmissions.first(where: \.isEmpty).sink { _ in handedOff.fulfill() }
        defer { observation.cancel() }
        mark("handoff-admission")
        let sent = ContinuousClock.now
        let (entered, retained) = await AgentSessionActor.run {
            (ContinuousClock.now, vm.test_runtimeScope.messageDelivery.hasPending(for: ObjectIdentifier(session)))
        }
        let resumed = ContinuousClock.now
        mark("handoff-producer toSession=\(sent.duration(to: entered)) backToMain=\(entered.duration(to: resumed)) retained=\(retained)")
        await fulfillment(of: [handedOff], timeout: 3)
        mark("handoff-check")
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
        XCTAssertEqual(session.liveProjectionMirror()?.isComposerSubmissionInFlight, false)
        let steers = await AgentSessionActor.run { session.pendingClaudeSteeringInstructions.map(\.draftText) }
        XCTAssertEqual(steers, ["Follow-up"])

        mark("session-refresh")
        _ = await vm.session(for: tabID)
        mark("live-claim")
        let next = try await composerClaim(viewModel: vm, session: session, text: "Next draft")
        XCTAssertTrue(composer.isSubmissionPending)
        mark("live-return")
        try editor.sendReturn()
        XCTAssertEqual(editor.textView.string, "Next draft")
        XCTAssertTrue(vm.ui.composer.pendingSubmissions.isEmpty)
        mark("release-claim")
        _ = await vm.releaseComposerSubmitClaim(next)
    }

    func testLocalInputOnlyComposerClaimGivesRetainedQueuedRowPositiveOrigin() async throws {
        let viewModel = try await makeSendingViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = await viewModel.session(for: tabID)
        try await installRestoredWriter(viewModel: viewModel, session: session)
        await AgentSessionActor.run {
            session.installLocalInputSeed(.init())
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            session.runState = .running
            session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let claim = try await composerClaim(viewModel: viewModel, session: session, text: "Research only; do not edit.")
        addTeardownBlock { _ = await AgentSessionActor.run { viewModel.test_linkExecution.releaseComposerSubmitClaim(claim) } }
        let result = await viewModel.submitClaimedComposerUserTurn(text: "Research only; do not edit.", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        let (composerRow, steeringCount, unsettledCount) = try await AgentSessionActor.run {
            let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
            return (composerRow, session.pendingClaudeSteeringInstructions.count, session.test_unsettledLocalComposerCandidateCount)
        }
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertEqual(steeringCount, 1)
        XCTAssertEqual(unsettledCount, 0)
        // Legacy shared default is deliberately still true for unrelated admission policy. It is
        // not proof of authorship: MCP/API callers never supply the positive composer token.
        let mcpResult = await viewModel.submitUserTurn(text: "MCP-origin instruction", tabID: tabID)
        XCTAssertEqual(mcpResult, .submitted)
        let mcpOrigin = await AgentSessionActor.run {
            let origin = session.items.last(where: { $0.kind == .user })?.userInputOrigin
            session.agentTask?.cancel()
            session.saveDebounceTask?.cancel()
            session.derivedTranscriptRefreshTask?.cancel()
            return origin
        }
        XCTAssertNil(mcpOrigin)
    }

    /// The queued-interrupt settle must outlive reply finalization: when `endActiveAssistantSegment`
    /// runs its flag-only batch after the input settled, the retained record stays offerable.
    func testLocalComposerQueuedInterruptOriginSurvivesReplyFinalizationBatch() async throws {
        let viewModel = try await makeSendingViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = await viewModel.session(for: tabID)
        try await installRestoredWriter(viewModel: viewModel, session: session)
        await AgentSessionActor.run {
            session.installLocalInputSeed(.init())
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            session.runState = .running
            session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let claim = try await composerClaim(viewModel: viewModel, session: session, text: "W1")
        addTeardownBlock { _ = await AgentSessionActor.run { viewModel.test_linkExecution.releaseComposerSubmitClaim(claim) } }
        let result = await viewModel.submitClaimedComposerUserTurn(text: "W1", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)

        try await AgentSessionActor.run {
            let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
            XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
            XCTAssertTrue(session.localInputIndex.records.contains { $0.itemID == composerRow.id })
            let epoch = session.localInputIndex.epoch
            let producedThrough = session.localInputIndex.producedThrough

            // The reply arrives and streams; its finalization touches no tracked membership or content.
            var reply = AgentChatItem.assistant("W1 sent", sequenceIndex: session.nextSequenceIndex)
            reply.isStreaming = true
            session.appendItem(reply)
            viewModel.test_stream.endActiveAssistantSegment(session)

            XCTAssertEqual(
                session.localInputIndex.epoch,
                epoch,
                "flag-only reply finalization must not rotate the local-input epoch"
            )
            XCTAssertEqual(session.localInputIndex.producedThrough, producedThrough)
            let snapshot = try XCTUnwrap(session.localInputIndex.snapshot)
            XCTAssertTrue(snapshot.records.contains { $0.itemID == composerRow.id && $0.content?.text != nil })

            session.agentTask?.cancel()
            session.saveDebounceTask?.cancel()
            session.derivedTranscriptRefreshTask?.cancel()
        }
    }

    private struct FirstSend {
        let viewModel: AgentModeViewModel
        let controller: RecordingComposerCodexController
        let source: AgentModeViewModel.TabSession
        let destination: AgentModeViewModel.TabSession
        let claim: AgentModeViewModel.AgentComposerSubmitClaim
        let text: String
    }

    /// A draft in an unbound tab, and the already bound chat that its first send will open.
    private func makeFirstSend(
        presented: Bool = false, prepare: @AgentSessionActor @Sendable (AgentModeViewModel, AgentTabSession) -> Void = { _, _ in }
    ) async throws -> FirstSend {
        let controller = RecordingComposerCodexController()
        let viewModel = try await makeSendingViewModel(codexController: controller)
        let source = await viewModel.session(for: UUID())
        let sourceTabID = source.tabID
        viewModel.test_setCurrentTabIDOverride(sourceTabID)
        let destination = await viewModel.session(for: UUID())
        try await installRestoredWriter(viewModel: viewModel, session: destination)
        let text = "Open a new chat for this"
        await AgentSessionActor.run {
            source.selectedAgent = .codexExec
            source.selectedModelRaw = "gpt-6.1-sol-high"
            prepare(viewModel, source)
            viewModel.test_runtimeHost.w25StoreDraftText(tabID: sourceTabID, text: text, acknowledgingThrough: 0, publish: { _, _ in })
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: source)
        }
        return try await .init(
            viewModel: viewModel, controller: controller, source: source, destination: destination,
            claim: composerClaim(viewModel: viewModel, session: source, text: text, presented: presented), text: text
        )
    }

    private func makeSendingViewModel(
        codexController: (any CodexSessionControlling)? = nil, prompt: PromptViewModel? = nil
    ) async throws -> AgentModeViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                if let codexController { return codexController }
                preconditionFailure("This test must not start Codex")
            },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") },
            testPromptManager: prompt
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        addTeardownBlock {
            await Task { @AgentSessionActor in
                for session in viewModel.test_sessions.values {
                    await viewModel.test_runtimeHost.codexCoordinator.shutdownCodexSession(session)
                    session.saveDebounceTask?.cancel()
                }
            }.value
            try? FileManager.default.removeItem(at: root)
        }
        return viewModel
    }

    /// These isolated fixtures have no workspace manager. Give their restored payload
    /// a real workspace-qualified runtime binding rather than admitting an unscoped presenter.
    private func installRestoredWriter(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession
    ) async throws {
        let sessionID = UUID()
        let rejection = await AgentSessionActor.run { () -> AgentSessionRuntimeStore.BindingRejection? in
            let rejection = viewModel.test_runtimeScope.bindingRejection(sessionID, on: session)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            return rejection
        }
        XCTAssertNil(rejection)
        let rawCommand = try await viewModel.runtimeCommand(sessionID: sessionID)
        let command = try XCTUnwrap(rawCommand)
        let (sameSession, isCurrent) = await AgentSessionActor.run {
            (command.writer.session === session, command.isCurrent)
        }
        XCTAssertTrue(sameSession)
        XCTAssertTrue(isCurrent)
    }

    private func composerClaim(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession,
        text: String,
        presented: Bool = false
    ) async throws -> AgentModeViewModel.AgentComposerSubmitClaim {
        await AgentSessionActor.run {
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text
        )
        let result = presented
            ? await viewModel.claimComposerSubmitForImmediatePresentation(attempt, requireActiveTabOwnership: false)
            : await viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        guard case let .claimed(claim) = result else {
            throw NSError(domain: "AgentComposerSubmissionAttemptTests", code: 1)
        }
        return claim
    }

    func testTypingAndPressingStopDuringSlowFirstSendRestoresTextAheadOfNewerTyping() async throws {
        let send = try await makeFirstSend(presented: true)
        let viewModel = send.viewModel
        let sourceTabID = send.source.tabID
        let destinationTabID = send.destination.tabID
        let (entered, resumeCreation) = await AgentSessionActor.run {
            (AgentSessionLinkStopSignal<Bool>(), AgentSessionLinkStopSignal<Void>())
        }
        addTeardownBlock { await AgentSessionActor.run { resumeCreation.finish(()) } }
        let sending = Task { @MainActor in
            let result = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
                await AgentSessionActor.run { entered.finish(true) }
                await resumeCreation.value()
                return destinationTabID
            }
            await AgentSessionActor.run { entered.finish(false) }
            return result
        }
        guard await entered.value() else { return XCTFail("First send did not reach tab creation") }
        await AgentSessionActor.run {
            viewModel.test_runtimeHost.w25StoreDraftText(tabID: sourceTabID, text: "typed during send", acknowledgingThrough: 0, publish: { _, _ in })
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: send.source)
        }
        let target = await viewModel.makeRunCancelTarget(tabID: sourceTabID, session: send.source)
        let stopped = await viewModel.cancelAgentRun(target: target)
        XCTAssertTrue(stopped)
        await AgentSessionActor.run { resumeCreation.finish(()) }
        let result = await sending.value
        guard case .blocked = result else { return XCTFail("Stopped first send must not dispatch") }
        XCTAssertTrue(send.controller.submittedTurns.isEmpty)
        let (sourceHasUser, destHasUser, draftText, claimFinalized, startCancelNil) = await AgentSessionActor.run {
            (
                send.source.items.contains { $0.kind == .user },
                send.destination.items.contains { $0.kind == .user },
                viewModel.test_drafts.text(for: sourceTabID),
                send.claim.cancellation.isFinalized,
                send.source.composerStartCancellation == nil
            )
        }
        XCTAssertFalse(sourceHasUser)
        XCTAssertFalse(destHasUser)
        XCTAssertEqual(draftText, "\(send.text)\ntyped during send")
        XCTAssertTrue(viewModel.ui.composer.pendingSubmissions.isEmpty)
        XCTAssertTrue(claimFinalized)
        XCTAssertTrue(startCancelNil)
    }

    func testStopAdmitsInPlaceBoundFirstSendRenderedBeforeBinding() async throws {
        let send = try await makeFirstSend(presented: true)
        let viewModel = send.viewModel, source = send.source
        let sourceTabID = source.tabID
        let initialSessionID = await AgentSessionActor.run { source.activeAgentSessionID }
        XCTAssertNil(initialSessionID)
        let target = await viewModel.makeRunCancelTarget(tabID: sourceTabID, session: source)
        XCTAssertNil(target.expectedActiveAgentSessionID)
        XCTAssertEqual(target.expectedPendingComposerAttemptID, send.claim.attempt.id)

        let workspaceID = UUID()
        try await AgentSessionActor.run {
            let creation = AgentSessionCreationClaim(workspaceID: workspaceID)
            source.installPersistentSessionBinding(.init(tabID: sourceTabID, sessionID: creation.sessionID, workspaceID: workspaceID))
            let handle = try XCTUnwrap(source.acceptFreshCreation(creation, workspaceID: workspaceID))
            let command = try send.claim.scope.admit(session: source, expectedWorkspaceID: workspaceID, requirement: .creation(handle))
            send.claim.scope.submissions.bindFirstSendInPlace(send.claim, writer: command.writer)
            viewModel.test_runtimeHost.w25StoreDraftText(tabID: sourceTabID, text: "typed during send", acknowledgingThrough: 0, publish: { _, _ in })
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: source)
        }

        let stopped = await viewModel.cancelAgentRun(target: target)
        XCTAssertTrue(stopped)
        let (isWithdrawn, isFinalized, activeAttempt, draftText) = await AgentSessionActor.run {
            (
                send.claim.cancellation.isWithdrawn,
                send.claim.cancellation.isFinalized,
                source.activeComposerSubmitAttempt,
                viewModel.test_drafts.text(for: sourceTabID)
            )
        }
        XCTAssertTrue(isWithdrawn)
        XCTAssertTrue(isFinalized)
        XCTAssertNil(activeAttempt)
        XCTAssertEqual(draftText, "\(send.text)\ntyped during send")
        XCTAssertTrue(send.controller.submittedTurns.isEmpty)
    }
}

private final class RecordingComposerCodexController: CodexSessionControllerPassiveStubDefaults, @unchecked Sendable {
    struct Submission: Equatable {
        let text: String
        let attachments: [AgentFileAttachment]
        var expectedTurnID: String?
        var model: String?
        var effort: String?
    }

    private let lock = NSLock()
    private var submissions: [Submission] = []
    private var active = false
    private let stream = AsyncStream<CodexNativeSessionController.Event>.makeStream()
    var hasActiveThread: Bool {
        lock.withLock { active }
    }

    var events: AsyncStream<CodexNativeSessionController.Event> {
        stream.stream
    }

    var submittedTurns: [Submission] {
        lock.withLock { submissions }
    }

    func steerUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt {
        lock.withLock { submissions.append(.init(text: text, attachments: attachments, expectedTurnID: expectedTurnID)) }
        return CodexTurnSteerReceipt(acceptedTurnID: expectedTurnID)
    }

    func startOrResume(
        existing _: CodexNativeSessionController.SessionRef?,
        baseInstructions _: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        lock.withLock { active = true }
        return .init(conversationID: "composer-send-test", rolloutPath: nil, model: model, reasoningEffort: reasoningEffort)
    }

    func startUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexTurnStartReceipt {
        lock.withLock {
            submissions.append(.init(text: text, attachments: attachments, model: model, effort: reasoningEffort))
        }
        return CodexTurnStartReceipt(provisionalSubmissionID: "composer-send-test")
    }

    func shutdown() async {
        lock.withLock { active = false }
        stream.continuation.finish()
    }
}

// MARK: - Slash-command composer suggestions

@MainActor
final class AgentSlashCommandSuggestionsTests: XCTestCase {
    func testClaudeCompactIsDiscoverableAndPrefixFiltered() async {
        let viewModel = await makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode

        let fresh = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertFalse(fresh.contains { $0.relativePath == "compact" })
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = .claudeCode
            session.providerSessionID = "   "
            return session
        }
        await viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)
        let emptyConversation = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertTrue(emptyConversation.isEmpty)
        await AgentSessionActor.run {
            session.providerSessionID = "restored-conversation"
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let all = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertEqual(all.first?.relativePath, "compact")
        let filtered = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertEqual(filtered.first?.displayName, "/compact")
        let unrelated = await viewModel.slashSkillSuggestions(for: "zz-no-command")
        XCTAssertFalse(unrelated.contains { $0.relativePath == "compact" })
        let explicitSkill = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertFalse(explicitSkill.contains { $0.subtitle == "Compact Claude Code conversation context" })
    }

    func testClaudeBuiltinDoesNotLeakIntoOtherProviderMenus() async {
        let viewModel = await makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        for provider: AgentProviderKind in [.codexExec, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .cursor, .openCode, .grokBuild, .devin, .antigravity] {
            viewModel.selectedAgent = provider
            let suggestions = await viewModel.slashSkillSuggestions(for: "comp")
            XCTAssertFalse(suggestions.contains { $0.subtitle == "Compact Claude Code conversation context" }, provider.rawValue)
        }
    }

    func testActiveClaudeRuntimeCommandsReachMenuButNotOtherProviders() async {
        let viewModel = await makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = .claudeCode
            session.providerSessionID = "restored-conversation"
            session.claudeController = SlashSuggestionRuntime()
            return session
        }
        await viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let claude = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(claude.map(\.relativePath), ["context"])
        await AgentSessionActor.run {
            session.selectedAgent = .cursor
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let cursor = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertFalse(cursor.contains { $0.relativePath == "context" })
    }

    func testSuspendedRuntimeLookupCannotPublishAfterProviderSwitch() async {
        let viewModel = await makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let started = expectation(description: "runtime command lookup started")
        let runtime = SlashSuggestionRuntime(holdLookup: true, onLookup: { started.fulfill() })
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = .claudeCode
            session.claudeController = runtime
            return session
        }
        await viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let pending = Task { await viewModel.slashSkillSuggestions(for: "context") }
        await fulfillment(of: [started], timeout: 2)
        await AgentSessionActor.run {
            session.selectedAgent = .cursor
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        await runtime.releaseLookup()
        let stale = await pending.value
        XCTAssertTrue(stale.isEmpty)
    }

    func testAdvertisedCommandsAreMergedAndDeduplicatedWithCompactFallback() {
        let commands: [NativeAgentRuntimeSlashCommand] = [
            .init(name: "context", description: "Show context", argumentHint: "[detail]"),
            .init(name: "compact", description: "Provider compact", argumentHint: ""),
            .init(name: "CONTEXT", description: "Duplicate", argumentHint: "")
        ]
        let all = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: commands, canCompact: true)
        XCTAssertEqual(all.map(\.relativePath), ["compact", "context"])
        XCTAssertEqual(all.last?.subtitle, "Show context — [detail]")
        let filtered = AgentModeViewModel.claudeSlashCommandSuggestions(for: " CON ", runtimeCommands: commands, canCompact: true)
        XCTAssertEqual(filtered.map(\.relativePath), ["context"])
    }

    func testExactAdvertisedCommandSurvivesSuggestionLimit() {
        var commands = (0 ..< 80).map {
            NativeAgentRuntimeSlashCommand(name: "context-\($0)", description: "Related command", argumentHint: "")
        }
        commands.append(.init(name: "context", description: "Exact command", argumentHint: ""))
        let native = AgentModeViewModel.claudeSlashCommandSuggestions(for: "context", runtimeCommands: commands, canCompact: true)
        let suggestions = AgentModeViewModel.mergeClaudeSlashSuggestions(native: native, skills: [], query: "context")
        XCTAssertEqual(suggestions.count, 6)
        XCTAssertEqual(suggestions.first?.relativePath, "context")
        XCTAssertEqual(suggestions.count(where: { $0.relativePath == "context" }), 1)
    }

    func testCompactSkillCollisionKeepsNativeCommandAndExplicitSkillSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let commands = root.appendingPathComponent(".claude/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try "Local compact instructions".write(to: commands.appendingPathComponent("compact.md"), atomically: true, encoding: .utf8)
        try "---\ndescription: Local context skill\n---\nLocal context instructions".write(to: commands.appendingPathComponent("context.md"), atomically: true, encoding: .utf8)
        let catalog = await AgentSessionActor.run { AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home")) }
        let viewModel = await makeViewModel(root: root, catalog: catalog)
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = .claudeCode
            session.providerSessionID = "restored-conversation"
            session.claudeController = SlashSuggestionRuntime()
            return session
        }
        await viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let skillCatalog = viewModel.skillCatalog
        let perfRecorder = viewModel.perfRecorder
        func resolvedSlashSkillNames(in text: String, agentKind: AgentProviderKind) async -> [String] {
            await AgentSessionActor.run {
                let inputRuntime = viewModel.test_runtimeHost.w25ProviderInputRuntime {
                    viewModel.test_runtimeScope.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
                }
                return inputRuntime.resolvedSlashSkillInvocations(in: text, agentKind: agentKind).map(\.definition.name)
            }
        }

        let suggestions = await viewModel.slashSkillSuggestions(for: "compact")
        XCTAssertEqual(suggestions.map(\.relativePath), ["compact", "skill:compact"])
        let claudeCompactNames = await resolvedSlashSkillNames(in: "/compact", agentKind: .claudeCode)
        XCTAssertTrue(claudeCompactNames.isEmpty)
        let explicitSkillNames = await resolvedSlashSkillNames(in: "/skill:compact", agentKind: .claudeCode)
        XCTAssertEqual(explicitSkillNames.first, "compact")
        let explicit = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertEqual(explicit.map(\.relativePath), ["skill:compact"])
        let cursorCompactNames = await resolvedSlashSkillNames(in: "/compact", agentKind: .cursor)
        XCTAssertEqual(cursorCompactNames.first, "compact")
        // Deliberate compatibility policy: a local skill shadows even an advertised
        // non-compact built-in. The displayed local row must match actual expansion.
        let context = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(context.map(\.relativePath), ["context"])
        XCTAssertEqual(context.first?.subtitle, "Local context skill")
        let claudeContextNames = await resolvedSlashSkillNames(in: "/context", agentKind: .claudeCode)
        XCTAssertEqual(claudeContextNames.first, "context")
        XCTAssertFalse(context.first?.submitsOnExactEnter ?? true)
        await AgentSessionActor.run {
            session.selectedAgent = .cursor
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let claudeCompactAfter = await resolvedSlashSkillNames(in: "/compact", agentKind: .claudeCode)
        XCTAssertTrue(claudeCompactAfter.isEmpty)
        let cursorCompactAfter = await resolvedSlashSkillNames(in: "/compact", agentKind: .cursor)
        XCTAssertEqual(cursorCompactAfter.first, "compact")
    }

    func testLargeRuntimeMenuRetainsLocalSkillAfterDeduplication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let commands = root.appendingPathComponent(".claude/commands", isDirectory: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try "---\ndescription: Local review skill\n---\nReview instructions".write(to: commands.appendingPathComponent("review-local.md"), atomically: true, encoding: .utf8)
        var runtimeCommands = (0 ..< 9).map {
            NativeAgentRuntimeSlashCommand(name: "review-\($0)", description: "Runtime review", argumentHint: "", builtin: true)
        }
        runtimeCommands.append(.init(name: "review-local", description: "Runtime duplicate", argumentHint: ""))
        let commandsSnapshot = runtimeCommands
        let catalog = await AgentSessionActor.run { AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home")) }
        let viewModel = await makeViewModel(root: root, catalog: catalog)
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: UUID())
            session.selectedAgent = .claudeCode
            session.providerSessionID = "existing-conversation"
            session.claudeController = SlashSuggestionRuntime(commands: commandsSnapshot)
            return session
        }
        await viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let suggestions = await viewModel.slashSkillSuggestions(for: "review")
        XCTAssertEqual(suggestions.count, 6)
        XCTAssertEqual(Set(suggestions.map(\.relativePath)).count, 6)
        XCTAssertEqual(suggestions.count(where: { $0.relativePath == "review-local" }), 1)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review-local" }?.subtitle, "Local review skill")
    }

    func testRuntimeBuiltinMarkerAndArgumentHintsControlExactEnterPolicy() {
        let snapshot = ClaudeNativeProcessSessionController.parseInitializeResponseSnapshot(from: ["commands": [
            ["name": "context", "description": "Context", "argumentHint": "", "builtin": true],
            ["name": "review", "description": "Review", "argumentHint": "<file>", "builtin": true],
            ["name": "review-skill", "description": "Skill", "argumentHint": ""],
            ["name": "compact", "description": "Compact", "argumentHint": "", "builtin": true]
        ]])
        let suggestions = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: snapshot.commands, canCompact: false)
        XCTAssertEqual(suggestions.first { $0.relativePath == "context" }?.submitsOnExactEnter, true)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review" }?.submitsOnExactEnter, false)
        XCTAssertEqual(suggestions.first { $0.relativePath == "review-skill" }?.submitsOnExactEnter, false)
        XCTAssertFalse(suggestions.contains { $0.relativePath == "compact" })
        let compactWithHint = AgentModeViewModel.claudeSlashCommandSuggestions(for: "", runtimeCommands: [
            .init(name: "compact", description: "Compact", argumentHint: "[instructions]", builtin: true)
        ], canCompact: true)
        XCTAssertEqual(compactWithHint.first?.submitsOnExactEnter, false)
    }

    private func makeViewModel(root: URL? = nil, catalog: AgentSkillCatalog? = nil) async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root?.path,
            skillCatalog: catalog,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Slash suggestions must not start Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "slash suggestions test") }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }
}

/// Command discovery is a cached runtime read, not a provider launch or model turn.
private actor SlashSuggestionRuntime: NativeAgentRuntimeControlling {
    var hasActiveSession = true
    var hasTurnInFlight = false
    var events: AsyncStream<NativeAgentRuntimeEvent> {
        AsyncStream { $0.finish() }
    }

    private let commands: [NativeAgentRuntimeSlashCommand]
    private let holdLookup: Bool
    private let onLookup: (@Sendable () -> Void)?
    private var lookupContinuation: CheckedContinuation<Void, Never>?
    private var lookupReleased = false

    init(
        commands: [NativeAgentRuntimeSlashCommand] = [.init(name: "context", description: "Show runtime context", argumentHint: "", builtin: true)],
        holdLookup: Bool = false,
        onLookup: (@Sendable () -> Void)? = nil
    ) {
        self.commands = commands
        self.holdLookup = holdLookup
        self.onLookup = onLookup
    }

    func availableSlashCommands() async -> [NativeAgentRuntimeSlashCommand] {
        onLookup?()
        if holdLookup, !lookupReleased {
            await withCheckedContinuation { lookupContinuation = $0 }
        }
        return commands
    }

    func releaseLookup() {
        lookupReleased = true
        lookupContinuation?.resume()
        lookupContinuation = nil
    }

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}
    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        .init(sessionID: "slash-test")
    }

    func applyModelAndEffort(model: String?, effortLevel: NativeAgentRuntimeEffortLevel?) {}
    func shutdown() {
        hasActiveSession = false
    }

    func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) {}

    func startOrResume(existingSessionID: String?, model: String?, effortLevel: NativeAgentRuntimeEffortLevel?, systemPromptOverride: String?) -> NativeAgentRuntimeSessionRef {
        preconditionFailure("Slash suggestions must not start a provider")
    }

    func sendUserMessage(_ text: String) -> UUID {
        preconditionFailure("Slash suggestions must not send provider messages")
    }

    func interruptTurn(reason: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }
}

// MARK: - Workflow availability

@MainActor
final class WorkflowAvailabilityTests: XCTestCase {
    func testIncompleteWorkflowReadsKeepFavoritesUntilACompleteScanConfirmsRemoval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "WorkflowFavorites-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let id = UUID()
        let favorite = "custom-\(id.uuidString)"
        let key = "AgentWorkflowStore.featuredWorkflowIDs"
        defaults.set([favorite], forKey: key)
        defaults.set(3, forKey: "AgentWorkflowStore.featuredDefaultsVersion")

        let store = AgentWorkflowStore(workflowsDirectoryURL: directory, userDefaults: defaults)
        XCTAssertEqual(defaults.stringArray(forKey: key), [favorite])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = directory.appendingPathComponent("workflow-\(id.uuidString).md")
        try Data([0xFF, 0xFE, 0xFF]).write(to: original)
        try Data("Other".utf8).write(to: directory.appendingPathComponent("other.md"))
        store.refresh()
        XCTAssertEqual(store.customWorkflows.count, 1)
        let other = try XCTUnwrap(store.customWorkflows.first)
        store.toggleFeatured(other)
        XCTAssertEqual(defaults.stringArray(forKey: key), [favorite, other.id])

        try Data("Recovered".utf8).write(to: original)
        store.refresh()
        XCTAssertEqual(store.featuredWorkflows.map(\.id), [favorite, other.id])
        try FileManager.default.removeItem(at: original)
        store.refresh()
        XCTAssertEqual(defaults.stringArray(forKey: key), [other.id])
    }

    func testUnavailableWorkflowPreservesManualSelectionAndDraft() async throws {
        let fixture = try await makeFixture(presented: false)
        let vm = fixture.viewModel
        let tabID = fixture.session.tabID
        await AgentSessionActor.run {
            fixture.session.selectedWorkflow = AgentWorkflow.review.definition
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: fixture.session)
        }
        let network = ServerNetworkManager.shared
        let previous = network.toolsGloballyEnabled
        let hidden = AgentWorkflowStore.shared.hiddenBuiltInIDs
        let featured = AgentWorkflowStore.shared.featuredWorkflowIDs
        await network.setEnabled(false)
        let result = await vm.submitUserTurn(text: Self.text, tabID: tabID)
        XCTAssertEqual(result, .blocked(message: AgentWorkflowAvailability.Reason.mcpDisabled.message))
        let (selectedWorkflow, draftText, itemsEmpty) = await AgentSessionActor.run {
            (fixture.session.selectedWorkflow, fixture.session.draftText, fixture.session.items.isEmpty)
        }
        XCTAssertEqual(selectedWorkflow, AgentWorkflow.review.definition)
        XCTAssertEqual(draftText, Self.text)
        XCTAssertTrue(itemsEmpty)
        await network.setEnabled(previous)
        await AgentSessionActor.run {
            fixture.session.selectedWorkflow = nil
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: fixture.session)
        }
        let submittedResult = await vm.submitUserTurn(text: Self.text, tabID: tabID)
        XCTAssertEqual(submittedResult, .submitted)
        XCTAssertEqual(AgentWorkflowStore.shared.hiddenBuiltInIDs, hidden)
        XCTAssertEqual(AgentWorkflowStore.shared.featuredWorkflowIDs, featured)
    }

    func testWorkflowAvailabilityUsesTargetLineageAndRoleToolPolicy() {
        func availability(_ role: AgentModelCatalog.TaskLabelKind?, parented: Bool, controlled: Bool) -> AgentWorkflowAvailability {
            .evaluate(
                .refactor,
                routeToolSupport: .unrestricted,
                sessionPolicy: .init(taskLabelKind: role, isParented: parented, isMCPControlled: controlled),
                disabledToolNames: [],
                isMCPEnabled: true
            )
        }
        XCTAssertEqual(availability(nil, parented: true, controlled: true), .unavailable(.missingRouteCapabilities(["agent_run"])))
        for role in [AgentModelCatalog.TaskLabelKind.pair, .engineer, .design] {
            XCTAssertEqual(availability(role, parented: false, controlled: false), .unavailable(.missingRouteCapabilities(["agent_run"])))
            XCTAssertEqual(availability(role, parented: false, controlled: true), .available)
        }
        XCTAssertEqual(availability(nil, parented: false, controlled: false), .available)
        if case .available = availability(.explore, parented: false, controlled: true) { XCTFail("Explore has no external-control exception") }
    }

    func testIndependentWorkflowPromptsKeepFileHousekeepingWithoutSessionManagement() {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        for workflow in AgentWorkflow.allCases {
            let rendered = workflow.definition.wrapUserText("Task", housekeeping: support.workflowHousekeeping(enabled: true))
            XCTAssertFalse(rendered.contains("cleanup_sessions"), workflow.rawValue)
            XCTAssertFalse(rendered.contains("list_sessions"), workflow.rawValue)
            if [.deepPlan, .orchestrate, .optimize].contains(workflow) {
                XCTAssertEqual(rendered.components(separatedBy: "action: \"delete\"").count, 2, workflow.rawValue)
                XCTAssertEqual(workflow.definition.wrapUserText("Task").components(separatedBy: "cleanup_sessions").count, 2, workflow.rawValue)
            }
            if workflow == .investigate {
                XCTAssertTrue(rendered.contains("`agent_explore` only if its route offers it. Otherwise it performs those checks itself."))
            }
        }
    }

    func testDeepPlanCanAskInChatAndUseDirectPlanningAfterDiscovery() {
        let support = MCPRouteToolSupport.restricted(
            supportedToolNames: ["context_builder", "ask_oracle", "file_actions", "agent_run", "read_file"],
            projections: ["file_actions": .init(operations: ["create"])],
            contextBuilderCapabilities: .init(responseTypes: [.clarify], supportsExport: false)
        )
        XCTAssertEqual(AgentWorkflowAvailability.evaluate(
            .deepPlan, routeToolSupport: support, disabledToolNames: ["ask_user"], isMCPEnabled: true
        ), .available)
        XCTAssertEqual(AgentWorkflowAvailability.evaluate(
            .deepPlan, routeToolSupport: support, disabledToolNames: ["ask_oracle"], isMCPEnabled: true
        ), .unavailable(.disabledTools(["ask_oracle"])))
        let request = "Plan the migration with just one Oracle"
        let message = AgentWorkflow.deepPlan.definition.wrapUserText(request, housekeeping: support.workflowHousekeeping(enabled: true))
        XCTAssertEqual(message.components(separatedBy: request).count, 2)
        XCTAssertTrue(message.contains("`ask_oracle`"))
        XCTAssertTrue(message.contains("additional_oracles: []"))
        XCTAssertFalse(message.contains("response_type: \"plan\""))
        XCTAssertFalse(message.contains("action: \"delete\""))
        XCTAssertFalse(message.contains("ask_user"))
    }

    func testCoordinatorCanDelegateWithoutEditingOrPolling() {
        let support = MCPRouteToolSupport.restricted(
            supportedToolNames: ["context_builder", "agent_manage", "agent_run"],
            projections: [
                "agent_manage": .init(operations: ["list_agents"]),
                "agent_run": .init(operations: ["start", "wait", "steer"])
            ],
            contextBuilderCapabilities: .init(responseTypes: [.plan], supportsExport: true)
        )
        XCTAssertEqual(AgentWorkflowAvailability.evaluate(
            .orchestrate, routeToolSupport: support, disabledToolNames: ["apply_edits"], isMCPEnabled: true
        ), .available)
        let message = AgentWorkflow.orchestrate.definition.wrapUserText("Task", housekeeping: support.workflowHousekeeping(enabled: true))
        XCTAssertTrue(message.contains("`agent_run op=poll` where available"))
        XCTAssertTrue(message.contains("Never restart while its state is uncertain"))
    }

    func testWorkflowAvailabilityUsesDeclaredCapabilities() {
        let expected: [AgentWorkflow: [AgentWorkflow.Requirement]] = [
            .deepPlan: [.contextBuilder([.clarify]), .askOracle, .fileActions(["create"]), .agentRun(["start", "wait"]), .readFile],
            .investigate: [.contextBuilder([.question]), .askOracle, .agentRun(["start", "wait"]), .manageSelection(["add", "remove"])],
            .refactor: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .readFile],
            .review: [.contextBuilder([.review]), .git(["status", "log", "diff"])],
            .build: [.contextBuilder([.plan]), .fileTree, .applyEdits],
            .orchestrate: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .agentManage(["list_agents"])],
            .optimize: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .manageSelection(["set"]), .askOracle],
            .oracleExport: [.contextBuilder([.clarify]), .prompt(["export"])]
        ]
        for (workflow, tools): (AgentWorkflow, [String]) in [
            (.build, ["apply_edits"]), (.orchestrate, ["agent_run", "agent_manage"]), (.investigate, ["manage_selection"]), (.refactor, ["read_file"]), (.optimize, ["manage_selection", "ask_oracle", "agent_run"])
        ] {
            for tool in tools {
                XCTAssertEqual(AgentWorkflowAvailability.evaluate(
                    workflow,
                    routeToolSupport: .unrestricted,
                    disabledToolNames: [tool],
                    isMCPEnabled: true
                ), .unavailable(.disabledTools([tool])))
            }
        }
        for (workflow, operation): (AgentWorkflow, String) in [(.investigate, "add"), (.investigate, "remove"), (.optimize, "set"), (.optimize, "steer")] {
            let tool = operation == "steer" ? "agent_run" : "manage_selection"
            let support = MCPRouteToolSupport.restricted(
                supportedToolNames: Set(workflow.requirements.map(\.toolName)),
                projections: [tool: .init(operations: Set(["start", "wait", "steer", "add", "remove", "set"]).subtracting([operation]))],
                contextBuilderCapabilities: .init(responseTypes: [.question, .plan], supportsExport: true)
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(workflow, routeToolSupport: support, disabledToolNames: [], isMCPEnabled: true),
                .unavailable(.missingRouteCapabilities([tool]))
            )
        }
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport
        for builtin in AgentWorkflow.allCases {
            XCTAssertEqual(builtin.requirements, expected[builtin])
            XCTAssertEqual(AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: .unrestricted, disabledToolNames: [], isMCPEnabled: true), .available)
            let missingPrompt = AgentWorkflowAvailability.unavailable(.missingRouteCapabilities(["prompt"]))
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: support, disabledToolNames: [], isMCPEnabled: true),
                builtin == .oracleExport ? missingPrompt : .available
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: support, disabledToolNames: ["context_builder"], isMCPEnabled: true),
                builtin == .oracleExport ? missingPrompt : .unavailable(.disabledTools(["context_builder"]))
            )
            XCTAssertEqual(
                AgentWorkflowAvailability.evaluate(builtin, routeToolSupport: .unrestricted, disabledToolNames: ["context_builder"], isMCPEnabled: true),
                .unavailable(.disabledTools(["context_builder"]))
            )
        }
        let custom = AgentWorkflowDefinition(customID: UUID(), displayName: "custom", template: "Use context_builder and ask_oracle")
        let list = AgentManageMCPToolService.listWorkflows([AgentWorkflow.oracleExport.definition, custom], routeToolSupport: support, disabledToolNames: [])
        XCTAssertEqual(list.objectValue?["workflows"]?.arrayValue, [.object([
            "id": .string(custom.id), "name": .string(custom.displayName), "source": .string("custom"),
            "icon": .string(custom.iconName), "description": .null, "tooltip": .null
        ])])
        XCTAssertEqual(AgentWorkflowAvailability.evaluate(custom.builtInWorkflow, routeToolSupport: .none, disabledToolNames: ["ask_oracle"], isMCPEnabled: false), .available)
    }

    func testWorkflowDecisionBoundariesAcrossClients() {
        for variant in [WorkflowPromptVariant.agent, .mcp, .cli] {
            let plan = RepoPromptWorkflowPrompts.render(id: .deepPlan, variant: variant)
            XCTAssertTrue(plan.contains("additional_oracles: []"))
            XCTAssertTrue(plan.contains("An explicit limit of one round rules out follow-ups"))
            XCTAssertTrue(plan.contains("additional_context_required"))
            XCTAssertFalse(plan.contains("ask_user"))
            let optimize = RepoPromptWorkflowPrompts.render(id: .optimize, variant: variant)
            XCTAssertTrue(optimize.contains("Before a sixth optimization attempt"))
            XCTAssertTrue(optimize.contains("explicit user approval for a new limit"))
            for id in [RepoPromptWorkflowID.review, .oracleExport] {
                let review = RepoPromptWorkflowPrompts.render(id: id, variant: variant)
                XCTAssertTrue(review.contains("all uncommitted changes"))
                XCTAssertTrue(review.contains("If the intended diff is missing or empty"))
            }
            let export = RepoPromptWorkflowPrompts.render(id: .oracleExport, variant: variant)
            XCTAssertTrue(export.contains("response_type: \"clarify\""))
            XCTAssertFalse(export.contains("response_type: \"review\""))
        }
    }

    func testBuiltInWorkflowsNameTheSwitchedOffFeature() {
        let refusal = "Context Builder is turned off. Turn it on in Settings → Context Builder."
        let features = OptionalFeatureSnapshot(stored: [.contextBuilder: false])
        for workflow in AgentWorkflow.allCases {
            XCTAssertEqual(AgentWorkflowAvailability.evaluate(
                workflow, routeToolSupport: .unrestricted, disabledToolNames: features.suppressedToolNames,
                features: features, isMCPEnabled: true
            ), .unavailable(.featureOff(refusal)), workflow.rawValue)
            // No built-in workflow uses the history tool.
            XCTAssertEqual(AgentWorkflowAvailability.evaluate(
                workflow, routeToolSupport: .unrestricted, disabledToolNames: ["history"],
                features: OptionalFeatureSnapshot(stored: [.history: false]), isMCPEnabled: true
            ), .available, workflow.rawValue)
        }
        XCTAssertEqual(AgentWorkflowAvailability.Reason.featureOff(refusal).message, refusal)
    }

    func testWorkflowHousekeepingRespectsPreferenceAndIndividualCapabilities() {
        let support = MCPIndependentHostCapabilities.independentRouteToolSupport.workflowHousekeeping(enabled: true)
        let hosted = AgentWorkflow.orchestrate.definition.wrapUserText("Task", housekeeping: support)
        XCTAssertFalse(hosted.contains("list_sessions"))
        XCTAssertFalse(hosted.contains("cleanup_sessions"))
        XCTAssertTrue(hosted.contains("action: \"delete\""))
        XCTAssertTrue(hosted.contains("Never replay a committed or uncertain mutation"))

        for enabled in [false, true] {
            for sessions in [false, true] {
                for files in [false, true] {
                    for id: RepoPromptWorkflowID in [.orchestrate, .optimize, .deepPlan, .refactor, .investigate] {
                        let text = RepoPromptWorkflowPrompts.render(
                            id: id,
                            variant: .agent,
                            housekeeping: .init(enabled: enabled, sessionCleanupAvailable: sessions, fileDeletionAvailable: files)
                        )
                        XCTAssertTrue(text.contains("Before a paid call"), id.rawValue)
                        XCTAssertTrue(text.contains("Never replay a committed or uncertain mutation"), id.rawValue)
                        XCTAssertTrue(text.contains("Retry once only"), id.rawValue)
                        XCTAssertEqual(text.contains("agent_run op=poll"), !(enabled && sessions), id.rawValue)
                        XCTAssertEqual(text.contains("list_sessions"), enabled && sessions, id.rawValue)
                        XCTAssertEqual(text.contains("cleanup_sessions"), enabled && sessions, id.rawValue)
                        let cleansExports = id == .deepPlan || (enabled && [.orchestrate, .optimize].contains(id))
                        XCTAssertEqual(text.contains("action: \"delete\""), cleansExports && files, id.rawValue)
                    }
                }
            }
        }
    }

    func testUnsubmittedDraftReturnsWhenComposerCloses() async throws {
        let fixture = try await makeFixture()
        let tabID = fixture.session.tabID
        fixture.viewModel.withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        try await AsyncTestWait.waitUntil("unpublished submission withdrawn") {
            await AgentSessionActor.run { fixture.claim.cancellation.isWithdrawn }
        }
        let (isWithdrawn, draftText) = await AgentSessionActor.run {
            (fixture.claim.cancellation.isWithdrawn, fixture.viewModel.test_drafts.text(for: tabID))
        }
        XCTAssertTrue(isWithdrawn)
        XCTAssertEqual(draftText, Self.text)
    }

    private nonisolated static let text = "Review the parser for correctness and edge cases"

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let claim: AgentModeViewModel.AgentComposerSubmitClaim
    }

    /// - Parameter presented: moves the draft into a pending send, as pressing Return does.
    private func makeFixture(presented: Bool = true) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Workflow tests must not launch Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        let workspace = WorkspaceModel(id: UUID(), dateModified: Date(), name: "Workflows", repoPaths: [root.path], lastUsed: Date(), composeTabs: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = await viewModel.session(for: tabID)
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.selectedModelRaw = "claude-opus-5-5"
            session.selectedClaudeEffortRaw = "high"
            viewModel.test_runtimeHost.w25StoreDraftText(tabID: tabID, text: Self.text, acknowledgingThrough: 0, publish: { _, _ in })
            viewModel.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: Self.text)
        let result = presented
            ? await viewModel.claimComposerSubmitForImmediatePresentation(attempt)
            : await viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        guard case let .claimed(claim) = result else {
            throw NSError(domain: "WorkflowAvailabilityTests", code: 1)
        }
        addTeardownBlock {
            _ = await AgentSessionActor.run { viewModel.test_linkExecution.releaseComposerSubmitClaim(claim) }
            await viewModel.test_retireAndCancelFixture()
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(viewModel: viewModel, session: session, claim: claim)
    }
}

/// Frozen current-main projection, retained only as the equivalence oracle for this refactor.
@MainActor
private extension AgentModeViewModel {
    func referenceCurrentComposerProps(tabID explicitTabID: UUID? = nil) -> AgentComposerProps {
        let tabID = explicitTabID ?? currentTabID
        let session = tabID.flatMap { sessions[$0] }
        let tabSnapshot = tabID.flatMap { runtimeHost.w25_cachedTabSnapshot(for: $0) }
        let isMCPControlled = isMCPControlled(tabID: tabID)
        let isCodexRunActive: Bool = {
            guard selectedAgent == .codexExec, let tabID else { return false }
            return isTabRunning(tabID)
        }()
        let cancelTarget = composerRunCancelTarget(tabID: tabID)
        let submitTarget = makeComposerSubmitTarget(tabID: tabID, session: session)
        let acpControls = acpModelParameterControls(session: session)
        // Cursor's catalog can refresh while a run is active. Metadata disappearing must
        // not unlock a model/configuration already captured by that run.
        let acpRunLocksModelControls = tabSnapshot?.runState.isActive == true
            && (selectedAgent == .cursor || !acpControls.isEmpty)
        return AgentComposerProps(
            computerUse: computerUseComposerProps(session: session),
            imageAttachmentNotice: tabSnapshot?.composerSessionSnapshot?.imageAttachmentNotice,
            submitDisabledReason: composerSubmitDisabledReason(tabID: tabID, session: session),
            currentTabID: tabID,
            submitTarget: submitTarget,
            attachments: AgentAttachmentStripSnapshot(
                scopeTabID: tabID,
                attachments: pendingFileAttachments,
                taggedFileAttachments: pendingTaggedFileAttachments
            ),
            runState: runState,
            cancelTarget: cancelTarget,
            backgroundCancelTarget: composerOracleBackgroundCancelTarget(tabID: tabID),
            isAgentBusy: isAgentBusy,
            isWaitingForInstruction: isWaitingForInstruction,
            canUseLinkedAgentSession: hasLinkedAgentSession(for: tabID),
            isCurrentTabMCPControlled: isMCPControlled,
            areModelControlsDisabled: isMCPControlled || acpRunLocksModelControls,
            providerControls: activeProviderControlsBinding,
            isCodexRunActive: isCodexRunActive,
            hasAvailableAgentProviders: hasAvailableAgentProviders,
            canSendWithCurrentProvider: canSendWithCurrentProvider,
            unavailableSelectedAgentMessage: unavailableSelectedAgentMessage,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            selectedModelDisplayName: selectedModelDisplayName,
            selectedReasoningEffortRaw: selectedReasoningEffortRaw,
            selectedReasoningEffortDisplayName: selectedReasoningEffortDisplayName,
            acpModelParameterControls: acpControls,
            availableAgents: availableAgents,
            autoEditEnabled: autoEditEnabled,
            stagedSlashCommand: stagedSlashCommandProps(tabID: tabID),
            draftRestorationEvent: draftRestorationEvent.map(AgentDraftRestorationProps.init),
            fileTagLookupContextIdentity: agentWorkspaceLookupContextIdentity(tabID: tabID, session: session)
        )
    }
}

@MainActor
final class AgentComposerProjectionEquivalenceTests: XCTestCase {
    func testCurrentWorkspaceProjectionMatchesReferenceAcrossProvidersAndRunStates() async throws {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Projection must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "projection only") }
        )
        await vm.test_ensureRuntimeBootstrapped()
        vm.test_setSuppressesAgentSessionPersistence(true)
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let freshID = UUID()
        vm.test_setCurrentTabIDOverride(freshID)
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let tabID = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = await vm.session(for: tabID)
        await AgentSessionActor.run {
            session.hasLoadedPersistedState = true
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                session.saveDebounceTask?.cancel()
                session.persistedLoadTask?.cancel()
            }
        }
        for agent in [AgentProviderKind.claudeCode, .codexExec, .cursor] {
            for state in [AgentSessionRunState.idle, .running, .waitingForUser] {
                for managed in [false, true] {
                    await AgentSessionActor.run {
                        session.selectedAgent = agent
                        session.selectedModelRaw = AgentModelCatalog.defaultModelRaw(for: agent)
                        session.runState = state
                        session.isMCPOriginated = managed
                        session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/explicit.txt"), title: "explicit.txt", fileName: "explicit.txt")]
                        vm.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                    }
                    vm.updateBindingsFromSession(session)
                    try await AsyncTestWait.waitUntil("bindings reflect \(agent) \(state) \(managed)") {
                        vm.selectedAgent == agent && vm.runState == state && vm.statusPillsSessionSnapshot(for: tabID)?.runState == state
                    }
                    var expected = vm.referenceCurrentComposerProps()
                    // The pre-queue projection has no queue capability. This fixture has no Codex
                    // Computer Use or compaction. Without a prompt to steer, Cursor queues in any active state.
                    expected.canQueueWhileRunning = state == .running || (agent == .cursor && state.isActive)
                    expected.returnMustWait = agent == .cursor && state.isActive
                    XCTAssertEqual(vm.makeComposerProps(), expected, "\(agent) / \(state) / managed \(managed)")
                    var expectedStatus = vm.referenceCurrentStatusSnapshot()
                    if agent == .codexExec {
                        let pillSnapshot = try XCTUnwrap(vm.statusPillsSessionSnapshot(for: tabID))
                        let window = try XCTUnwrap(AgentCodexWindowProps(snapshot: pillSnapshot))
                        XCTAssertEqual(window.isBusy, state.isActive)
                        expectedStatus.codexWindow = window
                    }
                    XCTAssertEqual(vm.makeStatusPillsSnapshot(), expectedStatus, "Status \(agent) / \(state) / managed \(managed)")
                }
            }
        }
    }

    func testExplicitEditorSubjectAndCanonicalRestorationDoNotFollowForegroundTab() async throws {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Editor must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "editor only") }
        )
        await vm.test_ensureRuntimeBootstrapped()
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = await vm.session(for: foregroundID), target = await vm.session(for: targetID)
        addTeardownBlock {
            await AgentSessionActor.run {
                for session in [foreground, target] {
                    session.saveDebounceTask?.cancel()
                    session.persistedLoadTask?.cancel()
                }
            }
        }
        let subject = AgentComposerSubject.tab(targetID)
        XCTAssertTrue(subject.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(subject.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(AgentComposerSubject.currentTab.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertTrue(AgentComposerSubject.currentTab.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        let actions = AgentComposerActions.make(vm: vm, subject: subject, composerUI: AgentComposerUIStore(), windowID: 0)
        await AgentSessionActor.run {
            vm.test_runtimeHost.w25StoreDraftText(tabID: foregroundID, text: "foreground untouched", acknowledgingThrough: 0, publish: { _, _ in })
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: foreground)
        }
        actions.storeDraft(targetID, "newer typing", 0)
        try await AsyncTestWait.waitUntil("target draft stored") {
            await AgentSessionActor.run { vm.test_drafts.text(for: targetID) == "newer typing" }
        }
        await vm.restoreComposerDraftAsync(tabID: targetID, text: "rejected message\nnewer typing", message: "attachment refused", strategy: .replaceAlways)
        try await AsyncTestWait.waitUntil("target draft restored") {
            vm.draftRestorationEvent?.tabID == targetID
        }
        await AgentSessionActor.run {
            target.runState = .running
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: target)
        }
        vm.reportAttachmentFailures(tabID: targetID, [.init(fileName: "image.png", reason: "Unreadable")])
        try await AsyncTestWait.waitUntil("attachment notice published") {
            AgentComposerProjection.props(vm: vm, subject: subject).imageAttachmentNotice?.tabID == targetID
        }
        let props = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertEqual(props.imageAttachmentNotice?.tabID, targetID)
        if let notice = props.imageAttachmentNotice {
            actions.acknowledgeAttachmentNotice(notice)
            try await AsyncTestWait.waitUntil("attachment notice cleared") {
                AgentComposerProjection.props(vm: vm, subject: subject).imageAttachmentNotice == nil
            }
            XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: subject).imageAttachmentNotice)
        }
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).imageAttachmentNotice)
        XCTAssertEqual(props.draftRestorationEvent?.tabID, targetID)
        XCTAssertEqual(props.draftRestorationEvent?.text, "rejected message\nnewer typing")
        let foregroundDraft = await AgentSessionActor.run { vm.test_drafts.text(for: foregroundID) }
        XCTAssertEqual(foregroundDraft, "foreground untouched")
        XCTAssertEqual(vm.currentTabID, foregroundID)
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).draftRestorationEvent)
        actions.storeDraft(targetID, "rejected message\nnewer typing\nmore typing", 0)
        try await AsyncTestWait.waitUntil("target draft updated") {
            AgentComposerProjection.props(vm: vm, subject: subject).draftText == "rejected message\nnewer typing\nmore typing"
        }
        await vm.restoreComposerDraftAsync(tabID: foregroundID, text: "foreground rejection", message: "other tab", strategy: .replaceAlways)
        try await AsyncTestWait.waitUntil("foreground restoration superseded window signal") {
            vm.draftRestorationEvent?.tabID == foregroundID
        }
        let coalesced = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertNil(coalesced.draftRestorationEvent, "Another tab may supersede the window-global signal")
        XCTAssertEqual(coalesced.draftText, "rejected message\nnewer typing\nmore typing", "Exact editor must still observe all canonical restoration and newer text")
    }

    func testFreshComposerDefaultsReadSavedPreferenceRatherThanHistoricalTab() throws {
        let name = "CC-fresh-defaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(AgentProviderKind.cursor.rawValue, forKey: "agentMode.lastUsedAgent")
        defaults.set([AgentProviderKind.cursor.rawValue: AgentModel.cursorAuto.rawValue], forKey: "agentMode.lastUsedModelsByAgent")
        let fresh = AgentModeViewModel.freshComposerSelection(defaults: defaults)
        XCTAssertEqual(fresh.agent, .cursor)
        XCTAssertEqual(fresh.modelRaw, AgentModel.cursorAuto.rawValue)
    }

    func testExplicitSlashSuggestionsUseSubjectProviderWithoutActivatingIt() async {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Suggestions must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "suggestions only") }
        )
        await vm.test_ensureRuntimeBootstrapped()
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = await vm.session(for: foregroundID), target = await vm.session(for: targetID)
        addTeardownBlock {
            await AgentSessionActor.run {
                for session in [foreground, target] {
                    session.saveDebounceTask?.cancel()
                    session.persistedLoadTask?.cancel()
                }
            }
        }
        let expected = await AgentSessionActor.run {
            foreground.selectedAgent = .claudeCode
            target.selectedAgent = .codexExec
            target.codexConversationID = "fixture-thread"
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: foreground)
            vm.test_runtimeHost.w25_refreshSnapshotCache(for: target)
            return vm.test_runtimeHost.codexCoordinator.nativeSlashCommandSuggestions(for: target, query: "compact", limit: 1)
        }
        let actual = await vm.slashSkillSuggestions(for: "compact", tabID: targetID)
        XCTAssertFalse(expected.isEmpty)
        for suggestion in expected {
            XCTAssertTrue(actual.contains { $0.relativePath == suggestion.relativePath })
        }
        XCTAssertEqual(vm.currentTabID, foregroundID)
        let before = Set(vm.sessions.keys)
        let missing = await vm.slashSkillSuggestions(for: "", tabID: UUID())
        XCTAssertTrue(missing.isEmpty)
        XCTAssertEqual(Set(vm.sessions.keys), before)
    }

    func testWorkspaceActivationAdoptingAndRefusedGateSubmitTargetWithoutThrowawaySessions() async {
        struct StubPreparationFailure: Error {}

        let freshTab = ComposeTabState(id: UUID(), name: "Fresh")
        let workspace = WorkspaceModel(
            id: UUID(),
            dateModified: Date(),
            name: "Activation Composer Gate Fixture",
            repoPaths: [],
            lastUsed: Date(),
            composeTabs: [freshTab],
            activeComposeTabID: freshTab.id
        )
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Composer gate test must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "composer gate test") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        vm.test_setCurrentTabIDOverride(freshTab.id)

        let enteredPreparation = expectation(description: "entered canonicalWorkspaceHostPreparation")
        var releasePreparation: CheckedContinuation<Void, Never>?
        vm.canonicalWorkspaceHostPreparation = { _, _, _ in
            await withCheckedContinuation { continuation in
                releasePreparation = continuation
                enteredPreparation.fulfill()
            }
            throw StubPreparationFailure()
        }
        defer { releasePreparation?.resume() }

        let owner = vm.test_receiveWorkspaceSwitchNotification(workspace)
        let adoptionTask = Task { @MainActor in
            await vm.test_handleWorkspaceSwitch(workspace, owner: owner)
        }
        await fulfillment(of: [enteredPreparation], timeout: 2)

        // 1. Transient adopting: nil submitTarget, zero throwaway session churn, loading reason.
        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.refusedWorkspaceActivationOwner)
        XCTAssertNil(vm.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))
        XCTAssertTrue(vm.sessions.isEmpty)
        XCTAssertNil(vm.ui.composer.props.submitTarget)
        XCTAssertEqual(vm.ui.composer.props.submitDisabledReason, "Wait for this workspace to finish loading.")

        let adoptingPropsFirst = vm.makeComposerProps(tabID: freshTab.id)
        let adoptingPropsSecond = vm.makeComposerProps(tabID: freshTab.id)
        XCTAssertEqual(
            adoptingPropsFirst,
            adoptingPropsSecond,
            "Repeated composer syncs during adoption must not churn throwaway session identities"
        )
        XCTAssertNil(adoptingPropsFirst.submitTarget)
        XCTAssertEqual(adoptingPropsFirst.submitDisabledReason, "Wait for this workspace to finish loading.")

        // 2. Refused activation (#1866): nil submitTarget, distinct failure reason published to UI store.
        releasePreparation?.resume()
        releasePreparation = nil
        await adoptionTask.value

        XCTAssertEqual(vm.refusedWorkspaceActivationOwner, owner)
        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.makeComposerSubmitTarget(tabID: freshTab.id, session: nil))
        XCTAssertTrue(vm.sessions.isEmpty)

        let refusedPropsFirst = vm.makeComposerProps(tabID: freshTab.id)
        let refusedPropsSecond = vm.makeComposerProps(tabID: freshTab.id)
        XCTAssertEqual(refusedPropsFirst, refusedPropsSecond)
        XCTAssertNil(refusedPropsFirst.submitTarget)
        XCTAssertEqual(
            refusedPropsFirst.submitDisabledReason,
            AgentModeViewModel.workspaceActivationFailureMessage
        )
        XCTAssertEqual(
            vm.ui.composer.props.submitDisabledReason,
            AgentModeViewModel.workspaceActivationFailureMessage
        )
        XCTAssertNotEqual(refusedPropsFirst.submitDisabledReason, adoptingPropsFirst.submitDisabledReason)

        // 3. Retry re-entering preparation immediately replaces the stale refusal reason with loading state.
        let retryEnteredPreparation = expectation(description: "re-entered canonicalWorkspaceHostPreparation on Retry")
        var releaseRetryPreparation: CheckedContinuation<Void, Never>?
        vm.canonicalWorkspaceHostPreparation = { _, _, _ in
            await withCheckedContinuation { continuation in
                releaseRetryPreparation = continuation
                retryEnteredPreparation.fulfill()
            }
            throw StubPreparationFailure()
        }
        defer { releaseRetryPreparation?.resume() }

        let retryOwner = vm.test_receiveWorkspaceSwitchNotification(workspace)
        let retryTask = Task { @MainActor in
            await vm.test_handleWorkspaceSwitch(workspace, owner: retryOwner)
        }
        await fulfillment(of: [retryEnteredPreparation], timeout: 2)

        XCTAssertTrue(vm.isAwaitingWorkspaceAdoption)
        XCTAssertNil(vm.refusedWorkspaceActivationOwner)
        XCTAssertTrue(vm.sessions.isEmpty)
        XCTAssertNil(vm.ui.composer.props.submitTarget)
        XCTAssertEqual(vm.ui.composer.props.submitDisabledReason, "Wait for this workspace to finish loading.")

        releaseRetryPreparation?.resume()
        releaseRetryPreparation = nil
        await retryTask.value

        await vm.test_retireAndCancelFixture()
    }

    func testCanonicalWindowPreAdoptionBootstrapRefusesLegacyStartAndPostAdoptionSubmitsThroughIndependentHost() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalComposerSubmit-\(UUID().uuidString)", isDirectory: true)
        let repoURL = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-composer-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let reply = "Canonical composer reply."
        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode,
            commandPath: script.path,
            environment: ["ACP_ASSISTANT_TEXT_ON_PROMPT": reply]
        )
        provider.usesDefaultNormalizer = true
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Canonical composer test only launches ACP") },
            acp: { _, _ in provider },
            controller: { try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true) }
        )

        let window = WindowState(
            domainRuntime: runtime,
            visibleAgentProviderResources: providerResources,
            mcpTransport: transport
        )
        window.apiSettingsViewModel.isOpenCodeConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if let shutdownTask = await AgentSessionActor.run(body: {
                activeHost.workspaceActivation != nil && !activeHost.scope.hasReleasedWriterClaims
                    ? activeHost.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        let agent = window.agentModeViewModel
        let bootstrapHost = agent.runtimeHost

        // 1. Pre-adoption canonical window refuses legacy startAgentRun without spawning a provider.
        XCTAssertNotNil(agent.canonicalWorkspaceHostPreparation)
        let (bootstrapActivationNil, bootstrapExecutionNil) = await AgentSessionActor.run {
            (bootstrapHost.workspaceActivation == nil, bootstrapHost.scope.execution == nil)
        }
        XCTAssertTrue(bootstrapActivationNil)
        XCTAssertTrue(bootstrapExecutionNil)
        let preAdoptionTabID = UUID()
        let preAdoptionOutcome = await AgentSessionActor.run { AgentRunStartOutcomeRecorder() }
        let preAdoptionResult = await agent.startAgentRun(
            tabID: preAdoptionTabID,
            initialMessage: "Should refuse pre-adoption",
            startOutcome: preAdoptionOutcome
        )
        XCTAssertEqual(preAdoptionResult, .preDispatchRejected(message: AgentModeViewModel.staleComposerSubmitTargetMessage))
        let preAdoptionDidStart = await AgentSessionActor.run { preAdoptionOutcome.outcome.didStart }
        XCTAssertFalse(preAdoptionDidStart)
        let preAdoptionSessionNil = await AgentSessionActor.run { bootstrapHost.scope.sessions[preAdoptionTabID] == nil }
        XCTAssertTrue(preAdoptionSessionNil)
        XCTAssertEqual(provider.supportCallCount, 0)
        XCTAssertTrue(provider.promptedMessages.isEmpty)

        // 2. Adopt canonical workspace via DomainWorkspaceAuthorityClient -> independent AgentSessionRuntimeHost.
        let sourceTab = ComposeTabState(name: "Canonical Composer")
        var workspace = WorkspaceModel(
            name: "Canonical Composer Workspace",
            repoPaths: [repoURL.path],
            customStoragePath: directory.appendingPathComponent("sessions", isDirectory: true)
        )
        workspace.composeTabs = [sourceTab]
        workspace.activeComposeTabID = sourceTab.id
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)

        try await AsyncTestWait.waitUntil("project canonical composer workspace") {
            window.workspaceManager.workspace(withID: workspace.id) != nil
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(
            to: workspace, reason: "canonicalComposerWitness", silent: true
        )
        XCTAssertTrue(switched.didSwitch)
        let adopted = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)

        let host = agent.runtimeHost
        addTeardownBlock {
            if let shutdownTask = await AgentSessionActor.run(body: {
                !host.scope.hasReleasedWriterClaims ? host.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        XCTAssertFalse(host === bootstrapHost)
        let (routeKind, activationWorkspaceID, activationCurrent) = await AgentSessionActor.run {
            (host.route.identity.kind, host.workspaceActivation?.key.owner.workspaceID, host.workspaceActivation?.isCurrent == true)
        }
        XCTAssertEqual(routeKind, .independent)
        XCTAssertEqual(activationWorkspaceID, workspace.id)
        XCTAssertTrue(activationCurrent)

        // 3. Submit through real composer projection + claim + executePresentedComposerSubmitAttempt on the canonical host.
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let editorTabID = try XCTUnwrap(agent.currentTabID)
        let editorSession = await agent.ensureSessionReady(tabID: editorTabID)
        await AgentSessionActor.run {
            editorSession.selectedAgent = .openCode
            host.w25_refreshSnapshotCache(for: editorSession)
        }
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical composer publishes submit target") {
            presentedTarget = AgentComposerProjection.props(vm: agent, subject: .currentTab).submitTarget
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        let prompt = "Submit through canonical independent runtime host"
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: prompt
        )
        guard case let .claimed(claim) = await agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical composer failed to claim input")
        }
        let sendTask = Task { @MainActor in
            await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim)
        }
        var activeSession: AgentTabSession?
        try await AsyncTestWait.waitUntil("canonical composer launches scripted ACP provider") {
            guard let destinationTabID = agent.currentTabID else { return false }
            let candidate = await AgentSessionActor.run { () -> AgentTabSession? in
                guard let candidate = host.scope.sessions[destinationTabID],
                      candidate.acpController != nil, candidate.runID != nil else { return nil }
                return candidate
            }
            guard let candidate else { return false }
            activeSession = candidate
            return true
        }
        let session = try XCTUnwrap(activeSession)
        let (runID, controller) = try await AgentSessionActor.run {
            try (XCTUnwrap(session.runID), XCTUnwrap(session.acpController))
        }
        let controllerHost = await controller.hostForRoutingHandoff(expectedRunID: runID)
        let appHost = try XCTUnwrap(controllerHost as? ACPAgentSessionAppHost)
        var captured: MCPRunRoutingCleanupReceipt?
        try await AsyncTestWait.waitUntil("canonical composer routing receipt") {
            captured = appHost.test_originatingRoutingCleanupReceipt()
            return captured != nil
        }
        let receipt = try XCTUnwrap(captured)
        let generation = try XCTUnwrap(receipt.routingWaitGeneration)
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
        let submission = await sendTask.value
        XCTAssertEqual(submission, .submitted)
        let expectedWorkspaceID = workspace.id
        let (sessionID, writer, producer) = try await AgentSessionActor.run { () -> (UUID, AgentSessionRuntimeStore.Writer, Task<Void, Never>?) in
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            guard case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID),
                  writer.scope === host.scope, writer.session === session, writer.isCurrent
            else {
                throw NSError(domain: "AgentComposerProjectionEquivalenceTests", code: 101)
            }
            return (sessionID, writer, session.agentTask)
        }
        if let producer { await producer.value }

        var loaded: AgentSession?
        try await AsyncTestWait.waitUntil("canonical composer turn settles and automatically saves") {
            let ready = await AgentSessionActor.run {
                writer.isCurrent && !session.runState.isActive
                    && session.lastTerminalCommitRevision?.terminalState == .completed
                    && !session.isDirty && !host.scope.saveQueue.hasPendingSave(sessionID: sessionID)
            }
            guard ready else { return false }
            loaded = try? await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            let stillCurrent = await AgentSessionActor.run { writer.isCurrent }
            return stillCurrent && loaded != nil
        }
        XCTAssertEqual(provider.promptedMessages.count, 1)
        let stored = try XCTUnwrap(loaded)
        XCTAssertEqual(stored.transcript?.turns.compactMap { $0.request?.text }, [prompt])
        XCTAssertTrue(stored.toLiveItems().contains { $0.kind == .assistant && $0.text == reply })
    }

    /// Defect #1 (#1877): Mid-turn Codex input submitted through `executePresentedComposerSubmitAttempt`
    /// whose rollback becomes impossible because active-run streaming advances `sourceItemsRevision`
    /// before a pre-dispatch refusal must record an explicit `.notDispatched` diagnostic rather than
    /// failing silently.
    func testCanonicalMidTurnCodexComposerInputStreamingRefusalRecordsNotDispatchedDiagnostic() async throws {
        try await assertStreamingRefusal(files: [])
    }

    func testCanonicalMidTurnCodexStopRestoresUnsentFileAboveNewerDraftAfterStreaming() async throws {
        try await assertStreamingRefusal(files: [.init(source: .url("https://example.invalid/unsent.png"))])
    }

    private func assertStreamingRefusal(files: [AgentFileAttachment]) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalMidTurnCodexRefusal-\(UUID().uuidString)", isDirectory: true)
        let repoURL = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-codex-midturn-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Codex mid-turn test must not launch headless provider") },
            acp: { _, _ in preconditionFailure("Codex mid-turn test must not launch ACP provider") },
            controller: { _, _ in preconditionFailure("Codex mid-turn test must not launch ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isCodexConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if let shutdownTask = await AgentSessionActor.run(body: {
                activeHost.workspaceActivation != nil && !activeHost.scope.hasReleasedWriterClaims
                    ? activeHost.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        let agent = window.agentModeViewModel
        let sessionID = UUID()
        let sourceTab = ComposeTabState(name: "Codex Mid-Turn", activeAgentSessionID: sessionID)
        var workspace = WorkspaceModel(
            name: "Canonical Codex Workspace",
            repoPaths: [repoURL.path],
            customStoragePath: directory.appendingPathComponent("sessions", isDirectory: true)
        )
        workspace.composeTabs = [sourceTab]
        workspace.activeComposeTabID = sourceTab.id
        let persisted = AgentSession(
            id: sessionID, workspaceID: workspace.id, composeTabID: sourceTab.id,
            name: sourceTab.name,
            items: [AgentChatItemPersist(from: .user("Active turn prompt", sequenceIndex: 0))],
            agentKind: AgentProviderKind.codexExec.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)
        try await AsyncTestWait.waitUntil("project codex workspace") {
            window.workspaceManager.workspace(withID: workspace.id) != nil
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(
            to: workspace, reason: "canonicalCodexMidTurn", silent: true
        )
        XCTAssertTrue(switched.didSwitch)
        let adopted = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)
        let host = agent.runtimeHost
        addTeardownBlock {
            if let shutdownTask = await AgentSessionActor.run(body: {
                !host.scope.hasReleasedWriterClaims ? host.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select codex canonical tab") { agent.currentTabID == sourceTab.id }
        let session = await agent.ensureSessionReady(tabID: sourceTab.id, expectedWorkspaceID: workspace.id)
        let (ownership, predecessorTicket) = await AgentSessionActor.run {
            session.selectedAgent = .codexExec
            let activeRunID = UUID()
            session.installRunID(activeRunID)
            let ownership = session.beginRunAttempt(source: "codex-midturn-streaming-test")
            session.runState = .running
            // Hold Codex's serial dispatch gate so the mid-turn submission queues behind the active turn.
            let predecessorTicket = session.codexDispatchSerialGate.issueTicket()
            session.pendingFileAttachments = files
            host.w25_refreshSnapshotCache(for: session)
            return (ownership, predecessorTicket)
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                session.codexDispatchSerialGate.finish(predecessorTicket)
                session.runState = .idle
                _ = session.endRunAttempt(ifCurrent: ownership, source: "codex-midturn-streaming-test")
            }
        }
        let prompt = "Mid-turn Codex follow-up"
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical Codex composer publishes submit target") {
            presentedTarget = agent.makeComposerSubmitTarget(tabID: sourceTab.id, session: session)
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: prompt
        )
        guard case let .claimed(claim) = await agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical Codex composer failed to claim mid-turn input")
        }
        let submission = await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim)
        XCTAssertEqual(submission, .submitted)
        let (hasUserPrompt, pendingEmptyBeforeStream, revBeforeStream, revAfterStream) = await AgentSessionActor.run {
            let hasUserPrompt = session.items.contains { $0.kind == .user && $0.text == prompt }
            let pendingEmpty = session.pendingFileAttachments.isEmpty
            // Simulate active-run streaming advancing `sourceItemsRevision` while the mid-turn input
            // is queued on the serial gate, then invalidate scheduled starts to force pre-dispatch refusal.
            let revBefore = session.sourceItemsRevision
            session.appendItem(.assistant("Streaming assistant delta", sequenceIndex: session.nextSequenceIndex))
            let revAfter = session.sourceItemsRevision
            agent.test_runtimeHost.w25StoreDraftText(tabID: sourceTab.id, text: "Later unsent draft typing", acknowledgingThrough: 0, publish: { _, _ in })
            session.stopState.invalidateScheduledStarts()
            session.codexDispatchSerialGate.finish(predecessorTicket)
            return (hasUserPrompt, pendingEmpty, revBefore, revAfter)
        }
        XCTAssertTrue(hasUserPrompt)
        XCTAssertTrue(pendingEmptyBeforeStream)
        XCTAssertGreaterThan(revAfterStream, revBeforeStream)

        try await AsyncTestWait.waitUntil("mid-turn pre-dispatch refusal records notDispatched diagnostic") {
            await AgentSessionActor.run {
                session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" }
            }
        }
        let (retainedUser, hasNotDispatched, pendingAfterRefusal, draftAfterRefusal, itemsAfterRefusal) = await AgentSessionActor.run {
            (
                session.items.contains { $0.kind == .user && $0.text == prompt },
                session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
                session.pendingFileAttachments,
                agent.test_drafts.text(for: sourceTab.id),
                session.items
            )
        }
        XCTAssertTrue(
            retainedUser,
            "User row must stay retained when streaming advanced sourceItemsRevision"
        )
        XCTAssertTrue(
            hasNotDispatched,
            "Refused mid-turn input must surface an explicit notDispatched diagnostic"
        )
        XCTAssertEqual(pendingAfterRefusal, files)
        XCTAssertEqual(
            draftAfterRefusal,
            files.isEmpty ? "Later unsent draft typing" : prompt + "\nLater unsent draft typing",
            "Failed rollback must never clobber later user draft typing"
        )
        let compactedTranscript = AgentTranscriptIO.buildTranscript(from: itemsAfterRefusal, terminalState: .idle)
        XCTAssertTrue(
            compactedTranscript.turns.flatMap(\.allActivities).contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
            "notDispatched diagnostic must be preserved in canonical transcript projection"
        )
    }

    /// Matrix Row 1 (#1877): Active canonical Codex turn + queued second input + released composer
    /// must dispatch the second input physically exactly once (no fictitious owner-change refusal)
    /// while keeping the composer claim free for subsequent user input.
    func testCanonicalMidTurnCodexQueuedInputReleasesComposerAndDispatchesExactlyOnce() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false)
    }

    func testCanonicalMidTurnCodexComposerSteersNewFileOnceAndPreservesOriginalReservation() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true)
    }

    func testCodexBootstrapRefusalReturnsTextOnlyMessageOnce() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: false, bootstrapReady: false)
    }

    func testCodexBootstrapRefusalRestoresUnwrittenFileWithoutReplacingActiveReservation() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, bootstrapReady: false)
    }

    func testCodexCancelledDuringBootstrapRestoresUnattemptedSerialFiles() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, bootstrapReady: false, cancelDuringSetup: true)
    }

    func testCodexCancelledInsideCoordinatorBeforeWriteRestoresSerialFiles() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, cancelBeforeWrite: true)
    }

    func testCodexQueuedFileSendNowSteersActiveTurn() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, fromQueue: true)
    }

    func testCodexQueuedFileRefusedAfterSendNowReturnsToTheComposer() async throws {
        try await assertCanonicalMidTurnCodexDispatch(withAttachment: true, bootstrapReady: false, fromQueue: true)
    }

    /// Queuing empties the composer, but the chat's file has the message only after a later save.
    func testAQueuedMessageSurvivesAForceQuitWhileItsChatIsNotSaved() async throws {
        for earlierSaveIsHeld in [true, false] {
            let fixture = try await makeCanonicalSession()
            let (agent, session) = (fixture.agent, fixture.session)
            let workspace = try XCTUnwrap(agent.workspaceManager?.activeWorkspace)
            let sessionTabID = session.tabID
            let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QueuedText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let unsentID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: unsentID, name: "Queued", customStoragePath: folder), root: folder
                )
            }
            let ownership = await Task { @AgentSessionActor in
                let drafts = agent.test_drafts
                drafts.unsentTextStore = AgentUnsentTextStore()
                await drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
                session.selectedAgent = .claudeCode
                session.installRunID(UUID())
                let ownership = session.beginRunAttempt(source: "queued-force-quit")
                session.runState = .running
                agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                return ownership
            }.value
            addTeardownBlock {
                await AgentSessionActor.run {
                    session.runState = .idle
                    _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-force-quit")
                }
            }

            var release: CheckedContinuation<Void, Never>?
            var failures = 0
            await AgentSessionActor.run {
                agent.test_persistence.debounce = { try await Task.sleep(for: .seconds(60)) }
                agent.test_persistence.saver = { payload, workspace, count in
                    if earlierSaveIsHeld, payload.pendingComposerQueueRecovery == nil {
                        await withCheckedContinuation { continuation in
                            Task { @MainActor in release = continuation }
                        }
                    } else if !earlierSaveIsHeld {
                        let shouldFail = await MainActor.run {
                            if failures == 0, payload.pendingComposerQueueRecovery != nil {
                                failures += 1
                                return true
                            }
                            return false
                        }
                        if shouldFail { throw CocoaError(.fileWriteOutOfSpace) }
                    }
                    return try await AgentSessionDataService.shared.saveAgentSession(
                        payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                    )
                }
            }
            if earlierSaveIsHeld {
                await AgentSessionActor.run { session.isDirty = true }
                Task { await Task { @AgentSessionActor in await agent.test_persistence.flushSave(for: sessionTabID) }.value }
                try await AsyncTestWait.waitUntil("an earlier save is being written") { release != nil }
            }
            await AgentSessionActor.run {
                agent.test_runtimeHost.w25StoreDraftText(tabID: sessionTabID, text: "Do this next", acknowledgingThrough: 0, publish: { _, _ in })
                agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            }
            let queued = await agent.enqueueComposerMessage(tabID: sessionTabID)
            XCTAssertEqual(queued, .queued)
            if !earlierSaveIsHeld {
                try await AsyncTestWait.waitUntil("the save fails") { failures == 1 }
                await Task { @AgentSessionActor in await agent.test_persistence.waitForInFlightSave(sessionID: sessionID) }.value
            }
            await Task { @AgentSessionActor in await agent.test_drafts.unsentTextStore.flushAll() }.value

            // The process ends here. Only the two files are left.
            let interrupted = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            XCTAssertNil(interrupted?.pendingComposerQueueRecovery)
            let reopenedDraft = await Task { @AgentSessionActor in
                let relaunched = AgentSessionRuntimeStore().makeScope()
                relaunched.drafts.unsentTextStore = AgentUnsentTextStore(writeDelay: .seconds(60))
                let reopened = relaunched.makeSession(tabID: sessionTabID)
                relaunched.installSession(reopened)
                await relaunched.drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
                return reopened.draftText
            }.value
            XCTAssertEqual(reopenedDraft, "Do this next", "held: \(earlierSaveIsHeld)")

            // Had it lived on, the next finished save would have replaced the copy.
            if let release {
                release.resume()
            } else {
                await Task { @AgentSessionActor in await agent.test_persistence.flushSave(for: sessionTabID) }.value
            }
            try await AsyncTestWait.waitUntil("the chat's file has replaced the copy") {
                await AgentSessionActor.run {
                    agent.test_drafts.unsentTextStore.claim(sessionTabID, in: unsentID, for: nil) { _ in true }.isEmpty
                }
            }
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            XCTAssertEqual(saved?.pendingComposerQueueRecovery?.map(\.text), ["Do this next"])
        }
    }

    func testAQueuedMessageIsSavedAtOnceAndOnlyInItsChat() async throws {
        let fixture = try await makeCanonicalSession()
        let (agent, session) = (fixture.agent, fixture.session)
        let workspace = try XCTUnwrap(agent.workspaceManager?.activeWorkspace)
        let sessionTabID = session.tabID
        let (sessionID, ownership) = try await AgentSessionActor.run {
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            let ownership = session.beginRunAttempt(source: "queued-save")
            session.runState = .running
            agent.test_persistence.debounce = { try await Task.sleep(for: .seconds(60)) }
            agent.test_runtimeHost.w25StoreDraftText(tabID: sessionTabID, text: "Do this next", acknowledgingThrough: 0, publish: { _, _ in })
            agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            return (sessionID, ownership)
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                session.runState = .idle
                _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-save")
            }
        }
        let queued = await agent.enqueueComposerMessage(tabID: sessionTabID)
        XCTAssertEqual(queued, .queued)
        try await AsyncTestWait.waitUntil("the queued message is saved without a pause", timeout: 5) {
            await AgentSessionActor.run { !session.isDirty }
        }

        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
        XCTAssertEqual(saved?.pendingComposerQueueRecovery?.map(\.text), ["Do this next"])
        let unsent = await AgentSessionActor.run {
            agent.test_drafts.unsentTextStore.claim(sessionTabID, in: workspace.id, for: nil) { _ in true }.map(\.draft.text)
        }
        XCTAssertEqual(unsent, [], "It would return twice")
    }

    /// While its file is read, a message has left the queue and has no row yet.
    func testAForceQuitDuringOrAfterSendingAQueuedMessageKeepsItOnce() async throws {
        for isRefused in [true, false] {
            let path = "QueuedNote.swift"
            let fixture = try await makeCanonicalSession(repoFiles: [path: "let queuedMarker = 1"])
            let (agent, session) = (fixture.agent, fixture.session)
            let workspace = try XCTUnwrap(agent.workspaceManager?.activeWorkspace)
            let sessionTabID = session.tabID
            let sessionID = try await AgentSessionActor.run { try XCTUnwrap(session.activeAgentSessionID) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SendingText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let unsentID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: unsentID, name: "Sending", customStoragePath: folder), root: folder
                )
            }
            let ownership = await Task { @AgentSessionActor in
                let drafts = agent.test_drafts
                drafts.unsentTextStore = AgentUnsentTextStore()
                await drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
                // Keep the normal debounce so a newer save can supersede the immediate queue write.
                session.selectedAgent = .claudeCode
                session.installRunID(UUID())
                let ownership = session.beginRunAttempt(source: "queued-send")
                session.runState = .waitingForApproval
                agent.test_runtimeHost.w25AddPendingTaggedFile(relativePath: path, displayName: nil, session: session)
                agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
                return ownership
            }.value
            addTeardownBlock {
                await AgentSessionActor.run {
                    session.runState = .idle
                    _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-send")
                }
            }

            /// Read both files as a restarted app would, optionally taking a save at the current dispatch step.
            func restart(save: Bool = true) async throws -> (unsent: [AgentQueuedDraft], rows: Int) {
                if save {
                    await Task { @AgentSessionActor in
                        session.isDirty = true
                        await agent.test_persistence.flushSave(for: sessionTabID)
                    }.value
                }
                await Task { @AgentSessionActor in await agent.test_drafts.unsentTextStore.flushAll() }.value
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
                let chat = try XCTUnwrap(saved)
                let entries = await Task { @AgentSessionActor in
                    let store = AgentUnsentTextStore()
                    store.open(unsentID, locate: locate)
                    await store.synchronize(unsentID)
                    return store.claim(sessionTabID, in: unsentID, for: nil) { _ in true }.map(\.draft)
                }.value
                return (
                    (chat.pendingComposerQueueRecovery ?? []) + entries,
                    (chat.transcript?.turns ?? []).count(where: { $0.request?.text == "read this" })
                )
            }

            let tags = await AgentSessionActor.run { session.pendingTaggedFileAttachments }
            let enqueueResult = await agent.enqueueComposerMessage(tabID: sessionTabID, rawDraftSnapshot: "read this", delivery: .steerWhenReady)
            XCTAssertEqual(enqueueResult, .queued)
            let id = try await AgentSessionActor.run { try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id) }
            try await AsyncTestWait.waitUntil("the queued message is saved", timeout: 5) {
                await AgentSessionActor.run { !session.isDirty }
            }
            await Task { @AgentSessionActor in await agent.test_persistence.waitForInFlightSave(sessionID: sessionID) }.value
            let queued = try await restart(save: false)
            XCTAssertEqual(queued.unsent.map(\.text), ["read this"])
            XCTAssertEqual(queued.unsent.flatMap(\.tags), tags)
            XCTAssertEqual(queued.rows, 0)

            var whileWaiting: Result<(unsent: [AgentQueuedDraft], rows: Int), Error>?
            agent.test_afterExplicitTaggedFilePreparation = { preparedSession in
                let snapshot: Result<(unsent: [AgentQueuedDraft], rows: Int), Error>
                do { snapshot = try await .success(restart()) } catch { snapshot = .failure(error) }
                await MainActor.run { whileWaiting = snapshot }
                if isRefused { await AgentSessionActor.run { preparedSession.runState = .waitingForApproval } }
            }
            defer { agent.test_afterExplicitTaggedFilePreparation = nil }
            // Holds the steering drain, so an accepted message stays with its row.
            await AgentSessionActor.run {
                session.isMCPInstructionDispatchInProgress = true
                session.runState = .running
                agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            }
            let promoted = await agent.promoteQueuedComposerMessageToSteer(tabID: sessionTabID, id: id)
            XCTAssertEqual(promoted, .submitted)
            try await AsyncTestWait.waitUntil("the send is settled", timeout: 5) {
                await AgentSessionActor.run {
                    session.composerState.dispatching.isEmpty && session.activeComposerSubmitAttempt == nil
                }
            }

            let waiting = try XCTUnwrap(whileWaiting).get()
            XCTAssertEqual(waiting.unsent.map(\.text), ["read this"], "refused: \(isRefused)")
            XCTAssertEqual(waiting.unsent.flatMap(\.tags), tags)
            XCTAssertEqual(waiting.rows, 0)
            let settled = try await restart()
            XCTAssertEqual(settled.unsent.map(\.text), isRefused ? ["read this"] : [], "refused: \(isRefused)")
            XCTAssertEqual(settled.unsent.flatMap(\.tags), isRefused ? tags : [])
            XCTAssertEqual(settled.rows, isRefused ? 0 : 1)
        }
    }

    func testRefusedQueuedMessageReturnsItsTextAndFilesOnce() async throws {
        let path = "QueuedNote.swift"
        let fixture = try await makeCanonicalSession(repoFiles: [path: "let queuedMarker = 1"])
        let (agent, session) = (fixture.agent, fixture.session)
        let sessionTabID = session.tabID
        let (ownership, tags) = await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            let ownership = session.beginRunAttempt(source: "queued-refusal")
            session.runState = .waitingForApproval
            agent.test_runtimeHost.w25AddPendingTaggedFile(relativePath: path, displayName: nil, session: session)
            agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
            return (ownership, session.pendingTaggedFileAttachments)
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                session.runState = .idle
                _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-refusal")
            }
        }
        XCTAssertEqual(tags.map(\.relativePath), [path])
        let enqueueResult = await agent.enqueueComposerMessage(tabID: sessionTabID, rawDraftSnapshot: "read this", delivery: .steerWhenReady)
        XCTAssertEqual(enqueueResult, .queued)
        let (id, rows) = try await AgentSessionActor.run {
            try (XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id), session.items)
        }

        // Another approval appears while the file is being read, so the writer refuses after publishing the row.
        agent.test_afterExplicitTaggedFilePreparation = { preparedSession in
            await AgentSessionActor.run { preparedSession.runState = .waitingForApproval }
        }
        defer { agent.test_afterExplicitTaggedFilePreparation = nil }
        await AgentSessionActor.run {
            session.runState = .running
            agent.test_runtimeHost.w25_refreshSnapshotCache(for: session)
        }
        let promoted = await agent.promoteQueuedComposerMessageToSteer(tabID: sessionTabID, id: id)
        XCTAssertEqual(promoted, .submitted)
        try await AsyncTestWait.waitUntil("the refused message returns", timeout: 5) {
            await AgentSessionActor.run {
                session.pendingTaggedFileAttachments == tags && session.activeComposerSubmitAttempt == nil
            }
        }
        let (runStateAfter, draftAfter, itemsAfter, pendingEmpty, dispatchingEmpty) = await AgentSessionActor.run {
            (session.runState, session.draftText, session.items, session.pendingInstructions.isEmpty, session.composerState.dispatchingFiles.isEmpty)
        }
        XCTAssertEqual(runStateAfter, .waitingForApproval, "The refusal must come after preparation")
        XCTAssertEqual(draftAfter, "read this")
        XCTAssertEqual(itemsAfter, rows)
        XCTAssertTrue(pendingEmpty)
        XCTAssertTrue(dispatchingEmpty)
    }

    private struct CanonicalSessionFixture {
        let agent: AgentModeViewModel
        let host: AgentSessionRuntimeHost
        let session: AgentTabSession
        let directory: URL
    }

    /// One saved session behind a real window and workspace host, with no provider running.
    private func makeCanonicalSession(repoFiles: [String: String] = [:]) async throws -> CanonicalSessionFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalMidTurnCodexPositive-\(UUID().uuidString)", isDirectory: true)
        let repoURL = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)
        for (name, contents) in repoFiles {
            try Data(contents.utf8).write(to: repoURL.appendingPathComponent(name))
        }
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-codex-row1-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Codex Row 1 test must not launch headless provider") },
            acp: { _, _ in preconditionFailure("Codex Row 1 test must not launch ACP provider") },
            controller: { _, _ in preconditionFailure("Codex Row 1 test must not launch ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isCodexConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if let shutdownTask = await AgentSessionActor.run(body: {
                activeHost.workspaceActivation != nil && !activeHost.scope.hasReleasedWriterClaims
                    ? activeHost.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        let agent = window.agentModeViewModel
        let sessionID = UUID()
        let sourceTab = ComposeTabState(name: "Codex Row 1", activeAgentSessionID: sessionID)
        var workspace = WorkspaceModel(
            name: "Canonical Codex Row 1 Workspace",
            repoPaths: [repoURL.path],
            customStoragePath: directory.appendingPathComponent("sessions", isDirectory: true)
        )
        workspace.composeTabs = [sourceTab]
        workspace.activeComposeTabID = sourceTab.id
        let persisted = AgentSession(
            id: sessionID, workspaceID: workspace.id, composeTabID: sourceTab.id,
            name: sourceTab.name,
            items: [AgentChatItemPersist(from: .user("First active turn", sequenceIndex: 0))],
            agentKind: AgentProviderKind.codexExec.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(persisted, for: workspace)
        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        let created = try await authority.create(
            workspace,
            fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
        )
        XCTAssertEqual(created.disposition, .applied)
        try await AsyncTestWait.waitUntil("project codex row 1 workspace") {
            window.workspaceManager.workspace(withID: workspace.id) != nil
        }
        let switched = await window.workspaceManager.requestWorkspaceSwitch(
            to: workspace, reason: "canonicalCodexRow1", silent: true
        )
        XCTAssertTrue(switched.didSwitch)
        let adopted = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)
        let host = agent.runtimeHost
        addTeardownBlock {
            if let shutdownTask = await AgentSessionActor.run(body: {
                !host.scope.hasReleasedWriterClaims ? host.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select codex row 1 tab") { agent.currentTabID == sourceTab.id }
        let session = await agent.ensureSessionReady(tabID: sourceTab.id, expectedWorkspaceID: workspace.id)
        // The synthetic active turn must start after activation has finished publishing
        // its roots and carrier. A change during dispatch invalidates the input lease.
        await window.workspaceManager.waitUntilPostSwitchGitDataLoadComplete()
        await window.workspaceManager.debugDrainScheduledSaves()
        window.apiSettingsViewModel.isCodexConnected = true
        window.apiSettingsViewModel.refreshAgentAvailability()
        return .init(agent: agent, host: host, session: session, directory: directory)
    }

    private func assertCanonicalMidTurnCodexDispatch(
        withAttachment: Bool, bootstrapReady: Bool = true, cancelDuringSetup: Bool = false, cancelBeforeWrite: Bool = false,
        fromQueue: Bool = false
    ) async throws {
        let fixture = try await makeCanonicalSession()
        let (agent, host, session, directory) = (fixture.agent, fixture.host, fixture.session, fixture.directory)
        let sessionTabID = session.tabID

        let observerCancellations = OSAllocatedUnfairLock(initialState: 0)
        if cancelBeforeWrite {
            await AgentSessionActor.run {
                host.codexCoordinator.testCodexSendObserverWaitEntered = {
                    observerCancellations.withLock { $0 += 1 }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        addTeardownBlock {
            await AgentSessionActor.run { host.codexCoordinator.testCodexSendObserverWaitEntered = nil }
        }
        let bootstrapAttempts = OSAllocatedUnfairLock(initialState: 0)
        if bootstrapReady {
            // A live turn already owns a registered transport when its next input arrives.
            let ready = await host.route.ensureHostProviderTransport()
            XCTAssertTrue(ready)
        } else {
            await agent.test_initializeRunService(mcpServerEnabler: {
                bootstrapAttempts.withLock { $0 += 1 }
                if cancelDuringSetup {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
                return false
            })
        }
        let controller = RecordingComposerCodexController()
        _ = try await controller.startOrResume(existing: nil, baseInstructions: "", model: "gpt-5.4", reasoningEffort: nil, serviceTier: nil)
        let ownership = try await AgentSessionActor.run { () throws -> AgentRunOwnership in
            session.selectedAgent = .codexExec
            session.codexController = controller
            session.codexConversationID = "row1-thread-1"
            // Active Codex turns defer reconnect until idle, preserving the live controller across mid-turn steer.
            session.codexNeedsReconnect = true
            session.codexControllerFeatureState = .init(
                computerUseEnabled: false,
                goalSupportEnabled: CodexGoalSupport.isEnabled,
                reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled,
                memoriesEnabled: CodexMemories.isEnabled,
                capabilities: host.codexCoordinator.codexCapabilitiesForLaunch(session.isMCPRelated)
            )
            session.codexControllerWorkspacePaths = try host.codexCoordinator.runtimeWorkspacePathsProvider(session)
            session.codexControllerPermissionProfile = session.permissionProfile
            session.codexControllerTaskLabelKind = session.mcpControlContext?.taskLabelKind
            let activeRunID = UUID()
            session.installRunID(activeRunID)
            let ownership = session.beginRunAttempt(source: "codex-row1-positive")
            session.codexAuthoritativeActiveTurn = .init(
                threadID: "row1-thread-1",
                turnID: "row1-active-turn",
                turnKind: .user,
                controllerInstanceID: ObjectIdentifier(controller),
                controllerGeneration: session.codexControllerGeneration,
                runID: activeRunID,
                runAttemptID: ownership.attemptID
            )
            session.runState = .running
            host.w25_refreshSnapshotCache(for: session)
            return ownership
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                session.codexController = nil
                session.runState = .idle
                _ = session.endRunAttempt(ifCurrent: ownership, source: "codex-row1-positive")
            }
        }

        var files: [AgentFileAttachment] = []
        if withAttachment {
            let original = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
            try await AgentSessionActor.run {
                let reservation = try XCTUnwrap(agent.test_attachments.reserveAttachmentsForTurn([original], session: session))
                agent.test_attachments.markAttachmentsConsumed(for: session, reservationID: reservation)
                XCTAssertEqual(session.attachmentTurnState, .consumed(reservationID: reservation, attachments: [original]))
            }

            // Import a real managed copy and remove the source before dispatch.
            let image = directory.appendingPathComponent("second.png")
            let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
            try png.write(to: image)
            await agent.attachFiles(tabID: sessionTabID, urls: [image]).value
            files = await AgentSessionActor.run { session.pendingFileAttachments }
            guard case let .localFile(path) = try XCTUnwrap(files.first).source else { return XCTFail("Expected managed image") }
            XCTAssertNotEqual(path, image.path)
            try FileManager.default.removeItem(at: image)
            addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        }
        let (originalTurnState, serialGate, predecessorTicket) = await AgentSessionActor.run {
            let originalTurnState = session.attachmentTurnState
            // Hold Codex's serial dispatch gate while submitting the second input.
            let serialGate = session.codexDispatchSerialGate
            let predecessorTicket = serialGate.issueTicket()
            return (originalTurnState, serialGate, predecessorTicket)
        }
        addTeardownBlock { await AgentSessionActor.run { serialGate.finish(predecessorTicket) } }
        let secondPrompt = "Second mid-turn input"
        var sentID: UUID?
        let workspaceID = try XCTUnwrap(agent.workspaceManager?.activeWorkspace?.id)
        func unsentCopies() async -> [AgentQueuedDraft] {
            let currentSentID = sentID
            return await AgentSessionActor.run {
                var copies: [AgentQueuedDraft] = []
                _ = agent.test_drafts.unsentTextStore.claim(sessionTabID, in: workspaceID, for: nil) { entry in
                    if entry.draft.queuedID == currentSentID { copies.append(entry.draft) }
                    return false
                }
                return copies
            }
        }
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical Codex Row 1 publishes submit target") {
            presentedTarget = agent.makeComposerSubmitTarget(tabID: sessionTabID, session: session)
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        if fromQueue {
            let queued = await agent.enqueueComposerMessage(tabID: sessionTabID, rawDraftSnapshot: secondPrompt)
            XCTAssertEqual(queued, .queued)
            let (pendingEmptyAfterQueue, turn) = try await AgentSessionActor.run {
                try (session.pendingFileAttachments.isEmpty, XCTUnwrap(session.pendingInstructions.first?.queuedTurn))
            }
            XCTAssertTrue(pendingEmptyAfterQueue)
            sentID = turn.id
            XCTAssertEqual(turn.attachments, files)
            let promoted = await agent.promoteQueuedComposerMessageToSteer(tabID: sessionTabID, id: turn.id)
            XCTAssertEqual(promoted, .submitted)
            let (instructionsEmpty, dispatchingEmpty, activeAttemptNil) = await AgentSessionActor.run {
                (session.pendingInstructions.isEmpty, session.composerState.dispatchingFiles.isEmpty, session.activeComposerSubmitAttempt == nil)
            }
            XCTAssertTrue(instructionsEmpty)
            XCTAssertTrue(dispatchingEmpty)
            XCTAssertTrue(activeAttemptNil)
        } else {
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: secondPrompt
            )
            guard case let .claimed(claim) = await agent.claimComposerSubmitForImmediatePresentation(attempt) else {
                return XCTFail("Canonical Codex composer failed to claim Row 1 second input")
            }
            sentID = attempt.id
            let copies = await unsentCopies()
            XCTAssertEqual(copies, [.init(text: secondPrompt, attachments: files, tags: [], workflow: nil)])
            let submission = await agent.executePresentedComposerSubmitAttempt(text: secondPrompt, claim: claim)
            XCTAssertEqual(submission, .submitted)
            let claimStillCurrent = await AgentSessionActor.run {
                host.scope.linkExecution?.composerSubmitClaimIsCurrent(claim) ?? true
            }
            XCTAssertFalse(
                claimStillCurrent,
                "Composer claim must be released immediately after handing the queued input to the active run"
            )
        }
        XCTAssertTrue(controller.submittedTurns.isEmpty)
        let (pendingEmptyMid, turnStateMid) = await AgentSessionActor.run {
            let result = (session.pendingFileAttachments.isEmpty, session.attachmentTurnState)
            if !bootstrapReady || cancelBeforeWrite {
                // Force a changed transcript so the receipt must classify the retained row.
                session.appendItem(.assistant("Active turn is streaming", sequenceIndex: session.nextSequenceIndex))
            }
            return result
        }
        XCTAssertTrue(pendingEmptyMid)
        XCTAssertEqual(turnStateMid, originalTurnState)

        // Join the queued producer before checking the complete set of physical dispatches.
        let drainTicket = await AgentSessionActor.run { serialGate.issueTicket() }
        let drainedBox = OSAllocatedUnfairLock(initialState: false)
        let drain = Task { @AgentSessionActor in
            guard await serialGate.awaitTurn(drainTicket) else { return }
            serialGate.finish(drainTicket)
            drainedBox.withLock { $0 = true }
        }
        addTeardownBlock {
            if !drainedBox.withLock({ $0 }) {
                await AgentSessionActor.run { serialGate.cancel(drainTicket) }
            }
        }
        await AgentSessionActor.run { serialGate.finish(predecessorTicket) }
        try await AsyncTestWait.waitUntil("queued second input producer drains", timeout: 5) { drainedBox.withLock { $0 } }
        await drain.value
        if !bootstrapReady || cancelBeforeWrite {
            XCTAssertEqual(observerCancellations.withLock { $0 }, cancelBeforeWrite ? 1 : 0)
            XCTAssertEqual(bootstrapAttempts.withLock { $0 }, bootstrapReady ? 0 : 1)
            XCTAssertTrue(controller.submittedTurns.isEmpty)
            let (curOwnership, curTurnState, curPending, curDraft, outcomes, promptAttachments) = await AgentSessionActor.run {
                (
                    session.activeRunOwnership,
                    session.attachmentTurnState,
                    session.pendingFileAttachments,
                    session.draftText,
                    session.items.compactMap { $0.recoveryDiagnostic?.outcome },
                    session.items.filter { $0.kind == .user && $0.text == secondPrompt }.map(\.attachments)
                )
            }
            XCTAssertEqual(curOwnership, ownership)
            XCTAssertEqual(curTurnState, originalTurnState)
            XCTAssertEqual(curPending, files)
            XCTAssertEqual(curDraft, secondPrompt)
            XCTAssertEqual(outcomes, ["notDispatched"])
            XCTAssertEqual(promptAttachments, [files])
            if withAttachment {
                guard case let .localFile(path) = try XCTUnwrap(files.first).source else { return XCTFail("Expected file") }
                XCTAssertFalse(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
            }
            return
        }
        let expectedText = AgentSessionProviderInputRuntime.renderProviderMessage(text: secondPrompt, attachments: files, agent: .codexExec)
        XCTAssertEqual(controller.submittedTurns, [.init(text: expectedText, attachments: files, expectedTurnID: "row1-active-turn")])
        let finalSentID = sentID
        let (promptAttachments, curOwnership, curTurnState, pendingEmptyEnd, hasNotDispatched, sentIDTexts) = await AgentSessionActor.run {
            let tuple = (
                session.items.filter { $0.kind == .user && $0.text == secondPrompt }.map(\.attachments),
                session.activeRunOwnership,
                session.attachmentTurnState,
                session.pendingFileAttachments.isEmpty,
                session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
                session.items.filter { $0.id == finalSentID }.map(\.text)
            )
            session.isDirty = true
            return tuple
        }
        XCTAssertEqual(promptAttachments, [files])
        XCTAssertEqual(curOwnership, ownership)
        XCTAssertEqual(curTurnState, originalTurnState)
        XCTAssertTrue(pendingEmptyEnd)
        XCTAssertFalse(
            hasNotDispatched,
            "Valid mid-turn queued input must not suffer a fictitious owner-change refusal"
        )
        XCTAssertEqual(sentIDTexts, [secondPrompt])
        await Task { @AgentSessionActor in await agent.test_persistence.flushSave(for: sessionTabID) }.value
        // Otherwise it would return after a normal quit.
        try await AsyncTestWait.waitUntil("a finished save has replaced the copy") { await unsentCopies().isEmpty }
    }

    /// Defect #2 (#1877): A waiting-instruction reply queued on canonical Host A must complete on
    /// Host A after a presenter workspace switch A -> B, and a waiting-instruction rollback after
    /// switching A -> B must mutate only Host A without touching Workspace B.
    func testCanonicalHostWaitingInstructionReplyCompletesAndRollsBackAcrossWorkspaceSwitch() async throws {
        try await assertWaitingReplyRollback(.none)
    }

    func testDeniedWaitingReplyRestoresFileAlongsideNewerDraftOnOriginalHost() async throws {
        try await assertWaitingReplyRollback(.image)
    }

    func testDeniedWaitingReplyRestoresTaggedFileAlongsideNewerDraftOnOriginalHost() async throws {
        try await assertWaitingReplyRollback(.tagged)
    }

    private enum WaitingAttachment { case none, image, tagged }

    private func assertWaitingReplyRollback(_ attachment: WaitingAttachment) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CanonicalWaitingReplySwitch-\(UUID().uuidString)", isDirectory: true)
        let repoA = directory.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = directory.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let path = "WaitingNote.swift"
        let contents = "let waitingReplyMarker = 417"
        if attachment == .tagged { try Data(contents.utf8).write(to: repoA.appendingPathComponent(path)) }
        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "canonical-waiting-\(UUID().uuidString)", storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()
        addTeardownBlock {
            _ = await runtime.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        addTeardownBlock { @MainActor in
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }
        let transport = MCPService(
            controller: ServerController(), hostBootstrapOperation: {},
            controllerStartOperation: {}, controllerFullShutdownOperation: {}
        )
        addTeardownBlock { await transport.fullShutdown() }
        let providerResources = AgentRunProviderComposition(
            headless: { _, _ in preconditionFailure("Waiting reply test must not launch headless provider") },
            acp: { _, _ in preconditionFailure("Waiting reply test must not launch ACP provider") },
            controller: { _, _ in preconditionFailure("Waiting reply test must not launch ACP controller") }
        )
        let window = WindowState(domainRuntime: runtime, visibleAgentProviderResources: providerResources, mcpTransport: transport)
        window.apiSettingsViewModel.isOpenCodeConnected = true
        WindowStatesManager.shared.registerWindowState(window)
        addTeardownBlock { @MainActor in
            let activeHost = window.agentModeViewModel.runtimeHost
            if WindowStatesManager.shared.allWindows.contains(where: { $0 === window }) {
                WindowStatesManager.shared.unregisterWindowState(window)
                await window.tearDown()
            }
            if let shutdownTask = await AgentSessionActor.run(body: {
                activeHost.workspaceActivation != nil && !activeHost.scope.hasReleasedWriterClaims
                    ? activeHost.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        let agent = window.agentModeViewModel
        let sessionAID = UUID()
        let tabA = ComposeTabState(name: "Waiting A", activeAgentSessionID: sessionAID)
        let tabB = ComposeTabState(name: "Target B")
        var workspaceA = WorkspaceModel(
            name: "Waiting Workspace A", repoPaths: [repoA.path],
            customStoragePath: directory.appendingPathComponent("sessions-a", isDirectory: true)
        )
        workspaceA.composeTabs = [tabA]
        workspaceA.activeComposeTabID = tabA.id
        let savedA = AgentSession(
            id: sessionAID, workspaceID: workspaceA.id, composeTabID: tabA.id,
            name: tabA.name,
            items: [AgentChatItemPersist(from: .user("Waiting origin", sequenceIndex: 0))],
            agentKind: AgentProviderKind.openCode.rawValue
        )
        _ = try await AgentSessionDataService.shared.saveAgentSession(savedA, for: workspaceA)
        var workspaceB = WorkspaceModel(
            name: "Waiting Workspace B", repoPaths: [repoB.path],
            customStoragePath: directory.appendingPathComponent("sessions-b", isDirectory: true)
        )
        workspaceB.composeTabs = [tabB]
        workspaceB.activeComposeTabID = tabB.id

        let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 0)
        _ = try await authority.create(
            workspaceA, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceA)
        )
        _ = try await authority.create(
            workspaceB, fileURL: CanonicalSavedWorkspaceFixture.documentURL(for: workspaceB)
        )
        try await AsyncTestWait.waitUntil("project waiting workspaces A and B") {
            window.workspaceManager.workspace(withID: workspaceA.id) != nil
                && window.workspaceManager.workspace(withID: workspaceB.id) != nil
        }

        let switchedA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "waitingA", silent: true)
        XCTAssertTrue(switchedA.didSwitch)
        let adoptedA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedA)
        let hostA = agent.runtimeHost
        addTeardownBlock {
            if let shutdownTask = await AgentSessionActor.run(body: {
                !hostA.scope.hasReleasedWriterClaims ? hostA.beginFinalShutdown() : nil
            }) {
                _ = await AgentSessionHostDrainRuntime.shutdown([shutdownTask])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select waiting tab A") { agent.currentTabID == tabA.id }
        let sessionA = await agent.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
        let workspaceAID = workspaceA.id
        let (actualSessionAID, commandA, linksA, waitOwnership1, gate1) = try await AgentSessionActor.run {
            let actualID = sessionA.activeAgentSessionID
            sessionA.selectedAgent = .openCode
            let commandA = try hostA.scope.admit(session: sessionA, expectedWorkspaceID: workspaceAID)
            let linksA = try XCTUnwrap(hostA.scope.linkExecution)
            // 1. Accepted waiting-instruction reply completes on Host A after presenter switches A -> B.
            sessionA.installRunID(UUID())
            let waitOwnership1 = sessionA.beginRunAttempt(source: "waiting-reply-1")
            let gate1 = sessionA.codexDispatchSerialGate.issueTicket()
            hostA.w25_refreshSnapshotCache(for: sessionA)
            return (actualID, commandA, linksA, waitOwnership1, gate1)
        }
        XCTAssertEqual(actualSessionAID, sessionAID)
        let waitID1 = UUID()
        let waitingTask1 = Task { @AgentSessionActor in
            try await linksA.waitForInstruction(command: commandA, waitID: waitID1, prompt: "Next?", timeoutSeconds: nil)
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
                waitingTask1.cancel()
                _ = sessionA.endRunAttempt(ifCurrent: waitOwnership1, source: "waiting-reply-1")
            }
        }
        try await AsyncTestWait.waitUntil("continuation 1 installed") {
            await AgentSessionActor.run {
                sessionA.instructionWaitID == waitID1 && sessionA.instructionContinuation != nil
            }
        }

        if attachment == .tagged {
            await AgentSessionActor.run {
                hostA.w25AddPendingTaggedFile(relativePath: path, displayName: nil, session: sessionA)
                hostA.w25_refreshSnapshotCache(for: sessionA)
            }
        }
        var target1: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("submit target 1 ready") {
            target1 = agent.makeComposerSubmitTarget(tabID: tabA.id, session: sessionA)
            return target1 != nil
        }
        let attempt1 = try AgentComposerSubmitAttempt(
            id: UUID(), target: XCTUnwrap(target1), inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "reply for host A"
        )
        guard case let .claimed(claim1) = await agent.claimComposerSubmitForImmediatePresentation(attempt1) else {
            await AgentSessionActor.run { sessionA.codexDispatchSerialGate.finish(gate1) }
            return XCTFail("Failed to claim waiting reply 1")
        }
        let submit1 = await agent.executePresentedComposerSubmitAttempt(text: "reply for host A", claim: claim1)
        guard submit1 == .submitted else {
            await AgentSessionActor.run { sessionA.codexDispatchSerialGate.finish(gate1) }
            return XCTFail("Waiting reply was not admitted: \(submit1)")
        }

        // Switch presenter A -> B while reply is queued on Host A's serial gate.
        let switchedB = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "waitingB", silent: true)
        XCTAssertTrue(switchedB.didSwitch)
        let adoptedB = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB)
        let hostB = agent.runtimeHost
        XCTAssertFalse(hostB === hostA)
        let sessionB = await agent.ensureSessionReady(tabID: tabB.id, expectedWorkspaceID: workspaceB.id)
        await AgentSessionActor.run {
            sessionB.draftText = "Workspace B draft"
            // Release Host A's serial gate: reply delivers to Host A; Workspace B stays untouched.
            sessionA.codexDispatchSerialGate.finish(gate1)
        }
        let response1 = try await waitingTask1.value
        let (sessionATagsEmpty, sessionBDraft, sessionBItemsEmpty) = await AgentSessionActor.run {
            _ = sessionA.endRunAttempt(ifCurrent: waitOwnership1, source: "waiting-reply-1")
            return (sessionA.pendingTaggedFileAttachments.isEmpty, sessionB.draftText, sessionB.items.isEmpty)
        }
        if attachment == .tagged {
            let delivered = try XCTUnwrap(response1.text)
            XCTAssertTrue(delivered.contains("reply for host A"))
            XCTAssertTrue(delivered.contains(contents))
            XCTAssertTrue(sessionATagsEmpty)
        } else {
            XCTAssertEqual(response1.text, "reply for host A")
        }
        XCTAssertEqual(sessionBDraft, "Workspace B draft")
        XCTAssertTrue(sessionBItemsEmpty)

        // 2. Rejected waiting-instruction rollback after A -> B switch mutates only Host A.
        let switchedBackA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "waitingBackA", silent: true)
        XCTAssertTrue(switchedBackA.didSwitch)
        let adoptedBackA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedBackA)
        XCTAssertTrue(agent.runtimeHost === hostA)

        let (waitOwnership2, gate2) = await AgentSessionActor.run {
            sessionA.installRunID(UUID())
            let waitOwnership2 = sessionA.beginRunAttempt(source: "waiting-reply-2")
            let gate2 = sessionA.codexDispatchSerialGate.issueTicket()
            return (waitOwnership2, gate2)
        }
        let waitID2 = UUID()
        let waitingTask2 = Task { @AgentSessionActor in
            try await linksA.waitForInstruction(command: commandA, waitID: waitID2, prompt: "Next 2?", timeoutSeconds: nil)
        }
        addTeardownBlock {
            await AgentSessionActor.run {
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
                waitingTask2.cancel()
                _ = sessionA.endRunAttempt(ifCurrent: waitOwnership2, source: "waiting-reply-2")
            }
        }
        try await AsyncTestWait.waitUntil("continuation 2 installed") {
            await AgentSessionActor.run {
                sessionA.instructionWaitID == waitID2 && sessionA.instructionContinuation != nil
            }
        }

        let files = attachment == .image ? [AgentFileAttachment(source: .url("https://example.invalid/reply.png"))] : []
        let tags = await AgentSessionActor.run {
            sessionA.pendingFileAttachments = files
            if attachment == .tagged { hostA.w25AddPendingTaggedFile(relativePath: path, displayName: nil, session: sessionA) }
            hostA.w25_refreshSnapshotCache(for: sessionA)
            return sessionA.pendingTaggedFileAttachments
        }
        XCTAssertEqual(tags.map(\.relativePath), attachment == .tagged ? [path] : [])
        let target2 = try XCTUnwrap(agent.makeComposerSubmitTarget(tabID: tabA.id, session: sessionA))
        let attempt2 = AgentComposerSubmitAttempt(
            id: UUID(), target: target2, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "rolled back reply"
        )
        guard case let .claimed(claim2) = await agent.claimComposerSubmitForImmediatePresentation(attempt2) else {
            await AgentSessionActor.run { sessionA.codexDispatchSerialGate.finish(gate2) }
            return XCTFail("Failed to claim waiting reply 2")
        }
        let submit2 = await agent.executePresentedComposerSubmitAttempt(text: "rolled back reply", claim: claim2)
        guard submit2 == .submitted else {
            await AgentSessionActor.run { sessionA.codexDispatchSerialGate.finish(gate2) }
            return XCTFail("Second waiting reply was not admitted: \(submit2)")
        }
        let (row, tagsEmptyAfterSubmit2) = try await AgentSessionActor.run {
            let row = try XCTUnwrap(sessionA.items.last { $0.kind == .user && $0.text == "rolled back reply" })
            return (row, sessionA.pendingTaggedFileAttachments.isEmpty)
        }
        XCTAssertEqual(row.attachments, files)
        XCTAssertEqual(row.taggedFileAttachments, tags)
        XCTAssertTrue(tagsEmptyAfterSubmit2)

        // Switch presenter A -> B and invalidate continuation on Host A before releasing gate2.
        let switchedB2 = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "waitingB2", silent: true)
        XCTAssertTrue(switchedB2.didSwitch)
        let adoptedB2 = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB2)
        await AgentSessionActor.run { AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA) }
        _ = try? await waitingTask2.value

        let pendingFilesEmptyBeforeRelease = await AgentSessionActor.run {
            let empty = sessionA.pendingFileAttachments.isEmpty
            if attachment != .none { sessionA.draftText = "newer typing" }
            sessionA.codexDispatchSerialGate.finish(gate2)
            return empty
        }
        XCTAssertTrue(pendingFilesEmptyBeforeRelease)
        try await AsyncTestWait.waitUntil("Host A settles rejected waiting reply") {
            await AgentSessionActor.run {
                !sessionA.items.contains { $0.kind == .user && $0.text == "rolled back reply" }
                    || sessionA.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" }
            }
        }
        let (hostADraft, aFiles, aTags, bFilesEmpty, bTagsEmpty, aStillHasReply, bDraftEnd, bItemsEmptyEnd) = await AgentSessionActor.run {
            (
                hostA.scope.drafts.text(for: tabA.id),
                sessionA.pendingFileAttachments,
                sessionA.pendingTaggedFileAttachments,
                sessionB.pendingFileAttachments.isEmpty,
                sessionB.pendingTaggedFileAttachments.isEmpty,
                sessionA.items.contains { $0.kind == .user && $0.text == "rolled back reply" },
                sessionB.draftText,
                sessionB.items.isEmpty
            )
        }
        XCTAssertEqual(hostADraft, attachment != .none ? "rolled back reply\nnewer typing" : "rolled back reply")
        XCTAssertEqual(aFiles, files)
        XCTAssertEqual(aTags, tags)
        XCTAssertTrue(bFilesEmpty)
        XCTAssertTrue(bTagsEmpty)
        if attachment == .none { XCTAssertFalse(aStillHasReply) }
        XCTAssertEqual(bDraftEnd, "Workspace B draft", "Host A rollback must never overwrite Workspace B draft")
        XCTAssertTrue(bItemsEmptyEnd)
    }
}

@MainActor
private extension AgentModeViewModel {
    func referenceCurrentStatusSnapshot() -> AgentStatusPillsSnapshot {
        #if DEBUG
            test_statusPillsSnapshotBuildCount += 1
        #endif
        let sessionSnapshot = currentTabID.flatMap { statusPillsSessionSnapshot(for: $0) }
        return AgentStatusPillsSnapshot(
            currentTabID: currentTabID,
            selectedWorkflow: selectedWorkflow,
            stagedSlashCommand: stagedSlashCommandProps(tabID: currentTabID),
            selectedAgent: selectedAgent,
            runState: runState,
            autoEditEnabled: autoEditEnabled,
            interviewFirst: interviewFirst,
            executionLocation: executionLocationProps(tabID: currentTabID),
            activeAgentSessionID: sessionSnapshot?.activeAgentSessionID,
            activeRunID: sessionSnapshot?.activeRunID,
            monitor: currentMonitorPillProps()
        )
    }
}
