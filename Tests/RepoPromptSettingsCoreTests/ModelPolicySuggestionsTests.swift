import Foundation
import os
@testable import RepoPromptSettingsCore
import XCTest

@MainActor
final class ModelPolicySuggestionsTests: XCTestCase {
    private func file() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("globalSettings.json")
        try GlobalSettingsFileStore(fileURL: url).save(GlobalSettingsDocument())
        return url
    }

    func testBoundedRetriesDeferredWriteRestartDismissalAndOptOut() async throws {
        let url = try file()
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let owner = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url, atomicWriter: { data, url in
            if data.range(of: Data("patch_tests_passed".utf8)) != nil {
                XCTAssertFalse(Thread.isMainThread)
                writes.withLock { $0 += 1 }
            }
            try data.write(to: url, options: .atomic)
        }))
        let workspace = UUID(), author = UUID()
        let original = owner.modelPolicy(workspaceID: workspace)
        for _ in 0 ..< 10000 {
            XCTAssertTrue(owner.proposePolicy(workspaceID: workspace, author: author, evidence: .patch, edit: .engineer))
        }
        owner.freezeDeferredProfileSavesForTermination()
        await owner.settleDeferredProfileSavesForTermination()
        XCTAssertEqual(writes.withLock { $0 }, 1)
        let fresh = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        let items = fresh.policyInbox(workspace).pending
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.author, author)
        XCTAssertEqual(item.evidence, .patch)
        XCTAssertTrue(fresh.policyInbox(UUID()).pending.isEmpty)
        XCTAssertTrue(fresh.dismissPolicySuggestion(item.id, workspaceID: workspace))
        XCTAssertTrue(fresh.setModelPolicySuggestionsEnabled(false))
        let restart = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        XCTAssertFalse(restart.proposePolicy(workspaceID: workspace, author: author, evidence: .review, edit: .pair))
        XCTAssertTrue(restart.policyInbox(workspace).pending.isEmpty)
        XCTAssertEqual(restart.modelPolicy(workspaceID: workspace).text, original.text)
    }

    func testReviewConflictEditedSaveAndStaleUndoAcrossRestart() async throws {
        let url = try file()
        let owner = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        let workspace = UUID()
        XCTAssertTrue(owner.proposePolicy(workspaceID: workspace, author: UUID(), evidence: .inventory, edit: .explore))
        let id = try XCTUnwrap(owner.policyInbox(workspace).pending.first?.id)
        let review = try XCTUnwrap(owner.reviewPolicySuggestion(id, workspaceID: workspace))
        XCTAssertEqual(owner.savePolicyReview(review, text: review.draft, workspaceID: UUID()), .conflict)
        XCTAssertEqual(owner.savePolicyReview(review, text: "token=placeholder", workspaceID: workspace), .sensitive)
        XCTAssertEqual(owner.modelPolicy(workspaceID: workspace).text, review.original.text)
        _ = try XCTUnwrap(owner.setModelPolicy("Prefer Pair for audits.", expected: review.original))
        XCTAssertEqual(owner.savePolicyReview(review, text: review.draft, workspaceID: workspace), .conflict)
        let edited = try XCTUnwrap(owner.reviewPolicySuggestion(id, workspaceID: workspace))
        XCTAssertEqual(owner.savePolicyReview(edited, text: "Prefer Explore for inventories.", workspaceID: workspace), .saved)
        let fresh = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        let receipt = fresh.policyInbox(workspace)
        XCTAssertTrue(receipt.pending.isEmpty)
        let saved = fresh.modelPolicy(workspaceID: workspace)
        XCTAssertEqual(saved.text, "Prefer Explore for inventories.")
        let other = try XCTUnwrap(fresh.setModelPolicy("Prefer Engineer.", expected: saved))
        _ = try XCTUnwrap(fresh.setModelPolicy(saved.text, expected: other))
        XCTAssertEqual(fresh.undoPolicySuggestion(receipt, workspaceID: workspace), .conflict)
        XCTAssertEqual(fresh.modelPolicy(workspaceID: workspace).text, saved.text)
    }

    func testUndoAfterRestartRestoresInheritance() async throws {
        let url = try file()
        let owner = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        let workspace = UUID()
        XCTAssertTrue(owner.proposePolicy(workspaceID: workspace, author: UUID(), evidence: .review, edit: .pair))
        let item = try XCTUnwrap(owner.policyInbox(workspace).pending.first)
        let review = try XCTUnwrap(owner.reviewPolicySuggestion(item.id, workspaceID: workspace))
        XCTAssertTrue(review.original.isInherited)
        XCTAssertEqual(owner.savePolicyReview(review, text: review.draft, workspaceID: workspace), .saved)
        let fresh = GlobalSettingsStore(fileStore: GlobalSettingsFileStore(fileURL: url))
        XCTAssertEqual(fresh.undoPolicySuggestion(fresh.policyInbox(workspace), workspaceID: workspace), .saved)
        XCTAssertTrue(fresh.modelPolicy(workspaceID: workspace).isInherited)
        XCTAssertFalse(fresh.policyInbox(workspace).canUndo)
    }
}
