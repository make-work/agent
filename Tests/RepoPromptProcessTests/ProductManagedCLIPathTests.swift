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

    /// Minibrain repairs links to its own app in the places it can be installed. A build 67 link, the
    /// opposite flavor and every RepoPrompt CE path belong to someone else.
    func testMinibrainOwnsOnlyItsOwnFlavorsLinks() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        for name in ["Minibrain Agent", "Minibrain Agent Debug"] {
            let helper = "\(name).app/Contents/MacOS/repoprompt-mcp"
            let destinations = ManagedCLIPathPolicy.managedDestinations(currentBundledCLIPath: nil, identity: name == "Minibrain Agent" ? .minibrainAgent(.release) : .minibrainAgent(.debug))
            XCTAssertEqual(destinations, [
                "/Applications/\(helper)", "\(home)/Applications/\(helper)", "\(home)/Library/Application Support/\(name) Apps/\(helper)"
            ])
            func classify(_ destination: String) throws -> ManagedCLIPathPolicy.SymlinkClassification {
                try ManagedCLIPathPolicy.classifySymlink(
                    at: directory.appendingPathComponent(link(to: destination)).path,
                    desiredDestination: "/nowhere/\(helper)", managedDestinations: destinations
                )
            }
            let translocated = "/private/var/folders/x/AppTranslocation/ABC/d/\(helper)"
            for own in ["/Applications/\(helper)", translocated] {
                XCTAssertEqual(try classify(own), .managedStale(destination: own))
            }
            let otherFlavor = name == "Minibrain Agent" ? "Minibrain Agent Debug" : "Minibrain Agent"
            for foreign in [
                bundled, "/Applications/RepoPrompt.app/Contents/MacOS/repoprompt-mcp", "\(home)/RepoPrompt/repoprompt_ce_cli",
                "/Applications/\(otherFlavor).app/Contents/MacOS/repoprompt-mcp", "/private/var/folders/x/AppTranslocation/ABC/d/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp"
            ] {
                XCTAssertEqual(try classify(foreign), .unmanaged, foreign)
            }
        }
    }

    func testMinibrainOwnsOnlyItsOwnWrapper() {
        let marker = "# claude-minibrain-agent: Claude Code wrapper configured for Minibrain Agent"
        XCTAssertEqual(ManagedCLIPathPolicy.claudeWrapperMarker(for: .minibrainAgent(.release)), marker)
        XCTAssertTrue(ManagedCLIPathPolicy.isManagedWrapper("#!/bin/sh\n\(marker)\n", identity: .minibrainAgent(.release)))
        XCTAssertFalse(ManagedCLIPathPolicy.isManagedWrapper("#!/bin/sh\n\(marker)\n", identity: .minibrainAgent(.debug)))
        let ce = ManagedCLIPathPolicy.claudeWrapperMarker(for: .repoPromptCE(.release))
        for foreign in [ce] + ManagedCLIPathPolicy.legacyClaudeWrapperMarkers(for: .repoPromptCE(.release)) {
            XCTAssertFalse(ManagedCLIPathPolicy.isManagedWrapper("#!/bin/sh\n\(foreign)\n", identity: .minibrainAgent(.release)), foreign)
        }
        XCTAssertFalse(ManagedCLIPathPolicy.isManagedWrapper("#!/bin/sh\n\(marker)\n", identity: .repoPromptCE(.release)))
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
