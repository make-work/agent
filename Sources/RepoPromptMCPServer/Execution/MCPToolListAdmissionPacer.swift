// swiftformat:disable redundantSendable
import Foundation
import os

/// Bounded, cancellable FIFO admission gate used to pace concurrent verified Antigravity
/// `tools/list` refreshes so parallel CLI helpers do not collide on local MCP schema writes.
///
/// The gate never holds its unfair lock across any `await` or continuation resumption.
/// Overflow and max-wait expiry proceed normally without failing requests.
package final class MCPToolListAdmissionPacer: Sendable {
    package struct Clock: Sendable {
        package let now: @Sendable () -> Duration
        package let sleep: @Sendable (Duration) async throws -> Void

        package init(
            now: @escaping @Sendable () -> Duration,
            sleep: @escaping @Sendable (Duration) async throws -> Void
        ) {
            self.now = now
            self.sleep = sleep
        }

        package static var live: Self {
            let clock = ContinuousClock()
            let origin = clock.now
            return Self(
                now: { origin.duration(to: clock.now) },
                sleep: { duration in
                    try await clock.sleep(for: duration)
                }
            )
        }
    }

    package enum Outcome: Equatable, Sendable {
        case immediate
        case paced
        case overflowBypass
        case maxWaitBypass
        case cancelled
        case dropped
    }

    package struct Diagnostics: Equatable, Sendable {
        package let immediateAdmissions: Int
        package let pacedAdmissions: Int
        package let overflowBypasses: Int
        package let maxWaitBypasses: Int
        package let cancelledWaiters: Int
        package let droppedWaiters: Int
        package let queuedWaiterCount: Int
    }

    package struct WaiterTicket: Hashable, Sendable {
        package let id: UUID
        package let connectionID: UUID
        package let runID: UUID
    }

    package enum Reservation: Equatable, Sendable {
        case resolved(Outcome)
        case pending(WaiterTicket)
    }

    private struct RegisteringWaiter: Sendable {
        let connectionID: UUID
        let runID: UUID
        let enqueuedAt: Duration
        var preDisposition: Outcome?
    }

    private struct Waiter: Sendable {
        let id: UUID
        let connectionID: UUID
        let runID: UUID
        let deadline: Duration
        let continuation: CheckedContinuation<Outcome, Never>
    }

    private struct State: Sendable {
        var nextEligibleAt: Duration?
        var waiters: [Waiter] = []
        var registeringWaiters: [UUID: RegisteringWaiter] = [:]
        var activePumpGeneration: UInt64 = 0
        var hasActivePump = false
        var activePumpTask: Task<Void, Never>?
        var activePumpWakeAt: Duration?
        var immediateAdmissions = 0
        var pacedAdmissions = 0
        var overflowBypasses = 0
        var maxWaitBypasses = 0
        var cancelledWaiters = 0
        var droppedWaiters = 0
    }

    private struct PumpTransition: Sendable {
        var cancelledPump: Task<Void, Never>?
        var startPump: (generation: UInt64, wakeAt: Duration)?
    }

    private struct PumpStepAction: Sendable {
        var resumptions: [(CheckedContinuation<Outcome, Never>, Outcome)] = []
        var nextWakeAt: Duration?
    }

    package static let defaultSpacing: Duration = .milliseconds(100)
    package static let defaultMaxQueuedWaiters = 15
    package static let defaultMaxWait: Duration = .milliseconds(1500)

    private let spacing: Duration
    private let maxQueuedWaiters: Int
    private let maxWait: Duration
    private let clock: Clock
    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(
        spacing: Duration = MCPToolListAdmissionPacer.defaultSpacing,
        maxQueuedWaiters: Int = MCPToolListAdmissionPacer.defaultMaxQueuedWaiters,
        maxWait: Duration = MCPToolListAdmissionPacer.defaultMaxWait,
        clock: Clock = .live
    ) {
        self.spacing = spacing
        self.maxQueuedWaiters = max(0, maxQueuedWaiters)
        self.maxWait = maxWait
        self.clock = clock
    }

    deinit {
        let (pump, waiters) = state.withLock { state -> (Task<Void, Never>?, [Waiter]) in
            let pump = state.activePumpTask
            state.hasActivePump = false
            state.activePumpTask = nil
            state.activePumpWakeAt = nil
            state.activePumpGeneration &+= 1
            let waiters = state.waiters
            state.waiters.removeAll()
            return (pump, waiters)
        }
        pump?.cancel()
        for waiter in waiters {
            waiter.continuation.resume(returning: .dropped)
        }
    }

    /// Synchronously resolves immediate admission/overflow or reserves a FIFO waiter slot
    /// before any actor suspension so synchronous invalidations cannot miss a pre-suspended waiter.
    package func reserve(connectionID: UUID, runID: UUID) -> Reservation {
        if Task.isCancelled {
            state.withLock { $0.cancelledWaiters += 1 }
            return .resolved(.cancelled)
        }

        let waiterID = UUID()
        return state.withLock { state in
            let now = clock.now()
            let activeRegisteringCount = state.registeringWaiters.values.reduce(0) { partial, entry in
                entry.preDisposition == nil ? partial + 1 : partial
            }
            if state.waiters.isEmpty, activeRegisteringCount == 0,
               state.nextEligibleAt.map({ now >= $0 }) ?? true
            {
                state.nextEligibleAt = spacing > .zero ? now + spacing : now
                state.immediateAdmissions += 1
                return .resolved(.immediate)
            }
            if state.waiters.count + activeRegisteringCount >= maxQueuedWaiters {
                state.overflowBypasses += 1
                return .resolved(.overflowBypass)
            }
            state.registeringWaiters[waiterID] = RegisteringWaiter(
                connectionID: connectionID,
                runID: runID,
                enqueuedAt: now,
                preDisposition: nil
            )
            return .pending(WaiterTicket(id: waiterID, connectionID: connectionID, runID: runID))
        }
    }

    package func wait(for ticket: WaiterTicket) async -> Outcome {
        if Task.isCancelled {
            return state.withLock { state in
                if let entry = state.registeringWaiters.removeValue(forKey: ticket.id) {
                    if let preDisposition = entry.preDisposition {
                        return preDisposition
                    }
                    state.cancelledWaiters += 1
                    return .cancelled
                }
                return .cancelled
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (immediateOutcome, pumpTransition) = registerContinuation(
                    ticket: ticket,
                    continuation: continuation
                )
                applyPumpTransition(pumpTransition)
                if let immediateOutcome {
                    continuation.resume(returning: immediateOutcome)
                }
            }
        } onCancel: {
            self.cancelWaiter(id: ticket.id)
        }
    }

    package func acquire(connectionID: UUID, runID: UUID) async -> Outcome {
        switch reserve(connectionID: connectionID, runID: runID) {
        case let .resolved(outcome):
            outcome
        case let .pending(ticket):
            await wait(for: ticket)
        }
    }

    package func dropWaiters(connectionID: UUID) {
        dropWaiters { $0.connectionID == connectionID }
    }

    package func dropWaiters(runID: UUID) {
        dropWaiters { $0.runID == runID }
    }

    package func dropAllWaiters() {
        dropWaiters { _ in true }
    }

    package func diagnostics() -> Diagnostics {
        state.withLock { state in
            Diagnostics(
                immediateAdmissions: state.immediateAdmissions,
                pacedAdmissions: state.pacedAdmissions,
                overflowBypasses: state.overflowBypasses,
                maxWaitBypasses: state.maxWaitBypasses,
                cancelledWaiters: state.cancelledWaiters,
                droppedWaiters: state.droppedWaiters,
                queuedWaiterCount: state.waiters.count
            )
        }
    }

    private func registerContinuation(
        ticket: WaiterTicket,
        continuation: CheckedContinuation<Outcome, Never>
    ) -> (Outcome?, PumpTransition) {
        state.withLock { state in
            guard let registering = state.registeringWaiters.removeValue(forKey: ticket.id) else {
                return (.dropped, PumpTransition())
            }
            if let preDisposition = registering.preDisposition {
                return (preDisposition, PumpTransition())
            }
            let now = clock.now()
            if state.waiters.isEmpty, state.nextEligibleAt.map({ now >= $0 }) ?? true {
                state.nextEligibleAt = spacing > .zero ? now + spacing : now
                state.immediateAdmissions += 1
                return (.immediate, PumpTransition())
            }
            let deadline = registering.enqueuedAt + maxWait
            if now >= deadline {
                state.maxWaitBypasses += 1
                return (.maxWaitBypass, PumpTransition())
            }
            if state.waiters.count >= maxQueuedWaiters {
                state.overflowBypasses += 1
                return (.overflowBypass, PumpTransition())
            }
            state.waiters.append(
                Waiter(
                    id: ticket.id,
                    connectionID: ticket.connectionID,
                    runID: ticket.runID,
                    deadline: deadline,
                    continuation: continuation
                )
            )
            let transition = reconcilePumpLocked(&state, now: now)
            return (nil, transition)
        }
    }

    private func cancelWaiter(id waiterID: UUID) {
        let (removed, transition) = state.withLock { state -> (Waiter?, PumpTransition) in
            if var registering = state.registeringWaiters[waiterID] {
                if registering.preDisposition == nil {
                    registering.preDisposition = .cancelled
                    state.registeringWaiters[waiterID] = registering
                    state.cancelledWaiters += 1
                }
                return (nil, PumpTransition())
            }
            guard let index = state.waiters.firstIndex(where: { $0.id == waiterID }) else {
                return (nil, PumpTransition())
            }
            let waiter = state.waiters.remove(at: index)
            state.cancelledWaiters += 1
            let transition = reconcilePumpLocked(&state, now: clock.now())
            return (waiter, transition)
        }
        applyPumpTransition(transition)
        removed?.continuation.resume(returning: .cancelled)
    }

    private func dropWaiters(matching predicate: @Sendable (ConnectionAndRun) -> Bool) {
        let (removed, transition) = state.withLock { state -> ([Waiter], PumpTransition) in
            for (id, var registering) in state.registeringWaiters {
                if registering.preDisposition == nil,
                   predicate(ConnectionAndRun(connectionID: registering.connectionID, runID: registering.runID))
                {
                    registering.preDisposition = .dropped
                    state.registeringWaiters[id] = registering
                    state.droppedWaiters += 1
                }
            }
            var dropped: [Waiter] = []
            var remaining: [Waiter] = []
            remaining.reserveCapacity(state.waiters.count)
            for waiter in state.waiters {
                if predicate(ConnectionAndRun(connectionID: waiter.connectionID, runID: waiter.runID)) {
                    dropped.append(waiter)
                    state.droppedWaiters += 1
                } else {
                    remaining.append(waiter)
                }
            }
            guard !dropped.isEmpty else {
                return ([], PumpTransition())
            }
            state.waiters = remaining
            let transition = reconcilePumpLocked(&state, now: clock.now())
            return (dropped, transition)
        }
        applyPumpTransition(transition)
        for waiter in removed {
            waiter.continuation.resume(returning: .dropped)
        }
    }

    private struct ConnectionAndRun {
        let connectionID: UUID
        let runID: UUID
    }

    private func reconcilePumpLocked(_ state: inout State, now: Duration) -> PumpTransition {
        guard !state.waiters.isEmpty else {
            let cancelled = state.activePumpTask
            let wasActive = state.hasActivePump
            state.hasActivePump = false
            state.activePumpTask = nil
            state.activePumpWakeAt = nil
            if wasActive || cancelled != nil {
                state.activePumpGeneration &+= 1
            }
            return PumpTransition(cancelledPump: cancelled, startPump: nil)
        }

        let desiredWakeAt = nextPumpWakeAtLocked(state, now: now)
        if state.hasActivePump, state.activePumpWakeAt == desiredWakeAt {
            return PumpTransition()
        }
        let cancelled = state.activePumpTask
        state.hasActivePump = true
        state.activePumpTask = nil
        state.activePumpGeneration &+= 1
        let generation = state.activePumpGeneration
        state.activePumpWakeAt = desiredWakeAt
        return PumpTransition(cancelledPump: cancelled, startPump: (generation, desiredWakeAt))
    }

    private func applyPumpTransition(_ transition: PumpTransition) {
        transition.cancelledPump?.cancel()
        guard let start = transition.startPump else { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await runPump(generation: start.generation, initialWakeAt: start.wakeAt)
        }
        let shouldCancelTask = state.withLock { state -> Bool in
            guard state.activePumpGeneration == start.generation else {
                return true
            }
            state.activePumpTask = task
            return false
        }
        if shouldCancelTask {
            task.cancel()
        }
    }

    private func runPump(generation: UInt64, initialWakeAt: Duration) async {
        var targetWakeAt = initialWakeAt
        while true {
            let nowBeforeSleep = clock.now()
            let delay = targetWakeAt - nowBeforeSleep
            if delay > .zero {
                do {
                    try await clock.sleep(delay)
                } catch {
                    state.withLock { state in
                        if state.activePumpGeneration == generation {
                            state.hasActivePump = false
                            state.activePumpTask = nil
                            state.activePumpWakeAt = nil
                        }
                    }
                    return
                }
            }
            let action = drainAndScheduleNext(generation: generation)
            for (continuation, outcome) in action.resumptions {
                continuation.resume(returning: outcome)
            }
            guard let nextWakeAt = action.nextWakeAt else {
                return
            }
            targetWakeAt = nextWakeAt
        }
    }

    private func drainAndScheduleNext(generation: UInt64) -> PumpStepAction {
        state.withLock { state in
            guard state.activePumpGeneration == generation else {
                return PumpStepAction()
            }
            var action = PumpStepAction()
            let now = clock.now()

            var afterStrictExpiry: [Waiter] = []
            afterStrictExpiry.reserveCapacity(state.waiters.count)
            for waiter in state.waiters {
                if now > waiter.deadline {
                    state.maxWaitBypasses += 1
                    action.resumptions.append((waiter.continuation, .maxWaitBypass))
                } else {
                    afterStrictExpiry.append(waiter)
                }
            }
            state.waiters = afterStrictExpiry

            if !state.waiters.isEmpty, state.nextEligibleAt.map({ now >= $0 }) ?? true {
                let head = state.waiters.removeFirst()
                state.nextEligibleAt = spacing > .zero ? now + spacing : now
                state.pacedAdmissions += 1
                action.resumptions.append((head.continuation, .paced))
            }

            if !state.waiters.isEmpty {
                var remaining: [Waiter] = []
                remaining.reserveCapacity(state.waiters.count)
                for waiter in state.waiters {
                    if now >= waiter.deadline {
                        state.maxWaitBypasses += 1
                        action.resumptions.append((waiter.continuation, .maxWaitBypass))
                    } else {
                        remaining.append(waiter)
                    }
                }
                state.waiters = remaining
            }

            if state.waiters.isEmpty {
                state.hasActivePump = false
                state.activePumpTask = nil
                state.activePumpWakeAt = nil
                return action
            }

            let nextWakeAt = nextPumpWakeAtLocked(state, now: now)
            state.activePumpWakeAt = nextWakeAt
            action.nextWakeAt = nextWakeAt
            return action
        }
    }

    private func nextPumpWakeAtLocked(_ state: State, now: Duration) -> Duration {
        let earliestDeadline = state.waiters.map(\.deadline).min()
        let slotWakeAt = state.nextEligibleAt ?? now
        if let earliestDeadline {
            return min(slotWakeAt, earliestDeadline)
        }
        return slotWakeAt
    }
}
