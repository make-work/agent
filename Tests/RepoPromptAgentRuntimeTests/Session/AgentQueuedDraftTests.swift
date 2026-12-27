import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentQueuedDraftTests: XCTestCase {
    @AgentSessionActor
    func testRefusedResidentPhotoReturnsOnlyItsCaptionAboveTheMacDraft() async throws {
        let photo = AgentFileAttachment(source: .url("https://example.invalid/photo.jpg"), kind: .image)
        for caption in ["Look at <this> & keep &lt;", "", AgentMCPResidentTaskEnvelope.frame("literal")] {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
            scope.replaceSessions([session.tabID: session])
            let frame = AgentMCPResidentTaskEnvelope.frame(caption)
            let row = AgentChatItem.user(frame, attachments: [photo])
            session.appendItem(row)
            let opening = try XCTUnwrap(AgentRunOpeningInput(rowID: row.id, session: session, startOutcome: nil))
            XCTAssertNil(opening.typedText)
            session.draftText = "Mac draft"
            scope.drafts.makeRunHooks().restoreRouteRefusedUnsentTurn(
                session, opening.rowID, "Refused", .init(typedText: opening.typedText)
            )
            XCTAssertEqual(session.draftText, caption.isEmpty ? "Mac draft" : caption + "\nMac draft")
            XCTAssertEqual(session.pendingFileAttachments, [photo])
            XCTAssertFalse(session.items.contains { $0.id == row.id })
            XCTAssertEqual(row.returnedText(typed: frame), frame)
            let local = AgentChatItem.user(frame, attachments: [photo], userInputOrigin: .localComposer)
            XCTAssertEqual(local.returnedText(typed: nil), frame)
        }
    }

    func testOnlyManagedReadableCopiesSurviveRecovery() throws {
        let temp = FileManager.default.temporaryDirectory
        let root = AgentAttachmentStore.managedStorageRootURL(for: temp)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copy = root.appendingPathComponent("\(UUID()).txt")
        let outside = temp.appendingPathComponent("\(UUID()).txt")
        let link = root.appendingPathComponent(UUID().uuidString)
        defer {
            for url in [link, outside, copy] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        try Data("ok".utf8).write(to: copy)
        try Data("other".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let files = [copy, outside, link, root.appendingPathComponent(UUID().uuidString)].map {
            AgentFileAttachment(source: .localFile(path: $0.path))
        }
        let tag = AgentTaggedFileAttachment(relativePath: "A.swift", displayName: "A.swift")
        var draft = AgentQueuedDraft(text: "review", attachments: files, tags: [tag], workflow: nil)
        draft.removeUnavailableFiles(AgentQueuedDraft.unavailableFiles(files))
        XCTAssertEqual(draft.attachments, [files[0]])
        XCTAssertEqual(draft.tags, [tag])
        XCTAssertEqual(draft.text, "review")
    }

    func testLegacyRecoveryAndFileOnlyRoundTrip() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(AgentQueuedDraft.self, from: Data(#"{"text":"draft","tags":[]}"#.utf8))
        XCTAssertEqual(legacy.attachments, [])
        XCTAssertThrowsError(try decoder.decode(AgentQueuedDraft.self, from: Data(#"{"text":"","tags":[],"attachments":42}"#.utf8)))

        let file = AgentFileAttachment(source: .localFile(path: "/fixture/input.png"))
        let turn = AgentQueuedComposerTurn(displayText: "", attachments: [file], tags: [], workflow: nil, workflowGeneration: 0)
        let instruction = AgentRunPendingInstruction(providerText: "expanded", localDraftText: "", queuedTurn: turn)
        XCTAssertFalse(instruction.canDeliverThroughInstructionWait)
        XCTAssertEqual(instruction.followUpAttachments, [file])
        let data = try JSONEncoder().encode(XCTUnwrap(AgentQueuedDraft(instruction)))
        XCTAssertEqual(try decoder.decode(AgentQueuedDraft.self, from: data), .init(text: "", attachments: [file], tags: [], workflow: nil))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("expanded"))
    }
}
