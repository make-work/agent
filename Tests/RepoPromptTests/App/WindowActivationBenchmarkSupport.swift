#if DEBUG
    import AppKit
    import Darwin
    import Foundation

    enum WindowActivationFailure: Int, Error {
        case cell = 1, lab, isolation, driver, timeout, clock, activation, input, frame, topology
        case placement, sidebar, detail, chrome, windowMapping, draft
    }

    struct WindowActivationCell {
        let arm: String
        let contrast: String?
        var preflight: Bool {
            arm.hasPrefix("preflight-")
        }

        var count: Int {
            preflight ? 3 : (arm == "floor" ? 1 : 57)
        }

        var fresh: Bool {
            arm.hasPrefix("fresh") || arm == "preflight-fresh"
        }

        var visited: Bool {
            arm.hasSuffix("-visited")
        }

        var reveal: Bool {
            arm.hasSuffix("-reveal")
        }

        var targetIndex: Int {
            reveal ? 1 : 0
        }

        var deferredCount: Int {
            fresh && !visited ? count - 1 - targetIndex : 0
        }

        static func admitted(_ environment: [String: String]) throws -> Self? {
            let prefix = "window57-"
            guard environment["CI"] == nil, environment["GITHUB_ACTIONS"] == nil,
                  let value = environment["RPCE_RUN_SCALE_TESTS"], value.hasPrefix(prefix) else { return nil }
            var arm = String(value.dropFirst(prefix.count))
            if arm == "bare-reveal" { return nil } // Exclusively the standalone AppKit target.
            if ["preflight-eager", "preflight-fresh"].contains(arm) { return Self(arm: arm, contrast: nil) }
            let contrast = ["toolbar", "accessory", "both", "probes-off"].first { arm.hasSuffix("-" + $0) }
            if let contrast { arm.removeLast(contrast.count + 1) }
            guard ["floor", "eager", "fresh", "eager-visited", "fresh-visited", "eager-reveal", "fresh-reveal"].contains(arm)
            else { throw WindowActivationFailure.cell }
            return Self(arm: arm, contrast: contrast)
        }

        /// Outside the checkout, provisioned only on the dedicated interactive lab account.
        static func requireLab() throws {
            let path = "/private/etc/rpce-window-activation-lab"
            var machine = UUID().uuid
            var wait = timespec(tv_sec: 1, tv_nsec: 0)
            var info = stat()
            guard getuid() != 0, getuid() == geteuid(), lstat(path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_uid == 0, info.st_mode & 0o022 == 0,
                  info.st_size <= 64, access(path, W_OK) != 0,
                  withUnsafeMutableBytes(of: &machine, { gethostuuid($0.bindMemory(to: UInt8.self).baseAddress, &wait) }) == 0,
                  try Data(contentsOf: URL(fileURLWithPath: path)) == Data("\(getuid()) \(UUID(uuid: machine))\n".utf8)
            else { throw WindowActivationFailure.lab }
        }

        static func requirePrivateRoot(_ sandbox: URL, temporary: URL, profile: URL) throws {
            let parent = sandbox.deletingLastPathComponent()
            var info = stat()
            guard parent.lastPathComponent.hasPrefix("rpce-local-tests-"),
                  lstat(parent.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700,
                  temporary.resolvingSymlinksInPath().path == sandbox.appendingPathComponent("tmp").path,
                  profile.standardizedFileURL.pathComponents.starts(with: sandbox.appendingPathComponent("home").pathComponents),
                  lstat(profile.path, &info) != 0, errno == ENOENT else { throw WindowActivationFailure.isolation }
        }
    }

    struct WindowActivationClock {
        let uptime: UInt64
        let absolute: UInt64
        let continuous: UInt64
        let numer: UInt64
        let denom: UInt64

        static func read() -> Self {
            var scale = mach_timebase_info_data_t()
            mach_timebase_info(&scale)
            return Self(
                uptime: clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
                absolute: mach_absolute_time(),
                continuous: mach_continuous_time(),
                numer: UInt64(scale.numer),
                denom: UInt64(scale.denom)
            )
        }

        func nanos(_ ticks: UInt64) -> UInt64? {
            let product = ticks.multipliedFullWidth(by: numer)
            guard numer > 0, product.high < denom else { return nil }
            return denom.dividingFullWidth(product).quotient
        }

        func agrees(with end: Self) -> Bool {
            guard numer == end.numer, denom == end.denom, uptime < end.uptime, continuous <= end.continuous,
                  let startTime = nanos(absolute), let endTime = nanos(end.absolute), startTime < endTime,
                  let elapsed = nanos(end.continuous - continuous) else { return false }
            func close(_ a: UInt64, _ b: UInt64) -> Bool {
                max(a, b) - min(a, b) < 2_000_000
            }
            return close(startTime, uptime) && close(endTime, end.uptime) && close(elapsed, end.uptime - uptime)
        }
    }

    struct WindowActivationReply: Decodable {
        let nonce: String
        let phase: String
        let start: UInt64?
        let posted: UInt64?
        let expose: UInt64?
        let visible: UInt64?
        let glyph: UInt64?
        let ok: Bool?
    }

    struct WindowActivationSample {
        var activated: UInt64?
        var waiting: UInt64?
        var dispatched: UInt64?
        var accepted: UInt64?
        var failure: WindowActivationFailure?

        mutating func didActivate(at time: UInt64) {
            guard activated == nil else {
                failure = .activation
                return
            }
            activated = time
        }

        func result(
            trial: Int,
            reply: WindowActivationReply,
            from first: WindowActivationClock,
            to last: WindowActivationClock,
            layouts: [Int]?
        ) throws -> String {
            let times = [
                "t0": reply.start,
                "tk": reply.posted,
                "td": activated,
                "tw": waiting,
                "dispatch": dispatched,
                "accepted": accepted,
                "expose": reply.expose,
                "visible": reply.visible,
                "glyph": reply.glyph
            ]
            var row: [String: Any] = times.mapValues { ($0 as Any?) ?? NSNull() }
            row["pid"] = getpid()
            row["trial"] = trial
            row["failure"] = validate(reply, from: first, to: last)?.rawValue ?? 0
            row["clock"] = [
                first.numer,
                first.denom,
                first.uptime,
                first.absolute,
                first.continuous,
                last.uptime,
                last.absolute,
                last.continuous
            ]
            row["layouts"] = (layouts as Any?) ?? NSNull()
            return try "RPCE_WINDOW57 " + String(decoding: JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        }

        func validate(_ reply: WindowActivationReply, from first: WindowActivationClock, to last: WindowActivationClock) -> WindowActivationFailure? {
            if let failure { return failure }
            guard first.agrees(with: last), let start = reply.start, start >= first.uptime, start <= last.uptime else { return .clock }
            guard let activated, let waiting, start <= activated, activated <= waiting, waiting <= last.uptime else { return .activation }
            guard let posted = reply.posted, let dispatched, let accepted,
                  start <= posted, posted <= dispatched, dispatched <= accepted, accepted <= last.uptime else { return .input }
            guard reply.ok == true, let visible = reply.visible, let glyph = reply.glyph,
                  start <= visible, visible <= glyph, accepted <= glyph, glyph <= last.uptime else { return .frame }
            if let expose = reply.expose, !(start ... visible).contains(expose) { return .frame }
            return nil
        }
    }

    @MainActor
    final class WindowActivationDriver {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private let nonce = UUID().uuidString
        private let exited = DispatchSemaphore(value: 0)
        private static let executable = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/window-activation-lab/driver")

        init(preflight: Bool = false) throws {
            guard try WindowActivationCell.admitted(ProcessInfo.processInfo.environment) != nil else { throw WindowActivationFailure.cell }
            try WindowActivationCell.requireLab()
            process.executableURL = Self.executable
            process.arguments = preflight ? ["--preflight"] : []
            process.environment = ProcessInfo.processInfo.environment.filter {
                ["HOME", "CFFIXED_USER_HOME", "TMPDIR", "RPCE_RUN_SCALE_TESTS", "CI", "GITHUB_ACTIONS"].contains($0.key)
            }
            process.standardInput = input
            process.standardOutput = output
            process.terminationHandler = { [exited] _ in exited.signal() }
            try process.run()
            if preflight {
                try stop()
            } else {
                let fd = output.fileHandleForReading.fileDescriptor
                guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                      fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0
                else {
                    try stop()
                    throw WindowActivationFailure.driver
                }
            }
        }

        func stop() throws {
            input.fileHandleForWriting.closeFile()
            guard exited.wait(timeout: .now() + 3) == .success else {
                if process.isRunning { process.terminate() }
                _ = exited.wait(timeout: .now() + 1)
                throw WindowActivationFailure.timeout
            }
            guard process.terminationStatus == 0 else { throw WindowActivationFailure.driver }
        }

        func exchange(
            _ phase: String,
            since: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
            values: [String: Int] = [:]
        ) async throws -> WindowActivationReply {
            if phase == "cover", let app = NSRunningApplication(processIdentifier: process.processIdentifier) {
                NSApp.yieldActivation(to: app)
            }
            var row: [String: Any] = values
            row["phase"] = phase
            row["nonce"] = nonce
            row["pid"] = getpid()
            row["time"] = since
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: row) + Data([10]))
            var bytes = Data()
            var chunk = [UInt8](repeating: 0, count: 1024)
            let deadline = DispatchTime.now() + 12
            while DispatchTime.now() < deadline {
                try Task.checkCancellation()
                let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &chunk, chunk.count)
                if count > 0 {
                    bytes.append(contentsOf: chunk.prefix(count))
                    guard bytes.count <= 1024 else { throw WindowActivationFailure.driver }
                    if bytes.last == 10 {
                        let reply = try JSONDecoder().decode(WindowActivationReply.self, from: bytes)
                        guard reply.phase == phase, reply.nonce == nonce else { throw WindowActivationFailure.driver }
                        return reply
                    }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    throw WindowActivationFailure.driver
                }
                Self.pumpEvents()
                await Task.yield()
            }
            throw WindowActivationFailure.timeout
        }

        static func wait(failure: WindowActivationFailure = .timeout, until ready: () -> Bool) async throws {
            let deadline = DispatchTime.now() + 10
            while !ready() {
                try Task.checkCancellation()
                guard DispatchTime.now() < deadline else { throw failure }
                pumpEvents()
                await Task.yield()
            }
        }

        /// XCTest does not run NSApplication.run(). Dispatch native events, including
        /// the posted key, without manufacturing application or window notifications.
        private static func pumpEvents() {
            if let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.002), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }
#endif
