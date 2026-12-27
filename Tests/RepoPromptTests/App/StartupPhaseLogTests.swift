@testable import RepoPromptApp
import RepoPromptInstrumentation
import XCTest

final class StartupPhaseLogTests: XCTestCase {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private let ticks: [TimeInterval]
        private var tickIndex = 0
        private var recorded: [String] = []
        var emissions: [String] {
            lock.withLock { recorded }
        }

        init(ticks: [TimeInterval]) {
            self.ticks = ticks
        }

        @MainActor
        func installLifecycleTrace() {
            WorkspaceRevealTrace.resetLifecycleForTesting()
            StartupPhaseLog.installForTesting(.init(
                uptime: { self.uptime() }, processStartUptime: 0, emit: { self.emit($0) }, tracesWindowLifecycle: true
            ))
        }

        @MainActor
        func resetLifecycleTrace() {
            StartupPhaseLog.resetForTesting()
            WorkspaceRevealTrace.resetLifecycleForTesting()
        }

        func events(_ field: String, phase: String = "windowLifecycle") -> [[String: Int]] {
            lock.lock()
            defer { lock.unlock() }
            return recorded.compactMap { line in
                guard line.hasPrefix("phase=\(phase) ") else { return nil }
                var fields: [String: Int] = [:]
                for part in line.split(separator: " ") {
                    let pair = part.split(separator: "=")
                    if pair.count == 2 { fields[String(pair[0])] = Int(pair[1]) }
                }
                return fields[field] == nil ? nil : fields
            }
        }

        func uptime() -> TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            defer { tickIndex += 1 }
            return ticks[min(tickIndex, ticks.count - 1)]
        }

        func emit(_ message: String) {
            lock.lock()
            recorded.append(message)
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

    @MainActor
    func testPreActivationRequestKeepsItsItemAndJoinsTheFirstActivation() throws {
        let log = Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        WorkspaceRevealTrace.armInput(request: 987, item: 3)
        let activation = WorkspaceRevealTrace()
        activation.mark(.willActivate)
        activation.mark(.didActivate)
        activation.mark(.activationBeforeWaiting)
        WorkspaceRevealTrace.firstInput(window: 1, number: 123, timestamp: 10, at: .now())
        let event = try XCTUnwrap(log.events("willActivate_ms", phase: "workspaceReveal").first?["event"])
        let key = try XCTUnwrap(log.events("firstKey").first)
        XCTAssertEqual(key["activation"], event)
        XCTAssertEqual(key["request"], 987)
        XCTAssertEqual(key["item"], 3)
    }

    @MainActor
    func testNewTraceInstallationClearsUnfinishedActivationAndInput() {
        let previous = Recorder(ticks: [1])
        previous.installLifecycleTrace()
        WorkspaceRevealTrace().mark(.willActivate)
        WorkspaceRevealTrace.layout(window: 1, column: .detail)
        WorkspaceRevealTrace.armInput(request: 987, item: 3)

        let log = Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        WorkspaceRevealTrace.firstInput(window: 1, number: 123, timestamp: 10, at: .now())
        XCTAssertTrue(log.events("firstKey").isEmpty)
        let activation = WorkspaceRevealTrace()
        activation.mark(.willActivate)
        WorkspaceRevealTrace.layout(window: 2, column: .sidebar)
        activation.mark(.activationBeforeWaiting)
        XCTAssertEqual(log.events("layouts").compactMap { $0["window"] }, [2])
    }

    @MainActor
    func testLifecycleCountsOnlyOuterActivationAndDropsUnansweredRequestBeforeNextKey() throws {
        let log = Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let t = DispatchTime(uptimeNanoseconds: 10_000_000_000)
        let firstLayout = t + .microseconds(10)
        let lastLayout = t + .microseconds(30)
        let nextStart = t + .microseconds(50)
        let dispatch = t + .milliseconds(300)
        let outer = WorkspaceRevealTrace(receipt: t)
        let nested = WorkspaceRevealTrace(receipt: t)
        let next = WorkspaceRevealTrace(receipt: t)
        WorkspaceRevealTrace.layout(window: 1, column: .detail, at: t)
        outer.mark(.willActivate, at: t)
        outer.mark(.didActivate)
        WorkspaceRevealTrace.layout(window: 1, column: .detail, at: firstLayout)
        nested.mark(.willActivate)
        nested.mark(.didActivate)
        WorkspaceRevealTrace.layout(window: 1, column: .sidebar, at: t + .microseconds(20))
        nested.mark(.activationBeforeWaiting)
        WorkspaceRevealTrace.layout(window: 2, column: .detail, at: t + .microseconds(25))
        WorkspaceRevealTrace.layout(window: 1, column: .detail, at: lastLayout)
        WorkspaceRevealTrace.armInput(request: 987)
        outer.mark(.activationBeforeWaiting)
        WorkspaceRevealTrace.layout(window: 1, column: .detail, at: t + .microseconds(40))
        next.mark(.willActivate, at: nextStart)
        next.mark(.didActivate)
        WorkspaceRevealTrace.layout(window: 1, column: .detail, at: t + .microseconds(60))
        next.mark(.activationBeforeWaiting)
        WorkspaceRevealTrace.firstInput(window: 1, number: 123, timestamp: 10.25, at: dispatch)

        let starts = log.events("willActivate_ms", phase: "workspaceReveal")
        let first = try XCTUnwrap(starts.first?["event"])
        let last = try XCTUnwrap(starts.last?["event"])
        XCTAssertNotEqual(first, last)
        XCTAssertEqual(starts.last?["uptime_ns"], Int(nextStart.uptimeNanoseconds))
        let counts = log.events("layouts")
        XCTAssertEqual(counts.count, 4)
        let initial = counts.filter { $0["activation"] == first }
        XCTAssertEqual(initial.first { $0["column"] == 1 }?["count"], 1)
        XCTAssertEqual(initial.first { $0["window"] == 2 }?["count"], 1)
        let detail = try XCTUnwrap(initial.first { $0["window"] == 1 && $0["column"] == 2 })
        XCTAssertEqual(detail["count"], 2)
        XCTAssertEqual(detail["first_ns"], Int(firstLayout.uptimeNanoseconds))
        XCTAssertEqual(detail["last_ns"], Int(lastLayout.uptimeNanoseconds))
        XCTAssertEqual(counts.first { $0["activation"] == last }?["count"], 1)
        let key = try XCTUnwrap(log.events("firstKey").first)
        XCTAssertNil(key["request"])
        XCTAssertNil(key["item"])
        XCTAssertEqual(key["activation"], last)
        XCTAssertEqual(key["native"], 123)
        XCTAssertEqual(key["input_ns"], 10_250_000_000)
        XCTAssertEqual(key["uptime_ns"], Int(dispatch.uptimeNanoseconds))
        WorkspaceRevealTrace.firstInput(window: 1, number: 123, timestamp: 11, at: t + .seconds(1))
        XCTAssertEqual(log.events("firstKey").count, 1)
        WorkspaceRevealTrace.armInput(request: 988, item: 2)
        WorkspaceRevealTrace.firstInput(window: 2, number: 456, timestamp: 12, at: t + .seconds(2))
        let reveal = try XCTUnwrap(log.events("firstKey").last)
        XCTAssertEqual(reveal["request"], 988)
        XCTAssertEqual(reveal["item"], 2)
        XCTAssertNil(reveal["activation"])
    }

    @MainActor
    func testLifecycleHydrationRejectsPreviousTabAndDoesNotImplyContent() {
        var snapshot = AgentTranscriptUISnapshot.empty
        let tab = UUID()
        snapshot.currentTabID = tab
        snapshot.activeSessionLoadInProgressTabID = tab
        snapshot.isHydrated = true
        snapshot.presentation = .init(tabID: UUID())
        let stale = WorkspaceRevealTrace.Transcript(snapshot)
        XCTAssertEqual(stale.fields["hydrated"], 0)
        XCTAssertEqual(stale.fields["loading"], 1)
        snapshot.presentation = .init(tabID: tab)
        snapshot.activeSessionLoadInProgressTabID = nil
        let ready = WorkspaceRevealTrace.Transcript(snapshot)
        XCTAssertEqual(ready.fields, ["matched": 1, "hydrated": 1, "loading": 0, "content": 0])
        snapshot.presentationRevision += 1
        XCTAssertEqual(ready, WorkspaceRevealTrace.Transcript(snapshot))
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

    func testOnceKeepsTheCallTimeAndEmitsEachBoundaryOnceOffMain() {
        let recorder = Recorder(ticks: [2, 5, 9])
        StartupPhaseLog.installForTesting(.init(uptime: { recorder.uptime() }, processStartUptime: 0, emit: {
            XCTAssertFalse(Thread.isMainThread)
            recorder.emit($0)
        }))
        XCTAssertTrue(StartupPhaseLog.once(.bridgeSubscribe, .begin, window: 3))
        XCTAssertFalse(StartupPhaseLog.once(.bridgeSubscribe, .begin, window: 4))
        XCTAssertTrue(StartupPhaseLog.once(.bridgeSubscribe, .end, window: 3))
        XCTAssertTrue(StartupPhaseLog.once(.firstComposerAppear, window: 4))
        XCTAssertFalse(StartupPhaseLog.once(.firstComposerAppear, window: 3))
        StartupPhaseLog.drainOnceForTesting()
        XCTAssertEqual(recorder.emissions, [
            "phase=bridgeSubscribe boundary=begin window=3 elapsed_ms=2000",
            "phase=bridgeSubscribe boundary=end window=3 elapsed_ms=5000 span_ms=3000",
            "phase=firstComposerAppear boundary=event window=4 elapsed_ms=9000"
        ])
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

#if DEBUG
    final class WindowActivationBenchmarkSupportTests: XCTestCase {
        private let start = WindowActivationClock(uptime: 100_000_000, absolute: 50_000_000, continuous: 60_000_000, numer: 2, denom: 1)
        private let end = WindowActivationClock(uptime: 120_000_000, absolute: 60_000_000, continuous: 70_000_000, numer: 2, denom: 1)

        func testOrdinaryScaleAndCIRunsAreInertAndUnknownLabCellsFailClosed() throws {
            let key = "RPCE_RUN_SCALE_TESTS"
            for environment in [
                [:],
                [key: "1"],
                [key: "another"],
                [key: "window57-bare-reveal"],
                [key: "window57-eager", "CI": "true"],
                [key: "window57-fresh", "GITHUB_ACTIONS": "true"]
            ] {
                XCTAssertNil(try WindowActivationCell.admitted(environment))
            }
            for invalid in ["", "park-reveal", "floor-visited", "fresh-reveal-visited", "fresh-both-toolbar", "eager ", "preflight-fresh-both"] {
                XCTAssertThrowsError(try WindowActivationCell.admitted([key: "window57-" + invalid])) {
                    XCTAssertEqual($0 as? WindowActivationFailure, .cell)
                }
            }
            let fresh = try XCTUnwrap(WindowActivationCell.admitted([key: "window57-fresh-reveal-accessory"]))
            XCTAssertTrue(fresh.reveal)
            XCTAssertEqual(fresh.targetIndex, 1)
            XCTAssertEqual(fresh.deferredCount, 55)
            XCTAssertEqual(fresh.contrast, "accessory")
            XCTAssertEqual(try WindowActivationCell.admitted([key: "window57-fresh-visited-both"])?.deferredCount, 0)
            XCTAssertEqual(try WindowActivationCell.admitted([key: "window57-floor"])?.count, 1)
        }

        func testPreflightsUseThreeWindowsWithoutVisitingADeferredDetail() throws {
            for (arm, deferred) in [("preflight-eager", 0), ("preflight-fresh", 2)] {
                let cell = try XCTUnwrap(WindowActivationCell.admitted(["RPCE_RUN_SCALE_TESTS": "window57-" + arm]))
                XCTAssertTrue(cell.preflight)
                XCTAssertFalse(cell.visited || cell.reveal)
                XCTAssertEqual(cell.targetIndex, 0)
                XCTAssertEqual(cell.count, 3)
                XCTAssertEqual(cell.deferredCount, deferred)
            }
        }

        func testMachConversionPreservesPrecisionAndRejectsOverflowMixedClocksAndSleep() {
            let scale = WindowActivationClock(uptime: 1, absolute: 1, continuous: 1, numer: 125, denom: 3)
            XCTAssertEqual(scale.nanos(240_000_000_000_000_000), 10_000_000_000_000_000_000)
            XCTAssertNil(scale.nanos(.max))
            XCTAssertNil(WindowActivationClock(uptime: 1, absolute: 1, continuous: 1, numer: 1, denom: 0).nanos(1))
            XCTAssertTrue(start.agrees(with: end))
            XCTAssertFalse(end.agrees(with: start))
            XCTAssertFalse(start.agrees(with: .init(uptime: end.uptime, absolute: end.absolute, continuous: 72_000_000, numer: 2, denom: 1)))
            XCTAssertFalse(start.agrees(with: .init(uptime: end.uptime, absolute: end.absolute, continuous: end.continuous, numer: 1, denom: 1)))
            XCTAssertFalse(start.agrees(with: .init(uptime: end.uptime, absolute: 58_000_000, continuous: end.continuous, numer: 2, denom: 1)))
        }

        private var sample: WindowActivationSample {
            WindowActivationSample(activated: 103_000_000, waiting: 106_000_000, dispatched: 104_000_000, accepted: 105_000_000)
        }

        private func reply(glyph: UInt64? = 108_000_000, expose: UInt64? = nil) -> WindowActivationReply {
            WindowActivationReply(
                nonce: "private-nonce",
                phase: "go",
                start: 101_000_000,
                posted: 102_000_000,
                expose: expose,
                visible: 103_000_000,
                glyph: glyph,
                ok: true
            )
        }

        func testEarlyKeyPostCanSucceedButNestedActivationAndStaleOrMissingObservationsCannot() {
            XCTAssertNil(sample.validate(reply(), from: start, to: end))
            XCTAssertNil(sample.validate(reply(expose: 102_000_000), from: start, to: end))
            XCTAssertEqual(sample.validate(reply(expose: 103_000_001), from: start, to: end), .frame)
            var nested = sample
            nested.didActivate(at: 104_000_000)
            XCTAssertEqual(nested.activated, sample.activated)
            XCTAssertEqual(nested.validate(reply(), from: start, to: end), .activation)
            var invalid = sample
            invalid.waiting = nil
            XCTAssertEqual(invalid.validate(reply(), from: start, to: end), .activation)
            invalid = sample
            invalid.dispatched = 101_500_000
            XCTAssertEqual(invalid.validate(reply(), from: start, to: end), .input)
            invalid = sample
            invalid.accepted = nil
            XCTAssertEqual(invalid.validate(reply(), from: start, to: end), .input)
            for frame in [nil, 104_999_999, 120_000_001] as [UInt64?] {
                XCTAssertEqual(sample.validate(reply(glyph: frame), from: start, to: end), .frame)
            }
        }

        func testTrialRecordKeepsMissingFrameAndDisabledLayoutsNullAndRedactsHandshake() throws {
            let line = try sample.result(trial: 1, reply: reply(glyph: nil), from: start, to: end, layouts: nil)
            XCTAssertFalse(line.contains("private-nonce"))
            let data = Data(line.dropFirst("RPCE_WINDOW57 ".count).utf8)
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertTrue(result["glyph"] is NSNull)
            XCTAssertTrue(result["layouts"] is NSNull)
            XCTAssertEqual(result["failure"] as? Int, WindowActivationFailure.frame.rawValue)
            XCTAssertEqual(result["accepted"] as? Int, 105_000_000)
        }
    }
#endif
