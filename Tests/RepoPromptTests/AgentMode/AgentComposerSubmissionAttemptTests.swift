import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
@testable import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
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

    func testLatchSuppressesRapidSameTabCallbacksButAllowsAnotherTab() throws {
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

    func testMatchingCompletionClearsOnlyUnchangedInput() throws {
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

    func testNewerTypingAndDraftRestorationSurviveCompletion() throws {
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

    func testTabSwitchPreventsOldCompletionFromClearingCurrentDraft() throws {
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

    func testStaleCompletionCannotReleaseNewerAttempt() throws {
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

    func testBlockedCompletionCannotOverwriteNewerNotice() throws {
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
        let viewModel = try makeSendingViewModel(codexController: controller)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        session.selectedReasoningEffortRaw = "high"
        try installRestoredWriter(viewModel: viewModel, session: session)
        let text = "Implement parser and tests"
        let claim = try composerClaim(viewModel: viewModel, session: session, text: text)
        let shown = session.composerModelSelection

        let result = await viewModel.submitClaimedComposerUserTurn(
            text: text, claim: claim, session: session, destinationTabID: tabID
        )

        XCTAssertEqual(result, .submitted)
        try await AsyncTestWait.waitUntil("Codex turn dispatched or rejected", timeout: 5) {
            !controller.submittedTurns.isEmpty || session.items.contains { $0.kind == .error }
        }
        let failures = session.items.map(\.text).joined(separator: "\n")
        XCTAssertEqual(controller.submittedTurns.map(\.model), ["gpt-6.1-sol"], failures)
        XCTAssertEqual(controller.submittedTurns.map(\.effort), ["high"], failures)
        XCTAssertEqual(session.composerModelSelection, shown)
        XCTAssertEqual(session.automationTurnAudit.last?.acceptedProviderRaw, "codexExec")
    }

    /// The fresh turn runs without managed tooling. A fake controller never opens the tool connection that a managed start waits for.
    func testCodexQueuedFileStartsNextTurnOnce() async throws {
        let controller = RecordingComposerCodexController()
        let viewModel = try makeSendingViewModel(codexController: controller)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredWriter(viewModel: viewModel, session: session)
        session.selectedAgent = .codexExec
        session.selectedModelRaw = "gpt-6.1-sol-high"
        session.installRunID(UUID())
        let first = session.beginRunAttempt(source: "codex-first-turn")
        session.runState = .running

        // A queued file must still be in the app's own attachment folder when its turn starts.
        let attachments = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        let image = attachments.appendingPathComponent("queued-\(UUID().uuidString).png")
        try Data("queued image".utf8).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let file = AgentFileAttachment(source: .localFile(path: image.path))
        session.pendingFileAttachments = [file]
        XCTAssertEqual(viewModel.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: "use this next"), .queued)
        XCTAssertTrue(controller.submittedTurns.isEmpty, "The Queue button waits for the turn to end")

        // The first turn ends and its terminal barrier reserves the queued message.
        session.runState = .completed
        _ = session.endRunAttempt(ifCurrent: first, source: "codex-first-turn")
        let instruction = session.pendingInstructions.removeFirst()
        session.mcpFollowUpRunPending = true
        await viewModel.startFollowUpRun(for: session, instruction: instruction)

        let failures = session.items.filter { $0.kind == .error }.map(\.text).joined(separator: "\n")
        XCTAssertEqual(controller.submittedTurns.map(\.attachments), [[file]], failures)
        XCTAssertEqual(controller.submittedTurns.map(\.expectedTurnID), [nil])
        XCTAssertTrue(controller.submittedTurns.first?.text.contains("use this next") == true)
        XCTAssertEqual(session.items.filter { $0.id == instruction.queuedTurn?.id }.map(\.attachments), [[file]])
        XCTAssertEqual(session.draftText, "")
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertTrue(session.composerState.dispatchingFiles.isEmpty)
    }

    /// Preparing the new chat suspends the send. The message belongs to that chat even if the user looks elsewhere.
    func testFirstSendStaysWithItsNewChatAfterATabSwitch() async throws {
        let send = try makeFirstSend()
        let elsewhere = send.viewModel.session(for: UUID())
        let result = await send.viewModel.executeComposerSubmitAttempt(text: send.text, claim: send.claim) {
            send.viewModel.test_setCurrentTabIDOverride(elsewhere.tabID)
            return send.destination.tabID
        }

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(send.destination.items.filter { $0.kind == .user }.map(\.text), [send.text])
        XCTAssertEqual(send.destination.selectedModelRaw, send.source.selectedModelRaw)
        XCTAssertTrue(send.source.items.isEmpty)
        XCTAssertTrue(elsewhere.items.isEmpty)
        XCTAssertEqual(send.viewModel.currentTabID, elsewhere.tabID)
        XCTAssertEqual(send.viewModel.draftRuntime.text(for: send.source.tabID), "")
    }

    func testModelChangeWhileANewChatIsPreparedKeepsTheDraft() async throws {
        let send = try makeFirstSend()
        let result = await send.viewModel.executeComposerSubmitAttempt(text: send.text, claim: send.claim) {
            send.source.selectedModelRaw = "gpt-6-luna-low"
            return send.destination.tabID
        }

        guard case .blocked = result else { return XCTFail("The message was sent with another model") }
        XCTAssertTrue(send.source.items.isEmpty)
        XCTAssertTrue(send.destination.items.isEmpty)
        XCTAssertTrue(send.controller.submittedTurns.isEmpty)
        XCTAssertEqual(send.viewModel.draftRuntime.text(for: send.source.tabID), send.text)
    }

    func testRefusedSendReturnsItsTextAboveNewerTypingOnce() async throws {
        let send = try makeFirstSend(presented: true)
        let viewModel = send.viewModel, tabID = send.source.tabID
        XCTAssertEqual(viewModel.draftRuntime.text(for: tabID), "", "The composer clears before any async work")
        XCTAssertEqual(viewModel.ui.composer.pendingSubmissions[send.claim.attempt.id]?.text, send.text)
        XCTAssertTrue(send.source.items.isEmpty)
        viewModel.storeDraftText(for: tabID, "New typing")

        for _ in 0 ..< 2 {
            let result = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) { nil }
            guard case .blocked = result else { return XCTFail("A send without a chat must be refused") }
            XCTAssertEqual(viewModel.draftRuntime.text(for: tabID), "\(send.text)\nNew typing")
        }
        XCTAssertTrue(viewModel.ui.composer.pendingSubmissions.isEmpty)
        XCTAssertNil(send.source.activeComposerSubmitAttempt)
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
            let send = try makeFirstSend(presented: true) { viewModel, source in
                viewModel.draftRuntime.unsentTextStore = AgentUnsentTextStore()
                viewModel.draftRuntime.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)
                if ending == .noWorktree { source.pendingInitialStartLocation = .newWorktree }
            }
            let drafts = send.viewModel.draftRuntime

            /// Reads the file as a restarted app would.
            func restart() async -> [[String]] {
                await drafts.unsentTextStore.flushAll()
                let store = AgentUnsentTextStore()
                store.open(unsentID, locate: locate)
                await store.synchronize(unsentID)
                return [send.source, send.destination].map { session in
                    store.claim(session.tabID, in: unsentID, for: nil) { _ in true }.map(\.draft.text)
                }
            }

            var whilePreparing: [[String]] = []
            let result = await send.viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
                whilePreparing = await restart()
                return ending == .noChat ? nil : send.destination.tabID
            }
            XCTAssertEqual(whilePreparing, [[send.text], []], "\(ending)")
            let settled = await restart()
            guard ending == .sent else {
                XCTAssertNotEqual(result, .submitted, "\(ending)")
                XCTAssertEqual(settled, [[send.text], []], "\(ending)")
                XCTAssertEqual(drafts.text(for: send.source.tabID), send.text)
                continue
            }
            XCTAssertEqual(result, .submitted)
            XCTAssertEqual(settled, [[], [send.text]], "The new chat is not saved yet")
            let row = try XCTUnwrap(send.destination.items.first { $0.kind == .user })
            XCTAssertEqual(row.id, send.claim.attempt.id)
            var chat = AgentSession(name: "New chat")
            chat.transcript = .init(turns: [.init(request: .init(from: row), startedAt: row.timestamp)])
            drafts.chatSaved(chat, for: send.destination)
            let saved = await restart()
            XCTAssertEqual(saved, [[], []], "It would return after it was sent")
        }
    }

    func testLateExecutorOfACancelledSendKeepsTheRetrysClaim() async throws {
        let send = try makeFirstSend(presented: true)
        let viewModel = send.viewModel, tabID = send.source.tabID
        viewModel.storeDraftText(for: tabID, "Next draft")
        viewModel.cancelPresentedComposerSubmission(id: send.claim.attempt.id)
        XCTAssertFalse(viewModel.composerSubmitRuntime.isCurrent(send.claim))
        XCTAssertFalse(viewModel.ui.composer.hasPendingSubmission(tabID: tabID))

        // The editor loads the returned text before the user can send it again.
        let returned = viewModel.draftRuntime.loadSnapshot(tabID: tabID).text
        XCTAssertEqual(returned, "\(send.text)\nNext draft")
        let retry = try composerClaim(viewModel: viewModel, session: send.source, text: returned, presented: true)

        let late = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
            send.destination.tabID
        }
        guard case .blocked = late else { return XCTFail("A cancelled send was dispatched") }
        let stale = await viewModel.submitClaimedComposerUserTurn(
            text: send.text, claim: send.claim, session: send.source, destinationTabID: tabID
        )
        guard case .blocked = stale else { return XCTFail("A cancelled claim reached the chat") }
        XCTAssertTrue(viewModel.composerSubmitRuntime.isCurrent(retry), "The late executor released the retry's claim")
        XCTAssertEqual(viewModel.draftRuntime.text(for: tabID), "", "The cancelled text came back twice")
        XCTAssertEqual(viewModel.ui.composer.pendingSubmissions[retry.attempt.id]?.text, returned)
        XCTAssertTrue(send.source.items.isEmpty)
        XCTAssertTrue(send.destination.items.isEmpty)
        viewModel.releaseComposerSubmitClaim(retry)
    }

    func testCompletedSendKeepsNewerTypingAndShowsItsPreviewInTheNewChat() async throws {
        let send = try makeFirstSend(presented: true)
        let viewModel = send.viewModel, composer = send.viewModel.ui.composer
        var previews: [UUID] = []
        let observation = composer.$pendingSubmissions.sink { previews += $0.values.map(\.destinationTabID) }
        defer { observation.cancel() }

        // A preview is not a claim, so the chat that shows it can still send.
        let other = viewModel.session(for: UUID())
        viewModel.movePendingComposerSubmission(send.claim, to: other.tabID)
        XCTAssertTrue(composer.hasPendingSubmission(tabID: other.tabID))
        try viewModel.releaseComposerSubmitClaim(composerClaim(viewModel: viewModel, session: other, text: "Second send"))

        let result = await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
            viewModel.storeDraftText(for: send.source.tabID, "Next message")
            return send.destination.tabID
        }

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(previews, [send.source.tabID, other.tabID, send.destination.tabID])
        XCTAssertTrue(composer.pendingSubmissions.isEmpty)
        XCTAssertEqual(send.destination.items.filter { $0.kind == .user }.map(\.text), [send.text])
        XCTAssertEqual(viewModel.draftRuntime.text(for: send.source.tabID), "Next message")

        // The run starts in the background and holds the claim until it has begun.
        let claimEnded = await send.claim.cancellation.awaitFinalization(timeout: 5)
        XCTAssertTrue(claimEnded)
        XCTAssertNil(send.source.activeComposerSubmitAttempt)
        XCTAssertEqual(send.destination.items.filter { $0.kind == .user }.map(\.text), [send.text])
        XCTAssertEqual(viewModel.draftRuntime.text(for: send.source.tabID), "Next message")
    }

    func testLocalInputOnlyComposerClaimGivesRetainedQueuedRowPositiveOrigin() async throws {
        let viewModel = try makeSendingViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredWriter(viewModel: viewModel, session: session)
        session.installLocalInputSeed(.init())
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
        let claim = try composerClaim(viewModel: viewModel, session: session, text: "Research only; do not edit.")
        defer { viewModel.releaseComposerSubmitClaim(claim) }
        let result = await viewModel.submitClaimedComposerUserTurn(text: "Research only; do not edit.", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)
        let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertEqual(session.pendingClaudeSteeringInstructions.count, 1)
        XCTAssertEqual(session.test_unsettledLocalComposerCandidateCount, 0)
        // Legacy shared default is deliberately still true for unrelated admission policy. It is
        // not proof of authorship: MCP/API callers never supply the positive composer token.
        XCTAssertEqual(viewModel.submitUserTurn(text: "MCP-origin instruction", tabID: tabID), .submitted)
        XCTAssertNil(session.items.last(where: { $0.kind == .user })?.userInputOrigin)
        session.agentTask?.cancel()
        session.saveDebounceTask?.cancel()
        session.derivedTranscriptRefreshTask?.cancel()
    }

    /// The queued-interrupt settle must outlive reply finalization: when `endActiveAssistantSegment`
    /// runs its flag-only batch after the input settled, the retained record stays offerable.
    func testLocalComposerQueuedInterruptOriginSurvivesReplyFinalizationBatch() async throws {
        let viewModel = try makeSendingViewModel()
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        try installRestoredWriter(viewModel: viewModel, session: session)
        session.installLocalInputSeed(.init())
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        session.runState = .running
        session.isMCPInstructionDispatchInProgress = true // fake retained interrupt owner, no transport
        let claim = try composerClaim(viewModel: viewModel, session: session, text: "W1")
        defer { viewModel.releaseComposerSubmitClaim(claim) }
        let result = await viewModel.submitClaimedComposerUserTurn(text: "W1", claim: claim, session: session, destinationTabID: tabID)
        XCTAssertEqual(result, .submitted)

        let composerRow = try XCTUnwrap(session.items.last(where: { $0.kind == .user }))
        XCTAssertEqual(composerRow.userInputOrigin, .localComposer)
        XCTAssertTrue(session.localInputIndex.records.contains { $0.itemID == composerRow.id })
        let epoch = session.localInputIndex.epoch
        let producedThrough = session.localInputIndex.producedThrough

        // The reply arrives and streams; its finalization touches no tracked membership or content.
        var reply = AgentChatItem.assistant("W1 sent", sequenceIndex: session.nextSequenceIndex)
        reply.isStreaming = true
        session.appendItem(reply)
        viewModel.streamRuntime.endActiveAssistantSegment(session)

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
        presented: Bool = false, prepare: @MainActor (AgentModeViewModel, AgentTabSession) -> Void = { _, _ in }
    ) throws -> FirstSend {
        let controller = RecordingComposerCodexController()
        let viewModel = try makeSendingViewModel(codexController: controller)
        let source = viewModel.session(for: UUID())
        viewModel.test_setCurrentTabIDOverride(source.tabID)
        source.selectedAgent = .codexExec
        source.selectedModelRaw = "gpt-6.1-sol-high"
        let destination = viewModel.session(for: UUID())
        try installRestoredWriter(viewModel: viewModel, session: destination)
        prepare(viewModel, source)
        let text = "Open a new chat for this"
        viewModel.storeDraftText(for: source.tabID, text)
        return try .init(
            viewModel: viewModel, controller: controller, source: source, destination: destination,
            claim: composerClaim(viewModel: viewModel, session: source, text: text, presented: presented), text: text
        )
    }

    private func makeSendingViewModel(codexController: (any CodexSessionControlling)? = nil) throws -> AgentModeViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                if let codexController { return codexController }
                preconditionFailure("This test must not start Codex")
            },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") }
        )
        addTeardownBlock { @MainActor in
            for session in viewModel.sessions.values {
                await viewModel.test_codexCoordinator.shutdownCodexSession(session)
                session.saveDebounceTask?.cancel()
            }
            try? FileManager.default.removeItem(at: root)
        }
        return viewModel
    }

    /// These isolated fixtures have no workspace manager. Give their restored payload
    /// a real workspace-qualified runtime binding rather than admitting an unscoped presenter.
    private func installRestoredWriter(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession
    ) throws {
        let sessionID = UUID()
        XCTAssertNil(viewModel.runtimeSessionStore.bindingRejection(sessionID, on: session))
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let command = try XCTUnwrap(viewModel.runtimeCommand(sessionID: sessionID))
        XCTAssertTrue(command.writer.session === session)
        XCTAssertTrue(command.isCurrent)
    }

    private func composerClaim(
        viewModel: AgentModeViewModel,
        session: AgentModeViewModel.TabSession,
        text: String,
        presented: Bool = false
    ) throws -> AgentModeViewModel.AgentComposerSubmitClaim {
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: session.tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text
        )
        let result = presented
            ? viewModel.claimComposerSubmitForImmediatePresentation(attempt, requireActiveTabOwnership: false)
            : viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        guard case let .claimed(claim) = result else {
            throw NSError(domain: "AgentComposerSubmissionAttemptTests", code: 1)
        }
        return claim
    }

    func testTypingAndPressingStopDuringSlowFirstSendRestoresTextAheadOfNewerTyping() async throws {
        let send = try makeFirstSend(presented: true)
        let viewModel = send.viewModel
        let entered = AgentSessionLinkStopSignal<Bool>()
        let resumeCreation = AgentSessionLinkStopSignal<Void>()
        defer { resumeCreation.finish(()) }
        let sending = Task { @MainActor in
            defer { entered.finish(false) }
            return await viewModel.executePresentedComposerSubmitAttempt(text: send.text, claim: send.claim) {
                entered.finish(true)
                await resumeCreation.value()
                return send.destination.tabID
            }
        }
        guard await entered.value() else { return XCTFail("First send did not reach tab creation") }
        viewModel.storeDraftText(for: send.source.tabID, "typed during send")
        let target = viewModel.makeRunCancelTarget(tabID: send.source.tabID, session: send.source)
        let stopped = await viewModel.cancelAgentRun(target: target)
        XCTAssertTrue(stopped)
        resumeCreation.finish(())
        let result = await sending.value
        guard case .blocked = result else { return XCTFail("Stopped first send must not dispatch") }
        XCTAssertTrue(send.controller.submittedTurns.isEmpty)
        XCTAssertFalse(send.source.items.contains { $0.kind == .user })
        XCTAssertFalse(send.destination.items.contains { $0.kind == .user })
        XCTAssertEqual(viewModel.draftRuntime.text(for: send.source.tabID), "\(send.text)\ntyped during send")
        XCTAssertTrue(viewModel.ui.composer.pendingSubmissions.isEmpty)
        XCTAssertTrue(send.claim.cancellation.isFinalized)
        XCTAssertNil(send.source.composerStartCancellation)
    }

    func testStopAdmitsInPlaceBoundFirstSendRenderedBeforeBinding() async throws {
        let send = try makeFirstSend(presented: true)
        let viewModel = send.viewModel, source = send.source
        XCTAssertNil(source.activeAgentSessionID)
        let target = viewModel.makeRunCancelTarget(tabID: source.tabID, session: source)
        XCTAssertNil(target.expectedActiveAgentSessionID)
        XCTAssertEqual(target.expectedPendingComposerAttemptID, send.claim.attempt.id)

        let workspaceID = UUID()
        let creation = AgentSessionCreationClaim(workspaceID: workspaceID)
        source.installPersistentSessionBinding(.init(tabID: source.tabID, sessionID: creation.sessionID, workspaceID: workspaceID))
        let handle = try XCTUnwrap(source.acceptFreshCreation(creation, workspaceID: workspaceID))
        let command = try send.claim.scope.admit(session: source, expectedWorkspaceID: workspaceID, requirement: .creation(handle))
        send.claim.scope.submissions.bindFirstSendInPlace(send.claim, writer: command.writer)
        viewModel.storeDraftText(for: source.tabID, "typed during send")

        let stopped = await viewModel.cancelAgentRun(target: target)
        XCTAssertTrue(stopped)
        XCTAssertTrue(send.claim.cancellation.isWithdrawn)
        XCTAssertTrue(send.claim.cancellation.isFinalized)
        XCTAssertNil(source.activeComposerSubmitAttempt)
        XCTAssertEqual(viewModel.draftRuntime.text(for: source.tabID), "\(send.text)\ntyped during send")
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
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode

        let fresh = await viewModel.slashSkillSuggestions(for: "")
        XCTAssertFalse(fresh.contains { $0.relativePath == "compact" })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "   "
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)
        let emptyConversation = await viewModel.slashSkillSuggestions(for: "comp")
        XCTAssertTrue(emptyConversation.isEmpty)
        session.providerSessionID = "restored-conversation"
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
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        for provider: AgentProviderKind in [.codexExec, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .cursor, .openCode, .grokBuild, .devin, .antigravity] {
            viewModel.selectedAgent = provider
            let suggestions = await viewModel.slashSkillSuggestions(for: "comp")
            XCTAssertFalse(suggestions.contains { $0.subtitle == "Compact Claude Code conversation context" }, provider.rawValue)
        }
    }

    func testActiveClaudeRuntimeCommandsReachMenuButNotOtherProviders() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "restored-conversation"
        session.claudeController = SlashSuggestionRuntime()
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let claude = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(claude.map(\.relativePath), ["context"])
        session.selectedAgent = .cursor
        let cursor = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertFalse(cursor.contains { $0.relativePath == "context" })
    }

    func testSuspendedRuntimeLookupCannotPublishAfterProviderSwitch() async {
        let viewModel = makeViewModel()
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let started = expectation(description: "runtime command lookup started")
        let runtime = SlashSuggestionRuntime(holdLookup: true, onLookup: { started.fulfill() })
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.claudeController = runtime
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let pending = Task { await viewModel.slashSkillSuggestions(for: "context") }
        await fulfillment(of: [started], timeout: 2)
        session.selectedAgent = .cursor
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
        let catalog = AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home"))
        let viewModel = makeViewModel(root: root, catalog: catalog)
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        viewModel.selectedAgent = .claudeCode
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "restored-conversation"
        session.claudeController = SlashSuggestionRuntime()
        viewModel.test_installLiveSession(session)
        viewModel.test_setCurrentTabIDOverride(session.tabID)

        let suggestions = await viewModel.slashSkillSuggestions(for: "compact")
        XCTAssertEqual(suggestions.map(\.relativePath), ["compact", "skill:compact"])
        XCTAssertTrue(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .claudeCode).isEmpty)
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/skill:compact", agentKind: .claudeCode).first?.definition.name, "compact")
        let explicit = await viewModel.slashSkillSuggestions(for: "skill:compact")
        XCTAssertEqual(explicit.map(\.relativePath), ["skill:compact"])
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .cursor).first?.definition.name, "compact")
        // Deliberate compatibility policy: a local skill shadows even an advertised
        // non-compact built-in. The displayed local row must match actual expansion.
        let context = await viewModel.slashSkillSuggestions(for: "context")
        XCTAssertEqual(context.map(\.relativePath), ["context"])
        XCTAssertEqual(context.first?.subtitle, "Local context skill")
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/context", agentKind: .claudeCode).first?.definition.name, "context")
        XCTAssertFalse(context.first?.submitsOnExactEnter ?? true)
        session.selectedAgent = .cursor
        XCTAssertTrue(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .claudeCode).isEmpty)
        XCTAssertEqual(viewModel.providerInputRuntime.resolvedSlashSkillInvocations(in: "/compact", agentKind: .cursor).first?.definition.name, "compact")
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
        let viewModel = makeViewModel(root: root, catalog: AgentSkillCatalog(homeDirectoryURL: root.appendingPathComponent("home")))
        addTeardownBlock { await viewModel.test_retireAndCancelFixture() }
        let session = AgentModeViewModel.TabSession(tabID: UUID())
        session.selectedAgent = .claudeCode
        session.providerSessionID = "existing-conversation"
        session.claudeController = SlashSuggestionRuntime(commands: runtimeCommands)
        viewModel.test_installLiveSession(session)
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

    private func makeViewModel(root: URL? = nil, catalog: AgentSkillCatalog? = nil) -> AgentModeViewModel {
        AgentModeViewModel(
            testWorkspacePath: root?.path,
            skillCatalog: catalog,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Slash suggestions must not start Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "slash suggestions test") }
        )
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
    func testUnavailableWorkflowPreservesManualSelectionAndDraft() async throws {
        let fixture = try makeFixture(presented: false)
        let vm = fixture.viewModel
        fixture.session.selectedWorkflow = AgentWorkflow.review.definition
        let network = ServerNetworkManager.shared
        let previous = network.toolsGloballyEnabled
        let hidden = AgentWorkflowStore.shared.hiddenBuiltInIDs
        let featured = AgentWorkflowStore.shared.featuredWorkflowIDs
        await network.setEnabled(false)
        let result = vm.submitUserTurn(text: Self.text, tabID: fixture.session.tabID)
        XCTAssertEqual(result, .blocked(message: AgentWorkflowAvailability.Reason.mcpDisabled.message))
        XCTAssertEqual(fixture.session.selectedWorkflow, AgentWorkflow.review.definition)
        XCTAssertEqual(fixture.session.draftText, Self.text)
        XCTAssertTrue(fixture.session.items.isEmpty)
        await network.setEnabled(previous)
        fixture.session.selectedWorkflow = nil
        XCTAssertEqual(vm.submitUserTurn(text: Self.text, tabID: fixture.session.tabID), .submitted)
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
            XCTAssertFalse(rendered.contains("agent_manage list_sessions"), workflow.rawValue)
            if [.deepPlan, .orchestrate, .optimize].contains(workflow) {
                XCTAssertTrue(rendered.contains("file_actions.delete"), workflow.rawValue)
                XCTAssertTrue(workflow.definition.wrapUserText("Task").contains("cleanup_sessions"))
            }
            if workflow == .investigate {
                XCTAssertTrue(rendered.contains("if its route offers `agent_explore`. Otherwise it performs those checks itself."))
            }
            if workflow == .optimize {
                XCTAssertFalse(rendered.contains("Same session-cleanup hygiene as Phase 3."))
                XCTAssertTrue(workflow.definition.wrapUserText("Task").contains("Same session-cleanup hygiene as Phase 3."))
            }
        }
    }

    func testWorkflowAvailabilityUsesDeclaredCapabilities() {
        let expected: [AgentWorkflow: [AgentWorkflow.Requirement]] = [
            .deepPlan: [.contextBuilder([.plan], export: true), .fileActions(["create", "delete"]), .agentRun(["start", "wait"]), .askUser, .readFile],
            .investigate: [.contextBuilder([.question]), .askOracle, .agentRun(["start", "wait"]), .manageSelection(["add", "remove"])],
            .refactor: [.contextBuilder([.review, .plan], export: true), .agentRun(["start", "wait", "steer"]), .readFile],
            .review: [.contextBuilder([.review]), .git(["status", "log", "diff"])],
            .build: [.contextBuilder([.plan]), .fileTree, .applyEdits],
            .orchestrate: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .agentManage(["list_agents"]), .applyEdits],
            .optimize: [.contextBuilder([.plan], export: true), .agentRun(["start", "wait", "steer"]), .manageSelection(["set"]), .askOracle],
            .oracleExport: [.contextBuilder([.clarify]), .prompt(["export"])]
        ]
        for (workflow, tools): (AgentWorkflow, [String]) in [
            (.build, ["apply_edits"]), (.orchestrate, ["apply_edits"]), (.investigate, ["manage_selection"]), (.refactor, ["read_file"]), (.optimize, ["manage_selection", "ask_oracle", "agent_run"])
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

    func testBuiltInWorkflowsNameTheSwitchedOffFeature() {
        let refusal = "Context Builder is turned off. Turn it on in Settings → Experimental."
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
        XCTAssertFalse(hosted.contains("agent_manage list_sessions"))
        XCTAssertFalse(hosted.contains("cleanup_sessions"))
        XCTAssertTrue(hosted.contains("file_actions.delete"))
        XCTAssertTrue(hosted.contains("do not replay the mutation"))

        for enabled in [false, true] {
            for sessions in [false, true] {
                for files in [false, true] {
                    for id: RepoPromptWorkflowID in [.orchestrate, .optimize] {
                        let text = RepoPromptWorkflowPrompts.render(
                            id: id,
                            variant: .agent,
                            housekeeping: .init(enabled: enabled, sessionCleanupAvailable: sessions, fileDeletionAvailable: files)
                        )
                        XCTAssertEqual(text.contains("Before a paid agent or Oracle call"), enabled)
                        XCTAssertEqual(text.contains("do not replay the mutation"), enabled)
                        XCTAssertEqual(text.contains("stop retrying"), enabled)
                        XCTAssertEqual(text.contains("agent_manage list_sessions"), enabled && sessions)
                        XCTAssertEqual(text.contains("cleanup_sessions"), enabled && sessions)
                        XCTAssertEqual(text.contains("file_actions.delete"), enabled && files)
                    }
                }
            }
        }
    }

    func testUnsubmittedDraftReturnsWhenComposerCloses() async throws {
        let fixture = try makeFixture()
        fixture.viewModel.withdrawUnpublishedComposerSubmissionsForPresentationLoss()
        XCTAssertTrue(fixture.claim.cancellation.isWithdrawn)
        XCTAssertEqual(fixture.viewModel.draftRuntime.text(for: fixture.session.tabID), Self.text)
    }

    private static let text = "Review the parser for correctness and edge cases"

    private struct Fixture {
        let viewModel: AgentModeViewModel
        let session: AgentModeViewModel.TabSession
        let claim: AgentModeViewModel.AgentComposerSubmitClaim
    }

    /// - Parameter presented: moves the draft into a pending send, as pressing Return does.
    private func makeFixture(presented: Bool = true) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let viewModel = AgentModeViewModel(
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("Workflow tests must not launch Codex") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "test terminal") }
        )
        let workspace = WorkspaceModel(id: UUID(), dateModified: Date(), name: "Workflows", repoPaths: [root.path], lastUsed: Date(), composeTabs: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(tabID)
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.selectedModelRaw = "claude-opus-5-5"
        session.selectedClaudeEffortRaw = "high"
        viewModel.storeDraftText(for: tabID, Self.text)
        let target = try XCTUnwrap(viewModel.makeComposerSubmitTarget(tabID: tabID, session: session))
        let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: Self.text)
        let result = presented
            ? viewModel.claimComposerSubmitForImmediatePresentation(attempt)
            : viewModel.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
        guard case let .claimed(claim) = result else {
            throw NSError(domain: "WorkflowAvailabilityTests", code: 1)
        }
        addTeardownBlock { @MainActor in
            viewModel.releaseComposerSubmitClaim(claim)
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
        let acpRunLocksModelControls = session?.runState.isActive == true
            && (selectedAgent == .cursor || !acpControls.isEmpty)
        return AgentComposerProps(
            computerUse: computerUseComposerProps(session: session),
            imageAttachmentNotice: session?.imageAttachmentNotice,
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
            isProviderPickerLockedForCurrentTab: isProviderPickerLocked(tabID: tabID),
            lockedAgentSelectionMessage: lockedAgentSelectionMessage(tabID: tabID),
            autoEditEnabled: autoEditEnabled,
            stagedSlashCommand: stagedSlashCommandProps(tabID: tabID),
            draftRestorationEvent: draftRestorationEvent.map(AgentDraftRestorationProps.init),
            fileTagLookupContextIdentity: agentWorkspaceLookupContextIdentity(tabID: tabID, session: session)
        )
    }
}

@MainActor
final class AgentComposerProjectionEquivalenceTests: XCTestCase {
    func testCurrentWorkspaceProjectionMatchesReferenceAcrossProvidersAndRunStates() throws {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Projection must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "projection only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let freshID = UUID()
        vm.test_setCurrentTabIDOverride(freshID)
        XCTAssertEqual(vm.makeComposerProps(), vm.referenceCurrentComposerProps())
        let tabID = UUID()
        vm.test_setCurrentTabIDOverride(tabID)
        let session = vm.session(for: tabID)
        session.hasLoadedPersistedState = true
        defer { session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        }
        for agent in [AgentProviderKind.claudeCode, .codexExec, .cursor] {
            for state in [AgentSessionRunState.idle, .running, .waitingForUser] {
                for managed in [false, true] {
                    session.selectedAgent = agent
                    session.selectedModelRaw = AgentModelCatalog.defaultModelRaw(for: agent)
                    session.runState = state
                    session.isMCPOriginated = managed
                    session.pendingFileAttachments = [.init(source: .localFile(path: "/tmp/explicit.txt"), title: "explicit.txt", fileName: "explicit.txt")]
                    vm.updateBindingsFromSession(session)
                    var expected = vm.referenceCurrentComposerProps()
                    // The pre-queue projection has no queue capability. This fixture has no Codex
                    // Computer Use or compaction. Without a prompt to steer, Cursor queues in any active state.
                    expected.canQueueWhileRunning = state == .running || (agent == .cursor && state.isActive)
                    XCTAssertEqual(vm.makeComposerProps(), expected, "\(agent) / \(state) / managed \(managed)")
                    var expectedStatus = vm.referenceCurrentStatusSnapshot()
                    if agent == .codexExec {
                        let window = try XCTUnwrap(AgentCodexWindowProps(session))
                        XCTAssertEqual(window.isBusy, state.isActive)
                        expectedStatus.codexWindow = window
                    }
                    XCTAssertEqual(vm.makeStatusPillsSnapshot(), expectedStatus, "Status \(agent) / \(state) / managed \(managed)")
                }
            }
        }
    }

    func testExplicitEditorSubjectAndCanonicalRestorationDoNotFollowForegroundTab() {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Editor must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "editor only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = vm.session(for: foregroundID), target = vm.session(for: targetID)
        defer { for session in [foreground, target] {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        } }
        let subject = AgentComposerSubject.tab(targetID)
        XCTAssertTrue(subject.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(subject.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        XCTAssertFalse(AgentComposerSubject.currentTab.ownsEditor(tabID: targetID, ownerCurrentTabID: foregroundID))
        XCTAssertTrue(AgentComposerSubject.currentTab.ownsEditor(tabID: foregroundID, ownerCurrentTabID: foregroundID))
        let actions = AgentComposerActions.make(vm: vm, subject: subject, composerUI: AgentComposerUIStore(), windowID: 0)
        vm.storeDraftText(for: foregroundID, "foreground untouched")
        actions.storeDraft(targetID, "newer typing", 0)
        vm.restoreComposerDraft(tabID: targetID, text: "rejected message\nnewer typing", message: "attachment refused", strategy: .replaceAlways)
        target.runState = .running
        vm.reportAttachmentFailures(tabID: targetID, [.init(fileName: "image.png", reason: "Unreadable")])
        let props = AgentComposerProjection.props(vm: vm, subject: subject)
        XCTAssertEqual(props.imageAttachmentNotice?.tabID, targetID)
        if let notice = props.imageAttachmentNotice {
            actions.acknowledgeAttachmentNotice(notice)
            XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: subject).imageAttachmentNotice)
        }
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).imageAttachmentNotice)
        XCTAssertEqual(props.draftRestorationEvent?.tabID, targetID)
        XCTAssertEqual(props.draftRestorationEvent?.text, "rejected message\nnewer typing")
        XCTAssertEqual(vm.draftRuntime.text(for: foregroundID), "foreground untouched")
        XCTAssertEqual(vm.currentTabID, foregroundID)
        XCTAssertNil(AgentComposerProjection.props(vm: vm, subject: .tab(foregroundID)).draftRestorationEvent)
        actions.storeDraft(targetID, "rejected message\nnewer typing\nmore typing", 0)
        vm.restoreComposerDraft(tabID: foregroundID, text: "foreground rejection", message: "other tab", strategy: .replaceAlways)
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
        vm.test_setSuppressesAgentSessionPersistence(true)
        let foregroundID = UUID(), targetID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundID)
        let foreground = vm.session(for: foregroundID), target = vm.session(for: targetID)
        defer { for session in [foreground, target] {
            session.saveDebounceTask?.cancel()
            session.persistedLoadTask?.cancel()
        } }
        foreground.selectedAgent = .claudeCode
        target.selectedAgent = .codexExec
        target.codexConversationID = "fixture-thread"
        let expected = vm.codexCoordinator.nativeSlashCommandSuggestions(for: target, query: "compact", limit: 1)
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
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
            }
        }
        let agent = window.agentModeViewModel
        let bootstrapHost = agent.runtimeHost

        // 1. Pre-adoption canonical window refuses legacy startAgentRun without spawning a provider.
        XCTAssertNotNil(agent.canonicalWorkspaceHostPreparation)
        XCTAssertNil(bootstrapHost.workspaceActivation)
        XCTAssertNil(bootstrapHost.scope.execution)
        let preAdoptionTabID = UUID()
        let preAdoptionOutcome = AgentRunStartOutcomeRecorder()
        let preAdoptionResult = await agent.startAgentRun(
            tabID: preAdoptionTabID,
            initialMessage: "Should refuse pre-adoption",
            startOutcome: preAdoptionOutcome
        )
        XCTAssertEqual(preAdoptionResult, .preDispatchRejected(message: AgentModeViewModel.staleComposerSubmitTargetMessage))
        XCTAssertFalse(preAdoptionOutcome.outcome.didStart)
        XCTAssertNil(bootstrapHost.scope.sessions[preAdoptionTabID])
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
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        XCTAssertFalse(host === bootstrapHost)
        XCTAssertEqual(host.route.identity.kind, .independent)
        XCTAssertEqual(host.workspaceActivation?.key.owner.workspaceID, workspace.id)
        XCTAssertTrue(host.workspaceActivation?.isCurrent == true)

        // 3. Submit through real composer projection + claim + executePresentedComposerSubmitAttempt on the canonical host.
        let navigation = AgentModeNavigationController()
        navigation.onAppear(isEmptyWorkspace: false, windowState: window, agentModeVM: agent)
        let editorTabID = try XCTUnwrap(agent.currentTabID)
        let editorSession = await agent.ensureSessionReady(tabID: editorTabID)
        editorSession.selectedAgent = .openCode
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
        guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical composer failed to claim input")
        }
        let sendTask = Task { @MainActor in
            await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim)
        }
        var activeSession: AgentTabSession?
        try await AsyncTestWait.waitUntil("canonical composer launches scripted ACP provider") {
            guard let destinationTabID = agent.currentTabID,
                  let candidate = host.scope.sessions[destinationTabID],
                  candidate.acpController != nil, candidate.runID != nil else { return false }
            activeSession = candidate
            return true
        }
        let session = try XCTUnwrap(activeSession)
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)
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
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        guard case let .unique(writer) = host.scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspace.id),
              writer.scope === host.scope, writer.session === session, writer.isCurrent
        else {
            return XCTFail("The submitted turn must retain its exact canonical writer")
        }
        if let producer = session.agentTask { await producer.value }

        var loaded: AgentSession?
        try await AsyncTestWait.waitUntil("canonical composer turn settles and automatically saves") {
            guard writer.isCurrent, !session.runState.isActive,
                  session.lastTerminalCommitRevision?.terminalState == .completed,
                  !session.isDirty, !host.scope.saveQueue.hasPendingSave(sessionID: sessionID)
            else { return false }
            loaded = try? await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            return writer.isCurrent && loaded != nil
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
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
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
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select codex canonical tab") { agent.currentTabID == sourceTab.id }
        let session = await agent.ensureSessionReady(tabID: sourceTab.id, expectedWorkspaceID: workspace.id)
        session.selectedAgent = .codexExec
        let activeRunID = UUID()
        session.installRunID(activeRunID)
        let ownership = session.beginRunAttempt(source: "codex-midturn-streaming-test")
        session.runState = .running
        defer {
            session.runState = .idle
            _ = session.endRunAttempt(ifCurrent: ownership, source: "codex-midturn-streaming-test")
        }

        // Hold Codex's serial dispatch gate so the mid-turn submission queues behind the active turn.
        let predecessorTicket = session.codexDispatchSerialGate.issueTicket()
        defer { session.codexDispatchSerialGate.finish(predecessorTicket) }
        session.pendingFileAttachments = files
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
        guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
            return XCTFail("Canonical Codex composer failed to claim mid-turn input")
        }
        let submission = await agent.executePresentedComposerSubmitAttempt(text: prompt, claim: claim)
        XCTAssertEqual(submission, .submitted)
        XCTAssertTrue(session.items.contains { $0.kind == .user && $0.text == prompt })

        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        // Simulate active-run streaming advancing `sourceItemsRevision` while the mid-turn input
        // is queued on the serial gate, then invalidate scheduled starts to force pre-dispatch refusal.
        let revisionBeforeStreaming = session.sourceItemsRevision
        session.appendItem(.assistant("Streaming assistant delta", sequenceIndex: session.nextSequenceIndex))
        XCTAssertGreaterThan(session.sourceItemsRevision, revisionBeforeStreaming)
        agent.storeDraftText(for: sourceTab.id, "Later unsent draft typing")
        session.stopState.invalidateScheduledStarts()

        session.codexDispatchSerialGate.finish(predecessorTicket)
        try await AsyncTestWait.waitUntil("mid-turn pre-dispatch refusal records notDispatched diagnostic") {
            session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" }
        }
        XCTAssertTrue(
            session.items.contains { $0.kind == .user && $0.text == prompt },
            "User row must stay retained when streaming advanced sourceItemsRevision"
        )
        XCTAssertTrue(
            session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
            "Refused mid-turn input must surface an explicit notDispatched diagnostic"
        )
        XCTAssertEqual(session.pendingFileAttachments, files)
        XCTAssertEqual(
            agent.draftRuntime.text(for: sourceTab.id),
            files.isEmpty ? "Later unsent draft typing" : prompt + "\nLater unsent draft typing",
            "Failed rollback must never clobber later user draft typing"
        )
        let compactedTranscript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .idle)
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
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QueuedText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let unsentID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: unsentID, name: "Queued", customStoragePath: folder), root: folder
                )
            }
            let drafts = agent.draftRuntime
            drafts.unsentTextStore = AgentUnsentTextStore()
            await drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            let ownership = session.beginRunAttempt(source: "queued-force-quit")
            session.runState = .running
            defer {
                session.runState = .idle
                _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-force-quit")
            }

            agent.persistenceRuntime.debounce = { try await Task.sleep(for: .seconds(60)) }
            var release: CheckedContinuation<Void, Never>?
            var failures = 0
            agent.persistenceRuntime.saver = { payload, workspace, count in
                if earlierSaveIsHeld, payload.pendingComposerQueueRecovery == nil {
                    await withCheckedContinuation { release = $0 }
                } else if !earlierSaveIsHeld, failures == 0, payload.pendingComposerQueueRecovery != nil {
                    failures += 1
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }
            if earlierSaveIsHeld {
                session.isDirty = true
                Task { await agent.persistenceRuntime.flushSave(for: session.tabID) }
                try await AsyncTestWait.waitUntil("an earlier save is being written") { release != nil }
            }
            agent.storeDraftText(for: session.tabID, "Do this next")
            XCTAssertEqual(agent.enqueueComposerMessage(tabID: session.tabID), .queued)
            if !earlierSaveIsHeld {
                try await AsyncTestWait.waitUntil("the save fails") { failures == 1 }
                await agent.persistenceRuntime.waitForInFlightSave(sessionID: sessionID)
            }
            await drafts.unsentTextStore.flushAll()

            // The process ends here. Only the two files are left.
            let interrupted = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            XCTAssertNil(interrupted?.pendingComposerQueueRecovery)
            let relaunched = AgentSessionRuntimeStore().makeScope()
            relaunched.drafts.unsentTextStore = AgentUnsentTextStore(writeDelay: .seconds(60))
            let reopened = relaunched.makeSession(tabID: session.tabID)
            relaunched.installSession(reopened)
            await relaunched.drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
            XCTAssertEqual(reopened.draftText, "Do this next", "held: \(earlierSaveIsHeld)")

            // Had it lived on, the next finished save would have replaced the copy.
            if let release {
                release.resume()
            } else {
                await agent.persistenceRuntime.flushSave(for: session.tabID)
            }
            try await AsyncTestWait.waitUntil("the chat's file has replaced the copy") {
                drafts.unsentTextStore.claim(session.tabID, in: unsentID, for: nil) { _ in true }.isEmpty
            }
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            XCTAssertEqual(saved?.pendingComposerQueueRecovery?.map(\.text), ["Do this next"])
        }
    }

    func testAQueuedMessageIsSavedAtOnceAndOnlyInItsChat() async throws {
        let fixture = try await makeCanonicalSession()
        let (agent, session) = (fixture.agent, fixture.session)
        let workspace = try XCTUnwrap(agent.workspaceManager?.activeWorkspace)
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        let ownership = session.beginRunAttempt(source: "queued-save")
        session.runState = .running
        defer {
            session.runState = .idle
            _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-save")
        }
        agent.persistenceRuntime.debounce = { try await Task.sleep(for: .seconds(60)) }
        agent.storeDraftText(for: session.tabID, "Do this next")
        XCTAssertEqual(agent.enqueueComposerMessage(tabID: session.tabID), .queued)
        try await AsyncTestWait.waitUntil("the queued message is saved without a pause", timeout: 5) { !session.isDirty }

        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
        XCTAssertEqual(saved?.pendingComposerQueueRecovery?.map(\.text), ["Do this next"])
        let unsent = agent.draftRuntime.unsentTextStore.claim(session.tabID, in: workspace.id, for: nil) { _ in true }
        XCTAssertEqual(unsent.map(\.draft.text), [], "It would return twice")
    }

    /// While its file is read, a message has left the queue and has no row yet.
    func testAForceQuitDuringOrAfterSendingAQueuedMessageKeepsItOnce() async throws {
        for isRefused in [true, false] {
            let path = "QueuedNote.swift"
            let fixture = try await makeCanonicalSession(repoFiles: [path: "let queuedMarker = 1"])
            let (agent, session) = (fixture.agent, fixture.session)
            let workspace = try XCTUnwrap(agent.workspaceManager?.activeWorkspace)
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SendingText-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let unsentID = UUID()
            let locate: AgentUnsentTextStore.Locate = {
                WorkspaceSessionLocation(
                    AgentSessionWorkspaceDescriptor(id: unsentID, name: "Sending", customStoragePath: folder), root: folder
                )
            }
            let drafts = agent.draftRuntime
            drafts.unsentTextStore = AgentUnsentTextStore()
            await drafts.openUnsentText(in: unsentID, workflow: { _ in nil }, locate: locate)?.value
            // Keep the normal debounce so a newer save can supersede the immediate queue write.
            session.selectedAgent = .claudeCode
            session.installRunID(UUID())
            let ownership = session.beginRunAttempt(source: "queued-send")
            session.runState = .waitingForApproval
            defer {
                session.runState = .idle
                _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-send")
            }

            /// Read both files as a restarted app would, optionally taking a save at the current dispatch step.
            func restart(save: Bool = true) async throws -> (unsent: [AgentQueuedDraft], rows: Int) {
                if save {
                    session.isDirty = true
                    await agent.persistenceRuntime.flushSave(for: session.tabID)
                }
                await drafts.unsentTextStore.flushAll()
                let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
                let chat = try XCTUnwrap(saved)
                let store = AgentUnsentTextStore()
                store.open(unsentID, locate: locate)
                await store.synchronize(unsentID)
                let entries = store.claim(session.tabID, in: unsentID, for: nil) { _ in true }.map(\.draft)
                return (
                    (chat.pendingComposerQueueRecovery ?? []) + entries,
                    (chat.transcript?.turns ?? []).filter { $0.request?.text == "read this" }.count
                )
            }

            agent.addPendingTaggedFile(tabID: session.tabID, relativePath: path)
            let tags = session.pendingTaggedFileAttachments
            XCTAssertEqual(
                agent.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "read this", delivery: .steerWhenReady), .queued
            )
            let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
            try await AsyncTestWait.waitUntil("the queued message is saved", timeout: 5) { !session.isDirty }
            await agent.persistenceRuntime.waitForInFlightSave(sessionID: sessionID)
            let queued = try await restart(save: false)
            XCTAssertEqual(queued.unsent.map(\.text), ["read this"])
            XCTAssertEqual(queued.unsent.flatMap(\.tags), tags)
            XCTAssertEqual(queued.rows, 0)

            var whileWaiting: Result<(unsent: [AgentQueuedDraft], rows: Int), Error>?
            agent.test_afterExplicitTaggedFilePreparation = { session in
                do { whileWaiting = try await .success(restart()) } catch { whileWaiting = .failure(error) }
                if isRefused { session.runState = .waitingForApproval }
            }
            defer { agent.test_afterExplicitTaggedFilePreparation = nil }
            // Holds the steering drain, so an accepted message stays with its row.
            session.isMCPInstructionDispatchInProgress = true
            session.runState = .running
            XCTAssertEqual(agent.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: id), .submitted)
            try await AsyncTestWait.waitUntil("the send is settled", timeout: 5) {
                session.composerState.dispatching.isEmpty && session.activeComposerSubmitAttempt == nil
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
        session.selectedAgent = .claudeCode
        session.installRunID(UUID())
        let ownership = session.beginRunAttempt(source: "queued-refusal")
        session.runState = .waitingForApproval
        defer {
            session.runState = .idle
            _ = session.endRunAttempt(ifCurrent: ownership, source: "queued-refusal")
        }
        agent.addPendingTaggedFile(tabID: session.tabID, relativePath: path)
        let tags = session.pendingTaggedFileAttachments
        XCTAssertEqual(tags.map(\.relativePath), [path])
        XCTAssertEqual(
            agent.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: "read this", delivery: .steerWhenReady), .queued
        )
        let id = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn?.id)
        let rows = session.items

        // Another approval appears while the file is being read, so the writer refuses after publishing the row.
        agent.test_afterExplicitTaggedFilePreparation = { $0.runState = .waitingForApproval }
        defer { agent.test_afterExplicitTaggedFilePreparation = nil }
        session.runState = .running
        XCTAssertEqual(agent.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: id), .submitted)
        try await AsyncTestWait.waitUntil("the refused message returns", timeout: 5) {
            session.pendingTaggedFileAttachments == tags && session.activeComposerSubmitAttempt == nil
        }
        XCTAssertEqual(session.runState, .waitingForApproval, "The refusal must come after preparation")
        XCTAssertEqual(session.draftText, "read this")
        XCTAssertEqual(session.items, rows)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertTrue(session.composerState.dispatchingFiles.isEmpty)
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
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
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
        addTeardownBlock { @MainActor in
            if !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select codex row 1 tab") { agent.currentTabID == sourceTab.id }
        let session = await agent.ensureSessionReady(tabID: sourceTab.id, expectedWorkspaceID: workspace.id)
        return .init(agent: agent, host: host, session: session, directory: directory)
    }

    private func assertCanonicalMidTurnCodexDispatch(
        withAttachment: Bool, bootstrapReady: Bool = true, cancelDuringSetup: Bool = false, cancelBeforeWrite: Bool = false,
        fromQueue: Bool = false
    ) async throws {
        let fixture = try await makeCanonicalSession()
        let (agent, host, session, directory) = (fixture.agent, fixture.host, fixture.session, fixture.directory)
        session.selectedAgent = .codexExec

        var observerCancellations = 0
        if cancelBeforeWrite {
            host.codexCoordinator.testCodexSendObserverWaitEntered = {
                observerCancellations += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        defer { host.codexCoordinator.testCodexSendObserverWaitEntered = nil }
        var bootstrapAttempts = 0
        if !bootstrapReady {
            agent.test_initializeRunService(mcpServerEnabler: {
                bootstrapAttempts += 1
                if cancelDuringSetup {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
                return false
            })
        }
        let controller = RecordingComposerCodexController()
        _ = try await controller.startOrResume(existing: nil, baseInstructions: "", model: "gpt-5.4", reasoningEffort: nil, serviceTier: nil)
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
        defer {
            session.codexController = nil
            session.runState = .idle
            _ = session.endRunAttempt(ifCurrent: ownership, source: "codex-row1-positive")
        }

        var files: [AgentFileAttachment] = []
        if withAttachment {
            let original = AgentFileAttachment(source: .url("https://example.invalid/first.png"))
            let reservation = try XCTUnwrap(agent.attachmentRuntime.reserveAttachmentsForTurn([original], session: session))
            agent.attachmentRuntime.markAttachmentsConsumed(for: session, reservationID: reservation)
            XCTAssertEqual(session.attachmentTurnState, .consumed(reservationID: reservation, attachments: [original]))

            // Import a real managed copy and remove the source before dispatch.
            let image = directory.appendingPathComponent("second.png")
            let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
            try png.write(to: image)
            await agent.attachFiles(tabID: session.tabID, urls: [image]).value
            files = session.pendingFileAttachments
            guard case let .localFile(path) = try XCTUnwrap(files.first).source else { return XCTFail("Expected managed image") }
            XCTAssertNotEqual(path, image.path)
            try FileManager.default.removeItem(at: image)
            addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        }
        let originalTurnState = session.attachmentTurnState

        // Hold Codex's serial dispatch gate while submitting the second input.
        let serialGate = session.codexDispatchSerialGate
        let predecessorTicket = serialGate.issueTicket()
        defer { serialGate.finish(predecessorTicket) }
        let secondPrompt = "Second mid-turn input"
        var sentID: UUID?
        let workspaceID = try XCTUnwrap(agent.workspaceManager?.activeWorkspace?.id)
        func unsentCopies() -> [AgentQueuedDraft] {
            var copies: [AgentQueuedDraft] = []
            _ = agent.draftRuntime.unsentTextStore.claim(session.tabID, in: workspaceID, for: nil) { entry in
                if entry.draft.queuedID == sentID { copies.append(entry.draft) }
                return false
            }
            return copies
        }
        var presentedTarget: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("canonical Codex Row 1 publishes submit target") {
            presentedTarget = agent.makeComposerSubmitTarget(tabID: session.tabID, session: session)
            return presentedTarget != nil
        }
        let target = try XCTUnwrap(presentedTarget)
        if fromQueue {
            XCTAssertEqual(agent.enqueueComposerMessage(tabID: session.tabID, rawDraftSnapshot: secondPrompt), .queued)
            XCTAssertTrue(session.pendingFileAttachments.isEmpty)
            let turn = try XCTUnwrap(session.pendingInstructions.first?.queuedTurn)
            sentID = turn.id
            XCTAssertEqual(turn.attachments, files)
            XCTAssertEqual(agent.promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: turn.id), .submitted)
            XCTAssertTrue(session.pendingInstructions.isEmpty)
            XCTAssertTrue(session.composerState.dispatchingFiles.isEmpty)
            XCTAssertNil(session.activeComposerSubmitAttempt)
        } else {
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: secondPrompt
            )
            guard case let .claimed(claim) = agent.claimComposerSubmitForImmediatePresentation(attempt) else {
                return XCTFail("Canonical Codex composer failed to claim Row 1 second input")
            }
            sentID = attempt.id
            XCTAssertEqual(unsentCopies(), [.init(text: secondPrompt, attachments: files, tags: [], workflow: nil)])
            let submission = await agent.executePresentedComposerSubmitAttempt(text: secondPrompt, claim: claim)
            XCTAssertEqual(submission, .submitted)
            XCTAssertFalse(
                host.scope.linkExecution?.composerSubmitClaimIsCurrent(claim) ?? true,
                "Composer claim must be released immediately after handing the queued input to the active run"
            )
        }
        XCTAssertTrue(controller.submittedTurns.isEmpty)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertEqual(session.attachmentTurnState, originalTurnState)
        if !bootstrapReady || cancelBeforeWrite {
            // Force a changed transcript so the receipt must classify the retained row.
            session.appendItem(.assistant("Active turn is streaming", sequenceIndex: session.nextSequenceIndex))
        }

        // Join the queued producer before checking the complete set of physical dispatches.
        let drainTicket = serialGate.issueTicket()
        var drained = false
        let drain = Task { @MainActor in
            guard await serialGate.awaitTurn(drainTicket) else { return }
            serialGate.finish(drainTicket)
            drained = true
        }
        defer {
            if !drained { serialGate.cancel(drainTicket) }
        }
        serialGate.finish(predecessorTicket)
        try await AsyncTestWait.waitUntil("queued second input producer drains", timeout: 5) { drained }
        await drain.value
        if !bootstrapReady || cancelBeforeWrite {
            XCTAssertEqual(observerCancellations, cancelBeforeWrite ? 1 : 0)
            XCTAssertEqual(bootstrapAttempts, bootstrapReady ? 0 : 1)
            XCTAssertTrue(controller.submittedTurns.isEmpty)
            XCTAssertEqual(session.activeRunOwnership, ownership)
            XCTAssertEqual(session.attachmentTurnState, originalTurnState)
            XCTAssertEqual(session.pendingFileAttachments, files)
            XCTAssertEqual(session.draftText, secondPrompt)
            XCTAssertEqual(session.items.compactMap { $0.recoveryDiagnostic?.outcome }, ["notDispatched"])
            XCTAssertEqual(session.items.filter { $0.kind == .user && $0.text == secondPrompt }.map(\.attachments), [files])
            if withAttachment {
                guard case let .localFile(path) = try XCTUnwrap(files.first).source else { return XCTFail("Expected file") }
                XCTAssertFalse(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
            }
            return
        }
        let expectedText = AgentSessionProviderInputRuntime.renderProviderMessage(text: secondPrompt, attachments: files, agent: .codexExec)
        XCTAssertEqual(controller.submittedTurns, [.init(text: expectedText, attachments: files, expectedTurnID: "row1-active-turn")])
        XCTAssertEqual(session.items.filter { $0.kind == .user && $0.text == secondPrompt }.map(\.attachments), [files])
        XCTAssertEqual(session.activeRunOwnership, ownership)
        XCTAssertEqual(session.attachmentTurnState, originalTurnState)
        XCTAssertTrue(session.pendingFileAttachments.isEmpty)
        XCTAssertFalse(
            session.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" },
            "Valid mid-turn queued input must not suffer a fictitious owner-change refusal"
        )
        session.isDirty = true
        XCTAssertEqual(session.items.filter { $0.id == sentID }.map(\.text), [secondPrompt])
        await agent.persistenceRuntime.flushSave(for: session.tabID)
        // Otherwise it would return after a normal quit.
        try await AsyncTestWait.waitUntil("a finished save has replaced the copy") { unsentCopies().isEmpty }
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
            if activeHost.workspaceActivation != nil, !activeHost.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([activeHost.beginFinalShutdown()])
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
        addTeardownBlock { @MainActor in
            if !hostA.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([hostA.beginFinalShutdown()])
            }
        }
        agent.setAgentModeActive(true)
        try await AsyncTestWait.waitUntil("select waiting tab A") { agent.currentTabID == tabA.id }
        let sessionA = await agent.ensureSessionReady(tabID: tabA.id, expectedWorkspaceID: workspaceA.id)
        XCTAssertEqual(sessionA.activeAgentSessionID, sessionAID)
        sessionA.selectedAgent = .openCode
        let commandA = try hostA.scope.admit(session: sessionA, expectedWorkspaceID: workspaceA.id)
        let linksA = try XCTUnwrap(hostA.scope.linkExecution)

        // 1. Accepted waiting-instruction reply completes on Host A after presenter switches A -> B.
        sessionA.installRunID(UUID())
        let waitOwnership1 = sessionA.beginRunAttempt(source: "waiting-reply-1")
        let waitID1 = UUID()
        let gate1 = sessionA.codexDispatchSerialGate.issueTicket()
        let waitingTask1 = Task { @MainActor in
            try await linksA.waitForInstruction(command: commandA, waitID: waitID1, prompt: "Next?", timeoutSeconds: nil)
        }
        defer {
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
            waitingTask1.cancel()
            _ = sessionA.endRunAttempt(ifCurrent: waitOwnership1, source: "waiting-reply-1")
        }
        try await AsyncTestWait.waitUntil("continuation 1 installed") {
            sessionA.instructionWaitID == waitID1 && sessionA.instructionContinuation != nil
        }

        if attachment == .tagged { agent.addPendingTaggedFile(tabID: tabA.id, relativePath: path) }
        var target1: AgentComposerSubmitTarget?
        try await AsyncTestWait.waitUntil("submit target 1 ready") {
            target1 = agent.makeComposerSubmitTarget(tabID: tabA.id, session: sessionA)
            return target1 != nil
        }
        let attempt1 = try AgentComposerSubmitAttempt(
            id: UUID(), target: XCTUnwrap(target1), inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "reply for host A"
        )
        guard case let .claimed(claim1) = agent.claimComposerSubmitForImmediatePresentation(attempt1) else {
            sessionA.codexDispatchSerialGate.finish(gate1)
            return XCTFail("Failed to claim waiting reply 1")
        }
        let submit1 = await agent.executePresentedComposerSubmitAttempt(text: "reply for host A", claim: claim1)
        guard submit1 == .submitted else {
            sessionA.codexDispatchSerialGate.finish(gate1)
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
        sessionB.draftText = "Workspace B draft"

        // Release Host A's serial gate: reply delivers to Host A; Workspace B stays untouched.
        sessionA.codexDispatchSerialGate.finish(gate1)
        let response1 = try await waitingTask1.value
        _ = sessionA.endRunAttempt(ifCurrent: waitOwnership1, source: "waiting-reply-1")
        if attachment == .tagged {
            let delivered = try XCTUnwrap(response1.text)
            XCTAssertTrue(delivered.contains("reply for host A"))
            XCTAssertTrue(delivered.contains(contents))
            XCTAssertTrue(sessionA.pendingTaggedFileAttachments.isEmpty)
        } else {
            XCTAssertEqual(response1.text, "reply for host A")
        }
        XCTAssertEqual(sessionB.draftText, "Workspace B draft")
        XCTAssertTrue(sessionB.items.isEmpty)

        // 2. Rejected waiting-instruction rollback after A -> B switch mutates only Host A.
        let switchedBackA = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceA, reason: "waitingBackA", silent: true)
        XCTAssertTrue(switchedBackA.didSwitch)
        let adoptedBackA = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceA.id)
        XCTAssertTrue(adoptedBackA)
        XCTAssertTrue(agent.runtimeHost === hostA)

        sessionA.installRunID(UUID())
        let waitOwnership2 = sessionA.beginRunAttempt(source: "waiting-reply-2")
        let waitID2 = UUID()
        let gate2 = sessionA.codexDispatchSerialGate.issueTicket()
        let waitingTask2 = Task { @MainActor in
            try await linksA.waitForInstruction(command: commandA, waitID: waitID2, prompt: "Next 2?", timeoutSeconds: nil)
        }
        defer {
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
            waitingTask2.cancel()
            _ = sessionA.endRunAttempt(ifCurrent: waitOwnership2, source: "waiting-reply-2")
        }
        try await AsyncTestWait.waitUntil("continuation 2 installed") {
            sessionA.instructionWaitID == waitID2 && sessionA.instructionContinuation != nil
        }

        let files = attachment == .image ? [AgentFileAttachment(source: .url("https://example.invalid/reply.png"))] : []
        sessionA.pendingFileAttachments = files
        if attachment == .tagged { agent.addPendingTaggedFile(tabID: tabA.id, relativePath: path) }
        let tags = sessionA.pendingTaggedFileAttachments
        XCTAssertEqual(tags.map(\.relativePath), attachment == .tagged ? [path] : [])
        let target2 = try XCTUnwrap(agent.makeComposerSubmitTarget(tabID: tabA.id, session: sessionA))
        let attempt2 = AgentComposerSubmitAttempt(
            id: UUID(), target: target2, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "rolled back reply"
        )
        guard case let .claimed(claim2) = agent.claimComposerSubmitForImmediatePresentation(attempt2) else {
            sessionA.codexDispatchSerialGate.finish(gate2)
            return XCTFail("Failed to claim waiting reply 2")
        }
        let submit2 = await agent.executePresentedComposerSubmitAttempt(text: "rolled back reply", claim: claim2)
        guard submit2 == .submitted else {
            sessionA.codexDispatchSerialGate.finish(gate2)
            return XCTFail("Second waiting reply was not admitted: \(submit2)")
        }
        let row = try XCTUnwrap(sessionA.items.last { $0.kind == .user && $0.text == "rolled back reply" })
        XCTAssertEqual(row.attachments, files)
        XCTAssertEqual(row.taggedFileAttachments, tags)
        XCTAssertTrue(sessionA.pendingTaggedFileAttachments.isEmpty)

        // Switch presenter A -> B and invalidate continuation on Host A before releasing gate2.
        let switchedB2 = await window.workspaceManager.requestWorkspaceSwitch(to: workspaceB, reason: "waitingB2", silent: true)
        XCTAssertTrue(switchedB2.didSwitch)
        let adoptedB2 = await agent.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspaceB.id)
        XCTAssertTrue(adoptedB2)
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: sessionA)
        _ = try? await waitingTask2.value

        XCTAssertTrue(sessionA.pendingFileAttachments.isEmpty)
        if attachment != .none { sessionA.draftText = "newer typing" }
        sessionA.codexDispatchSerialGate.finish(gate2)
        try await AsyncTestWait.waitUntil("Host A settles rejected waiting reply") {
            !sessionA.items.contains { $0.kind == .user && $0.text == "rolled back reply" }
                || sessionA.items.contains { $0.recoveryDiagnostic?.outcome == "notDispatched" }
        }
        XCTAssertEqual(hostA.scope.drafts.text(for: tabA.id), attachment != .none ? "rolled back reply\nnewer typing" : "rolled back reply")
        XCTAssertEqual(sessionA.pendingFileAttachments, files)
        XCTAssertEqual(sessionA.pendingTaggedFileAttachments, tags)
        XCTAssertTrue(sessionB.pendingFileAttachments.isEmpty)
        XCTAssertTrue(sessionB.pendingTaggedFileAttachments.isEmpty)
        if attachment == .none { XCTAssertFalse(sessionA.items.contains { $0.kind == .user && $0.text == "rolled back reply" }) }
        XCTAssertEqual(sessionB.draftText, "Workspace B draft", "Host A rollback must never overwrite Workspace B draft")
        XCTAssertTrue(sessionB.items.isEmpty)
    }
}

@MainActor
private extension AgentModeViewModel {
    func referenceCurrentStatusSnapshot() -> AgentStatusPillsSnapshot {
        #if DEBUG
            test_statusPillsSnapshotBuildCount += 1
        #endif
        return AgentStatusPillsSnapshot(
            currentTabID: currentTabID,
            selectedWorkflow: selectedWorkflow,
            stagedSlashCommand: stagedSlashCommandProps(tabID: currentTabID),
            selectedAgent: selectedAgent,
            runState: runState,
            autoEditEnabled: autoEditEnabled,
            interviewFirst: interviewFirst,
            executionLocation: executionLocationProps(tabID: currentTabID),
            activeAgentSessionID: activeSession?.activeAgentSessionID,
            activeRunID: activeSession?.runID,
            monitor: currentMonitorPillProps()
        )
    }
}
