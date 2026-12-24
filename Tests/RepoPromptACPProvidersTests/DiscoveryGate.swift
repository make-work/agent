import Foundation
import RepoPromptAIContracts
import XCTest

/// Counts model discoveries and can hold them open after they are cancelled, like a slow CLI.
actor DiscoveryGate {
    static let models = ACPDiscoveredSessionModels(
        options: [.init(rawValue: "live", displayName: "Live", description: nil, isPlaceholderDefault: false, isProviderDefault: false)],
        currentModelRaw: "live"
    )

    private nonisolated let cancelled: AsyncStream<Void>
    private nonisolated let cancelledContinuation: AsyncStream<Void>.Continuation
    private nonisolated let started: AsyncStream<Void>
    private nonisolated let startedContinuation: AsyncStream<Void>.Continuation
    private(set) var starts = 0
    private(set) var maxConcurrent = 0
    private var running = 0
    private var isHeld: Bool
    private var held: [CheckedContinuation<Void, Never>] = []

    init(isHeld: Bool = false) {
        self.isHeld = isHeld
        let cancellations = AsyncStream<Void>.makeStream()
        cancelled = cancellations.stream
        cancelledContinuation = cancellations.continuation
        let discoveries = AsyncStream<Void>.makeStream()
        started = discoveries.stream
        startedContinuation = discoveries.continuation
    }

    func discover() async -> ACPDiscoveredSessionModels {
        starts += 1
        running += 1
        maxConcurrent = max(maxConcurrent, running)
        startedContinuation.yield()
        await withTaskCancellationHandler {
            if isHeld {
                await withCheckedContinuation { held.append($0) }
            }
        } onCancel: {
            cancelledContinuation.yield()
        }
        running -= 1
        return Self.models
    }

    nonisolated func waitForStart() async {
        for await _ in started {
            return
        }
    }

    nonisolated func waitForCancellation() async {
        for await _ in cancelled {
            return
        }
    }

    func release() {
        isHeld = false
        let waiting = held
        held = []
        for continuation in waiting {
            continuation.resume()
        }
    }
}

extension XCTestCase {
    /// Fails, rather than hangs, when an awaited poller event never arrives.
    func expectSoon(_ description: String, _ operation: @escaping @Sendable () async -> Void) async {
        let done = expectation(description: description)
        let task = Task {
            await operation()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        task.cancel()
    }
}
