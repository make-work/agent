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
        mark(.request, window: target.windowID, fields: fields)
    }

    func mark(_ point: Point, at time: DispatchTime = .now(), window: Int? = nil, fields: [String: Int] = [:]) {
        let cpu = Self.mainThreadCPU()
        var values = fields
        values["main_thread_cpu_ms"] = Self.cpuMilliseconds(from: initialCPU, to: cpu)
        values["event"] = event
        values["item"] = item
        values[point.rawValue + "_ms"] = milliseconds(time)
        StartupPhaseLog.mark(.workspaceReveal, window: window, fields: values)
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
