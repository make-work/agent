import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@MainActor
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
        var sent = payload(of: session)
        window.drafts.chatSaved(sent, for: session)
        await window.save()
        XCTAssertEqual(try saved()[session.tabID], ["yes"], "That save has neither the waiting message nor its row")
        let row = try AgentChatItem.user("yes", id: XCTUnwrap(queued.queuedTurn).id)
        sent.transcript = .init(turns: [.init(request: .init(from: row), startedAt: row.timestamp)])
        window.drafts.chatSaved(sent, for: session)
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

    // MARK: - Fixture

    /// One window. A new store and window on the same folder stand for a restarted app.
    @MainActor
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
        window.drafts.openUnsentText(in: workspaceID, workflow: { _ in nil }, locate: { @MainActor [weak self] in self?.location })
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

    private func payload(of session: AgentTabSession) -> AgentSession {
        var chat = AgentSession(name: "Chat")
        AgentSessionPayloadBuilder.refreshCreationConfiguration(from: session, name: "Chat", payload: &chat)
        return chat
    }

    private var location: WorkspaceSessionLocation? {
        guard isSaved else { return nil }
        return WorkspaceSessionLocation(
            AgentSessionWorkspaceDescriptor(
                id: workspaceID, name: "Example", customStoragePath: folder,
                registeredDocumentURL: folder.appendingPathComponent("workspace.json")
            ), root: folder.deletingLastPathComponent()
        )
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
}
