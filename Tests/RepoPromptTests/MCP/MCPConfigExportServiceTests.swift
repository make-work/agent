import Foundation
@testable import RepoPromptApp
import RepoPromptShared
import XCTest

final class MCPConfigExportServiceTests: XCTestCase {
    func testStableWrapperConfigLivesUnderCEOwnedDirectory() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configDirectory = root.appendingPathComponent("RepoPrompt CE/MCP", isDirectory: true)
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.debug),
            configDirectoryURL: configDirectory,
            renderServerConfig: { "{\"mcpServers\":{\"RepoPromptCE\":{\"command\":\"/tmp/repoprompt-mcp\"}}}" }
        )

        let url = try await service.prepareStableWrapperConfigFile()

        XCTAssertEqual(url, configDirectory.appendingPathComponent("discovery_debug.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(url.path.contains("Application Support/RepoPrompt/MCP"))
    }

    func testLaunchConfigsAreUniqueImmutableLeasesAndCleanupIsScoped() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.release),
            configDirectoryURL: root.appendingPathComponent("MCP", isDirectory: true),
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )

        let first = try await service.prepareLaunchConfig()
        let second = try await service.prepareLaunchConfig()
        XCTAssertNotEqual(first.url, second.url)
        XCTAssertEqual(try String(contentsOf: first.url), try String(contentsOf: second.url))
        let attributes = try FileManager.default.attributesOfItem(atPath: first.url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o400)

        first.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
        second.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
    }

    func testLeaseNeverRemovesAReplacementAtItsPath() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.debug),
            configDirectoryURL: root.appendingPathComponent("MCP", isDirectory: true),
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )
        let lease = try await service.prepareLaunchConfig()
        try FileManager.default.removeItem(at: lease.url)
        try "replacement".write(to: lease.url, atomically: true, encoding: .utf8)

        lease.release()

        XCTAssertEqual(try String(contentsOf: lease.url), "replacement")
    }

    func testLeaseRetriesCleanupAfterTransientRemovalFailure() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        defer { try? FileManager.default.removeItem(at: root) }
        let configDirectory = root.appendingPathComponent("MCP", isDirectory: true)
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.debug),
            configDirectoryURL: configDirectory,
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )
        let lease = try await service.prepareLaunchConfig()
        let launchDirectory = lease.url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: launchDirectory.path)

        lease.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: lease.url.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launchDirectory.path)
        lease.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lease.url.path))
    }

    func testStableConfigRejectsSymlinkedExistingPathComponent() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let redirectedDirectory = root.appendingPathComponent("redirected", isDirectory: true)
        try FileManager.default.createDirectory(at: redirectedDirectory, withIntermediateDirectories: false)
        let productDirectory = root.appendingPathComponent("RepoPrompt CE", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: productDirectory, withDestinationURL: redirectedDirectory)
        let configDirectory = productDirectory.appendingPathComponent("MCP", isDirectory: true)
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.debug),
            configDirectoryURL: configDirectory,
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )

        await XCTAssertThrowsErrorAsync {
            _ = try await service.prepareStableWrapperConfigFile()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: redirectedDirectory.appendingPathComponent("MCP").path))
    }

    func testLaunchConfigRejectsSymlinkedLeaseDirectory() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configDirectory = root.appendingPathComponent("MCP", isDirectory: true)
        let redirectedDirectory = root.appendingPathComponent("redirected", isDirectory: true)
        try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: redirectedDirectory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            at: configDirectory.appendingPathComponent("LaunchConfigs", isDirectory: true),
            withDestinationURL: redirectedDirectory
        )
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.debug),
            configDirectoryURL: configDirectory,
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )

        await XCTAssertThrowsErrorAsync {
            _ = try await service.prepareLaunchConfig()
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: redirectedDirectory.path), [])
    }

    func testExistingConfigAndLeaseDirectoryComponentsAreRestrictedToOwnerOnly() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configDirectory = root.appendingPathComponent("MCP", isDirectory: true)
        let launchDirectory = configDirectory.appendingPathComponent("LaunchConfigs", isDirectory: true)
        try FileManager.default.createDirectory(at: launchDirectory, withIntermediateDirectories: true)
        for directory in [root, configDirectory, launchDirectory] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        }
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.release),
            configDirectoryURL: configDirectory,
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )

        let lease = try await service.prepareLaunchConfig()
        defer { lease.release() }

        for directory in [root, configDirectory, launchDirectory] {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        }
    }

    func testEmptyConfigUsesSameUniqueLeaseLifecycle() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MCPConfigExportService(
            identity: .repoPromptCE(.debug),
            configDirectoryURL: root.appendingPathComponent("MCP", isDirectory: true),
            renderServerConfig: { "unused" }
        )

        let first = try await service.prepareEmptyLaunchConfig()
        let second = try await service.prepareEmptyLaunchConfig()
        XCTAssertNotEqual(first.url, second.url)
        XCTAssertTrue(try String(contentsOf: first.url).contains("\"mcpServers\": {}"))
        first.release()
        second.release()
    }

    /// Another process can swap the file between its creation and the moment a client is told about it.
    func testReplacementBeforeHandoffIsNeitherLeasedNorRemoved() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MCPConfigExportService(
            identity: .minibrainAgent(.release),
            configDirectoryURL: root.appendingPathComponent("MCP", isDirectory: true),
            renderServerConfig: { "{\"mcpServers\":{}}" },
            beforeLaunchConfigHandoff: { url in
                try? FileManager.default.removeItem(at: url)
                try? Data("replacement".utf8).write(to: url)
            }
        )
        await XCTAssertThrowsErrorAsync { _ = try await service.prepareLaunchConfig() }
        let directory = root.appendingPathComponent("MCP/LaunchConfigs", isDirectory: true)
        let left = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(try left.map { try String(contentsOf: $0, encoding: .utf8) }, ["replacement"])
    }

    /// Only folders below the product's own state are tightened. The ones above belong to the user.
    func testFoldersAboveTheProductKeepTheirPermissions() async throws {
        let shared = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: shared) }
        let state = shared.appendingPathComponent("Minibrain Agent", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for directory in [shared, state] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        }
        let service = MCPConfigExportService(
            identity: .minibrainAgent(.release),
            configDirectoryURL: state.appendingPathComponent("MCP", isDirectory: true),
            renderServerConfig: { "{\"mcpServers\":{}}" }
        )
        let lease = try await service.prepareLaunchConfig()
        defer { lease.release() }
        func mode(_ url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode(shared), 0o755)
        XCTAssertEqual(try mode(state), 0o700)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MCPConfigExportServiceTests-\(UUID().uuidString)", isDirectory: true)
    }
}

/// What a Minibrain launch checks, and what it leaves alone.
final class MinibrainAppIsolationTests: XCTestCase {
    /// Preference domains are shared with the apps installed on this Mac, so nothing here writes one.
    private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
        var values: [String: Any]

        init(_ values: [String: Any]) {
            self.values = values
            super.init(suiteName: "minibrain-isolation-\(UUID().uuidString)")!
        }

        override func string(forKey defaultName: String) -> String? {
            values[defaultName] as? String
        }

        override func removeObject(forKey defaultName: String) {
            values[defaultName] = nil
        }

        override func persistentDomain(forName _: String) -> [String: Any]? {
            values
        }

        override func removePersistentDomain(forName _: String) {
            values = [:]
        }
    }

    private var sandbox = URL(fileURLWithPath: "/")
    private var support: URL {
        sandbox.appendingPathComponent("home/Library/Application Support", isDirectory: true)
    }

    private var release: AppProfileLocations {
        AppProfileLocations(identity: .minibrainAgent(.release), homeDirectory: sandbox.appendingPathComponent("home", isDirectory: true))
    }

    override func setUpWithError() throws {
        // Resolved, because link destinations are compared as absolute paths.
        sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mba-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: sandbox)
    }

    func testOnlyASignedLaterBuildOpensTheReleaseProfile() {
        func verify(
            bundle: String? = "dev.minibrain.agent", executable: String? = "MinibrainAgent", build: String? = "68",
            signed: Bool = true, identity: MCPFilesystemIdentity = .minibrainAgent(.release)
        ) throws {
            try MinibrainProfileBootstrap.verify(
                .init(bundleIdentifier: bundle, executableName: executable, buildNumber: build, isMakeWorkSigned: { signed }), identity: identity
            )
        }
        XCTAssertNoThrow(try verify())
        XCTAssertThrowsError(try verify(bundle: "dev.minibrain.agent.candidate"))
        XCTAssertThrowsError(try verify(bundle: nil))
        XCTAssertThrowsError(try verify(executable: "RepoPrompt"))
        for build in ["67", "1", "068", "68.1", "", nil] {
            XCTAssertThrowsError(try verify(build: build), build ?? "nil")
        }
        XCTAssertThrowsError(try verify(signed: false))
        // A debug build has no distribution signature or release number. It has its own profile.
        XCTAssertNoThrow(try verify(
            bundle: "dev.minibrain.agent.debug", executable: "MinibrainAgentDebug", build: nil, signed: false, identity: .minibrainAgent(.debug)
        ))
        XCTAssertThrowsError(try verify(build: "68", signed: true, identity: .minibrainAgent(.debug)))
    }

    /// Build 67 left its preferences in this domain. Choices such as appearance stay. Grants kept from
    /// a Minibrain profile that no longer exists go, and build 67's own grants stay unread.
    func testFirstLaunchDropsGrantsFromAMissingProfileOnly() throws {
        let kept: [String: Any] = ["appearance": "dark", "agentModeAutoEditEnabled": true, "GlobalCustomStorageURL": "/Volumes/Work"]
        let defaults = MemoryDefaults(kept.merging(["b15.agentModeAutoEditEnabled": true, "b15.mcp.alwaysAllowedClients": ["x"]]) { $1 })
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        XCTAssertEqual(defaults.values as NSDictionary, kept as NSDictionary)

        defaults.values["b15.agentModeAutoEditEnabled"] = true
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        XCTAssertEqual(defaults.values["b15.agentModeAutoEditEnabled"] as? Bool, true, "A live profile keeps its grants")
    }

    func testLostProfileWithACustomFolderStopsUntilTheUserDecides() throws {
        let folder = sandbox.appendingPathComponent("Work").path
        let defaults = MemoryDefaults(["MinibrainCustomStorageURL": folder])
        XCTAssertThrowsError(try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)) {
            XCTAssertEqual($0 as? MinibrainProfileBootstrap.Failure, .orphanedCustomStorage(folder))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.applicationSupportRoot.path))
        XCTAssertNotNil(defaults.values["MinibrainCustomStorageURL"])
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults, discardsOrphanedStorage: true)
        XCTAssertNil(defaults.values["MinibrainCustomStorageURL"])
    }

    func testDisconnectedCustomFolderBlocksLaunchAndKeepsTheSelection() throws {
        let defaults = MemoryDefaults([:])
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        let folder = sandbox.appendingPathComponent("Unplugged").path
        defaults.values["MinibrainCustomStorageURL"] = folder
        XCTAssertThrowsError(try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)) {
            guard case .unsafeCustomStorage(folder, _) = $0 as? MinibrainProfileBootstrap.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(defaults.values["MinibrainCustomStorageURL"] as? String, folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
    }

    func testOnlyTheUsersChoiceGivesUpAnUnusableCustomFolder() throws {
        let defaults = MemoryDefaults(["appearance": "dark"])
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        let folder = sandbox.appendingPathComponent("Dead Drive").path
        defaults.values["MinibrainCustomStorageURL"] = folder
        // Retry and Quit change nothing, however often the launch is repeated.
        for _ in 0 ..< 2 {
            XCTAssertThrowsError(try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)) {
                XCTAssertEqual(MinibrainProfileBootstrap.Recovery($0), .useDefaultStorage(insteadOf: folder))
            }
            XCTAssertEqual(defaults.values["MinibrainCustomStorageURL"] as? String, folder)
        }
        for failure in [MinibrainProfileBootstrap.Failure.unverifiedBuild(""), .anotherCopyRunning("")] {
            XCTAssertNil(MinibrainProfileBootstrap.Recovery(failure))
        }

        func useDefault(insteadOf path: String) throws {
            try MinibrainProfileBootstrap.useDefaultStorage(insteadOf: path, locations: release, defaults: defaults)
        }
        // The choice covers the folder that was shown, and waits for a helper that still has the profile open.
        try useDefault(insteadOf: "/Volumes/Another")
        let helper = try MinibrainProfileAdmission.joinReady(release)
        XCTAssertThrowsError(try useDefault(insteadOf: folder))
        XCTAssertEqual(defaults.values["MinibrainCustomStorageURL"] as? String, folder)
        withExtendedLifetime(helper) {}
    }

    func testDefaultStorageOpensOnceTheUserChoosesIt() throws {
        let defaults = MemoryDefaults(["appearance": "dark"])
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        let profile = try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
        let parent = sandbox.appendingPathComponent("Drive", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = try release.admitCustomWorkspaceRoot(selectedDirectory: parent)
        defaults.values["MinibrainCustomStorageURL"] = folder.path

        // The drive came back before the choice took effect.
        try MinibrainProfileBootstrap.useDefaultStorage(insteadOf: folder.path, locations: release, defaults: defaults)
        XCTAssertEqual(defaults.values["MinibrainCustomStorageURL"] as? String, folder.path)

        let unplugged = sandbox.appendingPathComponent("Unplugged", isDirectory: true)
        try FileManager.default.moveItem(at: parent, to: unplugged)
        let before = try FileManager.default.subpathsOfDirectory(atPath: unplugged.path)
        try MinibrainProfileBootstrap.useDefaultStorage(insteadOf: folder.path, locations: release, defaults: defaults)
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        XCTAssertEqual(defaults.values as NSDictionary, ["appearance": "dark"])
        XCTAssertEqual(try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain), profile)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: unplugged.path), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.path))
    }

    /// macOS keeps a login item that build 67 registered under the same bundle identifier.
    @MainActor func testInheritedLoginItemIsNotShownAsAChoice() {
        for (registered, chosen, minibrain) in [(true, false, false), (true, true, true), (false, true, false)] {
            XCTAssertEqual(
                RemoteAvailabilityController.showsLaunchAtLogin(isRegistered: registered, wasChosen: chosen, product: .minibrainAgent), minibrain
            )
            XCTAssertEqual(
                RemoteAvailabilityController.showsLaunchAtLogin(isRegistered: registered, wasChosen: chosen, product: .repoPromptCE), registered
            )
        }
    }

    // MARK: - Command directory

    func testCommandDirectoryIsCheckedButNeverChanged() throws {
        let directory = sandbox.appendingPathComponent(".minibrain/bin", isDirectory: true)
        try UserSpaceCLIDirectory.prepare(directory)
        let parent = directory.deletingLastPathComponent().path
        for (mode, accepted) in [(0o755, true), (0o775, false), (0o777, false)] {
            chmod(parent, mode_t(mode))
            if accepted { XCTAssertNoThrow(try UserSpaceCLIDirectory.prepare(directory)) }
            else { XCTAssertThrowsError(try UserSpaceCLIDirectory.prepare(directory)) }
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: parent)[.posixPermissions] as? Int, mode)
        }
        let linked = sandbox.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: directory)
        XCTAssertThrowsError(try UserSpaceCLIDirectory.prepare(linked.appendingPathComponent("bin")))
    }

    func testFileThatAppearsDuringAnUpdateSurvives() throws {
        let entry = sandbox.appendingPathComponent("command")
        func ownership(_ path: String) -> UserSpaceCLIDirectory.Ownership {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return .missing }
            return text == "ours" ? .managed : .unmanaged
        }
        for existing in [nil, "ours"] {
            if let existing { try Data(existing.utf8).write(to: entry) }
            let temporary = UserSpaceCLIDirectory.temporaryEntry(for: entry)
            try Data("ours".utf8).write(to: temporary)
            XCTAssertThrowsError(try UserSpaceCLIDirectory.commit(temporary, to: entry, ownership: ownership) {
                try? Data("theirs".utf8).write(to: entry)
            })
            XCTAssertEqual(try String(contentsOf: entry, encoding: .utf8), "theirs")
            XCTAssertThrowsError(try UserSpaceCLIDirectory.remove(entry, ownership: ownership))
            XCTAssertEqual(try String(contentsOf: entry, encoding: .utf8), "theirs")
            try FileManager.default.removeItem(at: entry)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sandbox.path), ["home"])
    }

    func testDeepLinksForAnotherProductAreRefused() throws {
        let everyScheme = ["repoprompt", "repoprompt-ce", "minibrain-agent", "minibrain-agent-debug"]
        #if MINIBRAIN_AGENT && DEBUG
            let own = ["minibrain-agent-debug"]
        #elseif MINIBRAIN_AGENT
            let own = ["minibrain-agent"]
        #else
            let own = ["repoprompt", "repoprompt-ce"]
        #endif
        for scheme in everyScheme {
            let url = try XCTUnwrap(URL(string: "\(scheme)://prompt?content=hello"))
            XCTAssertEqual(AppDeepLinkRoute.parse(url: url), own.contains(scheme) ? .route(.legacyURL(url)) : .unsupported, scheme)
        }
    }

    #if MINIBRAIN_AGENT
        func testStableCommandIsThisAppsLinkOrAnError() throws {
            let link = sandbox.appendingPathComponent(".minibrain/bin/minibrain-agent")
            func helper(_ name: String) throws -> URL {
                let url = sandbox.appendingPathComponent("\(name)/repoprompt-mcp")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\n".utf8).write(to: url)
                chmod(url.path, 0o755)
                return url
            }
            func destination() throws -> String {
                try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
            }
            let current = try helper("Current Copy")
            XCTAssertEqual(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current), link.path)
            XCTAssertEqual(try destination(), current.path)
            XCTAssertEqual(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current), link.path)

            // Our own app at an installed location can be repaired. Everyone else's stays.
            let installed = "/Applications/\(MCPFilesystemIdentity.current.productDisplayName).app/Contents/MacOS/repoprompt-mcp"
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: installed)
            XCTAssertEqual(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current), link.path)
            for foreign in ["/Applications/RepoPrompt CE.app/Contents/MacOS/repoprompt-mcp", "/usr/bin/true"] {
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: foreign)
                XCTAssertThrowsError(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current), foreign)
                XCTAssertThrowsError(try CLISymlinkManagerUserSpace.removeLink(at: link, helper: current), foreign)
                XCTAssertEqual(try destination(), foreign)
            }
            // The user moved the app after its first launch. Only their own request replaces the dead link.
            let moved = sandbox.appendingPathComponent("Downloads/\(MCPFilesystemIdentity.current.productDisplayName).app/Contents/MacOS/repoprompt-mcp").path
            func relink() throws {
                try? FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: moved)
            }
            try relink()
            XCTAssertThrowsError(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current)) {
                XCTAssertTrue($0.localizedDescription.contains("choose Update"), $0.localizedDescription)
            }
            XCTAssertFalse(CLISymlinkManagerUserSpace.ensureLocalSymlink(userSymlinkURL: link, bundledCLIURL: current), "Launch does not repair it")
            XCTAssertEqual(try destination(), moved)
            XCTAssertEqual(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current, repairsMovedApp: true), link.path)
            XCTAssertEqual(try destination(), current.path)
            try relink()
            XCTAssertNoThrow(try CLISymlinkManagerUserSpace.removeLink(at: link, helper: current))
            XCTAssertThrowsError(try destination())
            // Asking for a repair gives no right to anything else.
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/true")
            XCTAssertThrowsError(try CLISymlinkManagerUserSpace.requireLink(at: link, helper: current, repairsMovedApp: true))
            XCTAssertEqual(try destination(), "/usr/bin/true")

            let spaced = sandbox.appendingPathComponent("Home Folder/.minibrain/bin/minibrain-agent")
            XCTAssertThrowsError(try CLISymlinkManagerUserSpace.requireLink(at: spaced, helper: current)) {
                XCTAssertEqual($0 as? CLISymlinkManagerUserSpace.LinkFailure, .unsupportedPath(spaced.path))
            }
        }

        /// Names an earlier product registered can appear in transcripts. They approve nothing.
        func testOnlyThisServersToolNamesAreRecognized() {
            let server = MCPFilesystemIdentity.current.mcpServerName
            XCTAssertTrue(MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix("mcp__\(server)__read_file"))
            for other in ["RepoPromptCE", "RepoPrompt", "\(server)Other"] {
                XCTAssertFalse(MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix("mcp__\(other)__read_file"), other)
            }
        }

        func testEditsNeedReviewEvenIfBuild67AppliedThemDirectly() {
            let defaults = UserDefaults.standard
            defaults.set(true, forKey: "agentModeAutoEditEnabled")
            defer { defaults.removeObject(forKey: "agentModeAutoEditEnabled") }
            XCTAssertFalse(ApplyEditsApprovalStore.globalDefaultAutoEditEnabled())
        }
    #endif
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {}
}
