import Foundation
@testable import RepoPromptApp
import XCTest

#if DEBUG
    @MainActor
    final class MainRunLoopBusyRecorderTests: XCTestCase {
        func testCountsOneLongStallOnlyWhileRecording() throws {
            let recorder = MainRunLoopBusyRecorder()
            blockMainRunLoop(milliseconds: 60)
            XCTAssertEqual(recorder.snapshot()["intervals"] as? Int, 0, "Must be off until started")

            recorder.start()
            blockMainRunLoop(milliseconds: 60)
            recorder.stop()
            let recorded = recorder.snapshot()
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(recorded["longest_ms"] as? Double), 60)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(recorded["busy_ms"] as? Double), 60)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(recorded["stalls_50ms"] as? Int), 1)
            XCTAssertGreaterThanOrEqual(
                try XCTUnwrap(recorded["stalls_16_7ms"] as? Int),
                try XCTUnwrap(recorded["stalls_50ms"] as? Int)
            )

            blockMainRunLoop(milliseconds: 60)
            XCTAssertEqual(recorder.snapshot()["intervals"] as? Int, recorded["intervals"] as? Int)

            recorder.start()
            recorder.stop()
            XCTAssertEqual(recorder.snapshot()["intervals"] as? Int, 0, "Starting again must clear old counts")
        }

        /// Lets the run loop sleep, blocks it once from a timer, then lets it sleep again.
        private func blockMainRunLoop(milliseconds: Double) {
            nonisolated(unsafe) var didBlock = false // Main thread only: the timer runs on RunLoop.main.
            let timer = Timer(timeInterval: 0.02, repeats: false) { _ in
                let end = DispatchTime.now().uptimeNanoseconds + UInt64(milliseconds * 1_000_000)
                while DispatchTime.now().uptimeNanoseconds < end {}
                didBlock = true
            }
            RunLoop.main.add(timer, forMode: .default)
            // `run(mode:before:)` does not return when a timer fires, so each pass needs its own limit.
            let deadline = Date().addingTimeInterval(10)
            while !didBlock, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            timer.invalidate()
            XCTAssertTrue(didBlock, "The timer never fired")
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }
#endif
