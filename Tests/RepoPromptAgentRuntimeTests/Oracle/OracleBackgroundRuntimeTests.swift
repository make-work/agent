import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class OracleBackgroundRuntimeTests: XCTestCase {
    func testHandoffCommitWinsOverLaterAbortPending() {
        let handoff = OracleBackgroundHandoff()
        XCTAssertTrue(handoff.commit())
        XCTAssertTrue(handoff.isCommitted)
        handoff.abortPending()
        XCTAssertFalse(handoff.isCancelled)
    }

    func testHandoffAbortPendingPreventsCommit() {
        let handoff = OracleBackgroundHandoff()
        handoff.abortPending()
        XCTAssertTrue(handoff.isCancelled)
        XCTAssertFalse(handoff.commit())
        XCTAssertFalse(handoff.isCommitted)
    }

    @AgentSessionActor
    func testAWakeGivesBackOnlyItsOwnResultsAndStopEndsThem() async throws {
        let registry = OracleBackgroundInvocationRegistry()
        let owner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: UUID(), binding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID())
        )
        func finishOne() async throws -> UUID {
            let handle = OracleBackgroundInvocationRegistry.SingleHandle(chatID: UUID(), turnID: OracleBackgroundContract.makeStandaloneTurnID())
            let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try job.reserveSingle(handle, mode: "chat")
                try await job.preparedSingle()
                job.recordSingleOutcome(.completed("answer", saved: true))
            }
            try await registry.join(owner: owner, reference: reference)
            return handle.turnID
        }
        XCTAssertFalse(registry.wantsWake(owner, wakeID: nil), "A new registry owes nothing")
        let (firstWake, secondWake) = (UUID(), UUID())
        let first = try await finishOne()
        XCTAssertTrue(registry.wantsWake(owner, wakeID: nil))
        registry.markAttempted(owner, wakeID: firstWake)
        XCTAssertFalse(registry.wantsWake(owner, wakeID: nil), "One wake per result")
        XCTAssertTrue(registry.wantsWake(owner, wakeID: firstWake))
        let second = try await finishOne()
        registry.markAttempted(owner, wakeID: secondWake)
        XCTAssertEqual(registry.owedTurnIDs(for: owner), [first, second], "The next input still mentions both")
        registry.markTold([second], owner: owner)
        registry.restoreOwed(owner, wakeID: secondWake)
        XCTAssertFalse(registry.wantsWake(owner, wakeID: nil), "A told result is never owed again")
        registry.restoreOwed(owner, wakeID: firstWake)
        XCTAssertTrue(registry.wantsWake(owner, wakeID: nil))
        await registry.close(owner).value
        registry.restoreOwed(owner, wakeID: firstWake)
        XCTAssertFalse(registry.wantsWake(owner, wakeID: nil), "Stop ends every wake")
        XCTAssertFalse(registry.wantsWake(owner, wakeID: firstWake))
        XCTAssertEqual(registry.owedTurnIDs(for: owner), [first])
    }

    @AgentSessionActor
    func testDeletionFenceBlocksBackgroundInvocationStart() async {
        let sessionID = UUID()
        let registry = OracleBackgroundInvocationRegistry(
            deletionFence: .init(
                isDeletionInProgress: { $0 == sessionID },
                isPermanentlyDeleted: { _ in false }
            )
        )
        let owner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: UUID(),
            binding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: sessionID)
        )
        do {
            _ = try await registry.start(
                owner: owner,
                runID: UUID(),
                invocationID: UUID(),
                admissionIsCurrent: { true },
                operation: { _ in }
            )
            XCTFail("Expected staleOwner when deletion fence reports deletion in progress")
        } catch let error as OracleBackgroundInvocationRegistry.RegistryError {
            XCTAssertEqual(error, .staleOwner)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
