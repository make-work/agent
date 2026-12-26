import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

@AgentSessionActor
final class AgentACPSteeringAttemptLedgerTests: XCTestCase {
    private func makeOwnership() -> AgentRunOwnership {
        AgentTabSession(tabID: UUID()).beginRunAttempt(source: "ledger-test")
    }

    private func makeInstruction(
        id: UUID = UUID(),
        userItemID: UUID? = UUID(),
        text: String,
        managed: AgentTabSession.ACPSteeringManagedContext? = nil
    ) -> AgentTabSession.ACPSteeringInstruction {
        AgentTabSession.ACPSteeringInstruction(
            id: id,
            targetRunID: nil,
            targetRunAttemptID: nil,
            providerText: text,
            attachments: [],
            taggedFileAttachments: [],
            draftText: managed == nil ? text : "",
            optimisticUserItemID: userItemID,
            createdAt: Date(),
            managed: managed
        )
    }

    func testStartingTransitionsToReadyOnlyAfterConsumerAndInitialWrite() async {
        let ledger = AgentACPSteeringAttemptLedger(ownership: makeOwnership())
        var readyCount = 0
        ledger.onReady = { readyCount += 1 }

        XCTAssertEqual(ledger.phase, .starting)
        XCTAssertFalse(ledger.isReady)

        ledger.markConsumerReady()
        XCTAssertEqual(ledger.phase, .starting, "Consumer alone must not open steering before A wire write")
        XCTAssertEqual(readyCount, 0)

        let sourceID = UUID()
        ledger.noteInitialPromptWritten(provenance: [
            .init(sourceID: sourceID, providerText: "Prompt A")
        ])
        XCTAssertTrue(ledger.isReady)
        XCTAssertEqual(readyCount, 1)

        // Idempotent second call must not fire onReady again.
        ledger.markConsumerReady()
        XCTAssertEqual(readyCount, 1)
    }

    func testTerminalCutClaimsOnlyProvenUnwrittenBatchAndRevokesCanWrite() async {
        let ownership = makeOwnership()
        let ledger = AgentACPSteeringAttemptLedger(ownership: ownership, initiallyReady: true)
        let batchID = UUID()
        let entry = makeInstruction(text: "Steer B")
        let receipt = ACPAgentSessionController.PromptWriteReceipt()

        XCTAssertNotNil(ledger.reserveBatch(batchID: batchID, entries: [entry], writeReceipt: receipt))
        XCTAssertTrue(ledger.canWrite(batchID: batchID))

        let taken = ledger.close(ownership: ownership, reason: "terminal.completed")
        XCTAssertEqual(taken?.map(\.id), [entry.id])
        XCTAssertFalse(ledger.canWrite(batchID: batchID))
        XCTAssertTrue(ledger.isClosed)
        XCTAssertTrue(ledger.wasClaimedForRecovery(batchID: batchID))
    }

    func testUncertainWriteInvalidatesProvenanceSoSuccessorNeverReplaysB() async {
        let ownership = makeOwnership()
        let ledger = AgentACPSteeringAttemptLedger(
            ownership: ownership,
            initiallyReady: true,
            initialProvenance: [.init(sourceID: UUID(), providerText: "Prompt A")]
        )
        let batchID = UUID()
        let receipt = ACPAgentSessionController.PromptWriteReceipt()
        XCTAssertNotNil(ledger.reserveBatch(batchID: batchID, entries: [makeInstruction(text: "Uncertain B")], writeReceipt: receipt))

        let prior = ledger.predecessorProvenance
        ledger.finishPrompt(batchID: UUID(), confirmedMessages: nil)
        XCTAssertEqual(ledger.predecessorProvenance, prior)
        XCTAssertTrue(ledger.canWrite(batchID: batchID))

        ledger.finishPrompt(batchID: batchID, confirmedMessages: nil)
        XCTAssertEqual(ledger.phase, .awaitingTerminal)
        XCTAssertNil(ledger.inFlight)
        XCTAssertNil(ledger.reserveBatch(batchID: UUID(), entries: [makeInstruction(text: "Next")], writeReceipt: .init()))
        XCTAssertEqual(ledger.predecessorProvenance, .unknown)
        XCTAssertTrue(ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in true }).isEmpty)
    }

    func testIdentityBasedDedupPreservesIdenticalDeliberateMessagesAndDropsRevokedManaged() async {
        let ownership = makeOwnership()
        let sourceA = UUID()
        let sourceB = UUID()
        let ledger = AgentACPSteeringAttemptLedger(
            ownership: ownership,
            initiallyReady: true,
            initialProvenance: [.init(sourceID: sourceA, providerText: "continue")]
        )

        // Identical text with distinct sourceID must remain distinct.
        let retained = ledger.interruptedMessages(excluding: [sourceB], isManagedCurrent: { _, _ in true })
        XCTAssertEqual(retained.map(\.providerText), ["continue"])

        // Same sourceID is excluded.
        let excluded = ledger.interruptedMessages(excluding: [sourceA], isManagedCurrent: { _, _ in true })
        XCTAssertTrue(excluded.isEmpty)

        // Managed predecessor fails closed when isManagedCurrent returns false.
        let batchID = UUID()
        let receipt = ACPAgentSessionController.PromptWriteReceipt()
        let sink = AgentSessionLinkManagedSteerSink()
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let managedCtx = AgentTabSession.ACPSteeringManagedContext(
            sink: sink, attributedItemID: sourceB, endpoint: endpoint, attribution: nil
        )
        XCTAssertNotNil(ledger.reserveBatch(batchID: batchID, entries: [makeInstruction(userItemID: sourceB, text: "managed B", managed: managedCtx)], writeReceipt: receipt))
        ledger.recordConfirmedWrite(batchID: batchID, messages: [
            .init(sourceID: sourceB, providerText: "managed B", managed: managedCtx)
        ])

        XCTAssertEqual(
            ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in true }).map(\.providerText),
            ["managed B"]
        )
        XCTAssertTrue(
            ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in false }).isEmpty
        )
    }

    func testFileOnlyIntentsAreReplayedUnderTheSameRulesAsText() async {
        let file = AgentFileAttachment(source: .localFile(path: "/tmp/image.png"))
        let localID = UUID()
        let managedID = UUID()
        let endpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
            persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
        )
        let managed = AgentTabSession.ACPSteeringManagedContext(
            sink: AgentSessionLinkManagedSteerSink(), attributedItemID: managedID, endpoint: endpoint, attribution: nil
        )
        let ledger = AgentACPSteeringAttemptLedger(
            ownership: makeOwnership(),
            initiallyReady: true,
            initialProvenance: [
                .init(sourceID: localID, providerText: "", attachments: [file]),
                .init(sourceID: managedID, providerText: "", attachments: [file], managed: managed),
                .init(sourceID: UUID(), providerText: " ")
            ]
        )

        let all = ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in true })
        XCTAssertEqual(all.map(\.sourceID), [localID, managedID])
        XCTAssertEqual(all.map(\.attachments), [[file], [file]])
        XCTAssertEqual(
            ledger.interruptedMessages(excluding: [localID], isManagedCurrent: { _, _ in true }).map(\.sourceID), [managedID]
        )
        XCTAssertEqual(
            ledger.interruptedMessages(excluding: [], isManagedCurrent: { _, _ in false }).map(\.sourceID), [localID]
        )
    }

    func testIntentsThatDifferOnlyInFilesAreNotEqual() async {
        let id = UUID()
        let file = AgentFileAttachment(source: .localFile(path: "/tmp/image.png"))
        XCTAssertNotEqual(
            AgentACPSteeringAttemptLedger.ReplayableUserIntent(sourceID: id, providerText: "Look", attachments: [file]),
            .init(sourceID: id, providerText: "Look")
        )
    }

    func testAtomicWriteAdmissionAndRecoveryAreMutuallyExclusive() async {
        // Case 1: Recovery revokes receipt first -> controller write admission fails closed.
        let ownershipA = makeOwnership()
        let ledgerA = AgentACPSteeringAttemptLedger(ownership: ownershipA, initiallyReady: true)
        let receiptA = ACPAgentSessionController.PromptWriteReceipt()
        let entryA = makeInstruction(text: "Revoked before write")
        XCTAssertNotNil(ledgerA.reserveBatch(batchID: UUID(), entries: [entryA], writeReceipt: receiptA))

        let takenA = ledgerA.close(ownership: ownershipA, reason: "stop")
        XCTAssertEqual(takenA?.map(\.id), [entryA.id])
        XCTAssertTrue(receiptA.isRevokedBeforeWrite)
        XCTAssertFalse(receiptA.tryClaimWriteAdmission(), "Revoked receipt must fail closed before write")

        // Case 2: Controller claims write admission first -> recovery cannot reclaim batch as unwritten.
        let ownershipB = makeOwnership()
        let ledgerB = AgentACPSteeringAttemptLedger(ownership: ownershipB, initiallyReady: true)
        let receiptB = ACPAgentSessionController.PromptWriteReceipt()
        let entryB = makeInstruction(text: "Admitted before Stop")
        let admittedBatchID = UUID()
        XCTAssertNotNil(ledgerB.reserveBatch(batchID: admittedBatchID, entries: [entryB], writeReceipt: receiptB))

        XCTAssertTrue(receiptB.tryClaimWriteAdmission())
        XCTAssertFalse(receiptB.isRevokedBeforeWrite)
        XCTAssertFalse(receiptB.mayHaveBeenWritten, "Write admission is distinct from positive-byte write evidence")
        let takenB = ledgerB.close(ownership: ownershipB, reason: "stop")
        XCTAssertNil(takenB, "Once controller claims write admission, recovery must treat batch as non-reclaimable")
        ledgerB.finishPrompt(batchID: admittedBatchID, confirmedMessages: [.init(sourceID: entryB.id, providerText: entryB.providerText)])
        XCTAssertEqual(ledgerB.phase, .closed(reason: "stop"), "A late response cannot reopen a closed attempt")
        XCTAssertNil(ledgerB.inFlight)
    }

    func testNonCancellingConfirmedWriteReleasesSlotAndOnlyLatestFinishTransitionsToAwaitingTerminal() async {
        let ownership = makeOwnership()
        let ledger = AgentACPSteeringAttemptLedger(ownership: ownership, initiallyReady: true)
        var releaseCount = 0
        ledger.onSlotReleased = { releaseCount += 1 }

        let batch1 = UUID()
        let entry1 = makeInstruction(text: "Steer 1")
        XCTAssertNotNil(ledger.reserveBatch(batchID: batch1, entries: [entry1], writeReceipt: .init()))
        ledger.recordConfirmedWrite(
            batchID: batch1,
            messages: [.init(sourceID: entry1.id, providerText: entry1.providerText)],
            releasesSlot: true
        )
        XCTAssertNil(ledger.inFlight)
        XCTAssertEqual(ledger.phase, .ready)
        XCTAssertEqual(releaseCount, 1)

        let batch2 = UUID()
        let entry2 = makeInstruction(text: "Steer 2")
        XCTAssertNotNil(ledger.reserveBatch(batchID: batch2, entries: [entry2], writeReceipt: .init()))
        ledger.recordConfirmedWrite(
            batchID: batch2,
            messages: [.init(sourceID: entry2.id, providerText: entry2.providerText)],
            releasesSlot: true
        )
        XCTAssertNil(ledger.inFlight)
        XCTAssertEqual(ledger.phase, .ready)
        XCTAssertEqual(releaseCount, 2)

        let batch3 = UUID()
        let entry3 = makeInstruction(text: "Steer 3")
        XCTAssertNotNil(ledger.reserveBatch(batchID: batch3, entries: [entry3], writeReceipt: .init()))

        // Superseded batch 1 finishing while batch 3 is in flight must not alter phase or clear batch 3.
        ledger.finishPrompt(batchID: batch1, confirmedMessages: [.init(sourceID: entry1.id, providerText: entry1.providerText)])
        XCTAssertEqual(ledger.inFlight?.batchID, batch3)
        XCTAssertEqual(ledger.phase, .ready)

        ledger.recordConfirmedWrite(
            batchID: batch3,
            messages: [.init(sourceID: entry3.id, providerText: entry3.providerText)],
            releasesSlot: true
        )
        XCTAssertNil(ledger.inFlight)
        XCTAssertEqual(releaseCount, 3)

        // Superseded batch 2 finishing after batch 3 confirmed must not transition to awaitingTerminal.
        ledger.finishPrompt(batchID: batch2, confirmedMessages: [.init(sourceID: entry2.id, providerText: entry2.providerText)])
        XCTAssertEqual(ledger.phase, .ready)

        // Final owning batch 3 finishing transitions to awaitingTerminal and blocks further reservations.
        ledger.finishPrompt(batchID: batch3, confirmedMessages: [.init(sourceID: entry3.id, providerText: entry3.providerText)])
        XCTAssertEqual(ledger.phase, .awaitingTerminal)
        XCTAssertNil(ledger.reserveBatch(batchID: UUID(), entries: [makeInstruction(text: "Too late")], writeReceipt: .init()))

        ledger.close(ownership: ownership, reason: "completed")
        XCTAssertNil(ledger.onSlotReleased)
    }
}
