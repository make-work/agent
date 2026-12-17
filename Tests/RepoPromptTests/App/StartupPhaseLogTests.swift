@testable import RepoPromptApp
import RepoPromptInstrumentation
import XCTest

final class StartupPhaseLogTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private let ticks: [TimeInterval]
        private var tickIndex = 0
        private(set) var emissions: [String] = []

        init(ticks: [TimeInterval]) {
            self.ticks = ticks
        }

        func uptime() -> TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            defer { tickIndex += 1 }
            return ticks[min(tickIndex, ticks.count - 1)]
        }

        func emit(_ message: String) {
            lock.lock()
            emissions.append(message)
            lock.unlock()
        }
    }

    override func tearDown() {
        StartupPhaseLog.resetForTesting()
        super.tearDown()
    }

    @MainActor
    func testSceneIdentityUsesPairedIntegerSamplesWithoutWindowOrKey() throws {
        let log = Recorder(ticks: [10])
        StartupPhaseLog.installForTesting(.init(uptime: { 10 }, processStartUptime: 10, emit: { log.emit($0) }))
        let coordinator = WindowRestoreCoordinator()
        defer { coordinator.cancelForTermination() }
        let key = UUID()
        coordinator.beginLoading(awaitNativeRestoration: true)
        let sample = WindowRestoreCoordinator.SceneSample(initial: nil, stateInitial: nil)
        sample.attached = true
        sample.attachment = key
        coordinator.observeScene(sample, windowID: 7423) {}
        coordinator.windowUnregistered(windowID: 7423)
        var entry = WindowSessionEntry(
            windowKind: .standard, workspaceID: UUID(), workspaceName: "Private",
            isEphemeral: false, primaryRepoPath: "/private", lastFocused: false
        )
        entry.sceneID = key
        coordinator.finishLoading(entries: [entry])
        let line = try XCTUnwrap(log.emissions.first { $0.hasPrefix("phase=sceneIdentity ") })
        XCTAssertNotNil(line.wholeMatch(of: #/^phase=sceneIdentity boundary=event( [A-Za-z0-9_]+=[0-9]+)+$/#))
        XCTAssertFalse(line.contains("window="))
        XCTAssertFalse(line.contains("7423"))
        for field in ["savedUnique=1", "stateInitNonNil=0", "attachNonNil=1", "nilToExactAtAttach=1", "live=0"] {
            XCTAssertTrue(line.contains(field), field)
        }
    }

    @MainActor
    func testRevealMarkersSeparateInterleavedBatchesAndKeepOffsetsLocal() throws {
        let recorder = Recorder(ticks: [1])
        StartupPhaseLog.installForTesting(.init(uptime: { recorder.uptime() }, processStartUptime: 0, emit: { recorder.emit($0) }))
        let start = DispatchTime.now()
        var first = WorkspaceRevealTrace(receipt: start)
        let second = WorkspaceRevealTrace(receipt: start)
        let callback = first
        first.mark(.delegate, at: start, fields: ["count": 2])
        second.mark(.entry, at: start + .milliseconds(12))
        first.advance()
        first.mark(.itemStart, at: start + .milliseconds(43))
        callback.mark(.nextQueue, at: start + .milliseconds(8450))

        let lines = recorder.emissions.filter { $0.hasPrefix("phase=workspaceReveal ") }
        let schema = #/^phase=workspaceReveal boundary=event elapsed_ms=1000( (count|event|item|main_thread_cpu_ms|delegate_ms|entry_ms|itemStart_ms|nextQueue_ms)=\d+)+$/#
        let events = try lines.map { line in
            XCTAssertNotNil(line.wholeMatch(of: schema))
            return try XCTUnwrap(line.split(separator: " ").first { $0.hasPrefix("event=") })
        }
        guard events.count == 4 else { return XCTFail("Expected four reveal markers") }
        XCTAssertTrue(lines.allSatisfy { $0.contains(" main_thread_cpu_ms=") })
        XCTAssertNotEqual(events[0], events[1])
        XCTAssertEqual(events[0], events[2])
        XCTAssertEqual(events[0], events[3])
        XCTAssertTrue(lines[1].contains(" entry_ms=12 "))
        XCTAssertTrue(lines[2].contains(" item=1 itemStart_ms=43"))
        XCTAssertTrue(lines[3].contains(" item=0 "))
        XCTAssertTrue(lines[3].hasSuffix(" nextQueue_ms=8450"))
        XCTAssertEqual(WorkspaceRevealTrace.cpuMilliseconds(from: 10, to: 2_500_010), 2)
        XCTAssertNil(WorkspaceRevealTrace.cpuMilliseconds(from: 0, to: 100))
        XCTAssertNil(WorkspaceRevealTrace.cpuMilliseconds(from: 100, to: 99))
        XCTAssertEqual(first.milliseconds(start - .milliseconds(1)), 0)
    }

    /// The only values that may reach the unified log are the phase name, boundary,
    /// window ordinal, elapsed/span milliseconds and integer fields -- nothing
    /// user-identifying can appear because no string values are ever rendered.
    func testEmittedMarkersCarryOnlyPhaseDurationsOrdinalsAndCounts() {
        let recorder = Recorder(ticks: [125.0, 125.25, 125.25, 126.0])
        StartupPhaseLog.installForTesting(
            StartupPhaseLog.Runtime(
                uptime: { recorder.uptime() },
                processStartUptime: 100.0,
                emit: { recorder.emit($0) }
            )
        )

        StartupPhaseLog.mark(.windowAttached, window: 2)
        let span = StartupPhaseLog.begin(.windowComposition, window: 2)
        span.end(extraFields: ["entries": 42, "loaded": 40])

        let marker = #/^phase=[a-zA-Z]+ boundary=(begin|end|event)( window=\d+)? elapsed_ms=\d+( span_ms=\d+)?( [a-zA-Z0-9_]+=\d+)*$/#
        let knownPhases = Set(StartupPhaseLog.Phase.allCases.map(\.rawValue))
        var elapsed: [Int] = []
        for line in recorder.emissions {
            XCTAssertNotNil(line.wholeMatch(of: marker), "unexpected marker content: \(line)")
            let phase = line.components(separatedBy: " ")
                .first { $0.hasPrefix("phase=") }
                .map { String($0.dropFirst("phase=".count)) }
            XCTAssertEqual(phase.flatMap { knownPhases.contains($0) ? $0 : nil }, phase)
            let elapsedText = line.components(separatedBy: " ")
                .first { $0.hasPrefix("elapsed_ms=") }?
                .dropFirst("elapsed_ms=".count)
            elapsed.append(elapsedText.flatMap { Int($0) } ?? -1)
        }
        XCTAssertEqual(recorder.emissions.count, 3)
        XCTAssertEqual(elapsed, [25000, 25250, 26000])
        XCTAssertEqual(elapsed, elapsed.sorted())
        XCTAssertEqual(
            recorder.emissions.last,
            "phase=windowComposition boundary=end window=2 elapsed_ms=26000 span_ms=750 entries=42 loaded=40"
        )
    }

    func testRestoreRecorderPreservesStartupLevelsAndAttemptFields() {
        let normal = Recorder(ticks: [125])
        let debug = Recorder(ticks: [125])
        StartupPhaseLog.installForTesting(.init(
            uptime: { normal.uptime() }, processStartUptime: 100,
            emit: { normal.emit($0) }, debugEmit: { debug.emit($0) }
        ))
        let adapter: any WorkspaceRestorePerfRecording = AppWorkspaceRestorePerfRecorder()
        adapter.startupPhase(.oversightLaunchSeed, fields: ["entries": 2, "appended": 2])
        adapter.startupPhase(.oversightDiscoveryCompletion, debug: true, window: 3, fields: ["epoch": 2, "completed": 1])
        let observer = UUID()
        let target = UUID()
        adapter.oversightRestoreAttempt(observer: observer, target: target, outcome: .terminal, reason: "missing")
        adapter.oversightRestoreAttempt(observer: observer, target: target, outcome: .restored)
        XCTAssertEqual(normal.emissions, [
            "phase=oversightLaunchSeed boundary=event elapsed_ms=25000 appended=2 entries=2",
            "phase=oversightRestoreAttempt boundary=event elapsed_ms=25000 observer=\(observer.uuidString) target=\(target.uuidString) outcome=terminal reason=missing",
            "phase=oversightRestoreAttempt boundary=event elapsed_ms=25000 observer=\(observer.uuidString) target=\(target.uuidString) outcome=restored"
        ])
        XCTAssertEqual(debug.emissions, [
            "phase=oversightDiscoveryCompletion boundary=event window=3 elapsed_ms=25000 completed=1 epoch=2"
        ])
    }

    /// A regressed or imprecise start anchor must never emit negative timings.
    func testElapsedAndSpanMillisecondsClampToNonNegative() {
        XCTAssertEqual(StartupPhaseLog.elapsedMilliseconds(now: 42.0, processStart: 100.0), 0)
        XCTAssertEqual(StartupPhaseLog.elapsedMilliseconds(now: 100.4, processStart: 100.0), 400)
        XCTAssertEqual(StartupPhaseLog.spanMilliseconds(from: 10.5, to: 10.0), 0)
        XCTAssertEqual(StartupPhaseLog.spanMilliseconds(from: 10.0, to: 10.75), 750)
    }

    /// The span clock starts after begin emission returns, so a cold or descheduled
    /// emitter is charged to the marker path, not the measured phase. Here emission
    /// consumes 4.4s of the scripted clock; span_ms must exclude it while the begin
    /// line still records the request-time elapsed_ms.
    func testSpanClockStartsAfterBeginEmission() {
        let recorder = Recorder(ticks: [125.0, 129.4, 131.0])
        StartupPhaseLog.installForTesting(
            StartupPhaseLog.Runtime(
                uptime: { recorder.uptime() },
                processStartUptime: 100.0,
                emit: { recorder.emit($0) }
            )
        )

        let span = StartupPhaseLog.begin(.appInit)
        span.end()

        XCTAssertEqual(
            recorder.emissions,
            [
                "phase=appInit boundary=begin elapsed_ms=25000",
                "phase=appInit boundary=end elapsed_ms=31000 span_ms=1600"
            ]
        )
    }

    /// Phase names are fixed enum raw values -- letters only -- so no call site can
    /// interpolate names or identifiers into a marker.
    func testPhaseRawValuesAreFixedLetterOnlyNames() {
        for phase in StartupPhaseLog.Phase.allCases {
            XCTAssertNotNil(
                phase.rawValue.wholeMatch(of: #/^[a-zA-Z]+$/#),
                "phase name must be letters only: \(phase.rawValue)"
            )
        }
    }

    /// The restore span records the switch request's actual outcome as a bounded
    /// integer code, not a discarded result or a logged string.
    func testSwitchOutcomeMappingCoversEverySwitchResult() {
        XCTAssertEqual(StartupPhaseLog.SwitchOutcome(.switched), .accepted)
        XCTAssertEqual(StartupPhaseLog.SwitchOutcome(.blocked("busy")), .blocked)
        XCTAssertEqual(StartupPhaseLog.SwitchOutcome(.cancelled("superseded")), .cancelled)
        XCTAssertEqual(
            Set(
                [
                    StartupPhaseLog.SwitchOutcome.accepted.rawValue,
                    StartupPhaseLog.SwitchOutcome.blocked.rawValue,
                    StartupPhaseLog.SwitchOutcome.cancelled.rawValue
                ]
            ).count,
            3
        )
    }
}
