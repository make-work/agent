import AppKit
import CoreFoundation
import Darwin
import Foundation

/// Process-local sequence, shared receipt for a batch, zero-based item within it.
/// Every named time is a cumulative offset from receipt (or the activation callback).
struct WorkspaceRevealTrace {
    enum Point: String {
        case willActivate, didActivate, activationBeforeWaiting
        case delegate, taskScheduled, taskEntry, itemStart, itemEnd, rejected
        case entry, queued, navigationStart, route, catalogReady, restoreStart, restoreEnd
        case resolveStart, resolveEnd, matchStart, matchEnd, savedLookup, savedLookupEnd
        case openStart, opened, ready, switchStart, switchEnd
        case tabStart, sessionStart, sessionEnd, stashStart, stashEnd, tabSwitch, tabApply, fastState, fileState, recount
        case hydrationStart, hydrationEnd, selectionStart, focusStart
        case hintApplied, hintFailed, stale, stopped, immediateDone, revealReturned, backgroundRestore
        case request, returned, nextQueue, revealBeforeWaiting
    }

    @MainActor private static var sequence = 0
    let receipt: DispatchTime
    private let initialCPU: UInt64
    private let event: Int
    private(set) var item = 0

    @MainActor init(receipt: DispatchTime = .now()) {
        initialCPU = Self.mainThreadCPU()
        Self.sequence &+= 1
        event = Self.sequence
        self.receipt = receipt
    }

    private static func mainThreadCPU() -> UInt64 {
        Thread.isMainThread ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
    }

    /// Includes unrelated main-thread work during suspensions. Zero indicates an unavailable clock.
    static func cpuMilliseconds(from start: UInt64, to end: UInt64) -> Int? {
        guard start > 0, end >= start else { return nil }
        return Int((end - start) / 1_000_000)
    }

    func milliseconds(_ time: DispatchTime) -> Int {
        let start = receipt.uptimeNanoseconds
        return Int((max(start, time.uptimeNanoseconds) - start) / 1_000_000)
    }

    @MainActor func markRequest(for target: WindowState, immediate: Bool, minimized: Bool) {
        let prompt = target.promptManager
        var fields = ["immediate": immediate ? 1 : 0, "minimized": minimized ? 1 : 0, "tabs": prompt.currentComposeTabs.count]
        let presentation = target.agentModeViewModel.activeTranscriptPresentation
        if let tab = prompt.activeComposeTabID, presentation.tabID == tab {
            fields["projected_rows"] = presentation.visibleRows.count
        }
        if StartupPhaseLog.tracesWindowLifecycle { Self.armInput(request: event, item: item) }
        mark(.request, window: target.windowID, fields: fields)
    }

    func mark(_ point: Point, at time: DispatchTime = .now(), window: Int? = nil, fields: [String: Int] = [:]) {
        let cpu = Self.mainThreadCPU()
        var values = fields
        values["main_thread_cpu_ms"] = Self.cpuMilliseconds(from: initialCPU, to: cpu)
        values["event"] = event
        values["item"] = item
        values[point.rawValue + "_ms"] = milliseconds(time)
        let tracing = StartupPhaseLog.tracesWindowLifecycle
        if tracing {
            values["uptime_ns"] = Int(time.uptimeNanoseconds)
            values["receipt_ns"] = Int(receipt.uptimeNanoseconds)
        }
        StartupPhaseLog.mark(.workspaceReveal, window: window, fields: values)
        if tracing, point == .willActivate || point == .didActivate || point == .activationBeforeWaiting {
            // AppDelegate and the main run-loop observer deliver these synchronously.
            MainActor.assumeIsolated { Self.activationBoundary(point, event: event) }
        }
    }

    mutating func advance() {
        item += 1
    }

    /// A one-shot run-loop boundary can include queued work and layout. It cannot prove a paint.
    @MainActor func beforeWaiting(_ point: Point) {
        let observer: CFRunLoopObserver? = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, Int.max) { _, _ in
            mark(point)
        }
        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}

// MARK: - Opt-in observation, independent of content lifetime policy

@MainActor
extension WorkspaceRevealTrace {
    enum Milestone: String {
        case present, reattach, settled, miniaturized, deminiaturized, becameKey, contentRequested
        case created, attached, detached, firstLayout, dismantled, layouts, transcript, firstKey
    }

    enum Column: Int { case sidebar = 1, detail = 2 }

    static func record(_ milestone: Milestone, window: Int?, fields: [String: Int], at time: DispatchTime = .now()) {
        guard StartupPhaseLog.tracesWindowLifecycle else { return }
        var values = fields
        values[milestone.rawValue] = 1
        values["uptime_ns"] = Int(time.uptimeNanoseconds)
        if values["activation"] == nil { values["activation"] = outerActivation }
        StartupPhaseLog.mark(.windowLifecycle, window: window, fields: values)
    }

    /// Distinguish a returning native scene (1) from app placement (2),
    /// an unclaimed launch (0), and explicit non-restore intents (3).
    static func nativeFields(_ state: WindowState) -> [String: Int] {
        let path = switch state.openIntent {
        case .nativeRestored: 1
        case .restore: 2
        case nil: 0
        default: 3
        }
        var fields = [
            "path": path, "pending": state.pendingRestorePlacement == nil ? 0 : 1,
            "bound": state.nsWindow == nil ? 0 : 1
        ]
        if case .settled = state.windowStatesManager?.restoreCoordinator.phase { fields["restore_settled"] = 1 }
        guard let window = state.nsWindow else { return fields }
        fields["native"] = window.windowNumber
        fields["mini"] = window.isMiniaturized ? 1 : 0
        fields["key"] = window.isKeyWindow ? 1 : 0
        fields["main"] = window.isMainWindow ? 1 : 0
        fields["visible"] = window.isVisible ? 1 : 0
        fields["onscreen"] = window.occlusionState.contains(.visible) ? 1 : 0
        let group = window.tabGroup
        fields["group"] = group == nil ? 0 : 1
        fields["members"] = group?.windows.count ?? 0
        fields["overview"] = group?.isOverviewVisible == true ? 1 : 0
        if let selected = group?.selectedWindow {
            fields["selected"] = selected === window ? 1 : 0
            fields["selected_mini"] = selected.isMiniaturized ? 1 : 0
        }
        return fields
    }

    struct Transcript: Equatable {
        private let tab: UUID?
        private let matched: Bool
        private let loading: Bool
        private let hydrated: Bool
        private let content: Bool

        @MainActor init(_ snapshot: AgentTranscriptUISnapshot) {
            let current = snapshot.currentTabID
            tab = current
            matched = current != nil && snapshot.presentation.tabID == current
            loading = current != nil && snapshot.activeSessionLoadInProgressTabID == current
            hydrated = matched && snapshot.isHydrated
            content = matched && snapshot.panePresentation == .transcript && !snapshot.presentation.visibleRows.isEmpty
        }

        var fields: [String: Int] {
            [
                "matched": matched ? 1 : 0, "loading": loading ? 1 : 0,
                "hydrated": hydrated ? 1 : 0, "content": content ? 1 : 0
            ]
        }
    }

    private struct LayoutKey: Hashable {
        let window: Int
        let column: Column
    }

    private struct LayoutCount {
        let first: UInt64
        var last: UInt64
        var count: Int
    }

    // Count only between the callbacks, not through the next activation. A nested
    // callback must neither reset the outer counts nor close them on its own wait.
    private static var outerActivation: Int?
    private static var counts: [LayoutKey: LayoutCount] = [:]

    private static func activationBoundary(_ point: Point, event: Int) {
        if point != .activationBeforeWaiting {
            guard outerActivation == nil else { return }
            outerActivation = event
            // A URL can arm the first key just before activating the app. Only
            // discard a join that already belonged to a previous activation.
            if pendingInput?["activation"] != nil { pendingInput = nil }
            armInput()
            pendingInput?["activation"] = event
            return
        }
        guard outerActivation == event else { return }
        outerActivation = nil
        let finished = counts
        counts = [:]
        for (key, sample) in finished {
            record(.layouts, window: key.window, fields: [
                "activation": event, "column": key.column.rawValue, "count": sample.count,
                "first_ns": Int(sample.first), "last_ns": Int(sample.last)
            ])
        }
    }

    static func layout(window: Int, column: Column, at time: DispatchTime = .now()) {
        guard outerActivation != nil else { return }
        let key = LayoutKey(window: window, column: column)
        let now = time.uptimeNanoseconds
        if counts[key] == nil {
            counts[key] = LayoutCount(first: now, last: now, count: 1)
        } else {
            counts[key]?.count += 1
            counts[key]?.last = now
        }
    }

    // The local monitor witnesses dispatch, not editor acceptance. Join the external
    // request and first correct recorded frame by uptime and native window number.
    // Keep the arm across beforeWaiting: the fixture key may arrive after that edge.
    private static var inputMonitor: Any?
    private static var pendingInput: [String: Int]?

    #if DEBUG
        static func resetLifecycleForTesting() {
            outerActivation = nil
            counts = [:]
            pendingInput = nil
            if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
            inputMonitor = nil
        }
    #endif

    static func armInput(request: Int? = nil, item: Int = 0) {
        guard StartupPhaseLog.tracesWindowLifecycle else { return }
        if let request {
            pendingInput = ["request": request, "item": item]
            pendingInput?["activation"] = outerActivation
        } else if pendingInput == nil {
            pendingInput = [:]
        }
        guard inputMonitor == nil, !AppLaunchConfiguration.isUnitTestProcess else { return }
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                let time = DispatchTime.now()
                let state = (event.window?.delegate as? InterceptingWindowDelegateProxy)?.windowState
                firstInput(window: state?.windowID, number: event.windowNumber, timestamp: event.timestamp, at: time)
            }
            return event
        }
    }

    static func firstInput(window: Int?, number: Int, timestamp: TimeInterval, at time: DispatchTime) {
        guard var fields = pendingInput else { return }
        pendingInput = nil
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        fields["native"] = number
        fields["input_ns"] = Int(timestamp * 1_000_000_000)
        record(.firstKey, window: window, fields: fields, at: time)
    }
}
