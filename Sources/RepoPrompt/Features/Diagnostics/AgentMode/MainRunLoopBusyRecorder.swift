#if DEBUG
    import CoreFoundation
    import Dispatch

    /// Measures how long the main run loop stays busy between waking up and going back to sleep.
    ///
    /// Off until `start()`. Keeps a fixed histogram, never individual samples.
    @MainActor
    final class MainRunLoopBusyRecorder {
        /// Exclusive upper bounds; one more bucket holds everything longer.
        private static let bucketUpperBoundsMS: [Double] = [1, 4, 8.3, 16.7, 33.3, 50, 100, 250, 1000]

        private var observers: [CFRunLoopObserver] = []
        private var bucketCounts = [Int](repeating: 0, count: bucketUpperBoundsMS.count + 1)
        private var busyMS = 0.0
        private var longestMS = 0.0
        private var startedAt = DispatchTime.now()
        private var stoppedAt: DispatchTime?
        private var wokeAt: DispatchTime?

        func start() {
            stop()
            bucketCounts = [Int](repeating: 0, count: bucketCounts.count)
            busyMS = 0
            longestMS = 0
            startedAt = .now()
            stoppedAt = nil
            // First to run after waking and last before sleeping, so other observers count as
            // busy time. Core Animation commits in a `beforeWaiting` observer.
            observers = [
                observe(.afterWaiting, order: .min) { $0.wokeAt = .now() },
                observe(.beforeWaiting, order: .max) { $0.finishInterval() }
            ]
        }

        func stop() {
            guard !observers.isEmpty else { return }
            observers.forEach { CFRunLoopObserverInvalidate($0) }
            observers = []
            wokeAt = nil
            stoppedAt = .now()
        }

        func snapshot() -> [String: Any] {
            [
                "recording": !observers.isEmpty,
                "observed_ms": Self.milliseconds(from: startedAt, to: stoppedAt ?? .now()),
                "busy_ms": busyMS,
                "longest_ms": longestMS,
                "intervals": bucketCounts.reduce(0, +),
                "stalls_16_7ms": count(atLeast: 16.7),
                "stalls_50ms": count(atLeast: 50),
                "stalls_100ms": count(atLeast: 100),
                "bucket_upper_bounds_ms": Self.bucketUpperBoundsMS,
                "bucket_counts": bucketCounts
            ]
        }

        private func observe(
            _ activity: CFRunLoopActivity,
            order: CFIndex,
            _ body: @escaping @MainActor (MainRunLoopBusyRecorder) -> Void
        ) -> CFRunLoopObserver {
            let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    body(self)
                }
            }!
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            return observer
        }

        private func finishInterval() {
            guard let wokeAt else { return }
            self.wokeAt = nil
            let elapsed = Self.milliseconds(from: wokeAt, to: .now())
            busyMS += elapsed
            longestMS = max(longestMS, elapsed)
            bucketCounts[Self.bucketUpperBoundsMS.firstIndex { elapsed < $0 } ?? Self.bucketUpperBoundsMS.count] += 1
        }

        /// `bound` must be one of `bucketUpperBoundsMS`.
        private func count(atLeast bound: Double) -> Int {
            zip(Self.bucketUpperBoundsMS, bucketCounts.dropFirst()).reduce(0) { $1.0 >= bound ? $0 + $1.1 : $0 }
        }

        private static func milliseconds(from start: DispatchTime, to end: DispatchTime) -> Double {
            Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        }
    }
#endif
