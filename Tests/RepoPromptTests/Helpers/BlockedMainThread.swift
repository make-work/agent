import Foundation
import os

/// Nil means `operation` needed the main thread, which stays blocked until it answers.
@MainActor
func answerWithMainThreadBlocked<Answer: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Answer
) throws -> Answer? {
    let answer = OSAllocatedUnfairLock<Result<Answer, Error>?>(initialState: nil)
    let answered = DispatchSemaphore(value: 0)
    let task = Task.detached {
        let result: Result<Answer, Error>
        do { result = try await .success(operation()) } catch { result = .failure(error) }
        answer.withLockUnchecked { $0 = result }
        answered.signal()
    }
    guard answered.wait(timeout: .now() + 10) == .success else {
        task.cancel()
        return nil
    }
    return try answer.withLockUnchecked { $0 }?.get()
}
