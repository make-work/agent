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
        .init(pid: pid, startedAt: 1, executablePath: path, files: .visible(writable: writable, hidden: hidden))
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
            "/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp",
            "/usr/local/bin/rpce-cli"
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
        let denied = { RunningProductScan.Process(pid: $0, startedAt: 1, executablePath: $1, files: .denied) }
        XCTAssertEqual(reasons([
            process(2, nil), process(3, "/opt/tool", hidden: 1), denied(4, "/opt/tool"),
            process(5, "/System/Library/PrivateFrameworks/X/agent", hidden: 4), process(6, "/usr/libexec/routined", hidden: 1), denied(7, "/usr/libexec/routined"),
            denied(8, "/bin/zsh"), denied(9, "/usr/bin/python3"), process(10, "/bin/bash", hidden: 1), process(11, "/usr/bin/vim", hidden: 1),
            process(12, "/bin/zsh"), process(13, "/usr/sbin/cfprefsd", hidden: 1),
            process(14, "/System/Applications/TextEdit.app/Contents/MacOS/TextEdit", hidden: 1),
            process(15, "/System/Volumes/Data/Users/someone/tool", hidden: 1), process(16, "/System/Library/CoreServices/Finder", hidden: 1)
        ]), [2: .unknown, 3: .unknown, 4: .unknown, 7: .unknown, 8: .unknown, 9: .unknown, 10: .unknown, 11: .unknown, 13: .unknown, 14: .unknown, 15: .unknown, 16: .unknown])
    }

    /// Being part of the system excuses files that cannot be examined, not one that is known to be written.
    func testWritableFileWithoutANameStopsTheCopyWhateverHasItOpen() {
        let paths = [
            "/opt/tool", "/usr/libexec/routined", "/usr/sbin/cfprefsd", "/System/Library/PrivateFrameworks/X.framework/agent",
            "/System/Applications/TextEdit.app/Contents/MacOS/TextEdit", "/System/Volumes/Data/Users/someone/tool"
        ]
        let found = reasons(paths.enumerated().map { process(Int32($0.offset + 2), $0.element, writable: ["/tmp/x", ""]) })
        XCTAssertEqual(found.count, paths.count)
        XCTAssertTrue(found.values.allSatisfy { $0 == .unknown })
        XCTAssertEqual(reasons([process(2, "/opt/tool", writable: ["", root.path + "/x"])]), [2: .writing(root.path + "/x")])
        XCTAssertFalse(RunningProductScan.Process.Files.visible(writable: [""], hidden: 0).isComplete)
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

        typealias Identity = RunningProductScan.Identity
        for first in [Identity.running(since: 1), .refused] {
            XCTAssertTrue(first.hasExited(by: .exited))
            XCTAssertFalse(first.hasExited(by: .refused))
        }
        XCTAssertFalse(Identity.running(since: 1).hasExited(by: .running(since: 1)))
        XCTAssertTrue(Identity.running(since: 1).hasExited(by: .running(since: 2)), "The PID was used again")
        XCTAssertFalse(Identity.refused.hasExited(by: .running(since: 2)), "A failed query knows no start time")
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
