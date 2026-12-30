import Darwin
import Foundation
@testable import RepoPromptProcess
import XCTest

/// Which running processes stop a profile from being copied.
final class RunningProductScanTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/Users/someone/Library/Application Support/RepoPrompt CE", isDirectory: true)

    private func process(
        _ pid: Int32, _ path: String?, writable: [String] = [], hidden: Int = 0
    ) -> RunningProductScan.Process {
        .init(pid: pid, startedAt: 1, executable: path.map { .file($0) } ?? .unidentified, files: .visible(writable: writable, hidden: hidden))
    }

    /// A process whose program file is gone.
    private func replaced(
        _ pid: Int32, _ launchPath: String, names: [String], writable: [String] = [], hidden: Int = 0
    ) -> RunningProductScan.Process {
        .init(pid: pid, startedAt: 1, executable: .replaced(launchPath: launchPath, names: names), files: .visible(writable: writable, hidden: hidden))
    }

    private func reasons(
        _ processes: [RunningProductScan.Process], applications: [RunningProductScan.Application] = []
    ) -> [Int32: RunningProductScan.Finding.Reason] {
        Dictionary(uniqueKeysWithValues: RunningProductScan.findings(
            processes: processes, applications: applications, roots: [root], excluding: 1
        ).map { ($0.pid, $0.reason) })
    }

    func testEveryProductBuildAndHelperStopsTheCopy() {
        let paths = [
            "/Applications/RepoPrompt CE.app/Contents/MacOS/RepoPrompt",
            "/tmp/Build/RepoPrompt.app/Contents/MacOS/RepoPromptDebug",
            "/Applications/Minibrain Agent.app/Contents/MacOS/MinibrainAgent",
            "/Applications/Minibrain Agent.app/Contents/MacOS/minibrain-agent-mcp",
            "/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp",
            "/usr/local/bin/rpce-cli",
            "/Users/someone/RepoPrompt/repoprompt_ce_cli",
            "/Users/someone/RepoPrompt/repoprompt_ce_cli_debug",
            "/Users/someone/.minibrain/bin/minibrain-agent"
        ]
        let found = reasons(paths.enumerated().map { process(Int32($0.offset + 2), $0.element) })
        XCTAssertEqual(found.count, paths.count)
        XCTAssertTrue(found.values.allSatisfy { $0 == .product })
    }

    func testAppKitEvidenceCountsWhenTheProcessListMissesTheApp() {
        for identifier in ["com.repoprompt.ce", "com.pvncher.repoprompt.ce", "com.repoprompt.ce.debug", "dev.minibrain.agent"] {
            let finding = RunningProductScan.findings(
                processes: [], applications: [.init(pid: 7, bundleIdentifier: identifier, bundlePath: "/Applications/Renamed.app")],
                roots: [root], excluding: 1
            )
            XCTAssertEqual(finding, [.init(pid: 7, path: "/Applications/Renamed.app", reason: .product)])
        }
        XCTAssertTrue(reasons([], applications: [.init(pid: 7, bundleIdentifier: "com.apple.finder", bundlePath: nil)]).isEmpty)
    }

    func testOnlyWritersInsideTheSourceStopTheCopy() {
        let inside = root.path + "/Workspaces/a.json"
        XCTAssertEqual(reasons([
            process(2, "/opt/custom-writer", writable: ["/dev/null", inside]),
            process(3, "/opt/other", writable: [root.path + " Backup/a.json", "/Users/someone/notes.txt"]),
            process(4, "/usr/bin/python3", writable: [inside])
        ]), [2: .writing(inside), 4: .writing(inside)])
    }

    func testMissingEvidenceStopsTheCopyExceptForSystemAgents() {
        let denied = { RunningProductScan.Process(pid: $0, startedAt: 1, executable: .file($1), files: .denied) }
        XCTAssertEqual(reasons([
            process(2, nil), process(3, "/opt/tool", hidden: 1), denied(4, "/opt/tool"),
            process(5, "/System/Library/PrivateFrameworks/X/agent", hidden: 4), process(6, "/usr/libexec/routined", hidden: 1), denied(7, "/usr/libexec/routined"),
            denied(8, "/bin/zsh"), denied(9, "/usr/bin/python3"), process(10, "/bin/bash", hidden: 1), process(11, "/usr/bin/vim", hidden: 1),
            process(12, "/bin/zsh"), process(13, "/usr/sbin/cfprefsd", hidden: 1),
            process(14, "/System/Applications/TextEdit.app/Contents/MacOS/TextEdit", hidden: 1),
            process(15, "/System/Volumes/Data/Users/someone/tool", hidden: 1), process(16, "/System/Library/CoreServices/Finder", hidden: 1)
        ]), [
            2: .unidentified, 3: .hidesFiles, 4: .hidesFiles, 7: .hidesFiles, 8: .hidesFiles, 9: .hidesFiles, 10: .hidesFiles, 11: .hidesFiles,
            13: .hidesFiles, 14: .hidesFiles, 15: .hidesFiles, 16: .hidesFiles
        ])
    }

    /// Being part of the system excuses files that cannot be examined, not one that is known to be written.
    func testWritableFileWithoutANameStopsTheCopyWhateverHasItOpen() {
        let paths = [
            "/opt/tool", "/usr/libexec/routined", "/usr/sbin/cfprefsd", "/System/Library/PrivateFrameworks/X.framework/agent",
            "/System/Applications/TextEdit.app/Contents/MacOS/TextEdit", "/System/Volumes/Data/Users/someone/tool"
        ]
        let found = reasons(paths.enumerated().map { process(Int32($0.offset + 2), $0.element, writable: ["/tmp/x", ""]) })
        XCTAssertEqual(found.count, paths.count)
        XCTAssertTrue(found.values.allSatisfy { $0 == .hidesFiles })
        XCTAssertEqual(reasons([process(2, "/opt/tool", writable: ["", root.path + "/x"])]), [2: .writing(root.path + "/x")])
        XCTAssertFalse(RunningProductScan.Process.Files.visible(writable: [""], hidden: 0).isComplete)
    }

    /// An update replaces the file of a program that keeps running. That alone is no reason to stop.
    func testReplacedProgramIsJudgedByItsNamesAndFiles() {
        let inside = root.path + "/Workspaces/a.json"
        let host = "/Applications/Other.app/Contents/Helpers/chrome-native-host"
        let names = ["chrome-native-host", "chrome-native-h"]
        XCTAssertEqual(reasons([
            replaced(2, host, names: names),
            replaced(3, host, names: names, writable: ["/dev/null", "/tmp/log"]),
            replaced(4, "/Users/someone/.local/bin/claude", names: ["2.1.354"]),
            replaced(5, host, names: names, hidden: 1),
            replaced(6, host, names: names, writable: [""]),
            replaced(7, host, names: names, writable: [inside]),
            .init(pid: 8, startedAt: 1, executable: .replaced(launchPath: host, names: names), files: .denied),
            // The excuse for system agents is for programs that can still be seen where they belong.
            replaced(9, "/usr/libexec/routined", names: ["routined"], hidden: 1)
        ]), [5: .hidesFiles, 6: .hidesFiles, 7: .writing(inside), 8: .hidesFiles, 9: .hidesFiles])
    }

    /// Either the link that was started or the file behind it can give a helper away.
    func testReplacedProductStopsTheCopyUnderAnyOfItsNames() {
        let found = reasons([
            replaced(2, "/Users/someone/RepoPrompt/repoprompt_ce_cli", names: ["repoprompt-mcp"]),
            replaced(3, "/Users/someone/RepoPrompt/repoprompt_ce_cli", names: ["renamed"]),
            replaced(4, "/usr/local/bin/tool", names: ["repoprompt-mcp"]),
            replaced(5, "/Applications/RepoPrompt CE.app/Contents/MacOS/RepoPrompt", names: ["RepoPrompt"]),
            replaced(6, "/Applications/Minibrain Agent.app/Contents/MacOS/MinibrainAgent", names: ["MinibrainAgent"])
        ])
        XCTAssertEqual(found, [2: .product, 3: .product, 4: .product, 5: .product, 6: .product])
    }

    func testAProgramIsOnlyIdentifiedByCompleteAndUnchangedEvidence() {
        typealias Identity = RunningProductScan.Identity
        let process = Identity.running(since: 1, names: ["host"])
        func executable(
            _ path: String? = nil, code: Int32 = ENOENT, launchPath: String? = "/opt/host", first: Identity? = nil, last: Identity? = nil
        ) -> RunningProductScan.Process.Executable {
            RunningProductScan.executable(path: path, code: code, launchPath: launchPath, first: first ?? process, last: last ?? process)
        }
        XCTAssertEqual(executable(), .replaced(launchPath: "/opt/host", names: ["host"]))
        XCTAssertEqual(executable("/opt/host", code: 0), .file("/opt/host"))
        for code in [EPERM, EACCES, ESRCH, EINVAL, ENOMEM, 0] {
            XCTAssertEqual(executable(code: code), .unidentified, "\(code)")
        }
        XCTAssertEqual(executable(launchPath: nil), .unidentified)
        let nameless = Identity.running(since: 1, names: [])
        XCTAssertEqual(executable(first: nameless, last: nameless), .unidentified)
        for other in [Identity.running(since: 2, names: ["host"]), .running(since: 1, names: ["other"])] {
            XCTAssertEqual(executable(last: other), .unidentified, "Another process or program")
            XCTAssertEqual(executable("/opt/host", code: 0, last: other), .unidentified)
        }
        XCTAssertEqual(executable(last: .refused), .unidentified)
        XCTAssertEqual(executable(first: .refused, last: .refused), .unidentified)
        XCTAssertEqual(reasons([self.process(2, nil)]), [2: .unidentified], "Nothing about its files is claimed")
    }

    func testLaunchPathIsReadBeforeTheArguments() {
        func path(_ text: String) -> String? {
            RunningProductScan.launchPath(in: ([2, 0, 0, 0] + Array(text.utf8))[...])
        }
        XCTAssertEqual(path("/opt/ChatGPT for Chrome\0\0\0\0/opt/repoprompt-mcp\0--x\0"), "/opt/ChatGPT for Chrome")
        XCTAssertNil(path("\0/opt/tool\0"), "Erased")
        XCTAssertNil(path("/opt/to"), "Cut off")
        XCTAssertNil(path(""))
        XCTAssertNil(RunningProductScan.launchPath(in: [2, 0]))
        XCTAssertNil(RunningProductScan.launchPath(in: [2, 0, 0, 0, 0xFF, 0]))
    }

    func testARunningProgramIsStillIdentifiedAfterItsFileIsRemoved() throws {
        let directory = try makeTestDirectory()
        let source = directory.appendingPathComponent("stop.c")
        try Data("#include <signal.h>\nint main(void) { for (;;) raise(SIGSTOP); }\n".utf8).write(to: source)
        // macOS does not run copies of its own programs.
        let program = directory.appendingPathComponent("program")
        let compiler = try Foundation.Process.run(URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: ["clang", source.path, "-o", program.path])
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        for (name, reason) in [("unrelated-tool", nil), ("repoprompt-mcp", .product)] as [(String, RunningProductScan.Finding.Reason?)] {
            let (file, link) = (directory.appendingPathComponent(name), directory.appendingPathComponent("link"))
            try FileManager.default.copyItem(at: program, to: file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            // Started completely once it stops, so that nothing needs the file any more.
            let child = try StoppedChild(running: link.path)
            defer { child.end() }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.removeItem(at: link)

            let process = try XCTUnwrap(RunningProductScan.observe(pid: child.pid))
            guard case let .replaced(launchPath, names) = process.executable else { return XCTFail("\(process.executable)") }
            XCTAssertEqual(launchPath, link.path)
            XCTAssertTrue(names.contains(name), "\(names)")
            XCTAssertEqual(process.files, .visible(writable: [], hidden: 0), "Nothing is inherited from this process")
            let found = RunningProductScan.findings(processes: [process], applications: [], roots: [root])
            XCTAssertEqual(found.first?.reason, reason)
        }
    }

    /// A PID of zero or less stands for whole groups, and one that was reaped may already be somebody else's.
    func testOnlyAnOwnedChildIsEverWaitedForOrSignalled() throws {
        let stopped: Int32 = SIGSTOP << 8 | 0x7F
        var answers: [(pid: pid_t, status: Int32, code: Int32)] = []
        var waited: [pid_t] = [], killed: [pid_t] = []
        func start(_ code: Int32 = 0, _ pid: pid_t = 42, _ next: [(pid: pid_t, status: Int32, code: Int32)] = []) throws -> StoppedChild {
            (answers, waited, killed) = (next, [], [])
            return try StoppedChild(running: "/opt/tool", system: .init(
                spawn: { _ in (code, pid) },
                wait: { pid, _ in
                    waited.append(pid)
                    return answers.isEmpty ? (-1, 0, ECHILD) : answers.removeFirst()
                },
                kill: { killed.append($0) }
            ))
        }

        for (code, pid) in [(ENOENT, 0), (ENOENT, 42), (0, 0), (0, -1)] as [(Int32, pid_t)] {
            XCTAssertThrowsError(try start(code, pid)) { XCTAssertEqual($0 as? StoppedChild.Failure, .notStarted(code)) }
            XCTAssertEqual(waited, [])
            XCTAssertEqual(killed, [])
        }
        for status in [0, 1 << 8, SIGKILL] {
            XCTAssertThrowsError(try start(0, 42, [(42, status, 0)])) { XCTAssertEqual($0 as? StoppedChild.Failure, .ended(status)) }
            XCTAssertEqual(waited, [42], "Reaped by the first wait")
            XCTAssertEqual(killed, [])
        }
        XCTAssertThrowsError(try start(0, 42, [(-1, 0, ECHILD)])) { XCTAssertEqual($0 as? StoppedChild.Failure, .notWaitable(ECHILD)) }
        XCTAssertEqual(killed, [], "No longer a child of this process")
        XCTAssertThrowsError(try start(0, 42, [(-1, 0, EINVAL), (42, SIGKILL, 0)])) {
            XCTAssertEqual($0 as? StoppedChild.Failure, .notWaitable(EINVAL))
        }
        XCTAssertEqual(killed, [42], "Still running")

        let child = try start(0, 42, [(-1, 0, EINTR), (-1, 0, EINTR), (42, stopped, 0), (-1, 0, EINTR), (42, SIGKILL, 0)])
        XCTAssertEqual(waited, [42, 42, 42])
        XCTAssertEqual(killed, [])
        child.end()
        child.end()
        XCTAssertEqual(waited, [42, 42, 42, 42, 42])
        XCTAssertEqual(killed, [42])
    }

    /// Only the error that means "no longer there" proves it. Everything else hides something.
    func testOnlyAProvenAbsenceCountsAsGone() {
        typealias Answer = RunningProductScan.Answer
        XCTAssertEqual(Answer(bytes: 8, expecting: 8, code: 0, gone: ESRCH), .known)
        XCTAssertEqual(Answer(bytes: 0, code: 0, gone: ESRCH), .known, "No open files")
        XCTAssertEqual(Answer(bytes: 0, expecting: 8, code: ESRCH, gone: ESRCH), .gone)
        XCTAssertEqual(Answer(bytes: 0, expecting: 8, code: EBADF, gone: EBADF), .gone)
        for code in [EPERM, EACCES, EINVAL, ENOMEM, 0] {
            XCTAssertEqual(Answer(bytes: 0, expecting: 8, code: code, gone: ESRCH), .refused, "\(code)")
        }
        XCTAssertEqual(Answer(bytes: 4, expecting: 8, code: 0, gone: ESRCH), .refused, "A partial answer")
        XCTAssertEqual(Answer(bytes: 0, expecting: 8, code: ESRCH, gone: EBADF), .refused)
    }

    /// Programs that outlive their terminal window keep such descriptors.
    func testRevokedTerminalHidesNothing() throws {
        let terminal = posix_openpt(O_RDWR | O_NOCTTY)
        defer { close(terminal) }
        XCTAssertEqual(grantpt(terminal), 0)
        XCTAssertEqual(unlockpt(terminal), 0)
        let name = try String(cString: XCTUnwrap(ptsname(terminal)))
        let descriptor = open(name, O_RDWR | O_NOCTTY)
        defer { close(descriptor) }
        func files() throws -> RunningProductScan.Process.Files {
            try XCTUnwrap(RunningProductScan.observe(pid: getpid())).files
        }
        guard case let .visible(before, hidden) = try files() else { return XCTFail("Denied") }
        XCTAssertTrue(before.contains(name))
        XCTAssertEqual(revoke(name), 0)
        guard case let .visible(after, stillHidden) = try files() else { return XCTFail("Denied") }
        XCTAssertFalse(after.contains(name))
        XCTAssertEqual(stillHidden, hidden)
    }

    func testAnExitedProcessIsNotAnObstacleEvenBeforeItsParentNotices() {
        var pid = pid_t()
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("true"), nil]
        defer { free(arguments[0]) }
        XCTAssertEqual(posix_spawn(&pid, "/usr/bin/true", nil, nil, &arguments, nil), 0)
        defer { waitpid(pid, nil, 0) }
        var info = siginfo_t()
        XCTAssertEqual(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT), 0)
        XCTAssertNil(RunningProductScan.observe(pid: pid))
    }

    func testThisProcessIsNeverItsOwnObstacle() {
        XCTAssertTrue(reasons(
            [process(1, "/Applications/Minibrain Agent.app/Contents/MacOS/MinibrainAgent")],
            applications: [.init(pid: 1, bundleIdentifier: "dev.minibrain.agent", bundlePath: nil)]
        ).isEmpty)
    }

    func testObservationSeesAWritableDescriptorAndNotAReadableOne() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mba-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["read", "write"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let reading = try FileHandle(forReadingFrom: directory.appendingPathComponent("read"))
        let writing = try FileHandle(forWritingTo: directory.appendingPathComponent("write"))
        defer { try? reading.close()
            try? writing.close()
        }

        let own = try XCTUnwrap(RunningProductScan.observe(pid: getpid()))
        guard case let .visible(writable, _) = own.files else { return XCTFail("Own descriptors were denied") }
        XCTAssertEqual(
            writable.filter { $0.contains(directory.lastPathComponent) }.map { ($0 as NSString).lastPathComponent }, ["write"]
        )
        XCTAssertGreaterThan(own.startedAt, 0)
        XCTAssertTrue(try RunningProductScan.observe().contains { $0.pid == getpid() && $0.startedAt == own.startedAt })
        XCTAssertNil(RunningProductScan.observe(pid: Int32.max))
    }
}

/// A child process that was started and has stopped itself. It is signalled only until it is reaped.
private final class StoppedChild {
    enum Failure: Error, Equatable { case notStarted(Int32), ended(Int32), notWaitable(Int32) }

    struct System {
        var spawn: (String) -> (code: Int32, pid: pid_t) = System.spawn
        var wait: (pid_t, Int32) -> (pid: pid_t, status: Int32, code: Int32) = { pid, options in
            var status: Int32 = 0
            let answer = waitpid(pid, &status, options)
            return (answer, status, errno)
        }

        var kill: (pid_t) -> Void = { _ = Darwin.kill($0, SIGKILL) }

        /// Starts a program that inherits no descriptors.
        private static func spawn(_ path: String) -> (code: Int32, pid: pid_t) {
            var attributes: posix_spawnattr_t?
            var code = posix_spawnattr_init(&attributes)
            guard code == 0 else { return (code, 0) }
            defer { posix_spawnattr_destroy(&attributes) }
            code = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
            guard code == 0 else { return (code, 0) }
            var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("anything"), nil]
            defer { free(arguments[0]) }
            var pid = pid_t()
            code = posix_spawn(&pid, path, nil, &attributes, &arguments, nil)
            return (code, pid)
        }
    }

    let pid: pid_t
    private let system: System
    private var isOwned = true

    init(running path: String, system: System = .init()) throws {
        let started = system.spawn(path)
        guard started.code == 0, started.pid > 0 else { throw Failure.notStarted(started.code) }
        pid = started.pid
        self.system = system
        let answer = wait(WUNTRACED)
        guard answer.pid == pid else {
            if answer.code == ECHILD { isOwned = false }
            end()
            throw Failure.notWaitable(answer.code)
        }
        // What WIFSTOPPED tests. Any other status means that this wait has reaped the child.
        guard answer.status & 0x7F == 0x7F else {
            isOwned = false
            throw Failure.ended(answer.status)
        }
    }

    func end() {
        guard isOwned else { return }
        isOwned = false
        system.kill(pid)
        _ = wait(0)
    }

    private func wait(_ options: Int32) -> (pid: pid_t, status: Int32, code: Int32) {
        while true {
            let answer = system.wait(pid, options)
            if answer.pid != -1 || answer.code != EINTR { return answer }
        }
    }
}
