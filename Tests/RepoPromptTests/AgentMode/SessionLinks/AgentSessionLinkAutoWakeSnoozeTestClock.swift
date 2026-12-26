import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

/// Deterministic replacement for the Auto-wake snooze clock.
///
/// Controls one monotonic instant, records sleepers by deadline, and resumes each due sleeper exactly
/// once when the test advances it. Nothing here ever sleeps against wall time, so the expiry, delayed
/// timer, extension race, and stale token cases are decided by explicit steps rather than by timing.
///
/// `advance(by:)` is deliberately split into "move the clock" and "let the deadline task run", because
/// the load-bearing invariant is that an *elapsed but not yet cleaned up* record is already inactive
/// for scheduling and for final physical acquisition.
@MainActor
final class AgentSessionLinkAutoWakeSnoozeTestClock {
    typealias Instant = ContinuousClock.Instant

    private struct Sleeper {
        let id: UUID
        let deadline: Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var instant: Instant
        var wallNow: Date
        var sleepers: [Sleeper] = []
        var cancelledBeforeInstall: Set<UUID> = []
        var registeredSleepCount = 0
        var resumedSleepCount = 0
    }

    private nonisolated let state: OSAllocatedUnfairLock<State>

    var instant: Instant {
        state.withLock(\.instant)
    }

    var wallNow: Date {
        state.withLock(\.wallNow)
    }

    /// Every sleep ever registered, so a test can prove a re-arm actually replaced the previous task.
    var registeredSleepCount: Int {
        state.withLock(\.registeredSleepCount)
    }

    var resumedSleepCount: Int {
        state.withLock(\.resumedSleepCount)
    }

    init(
        instant: Instant = ContinuousClock.now,
        wallNow: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) {
        state = OSAllocatedUnfairLock(initialState: State(instant: instant, wallNow: wallNow))
    }

    /// The value to install on a `TabSession`.
    var clock: AgentSessionLinkAutoWakeSnoozeClock {
        let state = state
        return AgentSessionLinkAutoWakeSnoozeClock(
            now: { state.withLock(\.instant) },
            wallNow: { state.withLock(\.wallNow) },
            sleepUntil: { deadline in try await Self.sleep(until: deadline, state: state) }
        )
    }

    /// Sleepers still waiting for their deadline.
    var pendingSleepCount: Int {
        state.withLock { $0.sleepers.count }
    }

    var pendingDeadlines: [Instant] {
        state.withLock { $0.sleepers.map(\.deadline) }
    }

    /// Moves the monotonic clock without letting any deadline task observe it.
    ///
    /// This is the "delayed timer" state: records have elapsed, but nothing has cleaned them up.
    nonisolated func advanceWithoutFiring(seconds: Int) {
        state.withLock { state in
            state.instant = state.instant.advanced(by: .seconds(seconds))
            state.wallNow = state.wallNow.addingTimeInterval(TimeInterval(seconds))
        }
    }

    /// Resumes every sleeper whose deadline is now due, exactly once.
    nonisolated func fireDueSleepers() {
        let due: [Sleeper] = state.withLock { state in
            let due = state.sleepers.filter { $0.deadline <= state.instant }
            state.sleepers.removeAll { $0.deadline <= state.instant }
            state.resumedSleepCount += due.count
            return due
        }
        for sleeper in due {
            sleeper.continuation.resume()
        }
    }

    nonisolated func advance(seconds: Int) {
        advanceWithoutFiring(seconds: seconds)
        fireDueSleepers()
    }

    private nonisolated static func sleep(
        until deadline: Instant,
        state: OSAllocatedUnfairLock<State>
    ) async throws {
        if state.withLock({ $0.instant >= deadline }) { return }
        let id = UUID()
        defer {
            state.withLock { _ = $0.cancelledBeforeInstall.remove(id) }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Action {
                    case none
                    case resume
                    case cancel
                }
                let action: Action = state.withLock { state in
                    if state.cancelledBeforeInstall.remove(id) != nil {
                        return .cancel
                    }
                    if state.instant >= deadline {
                        return .resume
                    }
                    state.registeredSleepCount += 1
                    state.sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return .none
                }
                switch action {
                case .none:
                    break
                case .resume:
                    continuation.resume()
                case .cancel:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            // Serialize cancellation with the owner that replaces and fires deadlines.
            Task { @AgentSessionActor in
                Self.cancelSleeper(id, state: state)
            }
        }
    }

    private nonisolated static func cancelSleeper(
        _ id: UUID,
        state: OSAllocatedUnfairLock<State>
    ) {
        let cancelled: Sleeper? = state.withLock { state in
            guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                state.cancelledBeforeInstall.insert(id)
                return nil
            }
            return state.sleepers.remove(at: index)
        }
        cancelled?.continuation.resume(throwing: CancellationError())
    }
}
