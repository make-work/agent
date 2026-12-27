import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@AgentSessionActor
final class AgentUnsentTextStoreTests: XCTestCase {
    private var folder: URL!
    private let workspaceID = UUID()
    private var isSaved = true

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("UnsentText-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(["id": workspaceID.uuidString]).write(to: folder.appendingPathComponent("workspace.json"))
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: folder)
    }

    func testTextReturnsAfterTheProcessIsKilledAlsoInANeverSentChat() async {
        let neverSent = UUID(), sent = UUID(), unopened = UUID()
        do {
            let window = Window(AgentUnsentTextStore(writeDelay: .zero))
            window.addSession(neverSent)
            window.addSession(sent, isBound: true)
            await open(window)?.value
            window.drafts.store(tabID: neverSent, text: "First idea")
            window.drafts.store(tabID: sent, text: "Next question")
            window.drafts.store(tabID: unopened, text: "Typed before the chat loaded")
            // Nothing asks the store to finish: a killed process cannot.
            await waitForSavedTabs([neverSent, sent, unopened])
        }

        let window = Window(AgentUnsentTextStore())
        let first = window.addSession(neverSent)
        let second = window.addSession(sent, isBound: true)
        await open(window)?.value
        XCTAssertEqual(first.draftText, "First idea")
        XCTAssertEqual(second.draftText, "Next question")
        XCTAssertFalse(second.isDirty, "Restored text is not a change to the saved chat")

        // Text of a tab nobody opened stays with the store until the tab opens.
        XCTAssertEqual(window.drafts.text(for: unopened), "")
        let third = window.addSession(unopened)
        window.drafts.takeUnsentText(for: third)
        XCTAssertEqual(third.draftText, "Typed before the chat loaded")

        // Showing the restored text must not add it a second time once the user types on.
        let shown = window.drafts.loadSnapshot(tabID: neverSent)
        window.drafts.store(tabID: neverSent, text: shown.text + "!", acknowledgingThrough: shown.restorationSequence)
        XCTAssertEqual(first.draftText, "First idea!")
    }

    /// The old host takes the text of a workspace that is still loading or can't start.
    func testTextTypedBeforeItsWorkspaceOpensIsSavedThere() async throws {
        let early = UUID(), late = UUID(), store = AgentUnsentTextStore()
        for hasWorkspace in [true, false] {
            let old = Window(store)
            if hasWorkspace {
                await old.drafts.openUnsentText(in: UUID(), workflow: { _ in nil }, locate: { nil })?.value
            }
            old.drafts.store(tabID: early, text: "early")
            old.drafts.expect(tabIDs: [early, late], of: workspaceID, locate: { @AgentSessionActor [weak self] in self?.location })
            old.drafts.store(tabID: late, text: "late")
            await old.save()
            XCTAssertEqual(try saved(), [early: ["early"], late: ["late"]])

            // Another workspace is opened instead. The old host lets go of the text, and it stays saved.
            old.drafts.expect(tabIDs: [], of: UUID(), locate: { nil })
            XCTAssertEqual(old.drafts.text(for: early), "")
            await old.save()
            XCTAssertEqual(try saved(), [early: ["early"], late: ["late"]])

            let new = Window(store)
            let session = new.addSession(early)
            await open(new)?.value
            XCTAssertEqual(session.draftText, "early")
            store.discard(early, in: workspaceID)
            store.discard(late, in: workspaceID)
        }
    }

    func testRetainedHostReleasesSkippedWorkspaceBeforeItsNextVisit() async throws {
        let store = AgentUnsentTextStore()
        let a = Window(store), b = Window(store), c = Window(store), d = Window(store)
        let workspaceA = UUID(), workspaceB = UUID(), workspaceD = UUID()
        let tabA = UUID(), tabB = UUID(), tabC = UUID(), tabD = UUID()
        let locateC: AgentUnsentTextStore.Locate = { @AgentSessionActor [weak self] in self?.location }
        a.addSession(tabA, isBound: true)
        await a.drafts.openUnsentText(in: workspaceA, workflow: { _ in nil }, locate: { nil })?.value

        // A → B → C → D. B takes over while D is active, before D registers on A.
        a.drafts.expect(tabIDs: [tabB], of: workspaceB, locate: { nil })
        a.drafts.store(tabID: tabB, text: "for B")
        a.drafts.expect(tabIDs: [tabC], of: workspaceID, keeping: workspaceB, locate: locateC)
        a.drafts.store(tabID: tabC, text: "first")
        b.drafts.write(tabID: tabB, text: a.drafts.text(for: tabB))
        b.drafts.expect(tabIDs: [tabD], of: workspaceD, keeping: workspaceB, from: a.drafts, locate: { nil })
        XCTAssertEqual(a.drafts.text(for: tabB), "for B", "B still needs its final editor comparison")
        a.clearShownText(in: tabB)
        XCTAssertNil(a.drafts.pendingTabDrafts[tabC])
        XCTAssertEqual(b.drafts.text(for: tabB), "for B")

        // D → A → C. A takes a different edit from D without having shown the first one.
        await d.drafts.openUnsentText(in: workspaceD, workflow: { _ in nil }, locate: { nil })?.value
        d.drafts.expect(tabIDs: [tabA], of: workspaceA, locate: { nil })
        d.drafts.expect(tabIDs: [tabC], of: workspaceID, keeping: workspaceA, locate: locateC)
        d.drafts.store(tabID: tabC, text: "second")
        a.drafts.expect(tabIDs: [tabC], of: workspaceID, keeping: workspaceA, from: d.drafts, locate: locateC)
        XCTAssertEqual(a.drafts.text(for: tabC), "second")
        let chat = c.addSession(tabC)
        c.drafts.write(tabID: tabC, text: a.drafts.text(for: tabC))
        a.clearShownText(in: tabC)
        await open(c)?.value
        XCTAssertEqual(chat.draftText, "first\nsecond")
        await c.save()
        XCTAssertEqual(try saved(), [tabC: ["first\nsecond"]])

        let restarted = Window(AgentUnsentTextStore())
        let reopened = restarted.addSession(tabC)
        await open(restarted)?.value
        XCTAssertEqual(reopened.draftText, "first\nsecond")
    }

    func testSentClearedAndDeletedTextDoesNotReturn() async throws {
        let sent = UUID(), cleared = UUID(), deleted = UUID()
        let window = Window(AgentUnsentTextStore())
        for tabID in [sent, cleared, deleted] {
            window.addSession(tabID)
        }
        await open(window)?.value
        for tabID in [sent, cleared, deleted] {
            window.drafts.store(tabID: tabID, text: "Draft")
        }
        await window.save()
        XCTAssertEqual(try saved().count, 3)

        try XCTUnwrap(window.scope.sessions[sent]).draftText = ""
        window.drafts.store(tabID: cleared, text: "")
        window.scope.removeSession(tabID: deleted)
        window.drafts.unsentTextStore.discard(deleted, in: workspaceID)
        await window.save()
        XCTAssertEqual(try saved(), [:])
    }

    func testDeletingAChatRemovesTheTextThatWaitsForIt() async throws {
        let deleted = UUID(), sibling = UUID()
        let window = Window(.shared), store = AgentUnsentTextStore.shared
        await open(window)?.value
        store.keep("Gone", ofChat: deleted, in: workspaceID)
        store.keep("Stays", ofChat: sibling, in: workspaceID)
        await window.save()
        XCTAssertEqual(try saved(), [deleted: ["Gone"], sibling: ["Stays"]])

        let service = AgentSessionDataService()
        await service.test_setWorkspaceRootOverride(folder.deletingLastPathComponent())
        try await service.deleteAgentSession(id: deleted, for: workspace)
        // A second window can still give its text back, before or after someone looks for it.
        store.keep("Late", ofChat: deleted, in: workspaceID)
        XCTAssertEqual(store.takeKept(ofChat: deleted, in: workspaceID), [])
        store.keep("Later", ofChat: deleted, in: workspaceID)
        await window.save()
        XCTAssertEqual(try saved(), [sibling: ["Stays"]])
    }

    func testLeavingAWorkspaceKeepsTextTypedBeforeTheChatLoaded() async throws {
        let tabID = UUID()
        let window = Window(AgentUnsentTextStore())
        await open(window)?.value
        window.drafts.store(tabID: tabID, text: "Draft")
        // What adoption does to the old workspace's drafts, inside the write delay.
        window.drafts.pendingTabDrafts = [:]
        window.drafts.openUnsentText(in: nil, workflow: { _ in nil }, locate: { nil })
        await window.save()
        XCTAssertEqual(try saved()[tabID], ["Draft"])

        await open(window)?.value
        let session = window.addSession(tabID, isBound: true, isLoaded: false)
        window.drafts.takeUnsentText(for: session)
        window.drafts.store(tabID: tabID, text: "New")
        await window.save()
        XCTAssertEqual(try saved()[tabID], ["Draft", "New"], "Typing before the text is back must not replace it")
        window.finishLoading(session)
        XCTAssertEqual(session.draftText, "Draft\nNew")
    }

    func testRetryingAWorkspaceSwitchDoesNotDoubleItsText() async throws {
        let tabID = UUID()
        let window = Window(AgentUnsentTextStore())
        await open(window)?.value
        window.drafts.store(tabID: tabID, text: "Draft")
        await open(window)?.value
        await window.save()
        XCTAssertEqual(try saved()[tabID], ["Draft"])
    }

    func testAWindowThatNeverOpensATabLeavesItsTextToTheOneThatDoes() async throws {
        let tabID = UUID()
        try write([tabID: "Draft"])
        let store = AgentUnsentTextStore()
        let first = Window(store), second = Window(store)
        await open(first)?.value
        await open(second)?.value
        let session = second.addSession(tabID)
        second.drafts.takeUnsentText(for: session)
        XCTAssertEqual(session.draftText, "Draft")
    }

    func testTwoWindowsNeverReplaceEachOthersText() async throws {
        let tabID = UUID()
        try write([tabID: "Draft"])
        let store = AgentUnsentTextStore()
        let first = Window(store), second = Window(store)
        let shown = first.addSession(tabID)
        _ = first.scope.presentation.attach(shown, sink: .init(
            activityChanged: { _, _ in }, refresh: { _, _, _ in }, turnComplete: { _ in }, turnFailed: { _, _ in }
        ))
        await open(first)?.value
        let other = second.addSession(tabID)
        await open(second)?.value
        XCTAssertEqual([shown.draftText, other.draftText], ["Draft", ""], "Only one window shows it")

        first.clearShownText(in: tabID)
        second.drafts.store(tabID: tabID, text: "Second")
        first.drafts.store(tabID: tabID, text: "First")
        await second.save()
        XCTAssertEqual(try saved()[tabID], ["Second", "First"])
        first.drafts.store(tabID: tabID, text: "")
        await second.save()
        XCTAssertEqual(try saved()[tabID], ["Second"])
    }

    func testLoadingKeepsTextOfATabTheWorkspaceDoesNotListYet() async throws {
        let tabID = UUID()
        try write([tabID: "Draft"])
        let window = Window(AgentUnsentTextStore())
        let other = window.addSession(UUID())
        await open(window)?.value
        window.drafts.store(tabID: other.tabID, text: "Other")
        await window.save()
        XCTAssertEqual(try saved(), [tabID: ["Draft"], other.tabID: ["Other"]])
    }

    func testTextTypedWhileAMessageIsQueuedIsSaved() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        queue("Queued", in: session)
        window.drafts.store(tabID: session.tabID, text: "Meanwhile")
        await window.save()
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["Queued"])
        XCTAssertEqual(try saved()[session.tabID], ["Meanwhile"])
    }

    func testAQueuedMessagesCopyStaysUntilASaveHasItOrItWasSent() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        let queued = queue("yes", in: session)
        window.drafts.keepCopy(.init(queued), for: session)
        window.drafts.store(tabID: session.tabID, text: "yes")
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["yes", "yes"], "Equal text typed next is a second message")

        // Reading the text again must not return a message that is still waiting.
        window.drafts.takeUnsentText(for: session)
        XCTAssertEqual(session.draftText, "yes")
        window.drafts.store(tabID: session.tabID, text: "")

        let chat = payload(of: session)
        session.pendingInstructions = []
        window.drafts.chatSaved(payload(of: session), for: session)
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["yes"], "That save has neither the waiting message nor its row")
        let row = try AgentChatItem.user("yes", id: XCTUnwrap(queued.queuedTurn).id)
        window.drafts.chatSaved(payload(of: session, sent: row), for: session)
        await window.save()
        XCTAssertEqual(try saved(), [:], "It was sent")

        session.pendingInstructions = [queued]
        window.drafts.keepCopy(.init(queued), for: session)
        session.pendingInstructions = []
        window.returnMessage("yes", to: session)
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["yes"], "The chat is not saved yet, so the copy stays")
        window.clearShownText(in: session.tabID)
        await window.save()
        XCTAssertEqual(try saved(), [:], "The user cleared it")

        session.pendingInstructions = [queued]
        window.drafts.keepCopy(.init(queued), for: session)
        window.drafts.chatSaved(chat, for: session)
        await window.save()
        XCTAssertEqual(try saved(), [:], "The chat's own file has it")
    }

    func testDirectSendBackupReturnsOnlyUnsentInputAfterACrash() async throws {
        let waiting = UUID(), sent = UUID()
        let file = AgentFileAttachment(source: .url("https://example.invalid/review.png"))
        let message = AgentChatItem.user(
            "Review this", attachments: [file], externalInputMetadata: .init(origin: .agentsMap, clientLabel: "Agents Map")
        )
        let delivered = AgentChatItem.user("Already sent", externalInputMetadata: message.externalInputMetadata)
        do {
            let window = Window(AgentUnsentTextStore())
            await open(window)?.value
            for (tab, row) in [(waiting, message), (sent, delivered)] {
                let session = window.addSession(tab, isBound: true)
                session.runState = .running
                XCTAssertTrue(session.enqueueDirectFollowUp(row) { XCTFail("Still busy") })
                let copy = try XCTUnwrap(payload(of: session).pendingComposerQueueRecovery?.first)
                XCTAssertEqual(copy.queuedID, row.id)
                window.drafts.keepCopy(copy, for: session)
            }
            await waitForSavedTabs([waiting, sent])
        }

        // The second chat saved its row, but the process died before it could remove either backup.
        let next = Window(AgentUnsentTextStore())
        let first = next.addSession(waiting, isBound: true)
        let second = next.addSession(sent, isBound: true)
        second.appendItem(delivered)
        await open(next)?.value
        next.drafts.takeUnsentText(for: first)
        XCTAssertEqual(first.draftText, message.text)
        XCTAssertEqual(first.pendingFileAttachments, [file])
        XCTAssertEqual(first.items.count(where: { $0.kind == .system && $0.text.contains("from Agents Map was not sent") }), 1)
        XCTAssertFalse(first.hasDirectFollowUps)
        XCTAssertTrue(second.draftText.isEmpty)
        XCTAssertEqual(second.items.map(\.id), [delivered.id])
    }

    func testQuittingKeepsTextThatEqualsAParkedMessage() async throws {
        let tabID = UUID()
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(tabID, isBound: true)
        await open(window)?.value
        window.drafts.keepCopy(.init(queue("continue", in: session)), for: session)
        window.drafts.store(tabID: tabID, text: "continue")
        window.scope.beginRetirement()
        let chat = payload(of: session)
        window.drafts.chatSaved(chat, for: session)
        await window.save()
        XCTAssertEqual(chat.pendingComposerQueueRecovery?.map(\.text), ["continue"])
        XCTAssertEqual(try saved()[tabID], ["continue"], "The chat's file has only the parked message")

        let next = Window(AgentUnsentTextStore())
        let reopened = next.addSession(tabID, isBound: true, isLoaded: false)
        await open(next)?.value
        next.returnMessage("continue", to: reopened)
        reopened.composerState.recoveredQueue = try XCTUnwrap(chat.pendingComposerQueueRecovery)
        next.finishLoading(reopened)
        XCTAssertEqual(reopened.draftText, "continue\ncontinue")
    }

    /// A crash between the two writes leaves both files with the message.
    func testAMessageInBothFilesReturnsOnce() async throws {
        let sender = Window(AgentUnsentTextStore()).addSession(UUID(), isBound: true)
        let copy = try XCTUnwrap(AgentQueuedDraft(queue("Queued", in: sender)))
        let chat = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(payload(of: sender)))
        for readsChatFirst in [true, false] {
            let tabID = UUID()
            try write([tabID: copy])
            let window = Window(AgentUnsentTextStore())
            let session = window.addSession(tabID, isBound: true, isLoaded: false)
            if !readsChatFirst { await open(window)?.value }
            let load = readsChatFirst ? open(window) : nil
            window.drafts.restore(tabID: tabID, text: "Queued", message: "", strategy: .prependAlways)
            session.composerState.recoveredQueue = try XCTUnwrap(chat.pendingComposerQueueRecovery)
            window.finishLoading(session)
            await load?.value
            XCTAssertEqual(session.draftText, "Queued")
            await window.save() // No write may still use the folder when it is removed.
        }
    }

    func testASlowReadKeepsBothTextsButNothingSentOrDeletedMeanwhile() async throws {
        let typed = UUID(), cleared = UUID(), deleted = UUID()
        try write([typed: "Old", cleared: "Old", deleted: "Old"])
        let window = Window(AgentUnsentTextStore())
        let typedSession = window.addSession(typed), clearedSession = window.addSession(cleared)
        // The read cannot finish before this test suspends.
        window.drafts.unsentTextStore.open(workspaceID) { nil }
        window.drafts.unsentTextStore.discard(deleted, in: workspaceID)
        let load = open(window)
        window.drafts.store(tabID: typed, text: "New")
        window.drafts.store(tabID: cleared, text: "Sent")
        window.drafts.store(tabID: cleared, text: "")
        await load?.value
        XCTAssertEqual(typedSession.draftText, "Old\nNew")
        XCTAssertEqual(clearedSession.draftText, "Old", "Nobody has seen this text yet")
        await window.save()
        XCTAssertEqual(try saved(), [typed: ["Old\nNew"], cleared: ["Old"]])
    }

    func testTheEntryStaysUntilTheChatIsSavedWithTheReturnedMessage() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        window.drafts.store(tabID: session.tabID, text: "Typed")
        window.returnMessage("Queued", to: session)
        await window.save()
        XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), ["Queued\nTyped"])
        XCTAssertEqual(try saved()[session.tabID], ["Typed"], "A force-quit now would lose it otherwise")

        // A save that started before the message returned does not count.
        window.drafts.chatSaved(AgentSession(name: "Chat"), for: session)
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Typed"])

        window.drafts.chatSaved(payload(of: session), for: session)
        await window.save()
        XCTAssertEqual(try saved(), [:])

        // Once that is sent or cleared, ordinary text is saved here again.
        window.clearShownText(in: session.tabID)
        window.drafts.store(tabID: session.tabID, text: "Next")
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Next"])
    }

    /// Equal text can be a second message, so only the order tells the two files apart.
    func testRecoveredMessagesComeBeforeTheTextTypedAfterThem() async throws {
        for (chat, entry) in [("Queued", "Typed"), ("yes", "yes"), ("One\nTwo", "Two")] {
            for readsChatFirst in [true, false] {
                let tabID = UUID()
                try write([tabID: entry])
                let window = Window(AgentUnsentTextStore())
                let session = window.addSession(tabID, isBound: true, isLoaded: false)
                if !readsChatFirst { await open(window)?.value }
                let load = readsChatFirst ? open(window) : nil
                XCTAssertEqual(session.draftText, "")

                window.drafts.restore(tabID: tabID, text: chat, message: "", strategy: .prependAlways)
                session.composerState.recoveredQueue = [.init(text: chat, tags: [], workflow: nil)]
                window.finishLoading(session)
                await load?.value
                XCTAssertEqual(session.draftText, chat + "\n" + entry)
                XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), [session.draftText])

                window.drafts.chatSaved(payload(of: session), for: session)
                await window.save()
                XCTAssertEqual(try saved(), [:])
            }
        }
    }

    /// The chat can finish loading after the file was read, but before the task that asked for it goes on.
    private func takeBeforeOpenResumes(
        files: [AgentFileAttachment] = []
    ) async throws -> (Window, AgentTabSession, Task<Void, Never>?) {
        let tabID = UUID()
        try write([tabID: AgentQueuedDraft(text: "Unsent", attachments: files, tags: [], workflow: nil)])
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(tabID, isBound: true, isLoaded: false)
        window.drafts.unsentTextStore.open(workspaceID) { @AgentSessionActor [weak self] in self?.location }
        await window.drafts.unsentTextStore.synchronize(workspaceID)

        let load = open(window)
        window.drafts.restore(tabID: tabID, text: "Queued", message: "", strategy: .prependAlways)
        session.composerState.recoveredQueue = [.init(text: "Queued", tags: [], workflow: nil)]
        window.finishLoading(session)
        XCTAssertEqual(session.draftText, "Queued\nUnsent")
        return (window, session, load)
    }

    func testTextReadJustBeforeTheChatLoadsReturnsOnce() async throws {
        let (window, session, load) = try await takeBeforeOpenResumes()
        await load?.value
        XCTAssertEqual(session.draftText, "Queued\nUnsent")
        XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), ["Queued\nUnsent"])

        window.drafts.chatSaved(payload(of: session), for: session)
        await window.save()
        XCTAssertEqual(try saved(), [:])
    }

    func testEditingBetweenTakesDoesNotBringBackTheOriginalText() async throws {
        let (window, session, load) = try await takeBeforeOpenResumes()
        let shown = window.drafts.loadSnapshot(tabID: session.tabID)
        window.drafts.store(tabID: session.tabID, text: "Edited", acknowledgingThrough: shown.restorationSequence)
        await load?.value
        XCTAssertEqual(session.draftText, "Edited")
        XCTAssertEqual(payload(of: session).pendingComposerQueueRecovery?.map(\.text), ["Edited"])
        await window.save()
        XCTAssertTrue(try saved()[session.tabID]?.contains("Unsent") == true, "Until the chat saves, the original remains recoverable")
        window.drafts.chatSaved(payload(of: session), for: session)
        await window.save()
        XCTAssertEqual(try saved(), [:])
    }

    func testRemovingAFileBetweenTakesKeepsItRemoved() async throws {
        let file = AgentFileAttachment(source: .url("https://example.invalid/unsent.png"))
        let (window, session, load) = try await takeBeforeOpenResumes(files: [file])
        XCTAssertEqual(session.pendingFileAttachments, [file])
        session.pendingFileAttachments = []
        await load?.value
        XCTAssertEqual(session.pendingFileAttachments, [])
        XCTAssertEqual(session.draftText, "Queued\nUnsent")
        XCTAssertEqual(payload(of: session).pendingComposerQueueRecovery?.first?.attachments, [])
        await window.save()
    }

    func testSecondTakeStillPicksUpEqualTextFromAnotherWindow() async throws {
        let (window, session, load) = try await takeBeforeOpenResumes()
        let other = Window(window.drafts.unsentTextStore)
        other.drafts.unsentTextStore.record(
            .init(text: session.draftText, tags: [], workflow: nil), for: session.tabID, in: workspaceID, by: other.drafts
        )
        await load?.value
        XCTAssertEqual(session.draftText, "Queued\nUnsent\nQueued\nUnsent")
        window.drafts.takeUnsentText(for: session)
        XCTAssertEqual(session.draftText, "Queued\nUnsent\nQueued\nUnsent")
        await window.save()
    }

    func testTextTypedWhileTheChatLoadsJoinsTheSavedText() async throws {
        let tabID = UUID()
        try write([tabID: "Saved"])
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(tabID, isBound: true, isLoaded: false)
        await open(window)?.value
        window.drafts.store(tabID: tabID, text: "New")
        await window.save()
        XCTAssertEqual(try saved()[tabID], ["Saved", "New"], "A force-quit during a long load must not lose either")
        window.finishLoading(session)
        await window.save()
        XCTAssertEqual(session.draftText, "Saved\nNew")
        XCTAssertEqual(try saved()[tabID], ["Saved\nNew"])
    }

    func testPlainTextStaysWithItsTabWhenTheTabSwitchesChats() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        window.drafts.store(tabID: session.tabID, text: "Draft")
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
        await window.save()
        XCTAssertEqual(session.draftText, "Draft")
        XCTAssertEqual(try saved()[session.tabID], ["Draft"])
    }

    func testAMovedWorkspaceIsSavedInItsNewFolder() async throws {
        let window = Window(AgentUnsentTextStore())
        let first = window.addSession(UUID()), second = window.addSession(UUID())
        await open(window)?.value
        window.drafts.store(tabID: first.tabID, text: "Before")
        await window.save()

        let old = try XCTUnwrap(folder)
        folder = old.deletingLastPathComponent().appendingPathComponent("UnsentText-\(UUID())", isDirectory: true)
        try FileManager.default.moveItem(at: old, to: folder)
        window.drafts.store(tabID: second.tabID, text: "After")
        await window.save()
        XCTAssertEqual(try saved(), [first.tabID: ["Before"], second.tabID: ["After"]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func testTagsReturnWhenTheChatOpensAndMissingFilesAreReported() async throws {
        let tabID = UUID()
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let missing = AgentFileAttachment(source: .localFile(path: folder.appendingPathComponent("gone.png").path))
        try write([tabID: AgentQueuedDraft(text: "Look at this", attachments: [missing], tags: [tag], workflow: nil)])
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(tabID)
        await open(window)?.value
        XCTAssertEqual(session.draftText, "Look at this")
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(session.pendingFileAttachments, [])
        XCTAssertNotNil(session.attachmentNotice)
    }

    /// The weekly cleanup skips files named by a marker, which must go once the text is sent.
    func testAttachedFilesAreKeptFromTheCleanupWhileTheirTextIsUnsent() async throws {
        let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = AgentFileAttachment(source: .localFile(path: root.appendingPathComponent("\(UUID()).png").path))
        let marker = AgentSessionAttachmentStore.queuedFileMarker(for: fileURL, temporaryRoot: root)
        defer { try? FileManager.default.removeItem(at: marker) }
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID())
        await open(window)?.value

        session.pendingFileAttachments = [image]
        await window.save()
        let names = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: marker))
        XCTAssertEqual(names.count, 1)
        session.pendingFileAttachments = []
        await window.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testAnUnreadableFileIsSetAsideNotOverwritten() async throws {
        let unreadable = Data(#"{"version":2}"#.utf8)
        try unreadable.write(to: fileURL)
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID())
        await open(window)?.value
        window.drafts.store(tabID: session.tabID, text: "Draft")
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Draft"])
        let kept = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("UnsentText-unreadable-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [unreadable])
    }

    func testTextIsWrittenOnceTheWorkspaceHasAFolder() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID())
        isSaved = false
        await open(window)?.value
        window.drafts.store(tabID: session.tabID, text: "Draft")
        await window.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        isSaved = true
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Draft"])
    }

    // MARK: - Ordinary Send

    /// Send empties the composer at once. Until a finished save has the row, this file is the only place with the message.
    func testASentMessagesCopyStaysUntilASaveHasItsRow() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        session.pendingTaggedFileAttachments = [tag]
        let claim = try send("Do it", in: session, of: window)
        session.pendingTaggedFileAttachments = []
        window.drafts.store(tabID: session.tabID, text: "Next idea")
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Do it", "Next idea"], "The app can crash while it prepares the message")

        let earlier = payload(of: session)
        let row = publishRow(of: claim, in: session)
        window.drafts.chatSaved(earlier, for: session)
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Do it", "Next idea"], "A save that began before the row does not count")
        let next = Window(AgentUnsentTextStore(writeDelay: .seconds(60)))
        let reopened = next.addSession(session.tabID, isBound: true)
        await open(next)?.value
        XCTAssertEqual(reopened.draftText, "Do it\nNext idea")
        XCTAssertEqual(reopened.pendingTaggedFileAttachments, [tag])

        window.drafts.chatSaved(payload(of: session, sent: row), for: session)
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["Next idea"], "It was sent")
    }

    func testARefusedOrStoppedSendReturnsOnce() async throws {
        for isStopped in [true, false] {
            let window = Window(AgentUnsentTextStore())
            let session = window.addSession(UUID(), isBound: true)
            await open(window)?.value
            let claim = try send("Do it", in: session, of: window)
            if isStopped {
                publishRow(of: claim, in: session)
                XCTAssertTrue(claim.cancellation.withdraw(on: session))
                XCTAssertEqual(session.items, [])
            }
            claim.cancellation.restoreOwedDraftIfNeeded()
            XCTAssertEqual(session.draftText, "Do it")
            await window.save()
            XCTAssertEqual(try saved()[session.tabID], ["Do it"], "The chat is not saved yet, so the copy stays")

            let chat = payload(of: session)
            window.drafts.chatSaved(chat, for: session)
            await window.save()
            XCTAssertEqual(chat.pendingComposerQueueRecovery?.map(\.text), ["Do it"])
            XCTAssertNil(try saved()[session.tabID], "It would return twice")
        }
    }

    /// The new chat gets the row, so it also gets the copy. A refusal brings both back to where the text was typed.
    func testAFirstSendsCopyFollowsItsRowToTheNewChat() async throws {
        for isStopped in [true, false] {
            let window = Window(AgentUnsentTextStore())
            let source = window.addSession(UUID()), destination = window.addSession(UUID(), isBound: true)
            await open(window)?.value
            let claim = try send("First idea", in: source, of: window)
            XCTAssertTrue(window.scope.submissions.alias(claim, to: destination))
            await window.save()
            XCTAssertEqual(try saved()[source.tabID], ["First idea"], "The new chat may never open")

            let row = publishRow(of: claim, in: destination)
            await window.save()
            XCTAssertNil(try saved()[source.tabID])
            XCTAssertEqual(try saved()[destination.tabID], ["First idea"])

            if isStopped {
                XCTAssertTrue(claim.cancellation.withdraw(on: destination))
                await window.save()
                XCTAssertEqual(source.draftText, "First idea")
                XCTAssertEqual(try saved()[source.tabID], ["First idea"])
            } else {
                window.drafts.chatSaved(payload(of: destination, sent: row), for: destination)
                await window.save()
                XCTAssertNil(try saved()[source.tabID])
            }
            XCTAssertNil(try saved()[destination.tabID])
        }
    }

    func testRefusedTextFromAnotherWindowReturnsOnce() async throws {
        for isOpen in [true, false] {
            let window = Window(AgentUnsentTextStore())
            let session = window.addSession(UUID(), isBound: true)
            await open(window)?.value
            let pane = Pane("Typed elsewhere", isOpen: isOpen)
            let claim = try send(pane.text, in: session, of: window, from: pane)
            window.drafts.store(tabID: session.tabID, text: "Mine")
            await window.save()
            XCTAssertEqual(try saved()[session.tabID], ["Typed elsewhere", "Mine"])

            claim.cancellation.restoreOwedDraftIfNeeded()
            window.scope.submissions.release(claim)
            await window.save()
            if isOpen {
                XCTAssertEqual(session.draftText, "Mine")
                XCTAssertEqual(try saved()[session.tabID], ["Mine"], "Its own window shows it")
                continue
            }
            XCTAssertEqual(session.draftText, "Typed elsewhere\nMine")
            XCTAssertEqual(try saved()[session.tabID], ["Typed elsewhere", "Mine"], "The chat is not saved yet")
            let chat = payload(of: session)
            window.drafts.chatSaved(chat, for: session)
            await window.save()
            XCTAssertEqual(chat.pendingComposerQueueRecovery?.map(\.text), ["Typed elsewhere\nMine"])
            XCTAssertNil(try saved()[session.tabID])
        }
    }

    func testDeletingTheChatEndsTheCopyOfAMessageBeingSent() async throws {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        let claim = try send("Do it", in: session, of: window)
        publishRow(of: claim, in: session)
        window.drafts.unsentTextStore.discard(session.tabID, in: workspaceID)
        window.scope.replaceSessions([:])
        await window.save()
        XCTAssertEqual(try saved(), [:])
    }

    /// A closing chat's composer is saved nowhere, and the app may end before the chat is saved again.
    func testAMessageRefusedWhileQuittingReturnsOnceWithItsFiles() async throws {
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        for isChatSaved in [true, false] {
            let tabID = UUID()
            let window = Window(AgentUnsentTextStore())
            let session = window.addSession(tabID, isBound: true)
            await open(window)?.value
            session.pendingTaggedFileAttachments = [tag]
            let claim = try send("Do it", in: session, of: window)
            session.pendingTaggedFileAttachments = []
            window.scope.beginRetirement()
            claim.cancellation.restoreOwedDraftIfNeeded()
            let chat = payload(of: session)
            XCTAssertEqual(chat.pendingComposerQueueRecovery?.map(\.queuedID), [claim.attempt.id])
            if isChatSaved { window.drafts.chatSaved(chat, for: session) }
            await window.save()
            XCTAssertEqual(try saved()[tabID], isChatSaved ? nil : ["Do it"])

            let next = Window(AgentUnsentTextStore())
            let reopened = next.addSession(tabID, isBound: true, isLoaded: false)
            await open(next)?.value
            if isChatSaved {
                next.returnMessage("Do it", to: reopened)
                reopened.pendingTaggedFileAttachments = [tag]
                reopened.composerState.recoveredQueue = try XCTUnwrap(chat.pendingComposerQueueRecovery)
            }
            next.finishLoading(reopened)
            XCTAssertEqual(reopened.draftText, "Do it", "saved: \(isChatSaved)")
            XCTAssertEqual(reopened.pendingTaggedFileAttachments, [tag])
        }
    }

    func testQuitDuringFollowUpStartupRecoversOnlyARefusedMessage() async throws {
        for accepted in [false, true] {
            let window = Window(AgentUnsentTextStore())
            let session = window.addSession(UUID(), isBound: true)
            session.selectedAgent = .claudeCode
            let command = try window.scope.admit(session: session)
            let row = AgentChatItem.user("first", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(row)
            var followUp = AgentRunPendingInstruction(providerText: "expanded", localDraftText: "first")
            followUp.rowID = row.id
            queue("second", in: session)
            let hooks = window.scope.continuation.makeRunHooks {
                .init { _, _, outcome in
                    if accepted { outcome.recordAccepted() }
                    window.scope.beginRetirement()
                    if !accepted {
                        XCTAssertNotNil(command.rejection)
                        outcome.recordStartFailure(message: "Closing")
                    }
                }
            }
            hooks.startFollowUpRun(session, followUp)
            await window.scope.continuation.drainPendingStarts()

            let saved = try XCTUnwrap(payload(of: session).pendingComposerQueueRecovery)
            XCTAssertEqual(saved.map(\.text), accepted ? ["second"] : ["first", "second"])
            XCTAssertEqual(session.items.count(where: { $0.id == row.id }), accepted ? 1 : 0)
            if !accepted { XCTAssertEqual(saved.first?.queuedID, row.id) }
        }
    }

    /// The failed turn hands its waiting messages back just after quitting began.
    func testMessagesThatAFailedTurnReturnsWhileQuittingKeepTheirOrderAndFiles() async {
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(UUID(), isBound: true)
        await open(window)?.value
        queue("third", in: session)
        window.scope.beginRetirement()
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let messages: [(String, [AgentTaggedFileAttachment])] = [("first", [tag]), ("second", [])]
        let steers = messages.map { text, tags in
            AgentTabSession.ACPSteeringInstruction(
                id: UUID(), targetRunID: nil, targetRunAttemptID: nil, providerText: text, attachments: [],
                taggedFileAttachments: tags, draftText: text, optimisticUserItemID: UUID(), createdAt: Date()
            )
        }
        XCTAssertEqual(window.drafts.takeLocalDrafts(steers.map(\.returnedInput), for: session), [], "Nothing is left for the composer")
        let waiting = payload(of: session).pendingComposerQueueRecovery
        XCTAssertEqual(waiting?.map(\.text), ["first", "second", "third"])
        XCTAssertEqual(waiting?.first?.tags, [tag])
        XCTAssertEqual(waiting?.prefix(2).map(\.queuedID), steers.map(\.optimisticUserItemID))
    }

    // MARK: - Fixture

    /// Another window's composer for the same chat.
    @AgentSessionActor
    private final class Pane: AgentPeerComposerInput {
        let id = UUID()
        let text: String
        private let isOpen: Bool

        init(_ text: String, isOpen: Bool) {
            self.text = text
            self.isOpen = isOpen
        }

        func isCurrent(for _: AgentTabSession) -> Bool {
            isOpen
        }

        func accepted() {}

        func restore() -> Bool {
            isOpen
        }
    }

    /// One window. A new store and window on the same folder stand for a restarted app.
    @AgentSessionActor
    private final class Window {
        let sessionStore = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope: AgentSessionRuntimeStore.Scope

        var drafts: AgentSessionDraftRuntime {
            scope.drafts
        }

        init(_ store: AgentUnsentTextStore) {
            scope = sessionStore.makeScope()
            scope.drafts.unsentTextStore = store
        }

        @discardableResult
        func addSession(_ tabID: UUID, isBound: Bool = false, isLoaded: Bool = true) -> AgentTabSession {
            let session = scope.makeSession(tabID: tabID)
            if isBound {
                session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: UUID(), workspaceID: UUID()))
            }
            scope.installSession(session)
            if isBound, isLoaded { finishLoading(session) }
            return session
        }

        func finishLoading(_ session: AgentTabSession) {
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true
            drafts.takeUnsentText(for: session)
        }

        func returnMessage(_ text: String, to session: AgentTabSession) {
            drafts.restore(tabID: session.tabID, text: text, message: "", strategy: .prependAlways)
        }

        /// The composer says which restored text it has shown. Without that, the text returns above new input.
        func clearShownText(in tabID: UUID) {
            let shown = drafts.loadSnapshot(tabID: tabID)
            drafts.store(tabID: tabID, text: "", acknowledgingThrough: shown.restorationSequence)
        }

        /// What the delayed write does, without the wait.
        func save() async {
            await drafts.unsentTextStore.flushAll()
        }
    }

    private func open(_ window: Window) -> Task<Void, Never>? {
        window.drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: { @AgentSessionActor [weak self] in self?.location })
    }

    @discardableResult
    private func queue(_ text: String, in session: AgentTabSession) -> AgentRunPendingInstruction {
        let instruction = AgentRunPendingInstruction(
            providerText: text, localDraftText: text,
            stopFence: .init(
                binding: session.persistentSessionBindingIdentity, cancellationGeneration: UUID(),
                cancellationCount: 0, explicitStopGeneration: UUID()
            ),
            queuedTurn: .init(displayText: text, tags: [], workflow: nil, workflowGeneration: 0)
        )
        session.pendingInstructions = [instruction]
        return instruction
    }

    /// `row` is a message this save has as sent.
    private func payload(of session: AgentTabSession, sent row: AgentChatItem? = nil) -> AgentSession {
        var chat = AgentSession(name: "Chat")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: "Chat", payload: &chat)
        if let row { chat.transcript = .init(turns: [.init(request: .init(from: row), startedAt: row.timestamp)]) }
        return chat
    }

    /// Types `text` and presses Return, here or in another window's pane.
    private func send(
        _ text: String, in session: AgentTabSession, of window: Window, from pane: Pane? = nil
    ) throws -> AgentSessionComposerSubmitClaim {
        let submissions = window.scope.submissions
        if pane == nil { window.drafts.store(tabID: session.tabID, text: text) }
        var command: AgentSessionRuntimeStore.Command?
        if let id = session.activeAgentSessionID, case let .unique(writer) = window.scope.resolveWriter(sessionID: id) {
            command = try writer.admitCommand().get()
        }
        let target = command.flatMap { submissions.programmaticTarget($0) } ?? AgentComposerSubmitTarget(
            tabID: session.tabID, route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session), expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil, expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle, expectedRunID: nil, expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken, expectedInitialStartLocation: .local
        )
        let attempt = AgentComposerSubmitAttempt(
            id: pane?.id ?? UUID(), target: target, inputRevision: 0, noticeRevision: 0,
            rawDraftSnapshot: text, draftOrigin: pane == nil ? .session : .peerWindow
        )
        guard case let .claimed(claim) = submissions.claim(attempt, command: command) else {
            throw NSError(domain: "AgentUnsentTextStoreTests", code: 1)
        }
        if let pane {
            claim.cancellation.peerInput = pane
            submissions.keepCopy(claim)
        } else {
            submissions.captureSubmittedDraft(claim)
        }
        XCTAssertEqual(session.draftText, "")
        return claim
    }

    @discardableResult
    private func publishRow(of claim: AgentSessionComposerSubmitClaim, in session: AgentTabSession) -> AgentChatItem {
        let row = AgentChatItem.user(claim.attempt.rawDraftSnapshot, id: claim.attempt.id, sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        claim.cancellation.recordOptimisticInput(row.id, on: session)
        return row
    }

    private var workspace: AgentSessionWorkspaceDescriptor {
        AgentSessionWorkspaceDescriptor(
            id: workspaceID, name: "Example", customStoragePath: folder,
            registeredDocumentURL: folder.appendingPathComponent("workspace.json")
        )
    }

    private var location: WorkspaceSessionLocation? {
        isSaved ? WorkspaceSessionLocation(workspace, root: folder.deletingLastPathComponent()) : nil
    }

    private var fileURL: URL {
        folder.appendingPathComponent(AgentUnsentTextStore.filename)
    }

    private func write(_ texts: [UUID: String]) throws {
        try write(texts.mapValues { AgentQueuedDraft(text: $0, tags: [], workflow: nil) })
    }

    private func write(_ drafts: [UUID: AgentQueuedDraft]) throws {
        let entries = Dictionary(uniqueKeysWithValues: drafts.map { ($0.key.uuidString, [$0.value]) })
        try JSONEncoder().encode(entries).write(to: fileURL)
    }

    private func saved() throws -> [UUID: [String]] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let entries = try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: fileURL))
        return try Dictionary(uniqueKeysWithValues: entries.map { try (XCTUnwrap(UUID(uuidString: $0.key)), $0.value.map(\.text)) })
    }

    private func waitForSavedTabs(_ tabs: Set<UUID>) async {
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { [fileURL] _, _ in
            let data = try? Data(contentsOf: fileURL)
            let entries = data.flatMap { try? JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: $0) }
            return Set(entries.map { Array($0.keys) } ?? []) == Set(tabs.map(\.uuidString))
        }, object: nil)
        await fulfillment(of: [saved], timeout: 10)
    }

    func testRecoveredTakeoverWritesBeforeClearAndSurvivesAnOlderChatSave() async throws {
        let window = Window(AgentUnsentTextStore())
        await open(window)?.value
        let session = takeoverSession(in: window, tabID: UUID(), sessionID: UUID())
        let entries = [
            AgentQueuedDraft(text: "Legacy recovery", tags: [], workflow: nil),
            AgentQueuedDraft(text: "Identified recovery", tags: [], workflow: nil, queuedID: UUID())
        ]
        var olderChat = payload(of: session)
        olderChat.pendingComposerQueueRecovery = entries
        session.composerState.recoveredQueue = entries
        session.isDirty = false
        var clearCalls = 0
        let migrated = await window.drafts.migrateRecoveredMessagesIfNeeded(for: session, clearChatCopy: { session, binding in
            clearCalls += 1
            let onDisk = try? self.takeoverDiskEntries(for: session.tabID)
            XCTAssertEqual(onDisk?.map(\.text), entries.map(\.text))
            XCTAssertEqual(onDisk?.compactMap(\.queuedID).count, 2)
            XCTAssertEqual(session.composerState.recoveredQueue.count, 2)
            window.drafts.chatSaved(olderChat, for: session)
            var retained: [String] = []
            _ = window.drafts.unsentTextStore.claim(session.tabID, in: self.workspaceID, for: nil) { entry in
                retained.append(entry.draft.text)
                return false
            }
            XCTAssertEqual(retained, entries.map(\.text), "The older save cannot remove the identified recovery from the store")
            return window.drafts.clearMigratedRecoveredMessages(for: session, expectedBinding: binding)
        })
        XCTAssertTrue(migrated)
        XCTAssertEqual(clearCalls, 1)
        XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
        XCTAssertTrue(session.isDirty)
        let expected = "Legacy recovery\nIdentified recovery"
        XCTAssertEqual(session.draftText, expected)

        window.drafts.chatSaved(olderChat, for: session)
        await window.save()
        let pending = try takeoverDiskEntries(for: session.tabID)
        XCTAssertEqual(pending.map(\.text), [expected])
        XCTAssertEqual(pending.compactMap(\.queuedID).count, 1)

        var clearedChat = olderChat
        clearedChat.pendingComposerQueueRecovery = nil
        window.drafts.chatSaved(clearedChat, for: session)
        await window.save()
        let ordinary = try takeoverDiskEntries(for: session.tabID)
        XCTAssertEqual(ordinary.map(\.text), [expected])
        XCTAssertTrue(ordinary.compactMap(\.queuedID).isEmpty)
    }

    func testRecoveredTakeoverRestartsOnceBeforeChatClearEvenAfterEditing() async throws {
        for hasQueuedID in [false, true] {
            for editsBeforeRestart in [false, true] {
                let tabID = UUID(), sessionID = UUID()
                let attachment = AgentFileAttachment(source: .url("https://example.invalid/recovered.png"))
                let entries = [
                    AgentQueuedDraft(text: "Recovered", attachments: [attachment], tags: [], workflow: nil, queuedID: hasQueuedID ? UUID() : nil),
                    AgentQueuedDraft(text: "Second recovery", tags: [], workflow: nil)
                ]
                let expected = editsBeforeRestart ? "Edited recovery" : "Recovered\nSecond recovery"
                let chatOnDisk: AgentSession
                do {
                    let first = Window(AgentUnsentTextStore())
                    await open(first)?.value
                    let session = takeoverSession(in: first, tabID: tabID, sessionID: sessionID)
                    var chat = payload(of: session)
                    chat.pendingComposerQueueRecovery = entries
                    chatOnDisk = chat
                    session.composerState.recoveredQueue = entries
                    let migrated = await first.drafts.migrateRecoveredMessagesIfNeeded(for: session, clearChatCopy: { session, binding in
                        // No edits: stop immediately after the confirmed write, before clearing even in memory.
                        editsBeforeRestart && first.drafts.clearMigratedRecoveredMessages(for: session, expectedBinding: binding)
                    })
                    XCTAssertEqual(migrated, editsBeforeRestart)
                    if editsBeforeRestart {
                        let shown = first.drafts.loadSnapshot(tabID: tabID)
                        first.drafts.store(tabID: tabID, text: expected, acknowledgingThrough: shown.restorationSequence)
                    }
                    await first.save() // The chat never acknowledges its clear save.
                    XCTAssertEqual(try takeoverDiskEntries(for: tabID).map(\.text), editsBeforeRestart ? [expected] : entries.map(\.text))
                }

                let reopened = Window(AgentUnsentTextStore())
                await open(reopened)?.value
                let session = takeoverSession(in: reopened, tabID: tabID, sessionID: sessionID)
                session.composerState.recoveredQueue = try XCTUnwrap(chatOnDisk.pendingComposerQueueRecovery)
                let migrated = await reopened.drafts.migrateRecoveredMessagesIfNeeded(for: session)
                XCTAssertTrue(migrated)
                reopened.drafts.takeUnsentText(for: session)
                XCTAssertEqual(session.draftText, expected)
                XCTAssertEqual(session.pendingFileAttachments, [attachment])
                XCTAssertTrue(session.composerState.recoveredQueue.isEmpty)
                await reopened.save()
                XCTAssertEqual(try takeoverDiskEntries(for: tabID).map(\.text), [expected])
            }
        }
    }

    func testUnconfirmedRecoveredTakeoverLeavesTheChatCopyIntact() async {
        isSaved = false
        let window = Window(AgentUnsentTextStore())
        await open(window)?.value
        let session = takeoverSession(in: window, tabID: UUID(), sessionID: UUID())
        let id = UUID()
        let entry = AgentQueuedDraft(text: "Still in chat", tags: [], workflow: nil, queuedID: id)
        session.composerState.recoveredQueue = [entry]
        let migrated = await window.drafts.migrateRecoveredMessagesIfNeeded(for: session)
        XCTAssertFalse(migrated)
        XCTAssertEqual(session.composerState.recoveredQueue, [entry])
        XCTAssertEqual(session.composerState.recoveredQueue.first?.queuedID, id)
        XCTAssertTrue(session.draftText.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testRecoveredWaitingMessagePrecedesSeparatelySavedTyping() async throws {
        let tabID = UUID(), sessionID = UUID()
        let savedQueue: [AgentQueuedDraft]
        do {
            let window = Window(AgentUnsentTextStore())
            await open(window)?.value
            let session = takeoverSession(in: window, tabID: tabID, sessionID: sessionID)
            queue("Waiting message", in: session)
            window.drafts.store(tabID: tabID, text: "Newer typing")
            let migrated = await window.drafts.migrateRecoveredMessagesIfNeeded(for: session)
            XCTAssertFalse(migrated)
            savedQueue = try XCTUnwrap(AgentSessionPayloadBuilder.queuedDrafts(session))
            XCTAssertEqual(savedQueue.map(\.text), ["Waiting message"])
            await window.save()
            XCTAssertEqual(try takeoverDiskEntries(for: tabID).map(\.text), ["Newer typing"])
        }
        let reopened = Window(AgentUnsentTextStore())
        await open(reopened)?.value
        let session = takeoverSession(in: reopened, tabID: tabID, sessionID: sessionID)
        session.composerState.recoveredQueue = savedQueue
        let migrated = await reopened.drafts.migrateRecoveredMessagesIfNeeded(for: session)
        XCTAssertTrue(migrated)
        XCTAssertTrue(session.pendingInstructions.isEmpty)
        XCTAssertEqual(session.draftText, "Waiting message\nNewer typing")
        await reopened.save()
    }

    private func takeoverSession(in window: Window, tabID: UUID, sessionID: UUID) -> AgentTabSession {
        let session = window.addSession(tabID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        return session
    }

    private func takeoverDiskEntries(for tabID: UUID) throws -> [AgentQueuedDraft] {
        try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: fileURL))[tabID.uuidString] ?? []
    }
}
