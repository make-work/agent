import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

@MainActor
final class AgentUnsentTextStoreTests: XCTestCase {
    private var folder: URL!
    private var location: WorkspaceSessionLocation!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("UnsentText-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        let document = folder.appendingPathComponent("workspace.json")
        try JSONEncoder().encode(["id": id.uuidString]).write(to: document)
        location = WorkspaceSessionLocation(
            AgentSessionWorkspaceDescriptor(id: id, name: "Example", customStoragePath: folder, registeredDocumentURL: document),
            root: folder.deletingLastPathComponent()
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testTextReturnsAfterTheProcessIsKilledAlsoInANeverSentChat() async throws {
        let neverSent = UUID(), sent = UUID(), unopened = UUID()
        let tabs = [neverSent, sent, unopened]
        do {
            let window = Window(AgentUnsentTextStore(), typingPause: .zero)
            window.addSession(neverSent)
            window.addSession(sent, isBound: true)
            await open(window, tabs: tabs)?.value
            window.drafts.store(tabID: neverSent, text: "First idea")
            window.drafts.store(tabID: sent, text: "Next question")
            window.drafts.store(tabID: unopened, text: "Typed before the chat loaded")
            // Nothing asks the store to finish: a killed process cannot.
            await waitForSavedTabs(Set(tabs))
            window.isShown = false
        }

        let window = Window(AgentUnsentTextStore())
        let first = window.addSession(neverSent)
        let second = window.addSession(sent, isBound: true)
        await open(window, tabs: tabs)?.value
        XCTAssertEqual(first.draftText, "First idea")
        XCTAssertEqual(second.draftText, "Next question")
        XCTAssertFalse(second.isDirty, "Restored text is not a change to the saved chat")
        XCTAssertEqual(window.drafts.text(for: unopened), "Typed before the chat loaded")
        XCTAssertEqual(window.restorations.sorted { $0.uuidString < $1.uuidString }, tabs.sorted { $0.uuidString < $1.uuidString })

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
        await open(window, tabs: [sent, cleared, deleted])?.value
        for tabID in [sent, cleared, deleted] {
            window.drafts.store(tabID: tabID, text: "Draft")
        }
        await window.save()
        XCTAssertEqual(try saved().count, 3)

        // Neither waits for a pause in typing.
        try XCTUnwrap(window.scope.sessions[sent]).draftText = ""
        window.drafts.store(tabID: cleared, text: "")
        await window.drafts.unsentTextStore.flushAll()
        XCTAssertEqual(try Set(saved().keys), [deleted])
        window.isShown = false

        let reopened = Window(AgentUnsentTextStore())
        let sessions = [sent, cleared, deleted].map { reopened.addSession($0) }
        await open(reopened, tabs: [sent, cleared])?.value
        XCTAssertEqual(sessions.map(\.draftText), ["", "", ""])
        XCTAssertEqual(try saved(), [:])
    }

    func testAnIncompleteTabListRemovesNothing() async throws {
        let tabID = UUID()
        try write([tabID: "Draft"])
        await open(Window(AgentUnsentTextStore()), tabs: nil)?.value
        XCTAssertEqual(try saved()[tabID]?.text, "Draft")
    }

    func testAChatWithAQueuedOrReturnedMessageOwnsItsTextAlone() async throws {
        let tabID = UUID()
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(tabID, isBound: true)
        await open(window, tabs: [tabID])?.value
        window.drafts.store(tabID: tabID, text: "Draft")
        await window.save()
        XCTAssertEqual(try saved()[tabID]?.text, "Draft")

        let fence = AgentRunStartStopFence(
            binding: session.persistentSessionBindingIdentity, cancellationGeneration: UUID(),
            cancellationCount: 0, explicitStopGeneration: UUID()
        )
        session.pendingInstructions = [.init(
            providerText: "Queued", localDraftText: "Queued", stopFence: fence,
            queuedTurn: .init(displayText: "Queued", tags: [], workflow: nil, workflowGeneration: 0)
        )]
        await window.save()
        XCTAssertEqual(try saved(), [:])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["Queued"])

        session.pendingInstructions = []
        window.drafts.store(tabID: tabID, text: "Queued")
        AgentSessionDraftRuntime.preserveQueuedEditor(session)
        window.drafts.store(tabID: tabID, text: "Queued and more")
        await window.save()
        XCTAssertEqual(try saved(), [:])
        XCTAssertEqual(AgentSessionPayloadBuilder.queuedDrafts(session)?.map(\.text), ["Queued and more"])

        // Once that is sent or cleared, ordinary text is saved here again.
        window.drafts.store(tabID: tabID, text: "")
        window.drafts.store(tabID: tabID, text: "Next")
        await window.save()
        XCTAssertNil(AgentSessionPayloadBuilder.queuedDrafts(session))
        XCTAssertEqual(try saved()[tabID]?.text, "Next")
    }

    func testARecoveredMessageIsNotJoinedByAnEntryACrashLeftBehind() async throws {
        let tabID = UUID()
        try write([tabID: "Recovered"])
        let store = AgentUnsentTextStore()
        let window = Window(store)
        let session = window.addSession(tabID, isBound: true)
        session.draftText = "Recovered"
        AgentSessionDraftRuntime.preserveQueuedEditor(session)
        await open(window, tabs: [tabID])?.value
        await window.save()
        XCTAssertEqual(session.draftText, "Recovered")
        XCTAssertEqual(try saved(), [:])
    }

    func testTwoWindowsOnOneWorkspaceKeepEachOthersEntries() async throws {
        let left = UUID(), right = UUID()
        let store = AgentUnsentTextStore()
        let first = Window(store), second = Window(store)
        first.addSession(left)
        second.addSession(right)
        await open(first, tabs: [left, right])?.value
        first.drafts.store(tabID: left, text: "Left")
        await first.save()

        // The second window neither removes the first one's entry nor shows a copy of its text.
        let copy = second.addSession(left)
        await open(second, tabs: [right])?.value
        second.drafts.store(tabID: right, text: "Right")
        await second.save()
        XCTAssertEqual(try saved().mapValues(\.text), [left: "Left", right: "Right"])
        XCTAssertEqual(copy.draftText, "")

        first.drafts.store(tabID: left, text: "")
        await first.save()
        XCTAssertEqual(try saved().mapValues(\.text), [right: "Right"])
    }

    func testASlowLoadNeverReplacesNewerInput() async throws {
        let typed = UUID(), cleared = UUID()
        try write([typed: "Old", cleared: "Old"])
        let store = AgentUnsentTextStore()
        let window = Window(store)
        let typedSession = window.addSession(typed), clearedSession = window.addSession(cleared)
        // The load resumes on the main actor, so all of this happens before it can deliver.
        let load = open(window, tabs: [typed, cleared])
        window.drafts.store(tabID: typed, text: "New")
        window.drafts.store(tabID: cleared, text: "N")
        window.drafts.store(tabID: cleared, text: "")
        await load?.value
        XCTAssertEqual(typedSession.draftText, "New")
        XCTAssertEqual(clearedSession.draftText, "")
        await window.save()
        XCTAssertEqual(try saved().mapValues(\.text), [typed: "New"])
    }

    func testALoadThatEndsAfterTheWindowMovedOnRestoresNothing() async throws {
        let tabID = UUID()
        try write([tabID: "Draft"])
        let window = Window(AgentUnsentTextStore())
        let session = window.addSession(tabID)
        let load = open(window, tabs: [tabID])
        window.isShown = false
        await load?.value
        XCTAssertEqual(session.draftText, "")
        XCTAssertEqual(try saved()[tabID]?.text, "Draft")
    }

    func testTagsReturnWhenTheChatOpensAndMissingFilesAreReported() async throws {
        let tabID = UUID()
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        let missing = AgentFileAttachment(source: .localFile(path: folder.appendingPathComponent("gone.png").path))
        try write([tabID: AgentQueuedDraft(text: "Look at this", attachments: [missing], tags: [tag], workflow: nil)])
        let window = Window(AgentUnsentTextStore())
        await open(window, tabs: [tabID])?.value

        let session = window.scope.makeSession(tabID: tabID)
        window.drafts.moveWaitingInput(to: session)
        XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        XCTAssertEqual(session.pendingFileAttachments, [])
        XCTAssertNotNil(session.attachmentNotice)
    }

    func testAnUnreadableFileIsSetAsideNotOverwritten() async throws {
        let tabID = UUID()
        let unreadable = Data(#"{"version":2}"#.utf8)
        try unreadable.write(to: fileURL)
        let store = AgentUnsentTextStore()
        let window = Window(store)
        window.addSession(tabID)
        await open(window, tabs: [tabID])?.value
        window.drafts.store(tabID: tabID, text: "Draft")
        await window.save()
        XCTAssertEqual(try saved()[tabID]?.text, "Draft")
        let kept = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("UnsentText-unreadable-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [unreadable])
    }

    func testNothingIsSavedWithoutALocation() async {
        let tabID = UUID()
        let store = AgentUnsentTextStore()
        let window = Window(store)
        window.addSession(tabID)
        window.isSaved = false
        await open(window, tabs: [tabID])?.value
        window.drafts.store(tabID: tabID, text: "Draft")
        await window.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - Fixture

    /// One window. A new store and window on the same folder stand for a restarted app.
    @MainActor
    private final class Window {
        let sessionStore = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope: AgentSessionRuntimeStore.Scope
        var isShown = true
        var isSaved = true
        var restorations: [UUID] = []

        var drafts: AgentSessionDraftRuntime {
            scope.drafts
        }

        init(_ store: AgentUnsentTextStore, typingPause: Duration = .milliseconds(500)) {
            scope = sessionStore.makeScope()
            scope.drafts.unsentTextStore = store
            scope.drafts.typingPause = typingPause
        }

        @discardableResult
        func addSession(_ tabID: UUID, isBound: Bool = false) -> AgentTabSession {
            let session = scope.makeSession(tabID: tabID)
            if isBound {
                session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: UUID(), workspaceID: UUID()))
            }
            scope.installSession(session)
            return session
        }

        /// What a pause in typing does, without the wait.
        func save() async {
            scope.drafts.saveChangedInput()
            await scope.drafts.unsentTextStore.flushAll()
        }
    }

    private func open(_ window: Window, tabs: [UUID]?) -> Task<Void, Never>? {
        window.drafts.openUnsentText(
            at: window.isSaved ? location : nil, keeping: tabs.map { Set($0) },
            isShown: { [weak window] in window?.isShown == true },
            workflow: { _ in nil },
            restore: { [weak window] tabID, text in
                window?.restorations.append(tabID)
                window?.drafts.restore(tabID: tabID, text: text, message: "Restored", strategy: .prependAlways)
            }
        )
    }

    private var fileURL: URL {
        folder.appendingPathComponent(AgentUnsentTextStore.filename)
    }

    private func write(_ texts: [UUID: String]) throws {
        try write(texts.mapValues { AgentQueuedDraft(text: $0, tags: [], workflow: nil) })
    }

    private func write(_ drafts: [UUID: AgentQueuedDraft]) throws {
        let entries = Dictionary(uniqueKeysWithValues: drafts.map { ($0.key.uuidString, $0.value) })
        try JSONEncoder().encode(entries).write(to: fileURL)
    }

    private func saved() throws -> [UUID: AgentQueuedDraft] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let entries = try JSONDecoder().decode([String: AgentQueuedDraft].self, from: Data(contentsOf: fileURL))
        return try Dictionary(uniqueKeysWithValues: entries.map { try (XCTUnwrap(UUID(uuidString: $0.key)), $0.value) })
    }

    private func waitForSavedTabs(_ tabs: Set<UUID>) async {
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { [fileURL] _, _ in
            let data = try? Data(contentsOf: fileURL)
            let entries = data.flatMap { try? JSONDecoder().decode([String: AgentQueuedDraft].self, from: $0) }
            return Set(entries.map { Array($0.keys) } ?? []) == Set(tabs.map(\.uuidString))
        }, object: nil)
        await fulfillment(of: [saved], timeout: 10)
    }
}
