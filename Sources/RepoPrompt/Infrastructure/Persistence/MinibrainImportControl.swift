import Foundation

/// Decides, once, whether an import is stopped or published. A cancellation, a termination request
/// and an app launched meanwhile all arrive from other threads, and none may land during the rename.
final class MinibrainImportControl: @unchecked Sendable {
    struct Cancelled: Error {}

    private enum State { case running, stopped(Error), publishing }
    private let lock = NSLock()
    private var state = State.running
    private let isTerminating: () -> Bool

    init(isTerminating: @escaping () -> Bool = { false }) {
        self.isTerminating = isTerminating
    }

    /// Returns false when publication has already begun, after which the import can only finish.
    @discardableResult
    func stop(_ reason: Error = Cancelled()) -> Bool {
        lock.withLock {
            switch state {
            case .running: state = .stopped(reason)
            case .stopped: break
            case .publishing: return false
            }
            return true
        }
    }

    func check() throws {
        if isTerminating() { stop() }
        if case let .stopped(reason) = lock.withLock({ state }) { throw reason }
    }

    /// The point of no return.
    func beginPublishing() throws {
        try check()
        try lock.withLock {
            if case let .stopped(reason) = state { throw reason }
            state = .publishing
        }
    }
}
