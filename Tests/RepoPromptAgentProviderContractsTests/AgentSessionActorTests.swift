import Dispatch
import Foundation
import os
import RepoPromptAgentProviderContracts
import XCTest

final class AgentSessionActorTests: XCTestCase {
    // MARK: - Hidden Launch Setting Resolution

    func testLaunchSettingDefaultsToOffMainEnabled() {
        XCTAssertTrue(
            AgentSessionActor.resolveOffMainLaunchSetting(environment: [:], arguments: [])
        )
    }

    func testLaunchSettingParsesEnvironmentOverrides() {
        for truthy in ["1", "true", "TRUE", " yes ", "Y", "on"] {
            XCTAssertTrue(
                AgentSessionActor.resolveOffMainLaunchSetting(
                    environment: [AgentSessionActor.offMainEnvironmentKey: truthy],
                    arguments: []
                ),
                "Expected '\(truthy)' to enable off-main execution"
            )
        }
        for falsy in ["0", "false", "FALSE", " no ", "N", "off"] {
            XCTAssertFalse(
                AgentSessionActor.resolveOffMainLaunchSetting(
                    environment: [AgentSessionActor.offMainEnvironmentKey: falsy],
                    arguments: []
                ),
                "Expected '\(falsy)' to disable off-main execution"
            )
        }
    }

    func testLaunchSettingParsesLaunchArgumentsAndPrioritizesOverEnvironment() {
        XCTAssertFalse(
            AgentSessionActor.resolveOffMainLaunchSetting(
                environment: [AgentSessionActor.offMainEnvironmentKey: "1"],
                arguments: ["RepoPrompt", "-\(AgentSessionActor.offMainArgumentKey)", "0"]
            ),
            "Launch argument must override environment variable"
        )
        XCTAssertTrue(
            AgentSessionActor.resolveOffMainLaunchSetting(
                environment: [AgentSessionActor.offMainEnvironmentKey: "0"],
                arguments: ["RepoPrompt", "-\(AgentSessionActor.offMainArgumentKey)=true"]
            ),
            "Inline launch argument must override environment variable"
        )
        XCTAssertFalse(
            AgentSessionActor.resolveOffMainLaunchSetting(
                environment: [AgentSessionActor.offMainEnvironmentKey: "off"],
                arguments: ["RepoPrompt", "-\(AgentSessionActor.offMainArgumentKey)", "unrecognized"]
            ),
            "Unrecognized launch argument value should fall back to environment"
        )
        XCTAssertTrue(
            AgentSessionActor.resolveOffMainLaunchSetting(
                environment: [AgentSessionActor.offMainEnvironmentKey: "unrecognized"],
                arguments: []
            ),
            "Unrecognized environment value should fall back to default ON"
        )
    }

    func testActorModeIsFixedAtInitializationForBothModes() {
        let offMainActor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "1"]
        )
        let mainBackedActor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "0"]
        )
        XCTAssertTrue(offMainActor.runsOffMainThread)
        XCTAssertFalse(mainBackedActor.runsOffMainThread)
    }

    // MARK: - Isolation Across Await (ON & OFF)

    func testWorkStaysOnActorAcrossAwaitWhenOffMainEnabled() async {
        let actor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "1"]
        )
        XCTAssertTrue(actor.runsOffMainThread)

        let trace = await verifyStaysOnActorAcrossAwait(on: actor, includeMainHop: true)
        XCTAssertTrue(trace.before.onActor)
        XCTAssertFalse(trace.before.onMainThread)

        XCTAssertFalse(trace.duringGlobalHop.onActor)
        XCTAssertFalse(trace.duringGlobalHop.onMainThread)

        XCTAssertTrue(trace.afterGlobalHop.onActor)
        XCTAssertFalse(trace.afterGlobalHop.onMainThread)

        XCTAssertEqual(trace.duringMainHop?.onActor, false)
        XCTAssertEqual(trace.duringMainHop?.onMainThread, true)

        XCTAssertEqual(trace.afterMainHop?.onActor, true)
        XCTAssertEqual(trace.afterMainHop?.onMainThread, false)
    }

    func testWorkStaysOnActorAcrossAwaitWhenOffMainDisabled() async {
        let actor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "0"]
        )
        XCTAssertFalse(actor.runsOffMainThread)

        let trace = await verifyStaysOnActorAcrossAwait(on: actor, includeMainHop: false)
        XCTAssertTrue(trace.before.onActor)
        XCTAssertTrue(trace.before.onMainThread)

        XCTAssertFalse(trace.duringGlobalHop.onActor)
        XCTAssertFalse(trace.duringGlobalHop.onMainThread)

        XCTAssertTrue(trace.afterGlobalHop.onActor)
        XCTAssertTrue(trace.afterGlobalHop.onMainThread)
    }

    // MARK: - FIFO Execution Order (ON & OFF)

    func testTasksStartedInOrderExecuteFIFOWhenOffMainEnabled() async {
        let actor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "1"]
        )
        XCTAssertTrue(actor.runsOffMainThread)

        let samples = await executeFIFOOrder(on: actor, count: 32)
        XCTAssertEqual(samples.map(\.index), Array(0 ..< 32))
        XCTAssertTrue(samples.allSatisfy(\.onActor))
        XCTAssertTrue(samples.allSatisfy { !$0.onMainThread })
    }

    func testTasksStartedInOrderExecuteFIFOWhenOffMainDisabled() async {
        let actor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "0"]
        )
        XCTAssertFalse(actor.runsOffMainThread)

        let samples = await executeFIFOOrder(on: actor, count: 32)
        XCTAssertEqual(samples.map(\.index), Array(0 ..< 32))
        XCTAssertTrue(samples.allSatisfy(\.onActor))
        XCTAssertTrue(samples.allSatisfy(\.onMainThread))
    }

    // MARK: - Blocked Main Thread Behavior (ON & OFF)

    @MainActor
    func testWithMainThreadBlockedWorkFinishesOffMainWhenEnabled() async {
        XCTAssertTrue(currentThreadIsMain())
        let actor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "1"]
        )
        XCTAssertTrue(actor.runsOffMainThread)

        let workFinished = DispatchSemaphore(value: 0)
        let observed = OSAllocatedUnfairLock<ExecutionContextSnapshot?>(initialState: nil)

        let task = Task.detached {
            let snapshot = await actor.perform { isolatedActor in
                isolatedActor.preconditionIsolated()
                return captureContext(for: isolatedActor)
            }
            observed.withLock { $0 = snapshot }
            workFinished.signal()
        }

        let waitResult = waitSynchronously(on: workFinished, timeout: .now() + .seconds(5))
        XCTAssertEqual(
            waitResult,
            .success,
            "Off-main actor work must finish while the main thread is blocked"
        )

        await task.value
        let snapshot = observed.withLock { $0 }
        XCTAssertEqual(snapshot?.onActor, true)
        XCTAssertEqual(snapshot?.onMainThread, false)
    }

    @MainActor
    func testWithMainThreadBlockedWorkWaitsWhenDisabledThenCompletesOnMain() async {
        XCTAssertTrue(currentThreadIsMain())
        let actor = AgentSessionActor.makeForTesting(
            environment: [AgentSessionActor.offMainEnvironmentKey: "0"]
        )
        XCTAssertFalse(actor.runsOffMainThread)

        let taskStarted = DispatchSemaphore(value: 0)
        let actorEntered = DispatchSemaphore(value: 0)

        let task = Task.detached {
            taskStarted.signal()
            return await actor.perform { isolatedActor in
                isolatedActor.preconditionIsolated()
                let snapshot = captureContext(for: isolatedActor)
                actorEntered.signal()
                return snapshot
            }
        }

        XCTAssertEqual(
            waitSynchronously(on: taskStarted, timeout: .now() + .seconds(5)),
            .success
        )
        XCTAssertEqual(
            waitSynchronously(on: actorEntered, timeout: .now() + .milliseconds(150)),
            .timedOut,
            "Main-backed actor work must wait while the main thread is blocked"
        )

        // Suspending releases the main thread so queued work runs on main.
        let snapshot = await task.value
        XCTAssertEqual(waitSynchronously(on: actorEntered, timeout: .now()), .success)
        XCTAssertTrue(snapshot.onActor)
        XCTAssertTrue(snapshot.onMainThread)
    }

    // MARK: - Shared @AgentSessionActor Global Actor Verification

    func testSharedGlobalActorStaysIsolatedAcrossAwaitAndRunsFIFO() async {
        let expectsOffMain = AgentSessionActor.isRunningOffMain
        let trace = await verifySharedGlobalActorAcrossAwait()
        XCTAssertTrue(trace.before.onActor)
        XCTAssertEqual(trace.before.onMainThread, !expectsOffMain)
        XCTAssertFalse(trace.duringGlobalHop.onActor)
        XCTAssertFalse(trace.duringGlobalHop.onMainThread)
        XCTAssertTrue(trace.afterGlobalHop.onActor)
        XCTAssertEqual(trace.afterGlobalHop.onMainThread, !expectsOffMain)

        let samples = await executeSharedGlobalActorFIFO(count: 16)
        XCTAssertEqual(samples.map(\.index), Array(0 ..< 16))
        XCTAssertTrue(samples.allSatisfy(\.onActor))
        XCTAssertTrue(samples.allSatisfy { $0.onMainThread == !expectsOffMain })
    }

    @MainActor
    func testSharedGlobalActorMatchesLaunchSettingWhenMainThreadIsBlocked() async {
        XCTAssertTrue(currentThreadIsMain())
        let expectsOffMain = AgentSessionActor.isRunningOffMain
        let taskStarted = DispatchSemaphore(value: 0)
        let actorEntered = DispatchSemaphore(value: 0)

        let task = Task.detached {
            taskStarted.signal()
            return await runOnSharedGlobalActor {
                let snapshot = captureContext(for: AgentSessionActor.shared)
                actorEntered.signal()
                return snapshot
            }
        }

        if expectsOffMain {
            let waitResult = waitSynchronously(on: actorEntered, timeout: .now() + .seconds(5))
            XCTAssertEqual(
                waitResult,
                .success,
                "@AgentSessionActor must finish off-main while main is blocked when launch setting is ON"
            )
            let snapshot = await task.value
            XCTAssertTrue(snapshot.onActor)
            XCTAssertFalse(snapshot.onMainThread)
        } else {
            XCTAssertEqual(
                waitSynchronously(on: taskStarted, timeout: .now() + .seconds(5)),
                .success
            )
            XCTAssertEqual(
                waitSynchronously(on: actorEntered, timeout: .now() + .milliseconds(150)),
                .timedOut,
                "@AgentSessionActor must wait while main is blocked when launch setting is OFF"
            )
            let snapshot = await task.value
            XCTAssertEqual(waitSynchronously(on: actorEntered, timeout: .now()), .success)
            XCTAssertTrue(snapshot.onActor)
            XCTAssertTrue(snapshot.onMainThread)
        }
    }

    func testRunExecutesOnSharedAgentSessionActorAndPropagatesErrors() async throws {
        struct SampleError: Error, Equatable {}

        let expectsOffMain = AgentSessionActor.isRunningOffMain
        let snapshot = await AgentSessionActor.run {
            captureContext(for: AgentSessionActor.shared)
        }
        XCTAssertTrue(snapshot.onActor)
        XCTAssertEqual(snapshot.onMainThread, !expectsOffMain)

        do {
            let _: Int = try await AgentSessionActor.run {
                throw SampleError()
            }
            XCTFail("Expected AgentSessionActor.run to propagate thrown error")
        } catch is SampleError {
            // Expected
        }
    }
}

// MARK: - Sendable Test Helpers

private struct ExecutionContextSnapshot: Sendable {
    let onActor: Bool
    let onMainThread: Bool
}

private struct ExecutionSample: Sendable {
    let index: Int
    let onActor: Bool
    let onMainThread: Bool
}

private struct AwaitIsolationTrace: Sendable {
    let before: ExecutionContextSnapshot
    let duringGlobalHop: ExecutionContextSnapshot
    let afterGlobalHop: ExecutionContextSnapshot
    let duringMainHop: ExecutionContextSnapshot?
    let afterMainHop: ExecutionContextSnapshot?
}

private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

private func captureContext(for actor: AgentSessionActor) -> ExecutionContextSnapshot {
    ExecutionContextSnapshot(
        onActor: actor.isCurrentExecutionContextOnActor(),
        onMainThread: Thread.isMainThread
    )
}

private func waitSynchronously(
    on semaphore: DispatchSemaphore,
    timeout: DispatchTime
) -> DispatchTimeoutResult {
    semaphore.wait(timeout: timeout)
}

private func verifyStaysOnActorAcrossAwait(
    on actor: isolated AgentSessionActor,
    includeMainHop: Bool
) async -> AwaitIsolationTrace {
    actor.preconditionIsolated()
    let before = captureContext(for: actor)

    let duringGlobalHop: ExecutionContextSnapshot = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: captureContext(for: actor))
        }
    }

    actor.preconditionIsolated()
    let afterGlobalHop = captureContext(for: actor)

    var duringMainHop: ExecutionContextSnapshot?
    var afterMainHop: ExecutionContextSnapshot?
    if includeMainHop {
        duringMainHop = await MainActor.run {
            captureContext(for: actor)
        }
        actor.preconditionIsolated()
        afterMainHop = captureContext(for: actor)
    }

    return AwaitIsolationTrace(
        before: before,
        duringGlobalHop: duringGlobalHop,
        afterGlobalHop: afterGlobalHop,
        duringMainHop: duringMainHop,
        afterMainHop: afterMainHop
    )
}

private func executeFIFOOrder(
    on actor: isolated AgentSessionActor,
    count: Int
) async -> [ExecutionSample] {
    let recorded = OSAllocatedUnfairLock(initialState: [ExecutionSample]())
    var tasks: [Task<Void, Never>] = []
    tasks.reserveCapacity(count)

    for index in 0 ..< count {
        tasks.append(Task {
            actor.preconditionIsolated()
            let snapshot = captureContext(for: actor)
            recorded.withLock {
                $0.append(
                    ExecutionSample(
                        index: index,
                        onActor: snapshot.onActor,
                        onMainThread: snapshot.onMainThread
                    )
                )
            }
        })
    }

    for task in tasks {
        await task.value
    }

    return recorded.withLock { $0 }
}

@AgentSessionActor
private func verifySharedGlobalActorAcrossAwait() async -> AwaitIsolationTrace {
    AgentSessionActor.preconditionIsolated()
    let before = captureContext(for: AgentSessionActor.shared)

    let duringGlobalHop: ExecutionContextSnapshot = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: captureContext(for: AgentSessionActor.shared))
        }
    }

    AgentSessionActor.preconditionIsolated()
    let afterGlobalHop = captureContext(for: AgentSessionActor.shared)

    return AwaitIsolationTrace(
        before: before,
        duringGlobalHop: duringGlobalHop,
        afterGlobalHop: afterGlobalHop,
        duringMainHop: nil,
        afterMainHop: nil
    )
}

@AgentSessionActor
private func executeSharedGlobalActorFIFO(count: Int) async -> [ExecutionSample] {
    let recorded = OSAllocatedUnfairLock(initialState: [ExecutionSample]())
    var tasks: [Task<Void, Never>] = []
    tasks.reserveCapacity(count)

    for index in 0 ..< count {
        tasks.append(Task { @AgentSessionActor in
            AgentSessionActor.preconditionIsolated()
            let snapshot = captureContext(for: AgentSessionActor.shared)
            recorded.withLock {
                $0.append(
                    ExecutionSample(
                        index: index,
                        onActor: snapshot.onActor,
                        onMainThread: snapshot.onMainThread
                    )
                )
            }
        })
    }

    for task in tasks {
        await task.value
    }

    return recorded.withLock { $0 }
}

@AgentSessionActor
private func runOnSharedGlobalActor<T: Sendable>(_ operation: @Sendable () -> T) -> T {
    AgentSessionActor.preconditionIsolated()
    return operation()
}
