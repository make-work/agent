import Foundation
import os

enum ContextBuilderTeardownPublicationOutcome: Equatable, Sendable {
    case peerEOFDetached
    case detachedAfterResponseDeliveryDrained(reason: String)
    case detachedWithoutOrderlyPeerEOF(reason: String)
    case resolvedWithoutPeerEOFDetachment(reason: String)
    case timedOut
    case cancelled

    var completedDiscoveryCanCommit: Bool {
        switch self {
        case .peerEOFDetached, .detachedAfterResponseDeliveryDrained:
            true
        case .detachedWithoutOrderlyPeerEOF, .resolvedWithoutPeerEOFDetachment, .timedOut, .cancelled:
            false
        }
    }

    var diagnosticSource: String {
        switch self {
        case .peerEOFDetached:
            "peer_eof_detached"
        case let .detachedAfterResponseDeliveryDrained(reason):
            "detached_after_response_delivery_drained:\(reason)"
        case let .detachedWithoutOrderlyPeerEOF(reason):
            "detached_without_orderly_peer_eof:\(reason)"
        case let .resolvedWithoutPeerEOFDetachment(reason):
            "resolved_without_detachment:\(reason)"
        case .timedOut:
            "timeout"
        case .cancelled:
            "cancelled"
        }
    }
}

final class ContextBuilderTeardownPublicationCoordinator: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let runID: UUID
        let connectionID: UUID
    }

    private struct Waiter {
        let continuation: CheckedContinuation<ContextBuilderTeardownPublicationOutcome, Never>
        let timeoutTask: Task<Void, Never>
    }

    private struct State {
        var retainedOutcomes: [Key: ContextBuilderTeardownPublicationOutcome] = [:]
        var retainedOutcomeOrder: [Key] = []
        var waiters: [Key: [UUID: Waiter]] = [:]
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let retainedOutcomeLimit = 64

    func publish(
        _ outcome: ContextBuilderTeardownPublicationOutcome,
        runID: UUID,
        connectionID: UUID
    ) {
        let key = Key(runID: runID, connectionID: connectionID)
        let pending: [Waiter] = state.withLockUnchecked { state in
            guard state.retainedOutcomes[key] == nil else { return [] }
            state.retainedOutcomes[key] = outcome
            state.retainedOutcomeOrder.removeAll { $0 == key }
            state.retainedOutcomeOrder.append(key)
            while state.retainedOutcomeOrder.count > retainedOutcomeLimit {
                let expired = state.retainedOutcomeOrder.removeFirst()
                state.retainedOutcomes.removeValue(forKey: expired)
            }
            return state.waiters.removeValue(forKey: key).map { Array($0.values) } ?? []
        }
        for waiter in pending {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: outcome)
        }
    }

    func wait(
        runID: UUID,
        connectionID: UUID,
        timeoutSeconds: TimeInterval
    ) async -> ContextBuilderTeardownPublicationOutcome {
        let key = Key(runID: runID, connectionID: connectionID)
        if let outcome = state.withLockUnchecked({ $0.retainedOutcomes[key] }) {
            return outcome
        }

        let waiterID = UUID()
        let timeout = max(0, timeoutSeconds)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: ContextBuilderTeardownPublicationOutcome? = state.withLockUnchecked { state in
                    if let outcome = state.retainedOutcomes[key] {
                        return outcome
                    }
                    if Task.isCancelled {
                        return .cancelled
                    }
                    let timeoutTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(timeout), clock: .continuous)
                        guard !Task.isCancelled else { return }
                        self?.resolveWaiter(key: key, waiterID: waiterID, outcome: .timedOut)
                    }
                    state.waiters[key, default: [:]][waiterID] = Waiter(
                        continuation: continuation,
                        timeoutTask: timeoutTask
                    )
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            resolveWaiter(key: key, waiterID: waiterID, outcome: .cancelled)
        }
    }

    private func resolveWaiter(
        key: Key,
        waiterID: UUID,
        outcome: ContextBuilderTeardownPublicationOutcome
    ) {
        let waiter: Waiter? = state.withLockUnchecked { state in
            guard let removed = state.waiters[key]?.removeValue(forKey: waiterID) else { return nil }
            if state.waiters[key]?.isEmpty == true {
                state.waiters.removeValue(forKey: key)
            }
            return removed
        }
        guard let waiter else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: outcome)
    }
}
