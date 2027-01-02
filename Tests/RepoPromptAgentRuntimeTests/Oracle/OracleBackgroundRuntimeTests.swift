import Foundation
import os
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

    /// History keeps 64 results per chat and 256 in all. One nobody has heard about does not count.
    @AgentSessionActor
    func testHistoryKeepsEveryResultItStillOwes() async throws {
        typealias Registry = OracleBackgroundInvocationRegistry
        let clock = OSAllocatedUnfairLock(initialState: 0)
        let registry = Registry(now: {
            Date(timeIntervalSince1970: Double(clock.withLock { tick -> Int in
                tick += 1
                return tick
            }))
        })
        func makeOwner() -> Registry.Owner {
            .init(workspaceID: UUID(), binding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID()))
        }
        func finishOne(_ owner: Registry.Owner, saved: Bool = true) async throws -> Registry.SingleHandle {
            let handle = Registry.SingleHandle(chatID: UUID(), turnID: OracleBackgroundContract.makeStandaloneTurnID())
            let reference = try await registry.start(owner: owner, runID: UUID(), invocationID: UUID(), admissionIsCurrent: { true }) { job in
                try job.reserveSingle(handle, mode: "chat")
                try await job.preparedSingle()
                job.recordSingleOutcome(.completed("answer", saved: saved))
            }
            try await registry.join(owner: owner, reference: reference)
            return handle
        }

        let stopped = makeOwner()
        let stoppedResult = try await finishOne(stopped)
        await registry.close(stopped).value

        // One chat with 65 owed results, the first of them only in memory.
        let busy = makeOwner()
        let unsaved = try await finishOne(busy, saved: false)
        for _ in 0 ..< Registry.inactiveSessionLimit {
            _ = try await finishOne(busy)
        }
        // 257 chats with one each, as after a pause.
        var paused: [(Registry.Owner, Registry.SingleHandle)] = []
        for _ in 0 ... Registry.inactiveProcessLimit {
            let owner = makeOwner()
            try await paused.append((owner, finishOne(owner)))
        }

        XCTAssertEqual(registry.owedTurnIDs(for: busy).count, Registry.inactiveSessionLimit + 1)
        XCTAssertNotNil(registry.singleSnapshot(unsaved, owner: busy), "The unsaved answer has no other copy")
        XCTAssertEqual(paused.count(where: { registry.wantsWake($0.0, wakeID: nil) }), paused.count, "Every chat still gets its turn")
        XCTAssertNotNil(registry.singleSnapshot(stoppedResult, owner: stopped), "Owed results do not use the history up")

        // Results the agent heard about, or stopped, are history again.
        for (owner, handle) in paused {
            registry.markTold([handle.turnID], owner: owner)
        }
        _ = try await finishOne(makeOwner())
        XCTAssertNil(registry.singleSnapshot(stoppedResult, owner: stopped), "A stopped result leaves with its age")
        XCTAssertNil(registry.singleSnapshot(paused[0].1, owner: paused[0].0))
        XCTAssertNotNil(registry.singleSnapshot(paused[paused.count - 1].1, owner: paused[paused.count - 1].0))
        XCTAssertNotNil(registry.singleSnapshot(unsaved, owner: busy))
    }

    /// A released call stays listed, but what it could ask of its chat must not keep the chat alive.
    @AgentSessionActor
    func testASettledCallNoLongerHoldsItsChat() async throws {
        final class Chat: Sendable {}
        let registry = OracleBackgroundInvocationRegistry()
        let owner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: UUID(), binding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID())
        )
        let runID = UUID()
        let handle = OracleBackgroundInvocationRegistry.SingleHandle(chatID: UUID(), turnID: OracleBackgroundContract.makeStandaloneTurnID())
        weak var kept: Chat?
        do {
            let chat = Chat()
            kept = chat
            let (answers, answer) = AsyncStream<Void>.makeStream()
            let call = OracleBackgroundInvocationRegistry.AttachedCall { [chat] in _ = chat
                return false
            }
            let reference = try await registry.start(
                owner: owner, runID: runID, invocationID: UUID(), admissionIsCurrent: { true }, attached: call
            ) { job in
                try job.reserveSingle(handle, mode: "chat")
                try await job.preparedSingle()
                for await _ in answers {}
                job.recordSingleOutcome(.completed("answer", saved: true))
            }
            registry.releaseAttached(owner, runID: runID)
            answer.finish()
            try await registry.join(owner: owner, reference: reference)
        }

        XCTAssertNotNil(registry.singleSnapshot(handle, owner: owner), "The answer can still be collected")
        XCTAssertNil(kept)
        await registry.close(owner).value
    }

    /// Each case is one order of his message, the end of the Oracle, and the end of its call.
    @AgentSessionActor
    func testHisMessageReleasesAWaitingCallInEveryOrder() async throws {
        let beforeCommit = WaitingOracle(wrote: true)
        try await beforeCommit.start()
        try await assertReleasedAndOwed(beforeCommit, "before the job was committed")

        let beforeWait = WaitingOracle()
        try await beforeWait.start()
        beforeWait.hisMessage()
        try await assertReleasedAndOwed(beforeWait, "before the call waits")

        let whileWaiting = WaitingOracle()
        try await whileWaiting.start()
        let waiter = Task { try await whileWaiting.end() }
        for _ in 0 ..< 10 {
            await Task { @AgentSessionActor in }.value
        }
        whileWaiting.hisMessage()
        guard case .released = try await waiter.value else { return XCTFail("The waiting call must return") }
        whileWaiting.registry.cancelAttached(whileWaiting.call)
        try await assertReleasedAndOwed(whileWaiting, "the request ended after the release")

        let whileSaving = WaitingOracle()
        try await whileSaving.start()
        whileSaving.answer()
        try await whileSaving.savesStarted()
        whileSaving.hisMessage()
        try await assertReleasedAndOwed(whileSaving, "during the last saves")
    }

    @AgentSessionActor
    private func assertReleasedAndOwed(_ oracle: WaitingOracle, _ order: String, line: UInt = #line) async throws {
        guard case .released = oracle.call.end else { return XCTFail("Not released: \(order)", line: line) }
        XCTAssertEqual(oracle.registry.liveInvocations(for: oracle.owner).count, 1, order, line: line)
        XCTAssertFalse(oracle.registry.wantsWake(oracle.owner, wakeID: nil), order, line: line)
        oracle.answer()
        oracle.finishSaving()
        try await oracle.join()
        XCTAssertTrue(oracle.registry.wantsWake(oracle.owner, wakeID: nil), order, line: line)
        XCTAssertEqual(oracle.registry.owedTurnIDs(for: oracle.owner), [oracle.handle.turnID], order, line: line)
    }

    @AgentSessionActor
    func testHisMessageChangesNothingAfterTheEndOrForAnotherRun() async throws {
        let ended = WaitingOracle()
        try await ended.start()
        ended.answer()
        ended.finishSaving()
        _ = try await ended.end()
        ended.hisMessage()
        guard case .settled(nil) = ended.call.end else { return XCTFail("The call keeps its answer") }
        XCTAssertTrue(ended.registry.owedTurnIDs(for: ended.owner).isEmpty)

        for isStop in [false, true] {
            let stopped = WaitingOracle()
            try await stopped.start()
            if isStop { _ = stopped.registry.close(stopped.owner) } else { stopped.registry.cancelAttached(stopped.call) }
            stopped.hisMessage()
            stopped.finishSaving()
            guard case .settled(.some) = try await stopped.end() else { return XCTFail("A stopped Oracle gives no handle, isStop=\(isStop)") }
            XCTAssertTrue(stopped.registry.owedTurnIDs(for: stopped.owner).isEmpty)
        }

        let other = WaitingOracle()
        try await other.start()
        other.registry.releaseAttached(other.owner, runID: UUID())
        XCTAssertTrue(other.call.isWaiting, "Another run's message leaves this call waiting")
        other.hisMessage()
        other.finishSaving()
        try await other.stop()
        XCTAssertFalse(other.registry.wantsWake(other.owner, wakeID: nil), "Stop still cancels a released Oracle")
        XCTAssertTrue(other.registry.owedTurnIDs(for: other.owner).isEmpty)
    }

    /// The call's own check can fail because the release ended the call.
    @AgentSessionActor
    func testACheckThatFailsAfterTheReleaseLeavesTheOracleRunning() async throws {
        struct Refused: Error {}
        let oracle = WaitingOracle()
        try await oracle.start()
        var backgroundChecks = 0
        let background: @AgentSessionActor @Sendable () async throws -> Void = { backgroundChecks += 1 }
        do {
            try await oracle.call.authorize(asCall: { throw Refused() }, asBackground: background)
            XCTFail("A waiting call's check decides")
        } catch { XCTAssertTrue(error is Refused) }
        XCTAssertEqual(backgroundChecks, 0)
        try await oracle.call.authorize(asCall: {
            await oracle.hisMessage()
            throw Refused()
        }, asBackground: background)
        XCTAssertEqual(backgroundChecks, 1)
        try await oracle.call.authorize(asCall: { XCTFail("The call is over") }, asBackground: background)
        XCTAssertEqual(backgroundChecks, 2)
        oracle.finishSaving()
        try await oracle.stop()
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

/// A blocking call's Oracle that answers and saves only when the test lets it.
@AgentSessionActor
private final class WaitingOracle {
    let registry = OracleBackgroundInvocationRegistry()
    let owner = OracleBackgroundInvocationRegistry.Owner(
        workspaceID: UUID(), binding: AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID())
    )
    let handle = OracleBackgroundInvocationRegistry.SingleHandle(chatID: UUID(), turnID: OracleBackgroundContract.makeStandaloneTurnID())
    let call: OracleBackgroundInvocationRegistry.AttachedCall
    private let runID = UUID()
    private let answers = AsyncStream<Void>.makeStream()
    private let saves = AsyncStream<Void>.makeStream()
    private let started = AsyncStream<Void>.makeStream()
    private var reference: OracleBackgroundInvocationRegistry.Reference?

    init(wrote: Bool = false) {
        call = .init { wrote }
    }

    func start() async throws {
        let (handle, answers, saves) = (handle, answers.stream, saves.stream)
        reference = try await registry.start(
            owner: owner, runID: runID, invocationID: UUID(), admissionIsCurrent: { true }, attached: call
        ) { job in
            try job.reserveSingle(handle, mode: "chat", drainSaves: {
                self.started.continuation.finish()
                for await _ in saves {}
            })
            try await job.preparedSingle()
            for await _ in answers {}
            try Task.checkCancellation()
            job.recordSingleOutcome(.completed("answer", saved: true))
        }
    }

    func hisMessage() {
        registry.releaseAttached(owner, runID: runID)
    }

    func answer() {
        answers.continuation.finish()
    }

    func savesStarted() async throws {
        let started = started.stream
        try await within10Seconds { for await _ in started {} }
    }

    func end() async throws -> OracleBackgroundInvocationRegistry.AttachedCall.End {
        try await within10Seconds { await self.call.wait() }
    }

    func stop() async throws {
        try await within10Seconds { await self.registry.close(self.owner).value }
    }

    func finishSaving() {
        saves.continuation.finish()
    }

    func join() async throws {
        let reference = try XCTUnwrap(reference)
        try await within10Seconds { try await self.registry.join(owner: self.owner, reference: reference) }
    }

    /// A wait that never ends fails its test instead of holding the whole run.
    private func within10Seconds<Value: Sendable>(_ wait: @escaping @AgentSessionActor @Sendable () async throws -> Value) async throws -> Value {
        let ended = XCTestExpectation(description: "the wait ends")
        let task = Task {
            defer { ended.fulfill() }
            return try await wait()
        }
        guard await XCTWaiter().fulfillment(of: [ended], timeout: 10) == .completed else {
            task.cancel()
            throw CancellationError()
        }
        return try await task.value
    }
}
