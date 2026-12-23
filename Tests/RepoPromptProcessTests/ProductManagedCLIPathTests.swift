import Foundation
@testable import RepoPromptProcess
import XCTest

/// Pins which links and wrappers the installer may replace or remove, and which belong to someone else.
final class ProductManagedCLIPathTests: XCTestCase {
    private let bundled = "/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp"
    private var directory = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("managed-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testManagedDestinationsAreTheSameForBothFlavors() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let support = "\(home)/Library/Application Support/RepoPrompt CE"
        let expected: Set = [
            "\(home)/RepoPrompt/repoprompt_ce_cli",
            "\(home)/RepoPrompt/repoprompt_ce_cli_debug",
            "\(support)/repoprompt_ce_cli",
            "\(support)/repoprompt_ce_cli_debug",
            "\(support)/repoprompt_cli",
            "\(support)/repoprompt_cli_debug",
            "\(support)/DebugApps/RepoPrompt.app/Contents/MacOS/repoprompt-mcp",
            "/Applications/RepoPrompt.app/Contents/MacOS/repoprompt-mcp",
            "\(home)/Applications/RepoPrompt.app/Contents/MacOS/repoprompt-mcp"
        ]
        XCTAssertEqual(ManagedCLIPathPolicy.managedDestinations(currentBundledCLIPath: nil, identity: .repoPromptCE(.release)), expected)
        XCTAssertEqual(
            ManagedCLIPathPolicy.managedDestinations(currentBundledCLIPath: bundled, identity: .repoPromptCE(.debug)),
            expected.union([bundled])
        )
    }

    func testLinkOwnership() throws {
        let helper = directory.appendingPathComponent("helper")
        try Data("#!/bin/sh\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        XCTAssertEqual(classifyLink("absent", desired: helper.path), .missing)
        XCTAssertEqual(try classifyLink(link(to: helper.path), desired: helper.path), .managedCurrent(destination: helper.path))

        let legacy = "/Applications/RepoPrompt.app/Contents/MacOS/repoprompt-mcp"
        XCTAssertEqual(try classifyLink(link(to: legacy), desired: helper.path), .managedStale(destination: legacy))
        let translocated = "/private/var/folders/x/AppTranslocation/ABC/d/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp"
        XCTAssertEqual(try classifyLink(link(to: translocated), desired: helper.path), .managedStale(destination: translocated))

        for foreign in [
            "/Applications/Other.app/Contents/MacOS/repoprompt-mcp",
            "/private/var/folders/x/AppTranslocation/ABC/d/Other.app/Contents/MacOS/repoprompt-mcp",
            "/tmp/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp",
            "/opt/homebrew/bin/rpce-cli"
        ] {
            XCTAssertEqual(try classifyLink(link(to: foreign), desired: helper.path), .unmanaged, foreign)
        }
        XCTAssertEqual(classifyLink("helper", desired: helper.path), .unmanaged, "A regular file is never replaced")
    }

    func testWrapperOwnership() throws {
        let marker = "# claude-rpce: Claude Code wrapper configured for RepoPrompt CE"
        XCTAssertEqual(ManagedCLIPathPolicy.claudeWrapperMarker(for: .repoPromptCE(.release)), marker)
        XCTAssertEqual(ManagedCLIPathPolicy.claudeWrapperMarker(for: .repoPromptCE(.debug)), marker)

        let current = "#!/bin/sh\n\(marker)\nexec claude\n"
        XCTAssertEqual(try classifyWrapper(current, expected: current), .managedCurrent)
        for legacy in [
            marker,
            "# claude-rp-ce: Claude Code wrapper configured for RepoPrompt CE",
            "# claude-rp: Claude Code wrapper configured for RepoPrompt"
        ] {
            XCTAssertEqual(try classifyWrapper("#!/bin/sh\n\(legacy)\nexec old\n", expected: current), .managedOutdated, legacy)
        }
        for foreign in [
            "#!/bin/sh\nexec claude\n",
            "#!/bin/sh\n\(marker) Fork\nexec claude\n",
            String(repeating: "#\n", count: 8) + marker
        ] {
            XCTAssertEqual(try classifyWrapper(foreign, expected: current), .unmanaged, foreign)
        }
    }

    private func link(to destination: String) throws -> String {
        let name = UUID().uuidString
        try FileManager.default.createSymbolicLink(
            atPath: directory.appendingPathComponent(name).path, withDestinationPath: destination
        )
        return name
    }

    private func classifyLink(_ name: String, desired: String) -> ManagedCLIPathPolicy.SymlinkClassification {
        ManagedCLIPathPolicy.classifySymlink(
            at: directory.appendingPathComponent(name).path,
            desiredDestination: desired,
            managedDestinations: ManagedCLIPathPolicy.managedDestinations(currentBundledCLIPath: bundled, identity: .repoPromptCE(.release))
        )
    }

    private func classifyWrapper(_ content: String, expected: String) throws -> ManagedCLIPathPolicy.WrapperClassification {
        let path = directory.appendingPathComponent(UUID().uuidString)
        try Data(content.utf8).write(to: path)
        return ManagedCLIPathPolicy.classifyWrapper(at: path.path, expectedContent: expected, identity: .repoPromptCE(.release))
    }
}
