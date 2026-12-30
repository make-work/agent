import AppKit
import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptSecureStorage
import RepoPromptSettingsCore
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

/// Pin the rollback reader's stored key independently of the current app's identity.
private let build86OverseerKey = "b15.agentMode.delegation.autoApproveAllRequests"

/// What a Minibrain launch checks, and what it leaves alone.
final class MinibrainAppIsolationTests: XCTestCase {
    /// Preference domains are shared with the apps installed on this Mac, so nothing here writes one.
    private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
        private(set) var mutations = 0
        private(set) var flushed: [String: Any]?
        var values: [String: Any] {
            didSet { mutations += 1 }
        }

        init(_ values: [String: Any]) {
            self.values = values
            super.init(suiteName: "minibrain-isolation-\(UUID().uuidString)")!
        }

        var canFlush = true
        override func synchronize() -> Bool {
            guard canFlush else { return false }
            flushed = values
            return true
        }

        override func set(_ value: Bool, forKey defaultName: String) {
            values[defaultName] = value
        }

        override func object(forKey defaultName: String) -> Any? {
            values[defaultName]
        }

        override func bool(forKey defaultName: String) -> Bool {
            values[defaultName] as? Bool ?? false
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

    func testAbsentSourceIsRecheckedUnderExclusiveAdmissionAndSetupSurvivesRestart() throws {
        let defaults = MemoryDefaults(["agentOnboardingHasSeen": true])
        var checks = 0
        let result = try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults) { destination in
            checks += 1
            if checks == 2 {
                XCTAssertThrowsError(try DebugProfileAccessLease.acquire(locations: destination, exclusive: false)) {
                    guard case .busy = $0 as? DebugProfileAccessLease.Failure else { return XCTFail("\($0)") }
                }
            }
            return try MinibrainImportSource.stateExists(for: destination)
        }
        guard case let .opened(lease) = result else { return XCTFail("No CE data should need no decision") }
        lease.release()
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(defaults.flushed?[build86OverseerKey] as? Bool, false)

        func restart() throws -> MinibrainProfileReceipt {
            let receipt = try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
            guard case .opened = try MinibrainProfileBootstrap.admit(receipt, locations: release, defaults: defaults, sourceExists: { _ in
                XCTFail("A restart must not revisit the import decision")
                return true
            }) else { throw MinibrainProfileReceipt.Failure.pending }
            return try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
        }
        let pending = try restart()
        XCTAssertEqual(pending.setupPending, true)
        XCTAssertEqual(pending.requiresOverseerOptIn, true)
        XCTAssertFalse(OverseerGlobalAutoApprove.fallback(for: pending, identity: release.identity))
        XCTAssertFalse(try MinibrainProfileBootstrap.acknowledgeSetup(of: UUID(), locations: release))
        XCTAssertEqual(try restart(), pending)
        XCTAssertTrue(try MinibrainProfileBootstrap.acknowledgeSetup(of: pending.transactionID, locations: release))
        let finished = try restart()
        XCTAssertNil(finished.setupPending)
        XCTAssertEqual(finished.requiresOverseerOptIn, true)
        XCTAssertFalse(OverseerGlobalAutoApprove.fallback(for: finished, identity: release.identity))
        XCTAssertTrue(try MinibrainProfileBootstrap.acknowledgeSetup(of: pending.transactionID, locations: release))
        XCTAssertEqual(try restart(), finished)
    }

    func testPresentOrUncertainSourceAtEitherCheckRequiresChoiceBeforeAnyCleanup() throws {
        struct Inaccessible: Error {}
        let key = "b15.agentModeAutoEditEnabled"
        let defaults = MemoryDefaults([key: true])
        for stop in [1, 2] {
            for inaccessible in [false, true] {
                var checks = 0
                let result = try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults) { _ in
                    checks += 1
                    guard checks == stop else { return false }
                    if inaccessible {
                        throw Inaccessible()
                    }
                    return true
                }
                guard case .offerSetup = result else { return XCTFail("Expected the one-time import decision") }
                XCTAssertEqual(checks, stop)
                XCTAssertEqual(defaults.mutations, 0)
                XCTAssertNil(defaults.flushed)
                XCTAssertEqual(defaults.values[key] as? Bool, true)
                XCTAssertFalse(FileManager.default.fileExists(atPath: release.applicationSupportRoot.path))
                // The import controller needs exclusive access as soon as the user chooses Copy.
                _ = try DebugProfileAccessLease.acquire(locations: release, exclusive: true)
            }
        }
    }

    func testOnlyTheReleaseCEStateRootMattersAndAnExplicitFreshStartClosesImport() throws {
        let defaults = MemoryDefaults([:])
        let source = support.appendingPathComponent("RepoPrompt CE", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        guard case .offerSetup = try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults) else {
            return XCTFail("Even an empty CE directory warrants the choice")
        }
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(atPath: source.path, withDestinationPath: "missing")
        guard case .offerSetup = try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults) else {
            return XCTFail("A broken link is not evidence of absence")
        }
        func startFresh() throws -> MinibrainProfileBootstrap.Admission {
            try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults, startsFresh: true, sourceExists: { _ in
                XCTFail("Explicit Start Fresh already decided the question")
                return true
            })
        }
        // Start Fresh skips import discovery, not isolation of the protected CE root.
        XCTAssertThrowsError(try startFresh()) { error in
            guard case let ProfileLocationError.unavailable(path) = error else { return XCTFail("\(error)") }
            // Resolve /var aliases on the existing parent, never the dangling link itself.
            let refused = URL(fileURLWithPath: path, isDirectory: true)
            XCTAssertEqual(
                refused.deletingLastPathComponent().resolvingSymlinksInPath().path,
                source.deletingLastPathComponent().resolvingSymlinksInPath().path
            )
            XCTAssertEqual(refused.lastPathComponent, source.lastPathComponent)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.applicationSupportRoot.path))
        try FileManager.default.createDirectory(at: support.appendingPathComponent("missing"), withIntermediateDirectories: false)
        guard case .opened = try startFresh() else { return XCTFail("Explicit Start Fresh must open the profile") }
        let admitted = try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
        XCTAssertEqual(admitted.setupPending, true)
        XCTAssertEqual(defaults.flushed?[build86OverseerKey] as? Bool, false)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: source.path), "missing")
    }

    func testLegacyFreshProfileWithoutSeenPreferenceAndDebugAdmissionSkipTheImportCheck() throws {
        let defaults = MemoryDefaults([:])
        let legacy = MinibrainProfileReceipt(kind: .fresh, domain: release.preferencesDomain, phase: .ready)
        // A returning profile disappearing between lookup and exclusive admission is not consent.
        XCTAssertThrowsError(try MinibrainProfileBootstrap.admit(legacy, locations: release, defaults: defaults)) {
            XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .missing(release.applicationSupportRoot.path))
        }
        XCTAssertEqual(defaults.mutations, 0)
        try FileManager.default.createDirectory(at: release.applicationSupportRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try legacy.create(in: release.applicationSupportRoot)
        let debug = AppProfileLocations(identity: .minibrainAgent(.debug), homeDirectory: release.homeDirectory)
        for profile in [release, debug] {
            let receipt = try MinibrainProfileReceipt.load(from: profile.applicationSupportRoot, domain: profile.preferencesDomain)
            guard case .opened = try MinibrainProfileBootstrap.admit(receipt, locations: profile, defaults: defaults, sourceExists: { _ in
                XCTFail("Only a missing release profile checks CE")
                return true
            }) else { return XCTFail("Expected admission") }
            XCTAssertEqual(defaults.values[build86OverseerKey] as? Bool, receipt == nil ? false : nil)
        }
        let reopened = try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
        XCTAssertEqual(reopened.transactionID, legacy.transactionID)
        XCTAssertNil(reopened.setupPending)
        XCTAssertNil(reopened.requiresOverseerOptIn)
        XCTAssertTrue(OverseerGlobalAutoApprove.fallback(for: reopened, identity: release.identity))
    }

    /// Build 67 left its preferences in this domain. Choices such as appearance stay. Grants kept from
    /// a Minibrain profile that no longer exists go, and build 67's own grants stay unread.
    func testFirstLaunchDropsGrantsFromAMissingProfileOnly() throws {
        let kept: [String: Any] = ["appearance": "dark", "agentModeAutoEditEnabled": true, "GlobalCustomStorageURL": "/Volumes/Work"]
        let defaults = MemoryDefaults(kept.merging(["b15.agentModeAutoEditEnabled": true, "b15.mcp.alwaysAllowedClients": ["x"]]) { $1 })
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        XCTAssertEqual(defaults.values as NSDictionary, kept.merging([build86OverseerKey: false]) { $1 } as NSDictionary)

        defaults.values["b15.agentModeAutoEditEnabled"] = true
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        XCTAssertEqual(defaults.values["b15.agentModeAutoEditEnabled"] as? Bool, true, "A live profile keeps its grants")
    }

    func testOnlyNewFreshReceiptsRequireOverseerOptInEvenAfterInterruptedPublication() throws {
        let identity = release.identity
        let plain = "agentMode.delegation.autoApproveAllRequests"
        let key = build86OverseerKey
        var defaults = MemoryDefaults([key: true, plain: true])
        func enabled(_ receipt: MinibrainProfileReceipt) -> Bool {
            OverseerGlobalAutoApprove.choice(
                in: defaults, identity: identity, fallback: OverseerGlobalAutoApprove.fallback(for: receipt, identity: identity)
            ).enabled
        }

        defaults.canFlush = false
        XCTAssertThrowsError(try MinibrainProfileBootstrap.open(locations: release, defaults: defaults))
        XCTAssertNil(try MinibrainProfileReceipt.load(from: release.applicationSupportRoot, domain: release.preferencesDomain))
        XCTAssertNil(defaults.flushed)
        // Retry from the orphaned opt-in, not from any unflushed in-process changes.
        defaults = MemoryDefaults([key: true, plain: true])
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        // Restart from only the synchronized domain. Build 86 does not consult the receipt flag.
        defaults = try MemoryDefaults(XCTUnwrap(defaults.flushed))
        XCTAssertEqual(defaults.values[plain] as? Bool, true)
        XCTAssertEqual(defaults.values[key] as? Bool, false)
        XCTAssertFalse(identity.authorityChoice(plain, in: defaults, default: true))
        for stored in [false, true, nil] as [Bool?] {
            defaults.values[key] = stored
            let before = defaults.mutations
            _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
            let receipt = try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
            XCTAssertEqual(enabled(receipt), stored ?? false)
            XCTAssertEqual(identity.authorityChoice(plain, in: defaults, default: true), stored ?? true)
            XCTAssertEqual(defaults.mutations, before)
            XCTAssertNil(defaults.flushed)
        }
    }

    func testImportAfterInterruptedFreshStartClearsSeedWithoutReseeding() throws {
        // Crash after flushing but before publishFresh. The user chooses Copy on retry.
        let defaults = MemoryDefaults([build86OverseerKey: false])
        try MinibrainProfileBootstrap.clearOrphanedPreferences(locations: release, defaults: defaults, discardsOrphanedStorage: true)
        XCTAssertNil(defaults.values[build86OverseerKey])
        let pending = MinibrainProfileReceipt(
            kind: .imported, domain: release.preferencesDomain, phase: .pendingPreferences, pendingPreferences: [:], chooserPending: true
        )
        let before = defaults.mutations
        guard case .finishPreferences = try MinibrainProfileBootstrap.admit(pending, locations: release, defaults: defaults) else {
            return XCTFail("An unfinished import must not create a fresh profile")
        }
        XCTAssertEqual(defaults.mutations, before)
        XCTAssertNil(defaults.flushed)
    }

    func testExistingAndImportedReceiptsNeverSeedOverseerChoice() throws {
        for kind in [MinibrainProfileReceipt.Kind.fresh, .imported] {
            let locations = AppProfileLocations(identity: release.identity, homeDirectory: sandbox.appendingPathComponent(kind.rawValue))
            let root = locations.applicationSupportRoot
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try MinibrainProfileReceipt(kind: kind, domain: locations.preferencesDomain, phase: .ready).create(in: root)
            let receipt = try MinibrainProfileReceipt.requireReady(in: root, domain: locations.preferencesDomain)
            let fallback = OverseerGlobalAutoApprove.fallback(for: receipt, identity: locations.identity)
            for value in [nil, true, false] as [Bool?] {
                let defaults = MemoryDefaults([:])
                defaults.values[build86OverseerKey] = value
                let before = defaults.mutations
                _ = try MinibrainProfileBootstrap.admit(receipt, locations: locations, defaults: defaults)
                let choice = OverseerGlobalAutoApprove.choice(in: defaults, identity: locations.identity, fallback: fallback)
                XCTAssertEqual(choice.stored, value)
                XCTAssertEqual(choice.enabled, value ?? true)
                XCTAssertEqual(defaults.mutations, before)
                XCTAssertNil(defaults.flushed)
            }
            let legacy = MemoryDefaults(["agentMode.delegation.autoApproveAllRequests": false])
            XCTAssertFalse(OverseerGlobalAutoApprove.choice(in: legacy, identity: locations.identity, fallback: fallback).enabled)
        }
    }

    @MainActor func testFreshOverseerApplySurvivesReopenAndUndoRestoresBuild86Off() async throws {
        let defaults = MemoryDefaults([:])
        let identity = release.identity
        _ = try MinibrainProfileBootstrap.open(locations: release, defaults: defaults)
        let receipt = try MinibrainProfileReceipt.requireReady(in: release.applicationSupportRoot, domain: release.preferencesDomain)
        let fallback = OverseerGlobalAutoApprove.fallback(for: receipt, identity: identity)
        let review = AgentFullAccessReview(
            store: AgentPermissionSecureStore(secureStrings: FakeSecurePlainStringStore(), notificationCenter: NotificationCenter()),
            connection: AgentsMapConnection(recordURL: AgentsMapConnection.recordURL(in: release)),
            choice: { OverseerGlobalAutoApprove.choice(in: defaults, identity: identity, fallback: fallback) },
            write: { defaults.values[build86OverseerKey] = $0 }
        )
        let preview = await review.preview(.none)
        let plan = try XCTUnwrap(preview)
        XCTAssertEqual(plan.overseer.stored, false)
        await review.apply(plan, excluding: ["Subagents"], availability: { .none })
        XCTAssertEqual(defaults.values[build86OverseerKey] as? Bool, true)
        // A ready receipt wins even if the initial lookup missed it. Setup completion is not creation.
        _ = try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults, startsFresh: true)
        XCTAssertTrue(try MinibrainProfileBootstrap.acknowledgeSetup(of: receipt.transactionID, locations: release))
        XCTAssertEqual(defaults.values[build86OverseerKey] as? Bool, true)
        await review.undo()
        XCTAssertEqual(defaults.values[build86OverseerKey] as? Bool, false)
        XCTAssertFalse(identity.authorityChoice("agentMode.delegation.autoApproveAllRequests", in: defaults, default: true))
    }

    func testLostProfileWithACustomFolderStopsUntilTheUserDecides() throws {
        let folder = sandbox.appendingPathComponent("Work").path
        let defaults = MemoryDefaults(["MinibrainCustomStorageURL": folder])
        XCTAssertThrowsError(try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults) { _ in
            XCTFail("Resolve orphaned storage before offering an import")
            return true
        }) {
            XCTAssertEqual($0 as? MinibrainProfileBootstrap.Failure, .orphanedCustomStorage(folder))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.applicationSupportRoot.path))
        XCTAssertNotNil(defaults.values["MinibrainCustomStorageURL"])
        XCTAssertEqual(defaults.mutations, 0)
        guard case .opened = try MinibrainProfileBootstrap.admit(nil, locations: release, defaults: defaults, discardsOrphanedStorage: true) else {
            return XCTFail("Recovery should admit the fresh profile when CE is absent")
        }
        XCTAssertNil(defaults.values["MinibrainCustomStorageURL"])
        XCTAssertEqual(defaults.flushed?[build86OverseerKey] as? Bool, false)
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
        XCTAssertEqual(defaults.values as NSDictionary, ["appearance": "dark", build86OverseerKey: false])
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
            let installed = "/Applications/\(MCPFilesystemIdentity.current.appBundleFileName)/Contents/MacOS/repoprompt-mcp"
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
            let moved = sandbox.appendingPathComponent("Downloads/\(MCPFilesystemIdentity.current.appBundleFileName)/Contents/MacOS/repoprompt-mcp").path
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

        func testEditsApplyByDefaultButHonorLegacyOptOut() {
            let defaults = UserDefaults.standard
            let plain = "agentModeAutoEditEnabled"
            let current = MCPFilesystemIdentity.current.authorityPreferenceKey(plain)
            let previousPlain = defaults.object(forKey: plain)
            let previousCurrent = defaults.object(forKey: current)
            defer {
                defaults.set(previousPlain, forKey: plain)
                defaults.set(previousCurrent, forKey: current)
            }

            defaults.removeObject(forKey: plain)
            defaults.removeObject(forKey: current)
            XCTAssertTrue(ApplyEditsApprovalStore.globalDefaultAutoEditEnabled())
            defaults.set(false, forKey: plain)
            XCTAssertFalse(ApplyEditsApprovalStore.globalDefaultAutoEditEnabled())
            defaults.set(true, forKey: current)
            XCTAssertTrue(ApplyEditsApprovalStore.globalDefaultAutoEditEnabled())
        }
    #endif
}

// MARK: - Importing a RepoPrompt CE profile

/// A disposable home folder with a RepoPrompt CE profile. Processes, preferences and free space are
/// made up, so nothing here looks at this Mac.
final class ImportFixture {
    /// Preference domains by name. No real domain is read or written.
    final class Preferences: @unchecked Sendable {
        var domains: [String: [String: Any]] = [:]
        var reads: [String] = []
        var saves = true

        var store: MakeWorkDefaultsMigration.Store {
            .init(
                readDomain: { name, _ in
                    self.reads.append(name)
                    return self.domains[name] ?? [:]
                },
                setValue: { key, value, name in self.domains[name, default: [:]][key] = value },
                synchronize: { _ in self.saves }
            )
        }
    }

    let home: URL
    let ce: AppProfileLocations
    let minibrain: AppProfileLocations
    let preferences = Preferences()
    var processes: [RunningProductScan.Process] = []
    var availableBytes = Int64.max
    var fileFlags: (String, UInt32) -> UInt32 = { $1 }
    var willBegin: (MinibrainProfileImporter.Step) throws -> Void = { _ in }

    init(in parent: URL = FileManager.default.temporaryDirectory) throws {
        home = parent.resolvingSymlinksInPath()
            .appendingPathComponent("mba-import-\(UUID().uuidString)", isDirectory: true)
        ce = AppProfileLocations(identity: .repoPromptCE(.release), homeDirectory: home)
        minibrain = AppProfileLocations(identity: .minibrainAgent(.release), homeDirectory: home)
        try FileManager.default.createDirectory(at: ce.applicationSupportRoot, withIntermediateDirectories: true)
    }

    func remove() throws {
        try FileManager.default.removeItem(at: home)
    }

    var runtime: URL {
        ce.applicationSupportRoot.appendingPathComponent(MinibrainImportPlanBuilder.runtimeDirectory(ce), isDirectory: true)
    }

    // MARK: Records

    @discardableResult
    func write(_ data: Data, _ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    @discardableResult
    func write(json value: Any, _ url: URL) throws -> URL {
        try write(JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), url)
    }

    func object(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func directory(_ name: String, _ id: UUID, in root: URL? = nil) -> URL {
        (root ?? ce.workspaceRoot).appendingPathComponent("Workspace-\(name)-\(id.uuidString)", isDirectory: true)
    }

    func imported(_ name: String, _ id: UUID) -> URL {
        directory(name, id, in: minibrain.workspaceRoot)
    }

    @discardableResult
    func workspace(_ name: String, _ id: UUID, at directory: URL? = nil, _ extra: [String: Any] = [:]) throws -> URL {
        try write(
            json: ["id": id.uuidString, "name": name].merging(extra) { $1 },
            (directory ?? self.directory(name, id)).appendingPathComponent("workspace.json")
        )
    }

    func catalog(_ documents: [(UUID, URL)], version: Int = 1, deletions: [Any] = []) throws {
        try write(json: [
            "version": version, "revision": 1, "updatedAt": 0, "deletions": deletions,
            "entries": documents.map { ["workspaceID": $0.0.uuidString, "fileURL": $0.1.absoluteString] }
        ] as [String: Any], runtime.appendingPathComponent("workspace-catalog.json"))
    }

    func tombstone(_ id: UUID, _ url: URL) -> [String: Any] {
        ["version": 1, "workspaceID": id.uuidString, "fileURL": url.absoluteString, "deletedAt": 0, "operation": [
            "operationID": UUID().uuidString, "fingerprint": "", "recordedAt": 0, "disposition": "applied", "catalogRevision": 1
        ] as [String: Any]]
    }

    func journal(_ id: UUID, _ url: URL, working: Data? = nil, pendingDigest: String? = nil, savedDigest: String? = nil, version: Int = 1) throws {
        let digest = try savedDigest ?? DomainContentDigest.sha256(exists(url) ? Data(contentsOf: url) : Data())
        var record: [String: Any] = [
            "version": version, "workspaceID": id.uuidString, "fileURL": url.absoluteString, "savedDigest": digest, "updatedAt": 0,
            "revisions": ["workingRevision": 1, "savedRevision": 0], "contextRevisions": [Any](), "contextDigests": [Any](),
            "contextTombstones": [Any](), "operations": [Any]()
        ]
        record["workingDocument"] = working?.base64EncodedString()
        record["pendingSave"] = pendingDigest.map { ["operationID": UUID().uuidString, "documentDigest": $0] }
        try write(json: record, runtime.appendingPathComponent("working-journals/\(id.uuidString).json"))
    }

    @discardableResult
    func session(_ id: UUID, in directory: URL, workspace: UUID, name: String = "Chat", _ extra: [String: Any] = [:]) throws -> URL {
        let url = directory.appendingPathComponent("AgentSessions/AgentSession-\(id.uuidString).json")
        let session = AgentSession(id: id, workspaceID: workspace, name: name, fileURL: url)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        return try write(json: record.merging(extra) { $1 }, url)
    }

    @discardableResult
    func chat(_ id: UUID, in directory: URL, workspace: UUID, name: String = "Oracle", _ extra: [String: Any] = [:]) throws -> URL {
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ChatSession(id: id, workspaceID: workspace, name: name))) as? [String: Any])
        return try write(json: record.merging(extra) { $1 }, directory.appendingPathComponent("Chats/ChatSession-\(id.uuidString).json"))
    }

    func continuity(_ mutations: [OverseerContinuityMutation]) throws {
        let url = ce.applicationSupportRoot.appendingPathComponent("Overseer/continuity.sqlite")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        _ = try OverseerContinuityStore(databaseURL: url, profile: ce.identity.overseerProfileName)
            .commit(operationID: UUID(), origin: "fixture", mutations: mutations)
    }

    static func manageLink(_ observer: UUID, _ target: UUID) throws -> OverseerContinuityMutation {
        let payload = ["observerSessionID": observer.uuidString, "targetSessionID": target.uuidString]
        return try .put(.init(
            kind: .link, id: "\(observer.uuidString):\(target.uuidString)", ownerID: observer.uuidString, anchorID: target.uuidString,
            payload: JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
        ), expectedRevision: nil)
    }

    // MARK: Importing

    var environment: MinibrainProfileImporter.Environment {
        .init(
            processes: { self.processes }, applications: { [] }, fileFlags: { self.fileFlags($0, $1) },
            availableBytes: { _ in self.availableBytes }, preferences: preferences.store, willBegin: { try self.willBegin($0) }
        )
    }

    func importer(_ control: MinibrainImportControl = .init()) throws -> MinibrainProfileImporter {
        try MinibrainProfileImporter(
            destination: minibrain, lease: .acquire(locations: minibrain, exclusive: true), environment: environment, control: control
        )
    }

    func plan(
        confirming folders: Set<URL> = [], control: MinibrainImportControl = .init()
    ) throws -> MinibrainImportPlanBuilder.Outcome {
        try importer(control).plan(domain: "com.repoprompt.ce", confirmedFolders: folders)
    }

    func readyPlan(confirming folders: Set<URL> = [], control: MinibrainImportControl = .init()) throws -> MinibrainImportPlan {
        guard case let .ready(plan) = try plan(confirming: folders, control: control) else {
            XCTFail("The fixture needs a folder confirmed")
            throw CocoaError(.userCancelled)
        }
        return plan
    }

    @discardableResult
    func publish(
        confirming folders: Set<URL> = [], control: MinibrainImportControl = .init(), willPublish: () throws -> Void = {}
    ) throws -> MinibrainImportReport {
        // One lease at a time, so the plan comes first.
        let plan = try readyPlan(confirming: folders, control: control)
        return try importer(control).run(plan, willPublish: willPublish)
    }

    func finish(keepsExisting: Bool = false, didWrite: (String) throws -> Void = { _ in }) throws {
        try MinibrainImportPreferences.finish(minibrain, store: preferences.store, keepsExisting: keepsExisting, didWrite: didWrite)
    }

    func receipt() throws -> MinibrainProfileReceipt? {
        try MinibrainProfileReceipt.load(from: minibrain.applicationSupportRoot, domain: minibrain.preferencesDomain)
    }

    // MARK: Evidence

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func files(below root: URL) throws -> Set<String> {
        try Set(FileManager.default.subpathsOfDirectory(atPath: root.path).filter { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory) && !isDirectory.boolValue
        })
    }

    /// Names, identities, modes, times and bytes of everything below `roots`, but not when it was read.
    func fingerprint(_ roots: [URL]) throws -> [String] {
        try roots.flatMap { root in
            try ([""] + FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()).map { path in
                let url = root.appendingPathComponent(path)
                var status = stat()
                guard lstat(url.path, &status) == 0 else { throw CocoaError(.fileReadUnknown) }
                let bytes = status.st_mode & S_IFMT == S_IFREG && status.st_mode & 0o400 != 0 ? try Data(contentsOf: url).base64EncodedString() : ""
                return "\(path) \(status.st_ino) \(status.st_mode) \(status.st_nlink) \(status.st_size) \(status.st_mtimespec) \(status.st_ctimespec) \(bytes)"
            }
        }
    }

    /// Runs `body` and requires that the source is untouched and nothing half-finished remains.
    func leavingSourceUntouched(
        _ roots: [URL] = [], file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void
    ) throws {
        let roots = [ce.applicationSupportRoot] + roots
        let before = try fingerprint(roots)
        let domain = preferences.domains["com.repoprompt.ce"] as NSDictionary?
        try body()
        XCTAssertEqual(try fingerprint(roots), before, "The source changed", file: file, line: line)
        XCTAssertEqual(preferences.domains["com.repoprompt.ce"] as NSDictionary?, domain, file: file, line: line)
        XCTAssertFalse(exists(minibrain.recoveryRoot), "A stage was left behind", file: file, line: line)
    }
}

/// What the app decides before it opens a profile, and what the user is asked.
final class MinibrainProfileAdmissionTests: XCTestCase {
    /// Answers the panels from a script and records what they were shown.
    @MainActor private final class Script: MinibrainImportInterface {
        var choices: [MinibrainImportController.Choice]
        var recoveries: [MinibrainImportController.Recovery] = []
        var confirmsPlan = true
        var shownDomains: [[MinibrainImportController.Domain]] = []
        var shownFolders: [[URL]] = []
        var shownPlans: [String] = []
        var errors: [Error] = []
        /// Finished work, still referenced as a worker thread may do for a moment.
        private var finished: [Any] = []

        init(_ choices: [MinibrainImportController.Choice]) {
            self.choices = choices
        }

        func chooseSetup() -> MinibrainImportController.Choice {
            choices.isEmpty ? .quit : choices.removeFirst()
        }

        func chooseDomain(_ domains: [MinibrainImportController.Domain]) -> String? {
            shownDomains.append(domains)
            return domains.first?.name
        }

        func confirm(folders: [URL]) -> Bool {
            shownFolders.append(folders)
            return true
        }

        func confirm(_ plan: MinibrainImportPlan) -> Bool {
            shownPlans.append(MinibrainImportPanels.summary(plan))
            return confirmsPlan
        }

        func perform<Value>(
            _: String, control _: MinibrainImportControl,
            _ work: @escaping (@escaping (MinibrainProfileImporter.Progress) -> Void) throws -> Value
        ) throws -> Value {
            finished.append(work)
            return try work { _ in }
        }

        func recover(from error: Error) -> MinibrainImportController.Recovery {
            errors.append(error)
            return recoveries.isEmpty ? .quit : recoveries.removeFirst()
        }
    }

    private var fixture: ImportFixture!

    override func setUpWithError() throws {
        fixture = try ImportFixture()
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    @MainActor private func decide(_ script: Script) -> MinibrainImportController.Decision {
        var controller = MinibrainImportController(locations: fixture.minibrain) {}
        controller.interface = script
        controller.environment = fixture.environment
        return controller.offerSetup()
    }

    @MainActor func testSourcePreferencesAreNotReadUntilTheUserAsksForACopy() throws {
        XCTAssertEqual(decide(Script([.startFresh])), .startFresh)
        XCTAssertEqual(decide(Script([.quit])), .quit)
        XCTAssertEqual(fixture.preferences.reads, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.minibrain.applicationSupportRoot.deletingLastPathComponent().path), [
            "RepoPrompt CE"
        ])
    }

    @MainActor func testRunningSourceBlocksTheCopyButNotAFreshStart() throws {
        try fixture.workspace("Work", UUID())
        fixture.processes = [.init(
            pid: 4242, startedAt: 1, executable: .file("/Applications/RepoPrompt CE.app/Contents/MacOS/RepoPrompt"), files: .visible(writable: [], hidden: 0)
        )]
        let script = Script([.importCopy])
        script.recoveries = [.checkAgain, .startFresh]
        try fixture.leavingSourceUntouched {
            XCTAssertEqual(decide(script), .startFresh)
        }
        XCTAssertEqual(script.errors.count, 2, "Check Again looks again")
        for error in script.errors {
            XCTAssertTrue(error.localizedDescription.contains("PID 4242"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("/Applications/RepoPrompt CE.app"), error.localizedDescription)
        }
        XCTAssertNil(try fixture.receipt())
    }

    @MainActor func testConfirmedCopyIsPublishedAfterEveryFolderWasShown() throws {
        let id = UUID()
        let folder = fixture.home.appendingPathComponent("Elsewhere", isDirectory: true)
        let document = try fixture.workspace("Work", id, at: folder)
        try fixture.catalog([(id, document)])
        fixture.preferences.domains["com.pvncher.repoprompt.ce"] = ["GlobalCustomStorageURL": "/old/folder"]
        let script = Script([.importCopy, .importCopy])

        script.confirmsPlan = false
        script.choices.append(.quit)
        script.choices.remove(at: 1)
        XCTAssertEqual(decide(script), .quit, "Declining the plan returns to the choice")
        XCTAssertNil(try fixture.receipt())

        script.confirmsPlan = true
        script.choices = [.importCopy]
        guard case let .imported(report) = decide(script) else { return XCTFail("Not imported") }
        XCTAssertEqual(report.counts.workspaces, 1)
        XCTAssertEqual(script.shownFolders, [[folder], [folder]])
        XCTAssertEqual(script.shownDomains.last, [
            .init(name: "com.repoprompt.ce", customFolder: nil), .init(name: "com.pvncher.repoprompt.ce", customFolder: "/old/folder")
        ])
        XCTAssertTrue(try XCTUnwrap(script.shownPlans.last).contains(folder.path))
        XCTAssertEqual(try fixture.receipt()?.phase, .pendingPreferences)
        XCTAssertTrue(script.errors.isEmpty)
        XCTAssertNoThrow(try fixture.finish(), "The profile is free as soon as the import ends")
    }

    @MainActor func testSettingsThatDisagreeAlreadyAreKeptOnlyIfTheUserSaysSo() throws {
        let policy = WindowStatesManager.startupRestorePolicyDefaultsKey, legacy = WindowStatesManager.autoRestoreDefaultsKey
        let domain = fixture.minibrain.preferencesDomain
        let existing: [String: Any] = [policy: WindowStartupRestorePolicy.workspaceChooser.rawValue, legacy: true]
        try fixture.workspace("Work", UUID())
        fixture.preferences.domains["com.repoprompt.ce"] = [policy: WindowStartupRestorePolicy.allSavedWindows.rawValue, legacy: true]
        fixture.preferences.domains[domain] = existing
        let script = Script([.importCopy])
        script.recoveries = [.checkAgain, .keepCurrentSettings]
        guard case .imported = decide(script) else { return XCTFail("Not imported") }
        XCTAssertEqual(script.errors.map { $0 as? MinibrainImportFailure }, Array(repeating: .preferenceConflict([policy, legacy]), count: 2))
        try fixture.finish()
        XCTAssertEqual(fixture.preferences.domains[domain] as NSDictionary?, existing as NSDictionary)
    }

    /// The rename succeeded and something after it failed. Saying "nothing was imported" would be wrong.
    @MainActor func testFailureAfterPublicationReturnsToTheProfileCheck() throws {
        try fixture.workspace("Work", UUID())
        let state = fixture.minibrain.applicationSupportRoot
        fixture.willBegin = { step in
            guard step == .publication else { return }
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        }
        XCTAssertEqual(decide(Script([.importCopy])), .profileAppeared)
    }

    func testChooserStaysDueThroughRestartsUntilItWasShown() throws {
        try fixture.workspace("Work", UUID())
        try fixture.publish()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "mba-import-\(UUID().uuidString)"))
        func restart() throws -> MinibrainProfileBootstrap.Admission {
            try MinibrainProfileBootstrap.admit(fixture.receipt(), locations: fixture.minibrain, defaults: defaults) { _ in
                XCTFail("Recovery must not recheck the source")
                return false
            }
        }
        guard case .finishPreferences = try restart() else { return XCTFail("Import must finish before admission") }
        try fixture.finish()
        for _ in 0 ..< 2 {
            guard case .opened = try restart() else { return XCTFail("Expected the imported profile") }
            let receipt = try XCTUnwrap(fixture.receipt())
            XCTAssertEqual(receipt.chooserPending, true)
            XCTAssertNil(receipt.setupPending)
            XCTAssertNil(receipt.requiresOverseerOptIn)
            XCTAssertFalse(try MinibrainProfileBootstrap.acknowledgeSetup(of: receipt.transactionID, locations: fixture.minibrain))
            XCTAssertEqual(try fixture.receipt(), receipt)
        }
        let before = try XCTUnwrap(fixture.receipt())
        try MinibrainProfileBootstrap.acknowledgeChooser(of: UUID(), locations: fixture.minibrain)
        XCTAssertEqual(try fixture.receipt(), before, "The window belonged to another profile")
        try MinibrainProfileBootstrap.acknowledgeChooser(of: before.transactionID, locations: fixture.minibrain)
        XCTAssertEqual(try fixture.receipt(), before.acknowledgingChooser())
        XCTAssertNil(try fixture.receipt()?.chooserPending)
        XCTAssertNoThrow(try MinibrainProfileBootstrap.acknowledgeChooser(of: before.transactionID, locations: fixture.minibrain))
        _ = try MinibrainProfileBootstrap.open(locations: fixture.minibrain, defaults: defaults)
    }

    /// After a crash between publishing and the first launch, only the profile knows what was copied.
    func testCompletionIsReportedFromTheProfileThatWasPublished() throws {
        try fixture.workspace("Work", UUID())
        let report = try fixture.publish()
        try fixture.finish()
        let receipt = try XCTUnwrap(fixture.receipt())
        func shown(_ known: MinibrainImportReport?) -> MinibrainImportReport? {
            MinibrainProfileBootstrap.completionReport(known, receipt, locations: fixture.minibrain)
        }
        XCTAssertEqual(shown(nil), report)
        XCTAssertEqual(shown(report), report)
        XCTAssertEqual(shown(.init(transactionID: UUID())), report, "Another import's report")

        let url = fixture.minibrain.applicationSupportRoot.appendingPathComponent(MinibrainImportReport.fileName)
        let stored = try fixture.object(url)
        for change in [["transactionID": UUID().uuidString], ["version": 2], ["counts": "none"]] as [[String: Any]] {
            try fixture.write(json: stored.merging(change) { $1 }, url)
            XCTAssertNil(shown(nil), "\(change)")
        }
    }

    @MainActor func testUserIsToldWhatIsSharedAndWhatIsNot() throws {
        let terms = MinibrainImportPanels.terms(source: "Old", product: "New")
        for text in [
            "same IDs", "starts a new session with the AI provider", "chat, models, providers and automation",
            "keep their Auto-wake and edit-review choices, but Keep-alive is off",
            "Links are kept as history only", "Conversations no longer own the ones they started",
            "App-wide permissions are not copied", "By default, New gives Overseers full access",
            "new conversations apply edits without review. You can change both",
            "New creates its own device identity and MCP configuration"
        ] {
            XCTAssertTrue(terms.replacingOccurrences(of: "\n", with: " ").contains(text), text)
        }
        try fixture.workspace("Work", UUID())
        try fixture.write(json: [String: Any](), fixture.ce.applicationSupportRoot.appendingPathComponent("Settings/other.json"))
        let summary = try MinibrainImportPanels.summary(fixture.readyPlan())
        let details = try MinibrainImportPanels.details(fixture.publish())
        for group in ["chat", "models", "providers", "automation"] {
            XCTAssertTrue(summary.contains("Settings: " + group), summary)
            XCTAssertTrue(details.contains("Settings: " + group), details)
        }
    }

    /// The worker waits for the main thread, so this finishes only if the panel keeps it responsive.
    @MainActor func testMainThreadStaysResponsiveWhileTheWorkerRuns() throws {
        let control = MinibrainImportControl()
        let handled = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { handled.signal() }
        let ranOnMain = try MinibrainImportPanels().perform("Test", control: control) { progress in
            progress(.init(completedBytes: 1, totalBytes: 2))
            guard handled.wait(timeout: .now() + 20) == .success else { throw CocoaError(.userCancelled) }
            return Thread.isMainThread
        }
        XCTAssertFalse(ranOnMain)
        XCTAssertThrowsError(try MinibrainImportPanels().perform("Test", control: control) { _ in
            control.stop()
            try control.check()
        }) { XCTAssertTrue($0 is MinibrainImportControl.Cancelled) }
    }

    @MainActor func testSavedWindowsAreProtectedForOneLaunch() {
        RepoPromptApplication.protectSavedWindowsForThisLaunch()
        XCTAssertTrue(RepoPromptApplication.takeWindowSessionLaunchMigration().isProtectedChooser)
        XCTAssertFalse(RepoPromptApplication.takeWindowSessionLaunchMigration().isProtectedChooser)
    }

    @MainActor func testChooserCountsAsShownOnlyInAVisibleWindow() {
        var (isPresented, reports) = (false, 0)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = WindowPresentationObserver.ObserverView(onPresented: { reports += 1 }, isPresented: { _ in isPresented })
        window.contentView?.addSubview(view)
        func change() {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        change()
        XCTAssertEqual(reports, 0)
        isPresented = true
        change()
        change()
        XCTAssertEqual(reports, 1)
    }
}

/// Which records an import trusts, which it refuses, and what it never looks at.
final class MinibrainImportPlanTests: XCTestCase {
    private var fixture: ImportFixture!

    override func setUpWithError() throws {
        fixture = try ImportFixture()
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    private func names(_ folders: Set<URL> = []) throws -> [String] {
        try fixture.readyPlan(confirming: folders).workspaces.map(\.name).sorted()
    }

    private func failure(_ folders: Set<URL> = []) -> MinibrainImportFailure? {
        do {
            _ = try fixture.plan(confirming: folders)
            return nil
        } catch { return error as? MinibrainImportFailure }
    }

    private static func entry(_ id: UUID, _ name: String) -> [String: Any] {
        ["id": id.uuidString, "name": name, "isSystemWorkspace": false, "isHiddenInMenus": false]
    }

    private func bytes(_ id: UUID, _ name: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "name": name])
    }

    func testMissingSourceIsReported() throws {
        try FileManager.default.removeItem(at: fixture.ce.applicationSupportRoot)
        XCTAssertEqual(failure(), .noSource(fixture.ce.applicationSupportRoot.path))
        try FileManager.default.createDirectory(at: fixture.ce.applicationSupportRoot, withIntermediateDirectories: true)
        XCTAssertEqual(try names(), [], "An empty profile can be copied")
    }

    func testCatalogOutranksTheIndexWhichCountsOnlyWithoutACatalog() throws {
        let (listed, indexed) = (UUID(), UUID())
        let index = fixture.ce.workspaceRoot.appendingPathComponent("workspacesIndex.json")
        try fixture.workspace("Indexed", indexed)
        try fixture.write(json: [Self.entry(indexed, "Indexed")], index)
        XCTAssertEqual(try names(), ["Indexed"])

        try fixture.catalog([(listed, fixture.workspace("Listed", listed))])
        XCTAssertEqual(try names(), ["Listed"])
        try fixture.write(Data("broken".utf8), index)
        XCTAssertEqual(try names(), ["Listed"], "An obsolete index is never read")

        let catalog = fixture.runtime.appendingPathComponent("workspace-catalog.json")
        try fixture.write(Data("broken".utf8), catalog)
        XCTAssertEqual(failure(), .unreadable(catalog.path))
        try fixture.catalog([], version: 2)
        XCTAssertEqual(failure(), .unsupportedVersion(catalog.path, 2))
    }

    /// The order the runtime itself uses to decide which bytes are current.
    func testJournalDecidesWhichDocumentIsCurrent() throws {
        let id = UUID()
        let url = try fixture.workspace("Saved", id)
        try fixture.catalog([(id, url)])
        let saved = try Data(contentsOf: url)
        let digest = DomainContentDigest.sha256(saved)

        try fixture.journal(id, url, working: bytes(id, "Working"), pendingDigest: digest)
        XCTAssertEqual(try names(), ["Saved"], "The interrupted save had reached the disk")
        try fixture.journal(id, url, working: bytes(id, "Working"), pendingDigest: "other")
        XCTAssertEqual(try names(), ["Working"])
        try fixture.journal(id, url)
        XCTAssertEqual(try names(), ["Saved"])

        try fixture.journal(id, url, pendingDigest: "other")
        XCTAssertEqual(failure(), .diverged(url.path), "Neither version is known to be current")
        try fixture.journal(id, url, working: bytes(id, "Working"), savedDigest: "older")
        XCTAssertEqual(failure(), .diverged(url.path), "The document was changed behind the unsaved version")
        try fixture.journal(id, url, working: saved, savedDigest: "older")
        XCTAssertEqual(try names(), ["Saved"], "Equal versions cannot disagree")
        try fixture.journal(id, url, savedDigest: "older")
        XCTAssertEqual(try names(), ["Saved"], "Only one version exists")
        try fixture.journal(id, url, working: bytes(UUID(), "Working"))
        XCTAssertEqual(failure(), .conflicting(url.path))
        try fixture.journal(id, url.deletingLastPathComponent().appendingPathComponent("Other/workspace.json"), working: bytes(id, "Working"))
        XCTAssertEqual(failure(), .conflicting(url.path))
        try fixture.journal(id, url, version: 2)
        XCTAssertEqual(failure(), .unsupportedVersion(fixture.runtime.appendingPathComponent("working-journals/\(id.uuidString).json").path, 2))
    }

    func testJournalAloneRestoresAWorkspaceUnlessItWasDeleted() throws {
        let (kept, deleted, buried) = (UUID(), UUID(), UUID())
        for (id, name) in [(kept, "Kept"), (deleted, "Deleted"), (buried, "Buried")] {
            try fixture.journal(id, fixture.directory(name, id).appendingPathComponent("workspace.json"), working: bytes(id, name))
        }
        let url = fixture.directory("Deleted", deleted).appendingPathComponent("workspace.json")
        try fixture.catalog([], deletions: [fixture.tombstone(deleted, url)])
        try fixture.write(json: fixture.tombstone(buried, url), fixture.runtime.appendingPathComponent("deletion-tombstones/\(buried.uuidString).json"))
        XCTAssertEqual(try names(), ["Kept"])
        try fixture.publish()
        XCTAssertEqual(try fixture.object(fixture.imported("Kept", kept).appendingPathComponent("workspace.json"))["name"] as? String, "Kept")
    }

    func testStaleEntryIsReportedButHistoryWithoutADocumentStops() throws {
        let id = UUID()
        let directory = fixture.directory("Gone", id)
        try fixture.catalog([(id, directory.appendingPathComponent("workspace.json"))])
        XCTAssertEqual(try fixture.readyPlan().omissions, [.init(item: id.uuidString, reason: .unavailable)])
        try fixture.session(UUID(), in: directory, workspace: id)
        XCTAssertEqual(failure(), .ambiguousHistory(directory.path))
    }

    /// Such names differ only in case, so the fixture needs a volume that tells them apart.
    func testOneWorkspaceCannotHoldAConversationTwice() throws {
        func hdiutil(_ arguments: String...) throws -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments + ["-quiet"]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let volume = fixture.home.appendingPathComponent("volume", isDirectory: true)
        let image = fixture.home.appendingPathComponent("image.sparseimage")
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        guard try hdiutil("create", "-size", "16m", "-type", "SPARSE", "-fs", "Case-sensitive APFS", image.path),
              try hdiutil("attach", "-nobrowse", "-mountpoint", volume.path, image.path)
        else { throw XCTSkip("This environment cannot mount a disk image") }
        defer { XCTAssertTrue(try hdiutil("detach", "-force", volume.path)) }

        let sensitive = try ImportFixture(in: volume)
        let id = UUID()
        let document = try sensitive.workspace("Work", id)
        try sensitive.catalog([(id, document)])
        for write in [
            { try sensitive.session(UUID(), in: document.deletingLastPathComponent(), workspace: id) },
            { try sensitive.chat(UUID(), in: document.deletingLastPathComponent(), workspace: id) }
        ] {
            let record = try write()
            XCTAssertNoThrow(try sensitive.plan())
            let twin = record.deletingLastPathComponent().appendingPathComponent(record.lastPathComponent.replacingOccurrences(
                of: record.lastPathComponent.suffix(41), with: record.lastPathComponent.suffix(41).lowercased()
            ))
            try FileManager.default.copyItem(at: record, to: twin)
            XCTAssertThrowsError(try sensitive.plan()) {
                XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .collision(record.deletingLastPathComponent().path))
            }
            try FileManager.default.removeItem(at: twin)
        }
    }

    func testTwoWorkspacesCannotShareAFolderOrAnID() throws {
        let (first, second) = (UUID(), UUID())
        let urls = try [(first, fixture.workspace("First", first)), (second, fixture.workspace("Second", second))]
        try fixture.catalog([urls[0], (second, urls[0].1)])
        guard case .conflicting = failure() else { return XCTFail("Two workspaces share a folder") }
        try fixture.write(json: [Self.entry(first, "A"), Self.entry(first, "B")], fixture.ce.workspaceRoot.appendingPathComponent("workspacesIndex.json"))
        try FileManager.default.removeItem(at: fixture.runtime.appendingPathComponent("workspace-catalog.json"))
        guard case .conflicting = failure() else { return XCTFail("One ID is listed twice") }
    }

    func testFoldersOutsideTheProfileAreReadOnlyAfterConfirmation() throws {
        let id = UUID()
        let folder = fixture.home.appendingPathComponent("Custom", isDirectory: true)
        fixture.preferences.domains["com.repoprompt.ce"] = ["GlobalCustomStorageURL": folder.path]
        let directory = fixture.directory("Work", id, in: folder)
        try fixture.workspace("Work", id, at: directory, ["customStoragePath": directory.absoluteString])
        try fixture.write(json: [Self.entry(id, "Work")], folder.appendingPathComponent("workspacesIndex.json"))
        var touched: [String] = []
        fixture.fileFlags = { path, flags in
            if path.hasPrefix(folder.path) { touched.append(path) }
            return flags
        }
        guard case .needsConfirmation([folder]) = try fixture.plan() else { return XCTFail("Not asked") }
        XCTAssertEqual(touched, [])
        XCTAssertEqual(try names([folder]), ["Work"])
        let unlisted = UUID()
        let forgotten = fixture.directory("Forgotten", unlisted, in: folder)
        try fixture.workspace("Forgotten", unlisted, at: forgotten)
        XCTAssertEqual(try fixture.readyPlan(confirming: [folder]).omissions, [.init(item: "Workspaces/" + forgotten.lastPathComponent, reason: .unavailable)])
        try fixture.leavingSourceUntouched([folder]) { try fixture.publish(confirming: [folder]) }
        let copy = try fixture.object(fixture.imported("Work", id).appendingPathComponent("workspace.json"))
        XCTAssertNil(copy["customStoragePath"])
    }

    func testVanishedFoldersAreLeftBehindWithoutAsking() throws {
        let (gone, kept) = (UUID(), UUID())
        let vanished = fixture.home.appendingPathComponent("T/Tests-1", isDirectory: true)
        let present = fixture.home.appendingPathComponent("code/app", isDirectory: true)
        let stale = (gone, vanished.appendingPathComponent("workspace.json"))
        try fixture.journal(gone, stale.1)
        try fixture.catalog([stale])
        let omission = MinibrainImportReport.Omission(item: gone.uuidString, reason: .unavailable)
        XCTAssertEqual(try fixture.readyPlan().omissions, [omission])

        try fixture.catalog([stale, (kept, fixture.workspace("App", kept, at: present))])
        guard case .needsConfirmation([present]) = try fixture.plan() else { return XCTFail("Asks only about the folder that is there") }
        XCTAssertEqual(try names([present]), ["App"])

        // A folder that comes back holds something the user was never asked about.
        fixture.willBegin = { step in
            if step == .verification { try FileManager.default.createDirectory(at: vanished, withIntermediateDirectories: true) }
        }
        XCTAssertThrowsError(try fixture.publish(confirming: [present])) {
            XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .changed(vanished.path))
        }
        fixture.willBegin = { _ in }
        guard case .needsConfirmation = try fixture.plan(confirming: [present]) else { return XCTFail("Not asked") }
        try FileManager.default.removeItem(at: vanished)
        XCTAssertEqual(try fixture.publish(confirming: [present]).omissions, [omission])
    }

    /// Nobody agreed to read it, so from the moment it was missing nothing in it is looked at.
    func testAVanishedFolderThatComesBackIsNotReadBeforeTheImportStops() throws {
        // The first one is inspected after the missing folder was looked for and before its document is.
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))
        let gone = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF"))
        let trigger = try fixture.workspace("Work", first)
        let direct = fixture.home.appendingPathComponent("T/Tests-1", isDirectory: true)
        let custom = fixture.home.appendingPathComponent("Custom", isDirectory: true)
        fixture.preferences.domains["com.repoprompt.ce"] = ["GlobalCustomStorageURL": custom.path]
        for (root, directory) in [(direct, direct), (custom, fixture.directory("Back", gone, in: custom))] {
            for working in try [nil, bytes(gone, "Restored")] {
                let document = directory.appendingPathComponent("workspace.json")
                try fixture.catalog([(first, trigger), (gone, document)])
                try fixture.journal(gone, document, working: working)
                func comeBack() {
                    do {
                        try fixture.workspace("Back", gone, at: directory)
                        try fixture.session(UUID(), in: directory, workspace: gone)
                    } catch { XCTFail("\(error)") }
                }
                var touched: [String] = []
                fixture.fileFlags = { path, flags in
                    if path == trigger.path, !self.fixture.exists(root) { comeBack() }
                    if path.contains("/\(root.lastPathComponent)/") { touched.append(path) }
                    return flags
                }
                let plan = try fixture.readyPlan()
                XCTAssertTrue(fixture.exists(document), "It came back while the plan was made")
                XCTAssertEqual(plan.workspaces.map(\.name), working == nil ? ["Work"] : ["Work", "Restored"])
                XCTAssertEqual(plan.conversationCount, 0)
                XCTAssertThrowsError(try fixture.importer().run(plan)) {
                    XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .changed(root.path))
                }
                XCTAssertEqual(touched, [])
                XCTAssertFalse(fixture.exists(fixture.minibrain.applicationSupportRoot))
                fixture.fileFlags = { $1 }
                try FileManager.default.removeItem(at: root)
            }
        }
    }

    /// Following the link would change what is staged: the checkout it leads to belongs to RepoPrompt CE,
    /// and references into it would be taken for references into the restored workspace.
    func testALinkInAVanishedFolderThatComesBackIsNotFollowed() throws {
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000000"))
        let gone = try XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF"))
        let session = UUID()
        let custom = fixture.home.appendingPathComponent("Custom", isDirectory: true)
        let directory = fixture.directory("Back", gone, in: custom)
        let document = directory.appendingPathComponent("workspace.json")
        let checkout = fixture.home.appendingPathComponent("code/.repoprompt-worktrees/app", isDirectory: true)
        let image = try fixture.write(Data([1]), checkout.appendingPathComponent("AgentSessions/image.png"))
        fixture.preferences.domains["com.repoprompt.ce"] = ["GlobalCustomStorageURL": custom.path]

        let trigger = try fixture.workspace("Work", first)
        var item = AgentChatItem(kind: .user, text: "")
        item.attachments = [image, directory.appendingPathComponent("AgentSessions/image.png")].map { .init(source: .localFile(path: $0.path)) }
        let items = try JSONSerialization.jsonObject(with: JSONEncoder().encode([AgentChatItemPersist(from: item)]))
        try fixture.session(session, in: trigger.deletingLastPathComponent(), workspace: first, ["items": items, "fileURL": image.absoluteString])
        try fixture.catalog([(first, trigger), (gone, document)])
        try fixture.journal(gone, document, working: JSONSerialization.data(withJSONObject: [
            "id": gone.uuidString, "name": "Restored", "repoPaths": [directory.path]
        ]))
        func comeBack() {
            do {
                try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: checkout)
            } catch { XCTFail("\(error)") }
        }
        fixture.fileFlags = { path, flags in
            if path == trigger.path, !self.fixture.exists(custom) { comeBack() }
            return flags
        }
        let plan = try fixture.readyPlan()
        XCTAssertTrue(fixture.exists(directory), "It came back while the plan was made")

        var staged: [String: Data] = [:]
        fixture.willBegin = { step in
            guard step == .verification else { return }
            let stage = self.fixture.minibrain.recoveryRoot
            for path in try self.fixture.files(below: stage) {
                staged[(path as NSString).lastPathComponent] = try Data(contentsOf: stage.appendingPathComponent(path))
                if path.hasSuffix("Restored-\(gone.uuidString)/workspace.json") {
                    staged["restored"] = try Data(contentsOf: stage.appendingPathComponent(path))
                }
            }
        }
        XCTAssertThrowsError(try fixture.importer().run(plan)) {
            XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .changed(custom.path))
        }
        let restored = try JSONSerialization.jsonObject(with: XCTUnwrap(staged["restored"])) as? [String: Any]
        XCTAssertEqual(restored?["repoPaths"] as? [String], [directory.path])
        let copy = try JSONDecoder().decode(AgentSession.self, from: XCTUnwrap(staged["AgentSession-\(session.uuidString).json"]))
        XCTAssertEqual(copy.fileURL?.path, image.path)
        XCTAssertEqual(copy.items.first?.attachments.first?.source, .localFile(path: image.path))
        guard case let .localFile(lost) = copy.items.first?.attachments.last?.source else { return XCTFail("No reference") }
        XCTAssertTrue(lost.hasPrefix(fixture.minibrain.applicationSupportRoot.path + "/Not Imported/"), lost)
        XCTAssertFalse(fixture.exists(fixture.minibrain.applicationSupportRoot))
    }

    func testVanishedFoldersAreNotListedAsReadAndTheirLostHistoryIsReported() throws {
        let (restored, gone, draft) = (UUID(), UUID(), UUID())
        let vanished = fixture.home.appendingPathComponent("T", isDirectory: true)
        let document = vanished.appendingPathComponent("Tests-1/workspace.json")
        try fixture.catalog([(restored, document), (gone, vanished.appendingPathComponent("Tests-2/workspace.json"))])
        try fixture.journal(restored, document, working: bytes(restored, "Restored"))
        // Never saved, so it has no history to lose.
        try fixture.journal(draft, fixture.directory("Draft", draft).appendingPathComponent("workspace.json"), working: bytes(draft, "Draft"))

        let plan = try fixture.readyPlan()
        XCTAssertEqual(plan.workspaces.map(\.name).sorted(), ["Draft", "Restored"])
        let history = "Workspaces/\(fixture.directory("Restored", restored).lastPathComponent): conversations"
        XCTAssertEqual(Set(plan.omissions.map(\.item)), [gone.uuidString, history])
        XCTAssertEqual(plan.omissions.map(\.reason), [.unavailable, .unavailable])
        let summary = MinibrainImportPanels.summary(plan)
        XCTAssertTrue(summary.contains("Read from:\n  " + fixture.ce.applicationSupportRoot.path), summary)
        XCTAssertFalse(summary.contains(vanished.path), summary)
        XCTAssertTrue(summary.contains(history), summary)

        XCTAssertEqual(try fixture.publish().omissions, plan.omissions)
        let report = fixture.minibrain.applicationSupportRoot.appendingPathComponent("import-report.json")
        XCTAssertFalse(try String(contentsOf: report, encoding: .utf8).contains(fixture.home.path))
    }

    /// Normalizing first would turn these into ordinary paths on this Mac.
    func testLocationsThatAreNotPlainPathsOnThisMacAreRefused() throws {
        let id = UUID()
        let index = fixture.ce.workspaceRoot.appendingPathComponent("workspacesIndex.json")
        let root = fixture.ce.applicationSupportRoot.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        var touched: [String] = []
        fixture.fileFlags = { path, flags in
            if path.contains("/W/") || path.hasSuffix("/W") { touched.append(path) }
            return flags
        }
        for location in [
            "file://server\(root)/Workspaces/W", "file://\(root)/Workspaces/../../W", "file://\(root)/./Workspaces/W",
            "file://\(root)/Workspaces/%2e%2e/W", "file://\(root)/Workspaces%2F..%2FW", "file://\(root)/Workspaces/W?x=1", "https://server/W"
        ] {
            let folder = try XCTUnwrap(URL(string: location))
            let document = location.hasSuffix("?x=1") ? folder : folder.appendingPathComponent("workspace.json")
            let expected = MinibrainImportFailure.unsafeLocation(document.absoluteString)
            try fixture.catalog([(id, document)])
            XCTAssertEqual(failure(), expected, "Catalog")
            try FileManager.default.removeItem(at: fixture.runtime)
            try fixture.journal(id, document, working: bytes(id, "Work"))
            XCTAssertEqual(failure(), expected, "Journal alone")
            try FileManager.default.removeItem(at: fixture.runtime)
            try fixture.write(json: [Self.entry(id, "Work").merging(["customStoragePath": location]) { $1 }], index)
            XCTAssertEqual(failure(), .unsafeLocation(location), "Index")
            try FileManager.default.removeItem(at: index)
        }
        for folder in ["/Users/../private", "/Users/./me", "relative/folder", "file:///Users/me"] {
            fixture.preferences.domains["com.repoprompt.ce"] = ["GlobalCustomStorageURL": folder]
            XCTAssertEqual(failure(), .unsafeLocation(folder), "Custom folder")
        }
        XCTAssertEqual(touched, [])
    }

    /// Only what a file says may be passed over. A file that cannot be read safely stops the import.
    func testUnsafeOptionalFilesStopTheImportUnread() throws {
        let state = fixture.ce.applicationSupportRoot
        let target = try fixture.write(json: ["secret": true], fixture.home.appendingPathComponent("private.json"))
        for path in ["Presets/modelPresets.json", "Settings/globalSettings.json", "windowSessions.json", "Partitions/key/a.json"] {
            let file = state.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plants: [(MinibrainSourceTree.Failure, () throws -> Void)] = [
                (.unsafe(file.path), { try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target) }),
                (.unsafe(file.path), { try FileManager.default.linkItem(at: target, to: file) }),
                (.notDownloaded(file.path), { try self.fixture.write(json: [String: Any](), file)
                    self.fixture.fileFlags = { $0.hasSuffix("/" + path) ? $1 | UInt32(SF_DATALESS) : $1 }
                }),
                (.unavailable(file.path, code: EACCES), { try self.fixture.write(json: [String: Any](), file)
                    chmod(file.path, 0)
                })
            ]
            for (expected, plant) in plants {
                try plant()
                try fixture.leavingSourceUntouched {
                    XCTAssertThrowsError(try fixture.publish(), path) { XCTAssertEqual($0 as? MinibrainSourceTree.Failure, expected) }
                }
                XCTAssertNil(try fixture.receipt())
                let tree = MinibrainSourceTree(root: state, fileFlags: fixture.fileFlags)
                XCTAssertThrowsError(try tree.read(path))
                XCTAssertEqual(tree.bytesRead, 0)
                fixture.fileFlags = { $1 }
                try FileManager.default.removeItem(at: file)
            }
        }
        XCTAssertNoThrow(try fixture.publish())
    }

    func testWindowsAndSettingsThisVersionCannotReadAreLeftBehind() throws {
        let state = fixture.ce.applicationSupportRoot
        let omitted = ["Settings/globalSettings.json", "windowSessions.json"].map {
            MinibrainImportReport.Omission(item: $0, reason: .unsupportedOrDamaged)
        }
        for (settings, windows) in [("{", "{"), (#"{"schemaVersion": 9999}"#, #"{"version": 9999, "windows": []}"#), ("[]", "[]")] {
            try fixture.write(Data(settings.utf8), state.appendingPathComponent("Settings/globalSettings.json"))
            try fixture.write(Data(windows.utf8), state.appendingPathComponent("windowSessions.json"))
            let plan = try fixture.readyPlan()
            XCTAssertEqual(plan.omissions.filter { $0.reason == .unsupportedOrDamaged }, omitted)
            XCTAssertEqual(try fixture.publish().omissions, plan.omissions)
            let new = fixture.minibrain.applicationSupportRoot
            XCTAssertEqual(try fixture.files(below: new), ["profile.json", "import-report.json", "Workspaces/workspacesIndex.json"])
            try FileManager.default.removeItem(at: new)
        }
    }

    /// The user sees these before agreeing, not after.
    func testOptionalFilesThatCannotBeCopiedAreInThePreview() throws {
        let state = fixture.ce.applicationSupportRoot
        for path in ["Presets/modelPresets.json", "Partitions/key/good.json", "Partitions/key/bad.json", "Partitions/key/notes.txt", "Partitions/stray", "Workflows/a.sh"] {
            try fixture.write(Data((path.hasSuffix("good.json") ? "{}" : "{").utf8), state.appendingPathComponent(path))
        }
        let plan = try fixture.readyPlan()
        XCTAssertEqual(plan.files.map(\.destination), ["Partitions/key/good.json"])
        XCTAssertEqual(plan.omissions, [
            .init(item: "Partitions/key/bad.json", reason: .unsupportedOrDamaged), .init(item: "Partitions/key/notes.txt", reason: .unrecognized),
            .init(item: "Partitions/stray", reason: .unrecognized), .init(item: "Presets/modelPresets.json", reason: .unsupportedOrDamaged),
            .init(item: "Workflows/a.sh", reason: .unrecognized)
        ])
        XCTAssertTrue(MinibrainImportPanels.summary(plan).contains("Presets/modelPresets.json (damaged"))
    }

    func testFoldersThatOverlapTheNewProfileOrAreNotConnectedAreRefused() throws {
        let id = UUID()
        for folder in [fixture.minibrain.applicationSupportRoot, fixture.minibrain.recoveryRoot, fixture.home] {
            let document = folder.appendingPathComponent("workspace.json")
            try fixture.catalog([(id, document)])
            XCTAssertEqual(failure([folder]), .insideDestination(folder.path))
        }
        let volume = "/Volumes/mba-missing-\(UUID().uuidString)"
        let link = fixture.home.appendingPathComponent("disk")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: volume)
        // Folders on the way are named without the system's /var link.
        let real = link.path.hasPrefix("/var/") ? "/private" + link.path : link.path
        let others = ["/volumes", "/VOLUMES"].map { ($0 + volume.dropFirst("/Volumes".count), MinibrainSourceTree.Failure.missing(volume)) }
        for (path, expected) in [(volume, .missing(volume)), (link.path, .unsafe(real))] + others {
            let folder = URL(fileURLWithPath: path + "/Work", isDirectory: true)
            try fixture.catalog([(id, folder.appendingPathComponent("workspace.json"))])
            guard case .needsConfirmation([folder]) = try fixture.plan() else { return XCTFail("Taken for a deleted folder: \(path)") }
            XCTAssertThrowsError(try fixture.plan(confirming: [folder])) { XCTAssertEqual($0 as? MinibrainSourceTree.Failure, expected) }
        }
    }

    func testCloudPlaceholdersAreRefusedWithoutReadingOrDescending() throws {
        let id = UUID()
        let document = try fixture.workspace("Work", id)
        try fixture.catalog([(id, document)])
        let session = try fixture.session(UUID(), in: document.deletingLastPathComponent(), workspace: id)
        for placeholder in [session.path, document.path, session.deletingLastPathComponent().path, document.deletingLastPathComponent().path] {
            var below: [String] = []
            fixture.fileFlags = { path, flags in
                // Folders on the way are named without the system's /var link.
                let path = path.hasPrefix("/private/var") ? String(path.dropFirst("/private".count)) : path
                if path.hasPrefix(placeholder + "/") { below.append(path) }
                return path == placeholder ? flags | UInt32(SF_DATALESS) : flags
            }
            XCTAssertThrowsError(try fixture.plan()) {
                guard case let .notDownloaded(path) = $0 as? MinibrainSourceTree.Failure else { return XCTFail("\($0)") }
                XCTAssertTrue(path.hasSuffix(placeholder), path)
            }
            XCTAssertEqual(below, [])
        }
        let tree = MinibrainSourceTree(root: session.deletingLastPathComponent(), fileFlags: { $1 | UInt32(SF_DATALESS) })
        XCTAssertThrowsError(try tree.read(session.lastPathComponent))
        XCTAssertEqual(tree.bytesRead, 0)
    }

    func testLinksAndSpecialFilesAreRefused() throws {
        let id = UUID()
        let document = try fixture.workspace("Work", id)
        try fixture.catalog([(id, document)])
        let attachments = document.deletingLastPathComponent().appendingPathComponent("AgentSessions/attachments", isDirectory: true)
        let target = try fixture.write(Data("secret".utf8), fixture.home.appendingPathComponent("private.txt"))
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        let entry = attachments.appendingPathComponent("entry")
        for make in [
            { try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: target) },
            { try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: self.fixture.home) },
            { try FileManager.default.linkItem(at: target, to: entry) },
            { XCTAssertEqual(mkfifo(entry.path, 0o600), 0) }
        ] {
            try make()
            XCTAssertThrowsError(try fixture.plan()) { XCTAssertEqual($0 as? MinibrainSourceTree.Failure, .unsafe(entry.path)) }
            try FileManager.default.removeItem(at: entry)
        }
        XCTAssertNoThrow(try fixture.plan())
    }

    func testPreferencesFillGapsAndNeverMixAPair() throws {
        let policy = WindowStatesManager.startupRestorePolicyDefaultsKey, legacy = WindowStatesManager.autoRestoreDefaultsKey
        let seen = AgentOnboardingGate.hasSeenOnboardingKey
        let source: [String: Any] = [
            policy: WindowStartupRestorePolicy.allSavedWindows.rawValue, legacy: true, seen: true, "SUFeedURL": "https://example.com",
            "GlobalCustomStorageURL": "/Volumes/Work", "agentModeAutoEditEnabled": true
        ]
        func missing(_ destination: [String: Any]) throws -> Set<String> {
            try Set(MinibrainImportPreferences.missing(from: source, in: destination).keys)
        }
        XCTAssertEqual(try missing([:]), [policy, legacy, seen], "Only approved keys")
        XCTAssertEqual(try missing([seen: false]), [policy, legacy])
        XCTAssertEqual(try missing([policy: WindowStartupRestorePolicy.workspaceChooser.rawValue]), [seen])
        XCTAssertThrowsError(try missing([policy: WindowStartupRestorePolicy.workspaceChooser.rawValue, legacy: true])) {
            XCTAssertEqual(MinibrainProfileBootstrap.Recovery($0), .keepCurrentSettings)
        }
    }
}

/// How a copy is published, what it carries, and what remains when it is stopped at any point.
final class MinibrainImportTransactionTests: XCTestCase {
    private struct Interrupted: Error {}
    private typealias Step = MinibrainProfileImporter.Step

    private var fixture: ImportFixture!
    private let (workspace, tab, session, other) = (UUID(), UUID(), UUID(), UUID())
    private let text = "See repoprompt-ce://session and /Users/me/Library/Application Support/RepoPrompt CE/Workspaces"

    private var directory: URL {
        fixture.directory("Work", workspace)
    }

    private var copy: URL {
        fixture.imported("Work", workspace)
    }

    override func setUpWithError() throws {
        fixture = try ImportFixture()
        try fixture.catalog([(workspace, fixture.workspace("Work", workspace, [
            "repoPaths": ["/Users/me/project"], "isHiddenInMenus": true,
            "composeTabs": [["id": tab.uuidString, "name": "Tab", "activeAgentSessionID": session.uuidString, "promptText": text]]
        ]))])
        let image = try fixture.write(Data([1, 2, 3]), directory.appendingPathComponent("AgentSessions/attachments/image.png"))
        let outside = fixture.home.appendingPathComponent("photo.png")
        var item = AgentChatItem(kind: .user, text: text)
        item.attachments = [image, outside].map { .init(source: .localFile(path: $0.path)) }
        let items = try JSONSerialization.jsonObject(with: JSONEncoder().encode([AgentChatItemPersist(from: item)]))
        try fixture.session(session, in: directory, workspace: workspace, name: "First", [
            "items": items, "composeTabID": tab.uuidString, "providerSessionID": "remote", "codexConversationID": "remote",
            "codexRolloutPath": "/remote", "lastRunState": "running", "autoWakeOnOversightUpdates": true, "routineWakeIntervalEnabled": true,
            "periodicIdleWakeEnabled": true, "autoEditEnabled": true, "pendingHandoffPayload": "deliver this",
            "delegationScopeID": UUID().uuidString, "agentSessionLinkAutoWakeTargetSessionIDs": [other.uuidString]
        ])
        try fixture.session(other, in: directory, workspace: workspace, name: "Second")
    }

    override func tearDownWithError() throws {
        try fixture.remove()
    }

    private func importedSession(_ id: UUID) throws -> AgentSession {
        try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: copy.appendingPathComponent("AgentSessions/AgentSession-\(id.uuidString).json")))
    }

    // MARK: - Content

    func testConversationKeepsHistoryAndPreferencesButLosesResumeAuthority() throws {
        try fixture.session(other, in: directory, workspace: workspace, name: "Opted out", [
            "autoWakeOnOversightUpdates": false, "routineWakeIntervalEnabled": false,
            "periodicIdleWakeEnabled": false, "autoEditEnabled": false
        ])
        let legacyID = UUID()
        let legacyURL = try fixture.session(legacyID, in: directory, workspace: workspace, name: "Legacy")
        var legacy = try fixture.object(legacyURL)
        for key in ["autoEditEnabled", "autoWakeOnOversightUpdates", "routineWakeIntervalEnabled", "periodicIdleWakeEnabled"] {
            legacy.removeValue(forKey: key)
        }
        try fixture.write(json: legacy, legacyURL)

        try fixture.leavingSourceUntouched { try fixture.publish() }
        let imported = try importedSession(session)
        XCTAssertEqual(imported.id, session)
        XCTAssertEqual(imported.workspaceID, workspace)
        XCTAssertEqual(imported.composeTabID, tab)
        XCTAssertEqual(imported.items.map(\.text), [text], "Text is never rewritten")
        XCTAssertEqual(imported.fileURL?.path, copy.appendingPathComponent("AgentSessions/AgentSession-\(session.uuidString).json").path)
        XCTAssertEqual(imported.items.first?.attachments.map(\.source), [
            .localFile(path: copy.appendingPathComponent("AgentSessions/attachments/image.png").path),
            .localFile(path: fixture.home.appendingPathComponent("photo.png").path)
        ])
        XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("AgentSessions/attachments/image.png")), Data([1, 2, 3]))

        for value in [
            imported.providerSessionID, imported.codexConversationID, imported.codexRolloutPath, imported.lastRunState,
            imported.pendingHandoffPayload, imported.delegationScopeID?.uuidString, imported.pendingHandoffExecutionLocationFailure
        ] {
            XCTAssertNil(value)
        }
        XCTAssertTrue(imported.autoWakeOnOversightUpdates)
        XCTAssertTrue(imported.routineWakeIntervalEnabled)
        XCTAssertFalse(imported.periodicIdleWakeEnabled)
        XCTAssertEqual(imported.agentSessionLinkAutoWakeTargetSessionIDs, [])
        XCTAssertTrue(imported.autoEditEnabled)

        let optedOut = try importedSession(other)
        XCTAssertFalse(optedOut.autoWakeOnOversightUpdates)
        XCTAssertFalse(optedOut.routineWakeIntervalEnabled)
        XCTAssertFalse(optedOut.periodicIdleWakeEnabled)
        XCTAssertFalse(optedOut.autoEditEnabled)
        let importedLegacy = try importedSession(legacyID)
        XCTAssertFalse(importedLegacy.autoWakeOnOversightUpdates)
        XCTAssertFalse(importedLegacy.routineWakeIntervalEnabled)
        XCTAssertFalse(importedLegacy.periodicIdleWakeEnabled)

        let document = try fixture.object(copy.appendingPathComponent("workspace.json"))
        XCTAssertEqual(document["repoPaths"] as? [String], ["/Users/me/project"])
        XCTAssertEqual(document["isHiddenInMenus"] as? Bool, true)
        XCTAssertEqual((document["composeTabs"] as? [[String: Any]])?.first?["promptText"] as? String, text)
    }

    func testConversationWithoutAnAutoEditChoiceGetsTheAppDefault() throws {
        let plain = AgentSessionAutoEditPreference.defaultsKey
        let key = MCPFilesystemIdentity.current.authorityPreferenceKey(plain)
        let defaults = UserDefaults.standard
        let saved = Set([plain, key]).map { ($0, defaults.object(forKey: $0)) }
        defer { saved.forEach { defaults.set($1, forKey: $0) } }

        // `session` is on and `other` is off. The third conversation has no value.
        try fixture.session(other, in: directory, workspace: workspace, name: "Off", ["autoEditEnabled": false])
        let unset = UUID()
        let url = try fixture.session(unset, in: directory, workspace: workspace, name: "Unset")
        var record = try fixture.object(url)
        XCTAssertNotNil(record.removeValue(forKey: "autoEditEnabled"))
        try fixture.write(json: record, url)
        let damaged = try (["false", "true", 1, NSNull()] as [Any]).map { value in
            let id = UUID()
            try fixture.session(id, in: directory, workspace: workspace, name: "Damaged", ["autoEditEnabled": value])
            return id
        }

        for choice in [nil, false, true] as [Bool?] {
            saved.forEach { defaults.removeObject(forKey: $0.0) }
            if let choice { defaults.set(choice, forKey: key) }
            try fixture.publish()
            let label = "App default: \(String(describing: choice))"
            XCTAssertTrue(try importedSession(session).autoEditEnabled, label)
            XCTAssertFalse(try importedSession(other).autoEditEnabled, label)
            XCTAssertEqual(try importedSession(unset).autoEditEnabled, choice ?? true, label)
            for id in damaged {
                XCTAssertFalse(try importedSession(id).autoEditEnabled, label)
            }
            for id in [session, other, unset] + damaged {
                let copied = try fixture.object(copy.appendingPathComponent("AgentSessions/AgentSession-\(id.uuidString).json"))
                XCTAssertEqual(copied["autoEditSettled"] as? Bool, true, label)
            }
            try FileManager.default.removeItem(at: fixture.minibrain.applicationSupportRoot)
        }
    }

    /// A reference into the old profile must lead to a copied file or nowhere.
    func testAttachmentsNeverLeadBackToTheOldProfile() throws {
        let state = fixture.ce.applicationSupportRoot
        let planned = directory.appendingPathComponent("AgentSessions/attachments/image.png")
        let excluded = try fixture.write(Data([4]), directory.appendingPathComponent("_git_data/diff.png"))
        let elsewhere = try fixture.write(Data([5]), state.appendingPathComponent("MCP/tool.png"))
        let missing = directory.appendingPathComponent("AgentSessions/attachments/lost.png")
        let external = try fixture.write(Data([6]), fixture.home.appendingPathComponent("project/notes.png"))
        let alias = fixture.home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let sources: [AgentAttachmentSource] = [
            .localFile(path: planned.path), .url(planned.absoluteString), .localFile(path: alias.path + "/AgentSessions/attachments/image.png"),
            .localFile(path: excluded.path), .url(elsewhere.absoluteString), .localFile(path: missing.path),
            .localFile(path: external.path), .url("https://example.com/a.png")
        ]
        var item = AgentChatItem(kind: .user, text: text)
        item.attachments = sources.map { .init(source: $0) }
        let items = try JSONSerialization.jsonObject(with: JSONEncoder().encode([AgentChatItemPersist(from: item)]))
        try fixture.session(other, in: directory, workspace: workspace, ["items": items])

        var report: MinibrainImportReport?
        try fixture.leavingSourceUntouched([external.deletingLastPathComponent()]) { report = try fixture.publish() }
        let attachments = try XCTUnwrap(importedSession(other).items.first).attachments
        XCTAssertEqual(attachments.map(\.id), item.attachments.map(\.id))
        let copied = AgentAttachmentSource.localFile(path: copy.appendingPathComponent("AgentSessions/attachments/image.png").path)
        XCTAssertEqual(attachments.prefix(3).map(\.source), [copied, copied, copied])
        XCTAssertEqual(attachments.suffix(2).map(\.source), Array(sources.suffix(2)), "The user's own files and pages")
        for attachment in attachments.dropFirst(3).prefix(3) {
            guard case let .localFile(path) = attachment.source else { return XCTFail("\(attachment.source)") }
            XCTAssertTrue(path.hasPrefix(fixture.minibrain.applicationSupportRoot.path + "/Not Imported/"), path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
        let record = "Workspaces/\(copy.lastPathComponent)/AgentSessions/AgentSession-\(other.uuidString).json: "
        XCTAssertEqual(report?.omissions.filter { $0.reason == .attachmentUnavailable }.map(\.item), ["diff.png", "tool.png", "lost.png"].map { record + $0 })
    }

    /// A folder that the user chose may hold their own files beside the ones the app put there.
    func testAttachmentsInChosenFoldersAreToldApart() throws {
        let (id, conversation) = (UUID(), UUID())
        let custom = fixture.home.appendingPathComponent("Custom", isDirectory: true)
        let project = fixture.home.appendingPathComponent("code/app", isDirectory: true)
        fixture.preferences.domains["com.repoprompt.ce"] = ["GlobalCustomStorageURL": custom.path]
        let document = try fixture.workspace("App", id, at: project)
        try fixture.catalog([(workspace, directory.appendingPathComponent("workspace.json")), (id, document)])
        let paths = [
            "code/app/AgentSessions/attachments/a.png", "code/app/docs/mock.png", "Custom/Workspace-notes/docs/photo.png",
            "code/app/_git_data/b.png", "Custom/\(fixture.directory("Old", UUID()).lastPathComponent)/agent_attachments/c.png"
        ]
        let files = try paths.map { try fixture.write(Data([1]), fixture.home.appendingPathComponent($0)) }
        var item = AgentChatItem(kind: .user, text: text)
        item.attachments = files.map { .init(source: .localFile(path: $0.path)) }
        let items = try JSONSerialization.jsonObject(with: JSONEncoder().encode([AgentChatItemPersist(from: item)]))
        try fixture.session(conversation, in: project, workspace: id, ["items": items])

        let report = try fixture.publish(confirming: [project])
        let record = fixture.imported("App", id).appendingPathComponent("AgentSessions/AgentSession-\(conversation.uuidString).json")
        let imported = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: record)).items.first?.attachments.map(\.source) ?? []
        let copied = fixture.imported("App", id).appendingPathComponent("AgentSessions/attachments/a.png")
        XCTAssertEqual(imported.prefix(3), [.localFile(path: copied.path), .localFile(path: files[1].path), .localFile(path: files[2].path)])
        XCTAssertEqual(report.omissions.filter { $0.reason == .attachmentUnavailable }.map { String($0.item.suffix(5)) }, ["b.png", "c.png"])
        XCTAssertFalse(imported.suffix(2).contains { "\($0)".contains(fixture.home.path + "/C") || "\($0)".contains(project.path) })
    }

    func testConversationFromACheckoutCannotContinueElsewhere() throws {
        let bound = UUID()
        try fixture.session(bound, in: directory, workspace: workspace, name: "Bound", ["worktreeBindings": [["id": "x"]]])
        let checkout = fixture.home.appendingPathComponent("code/.repoprompt-worktrees/app/feature", isDirectory: true)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let alias = fixture.home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
        let id = UUID(), affected = UUID()
        let document = try fixture.workspace("Lost", id, ["repoPaths": [checkout.path, alias.path, "/Users/me/project"], "customPath": checkout.deletingLastPathComponent().path])
        try fixture.session(affected, in: document.deletingLastPathComponent(), workspace: id)
        try fixture.catalog([(workspace, directory.appendingPathComponent("workspace.json")), (id, document)])

        let report = try fixture.publish()
        XCTAssertEqual(report.counts.blockedConversations, 2)
        XCTAssertEqual(report.omissions.filter { $0.reason == .managedCheckout }.map { $0.item.components(separatedBy: ": ").last }, ["feature", "alias", "app"])
        XCTAssertEqual(try importedSession(bound).worktreeBindings, [])
        XCTAssertNotNil(try importedSession(bound).pendingHandoffExecutionLocationFailure)
        XCTAssertNil(try importedSession(session).pendingHandoffExecutionLocationFailure)
        let lost = fixture.imported("Lost", id)
        XCTAssertEqual(try fixture.object(lost.appendingPathComponent("workspace.json"))["repoPaths"] as? [String], ["/Users/me/project"])
        let restarted = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(JSONDecoder().decode(
            AgentSession.self, from: Data(contentsOf: lost.appendingPathComponent("AgentSessions/AgentSession-\(affected.uuidString).json"))
        )))
        XCTAssertNotNil(restarted.pendingHandoffExecutionLocationFailure, "The block survives being saved again")
    }

    /// Everything not named by the importer stays behind, and what does is recorded.
    func testOnlyNamedRecordsArriveAndTheyArePrivate() throws {
        let state = fixture.ce.applicationSupportRoot
        let secret = Data("credential".utf8)
        for path in [
            "MCP/discovery.json", "LaunchConfigs/a.json", "delegationScopes.json", "device-id", "agentsMapConnection.json", "Settings/securePermissions.json",
            "Workspaces/Workspace-Work-\(workspace.uuidString)/_git_data/x", "Workspaces/Workspace-Work-\(workspace.uuidString)/AgentSessions/AgentSessionIndex.json"
        ] {
            try fixture.write(secret, state.appendingPathComponent(path))
        }
        try fixture.write(Data("# Flow".utf8), state.appendingPathComponent("Workflows/flow.md"))
        try fixture.write(json: ["prompts": []], fixture.ce.savedPromptsRoot.appendingPathComponent("SavedPrompts.json"))
        let chat = ChatSession(workspaceID: workspace, name: "Oracle", pendingStandaloneOracleTurnIDs: [UUID()])
        try fixture.write(JSONEncoder().encode(chat), directory.appendingPathComponent("Chats/ChatSession-\(chat.id.uuidString).json"))
        let window = WindowSessionEntry(
            windowKind: .standard, workspaceID: workspace, workspaceName: "Work", isSystemWorkspace: false, isEphemeral: false,
            primaryRepoPath: nil, lastFocused: true, workspaceInstanceNumber: 1, mcpToolsEnabled: true, frame: nil, tabGroup: nil, lastFocusedAt: nil
        )
        var stranger = window
        stranger.workspaceID = UUID()
        try fixture.write(JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [window, stranger])), state.appendingPathComponent("windowSessions.json"))

        let report = try fixture.publish()
        let new = fixture.minibrain.applicationSupportRoot
        let work = "Workspaces/Workspace-Work-\(workspace.uuidString)/"
        XCTAssertEqual(try fixture.files(below: new), [
            "profile.json", "import-report.json", "windowSessions.json", "Workflows/flow.md", "SavedPrompts/SavedPrompts.json",
            "Workspaces/workspacesIndex.json", work + "workspace.json", work + "Chats/ChatSession-\(chat.id.uuidString).json",
            work + "AgentSessions/AgentSession-\(session.uuidString).json", work + "AgentSessions/AgentSession-\(other.uuidString).json",
            work + "AgentSessions/attachments/image.png"
        ])
        for path in try [""] + FileManager.default.subpathsOfDirectory(atPath: new.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: new.appendingPathComponent(path).path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, attributes[.type] as? FileAttributeType == .typeDirectory ? 0o700 : 0o600, path)
        }
        XCTAssertEqual(new.appendingPathComponent("SavedPrompts").path, fixture.minibrain.savedPromptsRoot.path)
        for left in ["MCP", "LaunchConfigs", "delegationScopes.json", "device-id", "agentsMapConnection.json", "Settings/securePermissions.json", work + "_git_data"] {
            XCTAssertTrue(report.omissions.contains(.init(item: left, reason: .notTransferred)), left)
        }
        let windows = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: new.appendingPathComponent("windowSessions.json"))).windows
        XCTAssertEqual(windows.map(\.workspaceID), [workspace])
        XCTAssertNil(windows.first?.mcpToolsEnabled)
        let importedChat = try JSONDecoder().decode(ChatSession.self, from: Data(contentsOf: new.appendingPathComponent(work + "Chats/ChatSession-\(chat.id.uuidString).json")))
        XCTAssertNil(importedChat.pendingStandaloneOracleTurnIDs)
        XCTAssertFalse(try String(contentsOf: new.appendingPathComponent("import-report.json"), encoding: .utf8).contains(fixture.home.path))
    }

    private func group(_ workspace: UUID, _ name: String) async throws -> OracleGroupDocument {
        let models = try ["one", "two"].map { try OracleModelReference(providerID: "fixture", modelID: $0) }
        let turn = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: text), state: .prepared, startedAt: Date(timeIntervalSince1970: 1000)
        )
        return try await OracleGroupDocument(
            group: OracleGroupDescriptor(size: 2), owner: OracleViewModel.oracleGroupOwner(workspaceID: workspace, tabID: tab), name: name,
            revision: 1, createdAt: turn.startedAt, updatedAt: turn.startedAt,
            roster: OracleRoster(primary: models[0], additional: [models[1]]),
            members: models.enumerated().map { index, model in
                try OracleGroupMember(laneID: OracleLaneID(index: index), publicChatID: "\(name)-\(index)", model: model, providerConversationID: "remote")
            },
            turns: [turn]
        )
    }

    private func persistence(_ locations: AppProfileLocations) -> (DomainPersistenceCoordinator, DomainRuntimeIdentity) {
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 42, mode: .standalone, createdAt: Date())
        return (DomainPersistenceCoordinator(configuration: .init(
            mode: .standalone, profileIdentifier: locations.profileIdentifier, storageDirectory: locations.applicationSupportRoot,
            eventDirectory: locations.applicationSupportRoot.appendingPathComponent("Events"),
            temporaryDirectory: locations.applicationSupportRoot.appendingPathComponent("Temporary"), externalReloadInterval: nil
        ), identity: identity), identity)
    }

    /// Consolidating a workspace leaves a recoverable copy whose conversations keep their IDs.
    func testWorkspacesThatShareConversationsKeepTheirOwnCopies() async throws {
        // One sorts before the workspace in use and one after, so order alone cannot pick the right one.
        let retired = try ["00000000-0000-4000-8000-000000000000", "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF"].map { try XCTUnwrap(UUID(uuidString: $0)) }
        let chat = UUID()
        var documents = [(workspace, directory.appendingPathComponent("workspace.json"))]
        for id in retired {
            let document = try fixture.workspace("Old", id, ["consolidatedIntoWorkspaceID": workspace.uuidString])
            documents.append((id, document))
            try fixture.session(session, in: document.deletingLastPathComponent(), workspace: id, name: "Old first")
            try fixture.session(other, in: document.deletingLastPathComponent(), workspace: id, name: "Old second")
        }
        try fixture.catalog(documents)
        for (id, document) in documents {
            try fixture.chat(chat, in: document.deletingLastPathComponent(), workspace: id, name: id.uuidString)
        }
        try fixture.continuity([ImportFixture.manageLink(session, other)])
        let windows = documents.map { id, _ in
            WindowSessionEntry(windowKind: .standard, workspaceID: id, workspaceName: nil, isEphemeral: false, primaryRepoPath: nil, lastFocused: false)
        }
        try fixture.write(
            JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: windows)),
            fixture.ce.applicationSupportRoot.appendingPathComponent("windowSessions.json")
        )
        let groups = try await [group(workspace, "shared"), group(retired[0], "shared")]
        do {
            let (source, identity) = persistence(fixture.ce)
            let store = DomainOracleConversationStore(persistence: source, identity: identity)
            for document in groups {
                try await store.create(document)
            }
        }

        var published: MinibrainImportReport?
        try fixture.leavingSourceUntouched { published = try fixture.publish() }
        let report = try XCTUnwrap(published)
        XCTAssertEqual([report.counts.workspaces, report.counts.conversations, report.counts.chats, report.counts.oracleConversations], [3, 6, 3, 2])
        for (id, _) in documents {
            let isRetired = id != workspace
            let folder = fixture.imported(isRetired ? "Old" : "Work", id)
            let model = WorkspaceModel(id: id, name: "", repoPaths: [], customStoragePath: folder)
            for service in [AgentSessionDataService(), AgentSessionDataService()] {
                let records = try await service.metadataRecords(for: model)
                XCTAssertEqual(Set(records.map(\.workspaceID)), [id])
                XCTAssertEqual(
                    Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.name) }),
                    isRetired ? [session: "Old first", other: "Old second"] : [session: "First", other: "Second"]
                )
            }
            XCTAssertTrue(fixture.exists(folder.appendingPathComponent("AgentSessions/AgentSessionIndex.json")))
            let copy = try JSONDecoder().decode(ChatSession.self, from: Data(contentsOf: folder.appendingPathComponent("Chats/ChatSession-\(chat.uuidString).json")))
            XCTAssertEqual([copy.id, copy.workspaceID], [chat, id])
            XCTAssertEqual(copy.name, id.uuidString)
        }

        let link = try XCTUnwrap(report.links.first)
        XCTAssertEqual(report.links.count, 1)
        XCTAssertEqual([link.first.workspaceID, link.second.workspaceID], [workspace, workspace], "A consolidated copy cannot be opened by a link")
        XCTAssertEqual(Set([link.first.name, link.second.name]), ["First", "Second"])
        let state = fixture.minibrain.applicationSupportRoot
        let restored = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: state.appendingPathComponent("windowSessions.json")))
        XCTAssertEqual(restored.windows.map(\.workspaceID), documents.map(\.0))

        let (new, identity) = persistence(fixture.minibrain)
        let oracle = DomainOracleConversationStore(persistence: new, identity: identity)
        for expected in groups {
            let loaded = try await oracle.load(member: .init(publicChatID: "shared-0"), owner: expected.owner)
            XCTAssertEqual(loaded?.group.id, expected.group.id)
        }
    }

    /// The stores of the new profile, not the importer, have the last word on what was written.
    func testImportedProfileOpensWithTheAppsOwnStores() async throws {
        let id = UUID()
        let draft = try JSONSerialization.data(withJSONObject: ["id": id.uuidString, "name": "Draft"])
        try fixture.journal(id, fixture.directory("Draft", id).appendingPathComponent("workspace.json"), working: draft)

        var scalars = GlobalScalarPreferences()
        scalars.ui = .init(appearanceMode: "dark")
        scalars.notifications = try JSONDecoder().decode(GlobalScalarPreferences.NotificationSettings.self, from: Data(#"""
        {"enabled": true, "approveFromNotifications": true, "answerFromNotifications": true, "replyFromCompletion": true}
        """#.utf8))
        scalars.modelSelection = .init()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try fixture.write(
            encoder.encode(GlobalSettingsDocument(scalarPreferences: scalars)),
            fixture.ce.applicationSupportRoot.appendingPathComponent("Settings/globalSettings.json")
        )

        let (kept, stranger) = try await (group(workspace, "kept"), group(UUID(), "stranger"))
        do {
            let (source, identity) = persistence(fixture.ce)
            let store = DomainOracleConversationStore(persistence: source, identity: identity)
            for document in [kept, stranger] {
                try await store.create(document)
            }
        }

        let report = try fixture.publish()
        XCTAssertEqual(report.counts.oracleConversations, 1)
        try fixture.finish()

        let state = fixture.minibrain.applicationSupportRoot
        let settings = try GlobalSettingsFileStore(fileURL: state.appendingPathComponent("Settings/globalSettings.json")).load()
        XCTAssertEqual(settings.scalarPreferences?.ui?.appearanceMode, "dark")
        XCTAssertEqual(settings.scalarPreferences?.notifications?.enabled, true)
        XCTAssertNil(settings.scalarPreferences?.notifications?.approveFromNotifications)
        XCTAssertNil(settings.scalarPreferences?.notifications?.answerFromNotifications)
        XCTAssertNil(settings.scalarPreferences?.notifications?.replyFromCompletion)
        XCTAssertNil(settings.scalarPreferences?.modelSelection)

        let (new, identity) = persistence(fixture.minibrain)
        let oracle = DomainOracleConversationStore(persistence: new, identity: identity)
        let loaded = try await oracle.load(member: .init(publicChatID: "kept-0"), owner: kept.owner)
        XCTAssertEqual(loaded?.turns.map(\.input.userMessage), [text])
        XCTAssertEqual(loaded?.members.map(\.providerConversationID), [nil, nil])
        let absent = try await oracle.load(member: .init(publicChatID: "stranger-0"), owner: stranger.owner)
        XCTAssertNil(absent)

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: fixture.minibrain.profileIdentifier, storageDirectory: state,
            workspaceStorageDirectory: fixture.minibrain.workspaceRoot, eventDirectory: state.appendingPathComponent("Events"),
            temporaryDirectory: fixture.home.appendingPathComponent("Temporary"), externalReloadInterval: nil
        ))
        try await runtime.start()
        for (id, name) in [(workspace, "Work"), (id, "Draft")] {
            let snapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(id)
            XCTAssertEqual(snapshot?.document.metadata.name, name)
            XCTAssertEqual(snapshot?.document.fileURL.path, fixture.imported(name, id).appendingPathComponent("workspace.json").path)
        }
        _ = await runtime.shutdown()
    }

    func testFormerLinksAreHistoryWithoutAnyRight() async throws {
        let gone = UUID()
        try fixture.continuity([
            ImportFixture.manageLink(session, other), ImportFixture.manageLink(session, gone), ImportFixture.manageLink(session, UUID())
        ])
        try fixture.continuity([.deletedSession(gone.uuidString)])
        let activity = fixture.ce.applicationSupportRoot.appendingPathComponent("Overseer/link-activity.sqlite")
        let recorder = AgentSessionLinkActivityRecorder(databaseURL: activity, interval: .milliseconds(1))
        let lastWatch = Date(timeIntervalSince1970: 1_700_000_000)
        await recorder.record(.watch, links: [.init(id: UUID(), observer: session, target: other)], at: lastWatch).value
        await recorder.waitUntilIdle()
        var report: MinibrainImportReport?
        try fixture.leavingSourceUntouched { report = try fixture.publish() }
        let link = try XCTUnwrap(report?.links.first)
        XCTAssertEqual(report?.links.count, 1)
        XCTAssertEqual(report?.omissions.filter { $0.reason == .deletedOrUnlinked }, [.init(item: "2 links", reason: .deletedOrUnlinked)])
        XCTAssertEqual(Set([link.first, link.second].map(\.sessionID)), [session, other])
        XCTAssertEqual(Set([link.first, link.second].map(\.name)), ["First", "Second"])
        XCTAssertEqual([link.first, link.second].first { $0.sessionID == session }?.formerAccess, "manage")
        XCTAssertEqual(link.lastActivity, lastWatch)
        XCTAssertFalse(fixture.exists(fixture.minibrain.applicationSupportRoot.appendingPathComponent("Overseer")))
        let details = try MinibrainImportPanels.details(XCTUnwrap(report))
        for id in [session, other] {
            let url = try XCTUnwrap(AgentSessionDeepLink.canonicalSessionURL(workspaceID: workspace, sessionID: id))
            XCTAssertTrue(details.contains(url.absoluteString), details)
        }
    }

    func testRequiredContentThatCannotBeReadStopsTheImport() throws {
        let url = directory.appendingPathComponent("AgentSessions/AgentSession-\(other.uuidString).json")
        for (extra, expected) in [
            (["serializationVersion": 99], MinibrainImportFailure.unsupportedVersion(url.path, 99)),
            (["workspaceID": UUID().uuidString], .conflicting(url.path)),
            (["id": UUID().uuidString], .conflicting(url.path)), (["savedAt": "never"], .unreadable(url.path))
        ] as [([String: Any], MinibrainImportFailure)] {
            try fixture.session(other, in: directory, workspace: workspace, extra)
            try fixture.leavingSourceUntouched {
                XCTAssertThrowsError(try fixture.publish()) { XCTAssertEqual($0 as? MinibrainImportFailure, expected) }
            }
            XCTAssertNil(try fixture.receipt())
        }
        try fixture.session(other, in: directory, workspace: workspace)
        for key in ["id", "workspaceID"] {
            let chat = try fixture.chat(UUID(), in: directory, workspace: workspace, [key: UUID().uuidString])
            XCTAssertThrowsError(try fixture.publish(), key) { XCTAssertEqual($0 as? MinibrainImportFailure, .conflicting(chat.path)) }
            XCTAssertNil(try fixture.receipt())
            try FileManager.default.removeItem(at: chat)
        }
        XCTAssertNoThrow(try fixture.publish())
    }

    func testReadOnlySourceCanBeCopied() throws {
        try fixture.continuity([ImportFixture.manageLink(session, other)])
        let root = fixture.ce.applicationSupportRoot
        let paths = try [""] + FileManager.default.subpathsOfDirectory(atPath: root.path)
        let modes = try paths.map { path -> (String, mode_t) in
            let url = root.appendingPathComponent(path).path
            return try (url, mode_t(XCTUnwrap(FileManager.default.attributesOfItem(atPath: url)[.posixPermissions] as? Int)))
        }
        for (url, mode) in modes.reversed() {
            chmod(url, mode & 0o555)
        }
        defer { for (url, mode) in modes {
            chmod(url, mode)
        } }
        try fixture.leavingSourceUntouched { XCTAssertEqual(try fixture.publish().links.count, 1) }
    }

    // MARK: - Stopping

    /// Every point at which the import checks in, in order.
    private func steps() throws -> [Step] {
        var steps: [Step] = []
        fixture.willBegin = { steps.append($0) }
        try fixture.publish()
        fixture.willBegin = { _ in }
        try FileManager.default.removeItem(at: fixture.minibrain.applicationSupportRoot)
        return steps
    }

    private func requireStopped(at step: Step, _ body: () throws -> Void, _ check: (Error) -> Void) throws {
        XCTAssertThrowsError(try body(), "\(step)", check)
        XCTAssertFalse(fixture.exists(fixture.minibrain.applicationSupportRoot), "\(step)")
        XCTAssertFalse(fixture.exists(fixture.minibrain.recoveryRoot), "\(step)")
    }

    func testStoppingAnywhereBeforePublicationLeavesNothing() throws {
        try fixture.continuity([ImportFixture.manageLink(session, other)])
        let steps = try steps()
        XCTAssertEqual(steps.first, .inventory)
        XCTAssertEqual(steps.last, .publication)
        XCTAssertTrue(steps.contains(.backupBatch) && steps.contains(.file(0)))
        try fixture.leavingSourceUntouched {
            for step in Set(steps.map { "\($0)" }).compactMap({ name in steps.first { name == "\($0)" } }) {
                fixture.willBegin = { if $0 == step { throw Interrupted() } }
                try requireStopped(at: step, { try fixture.publish() }) { XCTAssertTrue($0 is Interrupted, "\($0)") }

                let control = MinibrainImportControl()
                fixture.willBegin = { if $0 == step { XCTAssertTrue(control.stop()) } }
                try requireStopped(at: step, { try fixture.publish(control: control) }) {
                    XCTAssertTrue($0 is MinibrainImportControl.Cancelled, "\(step): \($0)")
                }
            }
        }
        fixture.willBegin = { _ in }
        XCTAssertNoThrow(try fixture.publish(), "A stopped import can be repeated")
    }

    func testAnAppThatStartsMeanwhileStopsTheImportEvenAfterItQuits() throws {
        let started = MinibrainImportFailure.running([.init(pid: 7, path: "/Applications/RepoPrompt CE.app", detail: "")])
        for step in try steps() where step != .inventory {
            let control = MinibrainImportControl()
            fixture.willBegin = { if $0 == step { control.stop(started) } }
            try requireStopped(at: step, { try fixture.publish(control: control) }) { XCTAssertEqual($0 as? MinibrainImportFailure, started) }
        }
        // A writer without an app is found by the scans.
        for step in [Step.verification, .publication] {
            let file = fixture.ce.applicationSupportRoot.appendingPathComponent("x").path
            fixture.willBegin = { [fixture] in
                if $0 == step { fixture?.processes = [.init(pid: 9, startedAt: 1, executable: .file("/opt/tool"), files: .visible(writable: [file], hidden: 0))] }
            }
            try requireStopped(at: step, { try fixture.publish() }) {
                XCTAssertEqual($0 as? MinibrainImportFailure, .running([.init(pid: 9, path: "/opt/tool", detail: " is writing to \(file)")]))
            }
            fixture.processes = []
        }
    }

    /// Checking a large profile takes a while, so the last look comes after it.
    func testWriterThatStartsDuringTheLastCheckStopsPublication() throws {
        let file = fixture.ce.applicationSupportRoot.appendingPathComponent("x").path
        let gone = { RunningProductScan.Process.Executable.replaced(launchPath: $0, names: [$1]) }
        let quiet = RunningProductScan.Process.Files.visible(writable: [], hidden: 0)
        for (executable, files, path, detail) in [
            (.file("/opt/tool"), .visible(writable: [file], hidden: 0), "/opt/tool", " is writing to \(file)"),
            (.file("/bin/zsh"), .denied, "/bin/zsh", " hides which files it has open"),
            (gone("/opt/host", "host"), .visible(writable: [], hidden: 1), "/opt/host", " hides which files it has open"),
            (gone("/opt/link", "repoprompt-mcp"), quiet, "/opt/link", ""),
            (.unidentified, quiet, "Unknown process", " could not be identified")
        ] as [(RunningProductScan.Process.Executable, RunningProductScan.Process.Files, String, String)] {
            var isPublishing = false
            fixture.processes = []
            fixture.willBegin = { isPublishing = $0 == .publication }
            fixture.fileFlags = { [fixture] _, flags in
                if isPublishing { fixture?.processes = [.init(pid: 9, startedAt: 1, executable: executable, files: files)] }
                return flags
            }
            try requireStopped(at: .publication, { try fixture.publish() }) {
                XCTAssertEqual($0 as? MinibrainImportFailure, .running([.init(pid: 9, path: path, detail: detail)]))
            }
        }
    }

    func testLostAdmissionStopsPublication() throws {
        let lock = fixture.minibrain.applicationSupportRoot.deletingLastPathComponent()
            .appendingPathComponent(fixture.minibrain.identity.debugSeedLockFileName)
        for replaces in [false, true] {
            fixture.willBegin = { [fixture] step in
                guard step == .publication else { return }
                try FileManager.default.removeItem(at: lock)
                if replaces { try fixture?.write(Data(), lock) }
            }
            try requireStopped(at: .publication, { try fixture.publish() }) {
                guard case .unsafeLock = $0 as? DebugProfileAccessLease.Failure else { return XCTFail("\($0)") }
            }
            try? FileManager.default.removeItem(at: lock)
        }
    }

    func testAnyChangeInTheSourceStopsTheImport() throws {
        try fixture.continuity([ImportFixture.manageLink(session, other)])
        let state = fixture.ce.applicationSupportRoot
        let changes: [(String, () throws -> Void)] = [
            ("edited", { try self.fixture.session(self.other, in: self.directory, workspace: self.workspace, name: "Edited") }),
            ("added", { try self.fixture.session(UUID(), in: self.directory, workspace: self.workspace) }),
            ("removed", { try FileManager.default.removeItem(at: self.directory.appendingPathComponent("AgentSessions/attachments/image.png")) }),
            ("companion", { try self.fixture.write(Data(), state.appendingPathComponent("Overseer/continuity.sqlite-wal")) }),
            ("state", { try self.fixture.write(Data(), state.appendingPathComponent("new-file")) })
        ]
        for step in [Step.files, .verification, .publication] {
            for (name, change) in changes {
                let backup = fixture.home.appendingPathComponent("backup")
                try FileManager.default.copyItem(at: state, to: backup)
                fixture.willBegin = { if $0 == step { try change() } }
                try requireStopped(at: step, { try fixture.publish() }) {
                    guard case .changed = $0 as? MinibrainSourceTree.Failure else { return XCTFail("\(name) at \(step): \($0)") }
                }
                try FileManager.default.removeItem(at: state)
                try FileManager.default.moveItem(at: backup, to: state)
            }
        }
        fixture.willBegin = { [fixture] in
            if $0 == .publication { fixture?.preferences.domains["com.repoprompt.ce"] = ["changed": true] }
        }
        try requireStopped(at: .publication, { try fixture.publish() }) {
            XCTAssertEqual($0 as? MinibrainImportFailure, .preferencesChanged("com.repoprompt.ce"))
        }
    }

    func testTooLittleSpaceStopsBeforeAnythingIsWritten() throws {
        fixture.availableBytes = 1024
        try requireStopped(at: .files, { try fixture.publish() }) {
            guard case .insufficientSpace(_, 1024) = $0 as? MinibrainImportFailure else { return XCTFail("\($0)") }
        }
    }

    // MARK: - Publishing

    func testAProfileThatAppearsDuringTheImportIsKept() throws {
        let state = fixture.minibrain.applicationSupportRoot
        XCTAssertThrowsError(try fixture.publish(willPublish: {
            try self.fixture.write(Data("theirs".utf8), state.appendingPathComponent("file"))
        })) { XCTAssertEqual($0 as? MinibrainProfileAdmission.Failure, .appearedDuringSetup(state.path)) }
        XCTAssertEqual(try fixture.files(below: state), ["file"])
        XCTAssertFalse(fixture.exists(fixture.minibrain.recoveryRoot))
    }

    func testCancellingAfterThePointOfNoReturnIsRefused() throws {
        let control = MinibrainImportControl()
        var wasStopped = true
        try fixture.publish(control: control, willPublish: { wasStopped = control.stop() })
        XCTAssertFalse(wasStopped)
        XCTAssertEqual(try fixture.receipt()?.phase, .pendingPreferences)
        XCTAssertThrowsError(try fixture.publish(), "A second import never overwrites the first")
        XCTAssertEqual(try importedSession(session).name, "First")
    }

    func testOnlyVerifiedLeftoversAreRemovedAndOnlyWhenTheUserAgrees() throws {
        let recovery = fixture.minibrain.recoveryRoot
        func folder(_ name: String, _ children: [String], receipt: UUID? = nil, mode: Int = 0o700) throws {
            let url = recovery.appendingPathComponent(name)
            for path in [url] + children.map(url.appendingPathComponent) {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try receipt.map {
                try MinibrainProfileReceipt(transactionID: $0, kind: .fresh, domain: fixture.minibrain.preferencesDomain, phase: .ready)
                    .create(in: url.appendingPathComponent("payload"))
            }
            chmod(url.path, mode_t(mode))
        }
        let (staged, scratch, changed) = (UUID(), UUID(), UUID())
        try folder(staged.uuidString, ["payload", "scratch"], receipt: staged)
        try folder(scratch.uuidString, ["scratch"])
        try folder(changed.uuidString, ["payload"])
        // An archived profile, another transaction's stage, and folders setup would not have made.
        try folder(UUID().uuidString, ["state", "payload"])
        try folder(UUID().uuidString, ["payload"], receipt: UUID())
        try folder(UUID().uuidString, ["payload"], mode: 0o755)
        try folder("Notes", ["payload"])
        try folder(UUID().uuidString.lowercased(), ["payload"])
        try FileManager.default.createSymbolicLink(at: recovery.appendingPathComponent(UUID().uuidString), withDestinationURL: fixture.home)
        let all = try Set(FileManager.default.contentsOfDirectory(atPath: recovery.path))

        var offered: [UUID] = []
        XCTAssertEqual(try MinibrainAbandonedImports.offerCleanup(fixture.minibrain) { offered = $0.map(\.id)
            return false
        }, [])
        XCTAssertEqual(Set(offered), [staged, scratch, changed])
        try fixture.publish()
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: recovery.path)), all, "Declined, and not touched by a later import")

        let user = try DebugProfileAccessLease.acquire(locations: fixture.minibrain, exclusive: false)
        XCTAssertThrowsError(try MinibrainAbandonedImports.offerCleanup(fixture.minibrain) { _ in XCTFail("In use")
            return true
        })
        user.release()

        let removed = try MinibrainAbandonedImports.offerCleanup(fixture.minibrain) { _ in
            _ = try? self.fixture.write(Data(), recovery.appendingPathComponent(changed.uuidString + "/mine"))
            return true
        }
        XCTAssertEqual(Set(removed.map(\.id)), [staged, scratch])
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: recovery.path)), all.subtracting([staged, scratch].map(\.uuidString)))
    }

    /// Preferences are committed after the rename. A crash anywhere in between is completed later from
    /// the receipt, with RepoPrompt CE already gone.
    func testInterruptedPreferencesAreCompletedWithoutTheSource() throws {
        let policy = WindowStatesManager.startupRestorePolicyDefaultsKey, legacy = WindowStatesManager.autoRestoreDefaultsKey
        let wanted: [String: Any] = [policy: WindowStartupRestorePolicy.allSavedWindows.rawValue, legacy: true, AgentOnboardingGate.hasSeenOnboardingKey: true]
        let domain = fixture.minibrain.preferencesDomain
        fixture.preferences.domains["com.repoprompt.ce"] = wanted
        fixture.preferences.domains[domain] = ["appearance": "dark"]
        try fixture.publish()
        try FileManager.default.removeItem(at: fixture.ce.applicationSupportRoot)
        fixture.preferences.domains["com.repoprompt.ce"] = nil
        XCTAssertEqual(fixture.preferences.domains[domain] as NSDictionary?, ["appearance": "dark"], "Nothing is written before publication")
        XCTAssertThrowsError(try MinibrainProfileAdmission.joinReady(fixture.minibrain)) {
            XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .pending)
        }

        var writes = 0
        XCTAssertThrowsError(try fixture.finish(didWrite: { _ in
            writes += 1
            throw Interrupted()
        }))
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try fixture.receipt()?.phase, .pendingPreferences)
        fixture.preferences.saves = false
        XCTAssertThrowsError(try fixture.finish()) { XCTAssertEqual($0 as? MinibrainImportFailure, .preferencesUnavailable(domain)) }
        XCTAssertEqual(try fixture.receipt()?.phase, .pendingPreferences)
        fixture.preferences.saves = true
        try fixture.finish()
        XCTAssertEqual(fixture.preferences.domains[domain] as NSDictionary?, wanted.merging(["appearance": "dark"]) { $1 } as NSDictionary)
        let receipt = try XCTUnwrap(fixture.receipt())
        XCTAssertEqual(receipt.phase, .ready)
        XCTAssertNil(receipt.pendingPreferences)
        XCTAssertEqual(receipt.chooserPending, true)

        fixture.preferences.domains[domain]?[legacy] = false
        try fixture.finish()
        XCTAssertEqual(fixture.preferences.domains[domain]?[legacy] as? Bool, false, "A ready profile's preferences are the user's")
    }

    func testConflictingPreferenceStopsUntilTheUserKeepsTheirs() throws {
        let policy = WindowStatesManager.startupRestorePolicyDefaultsKey, legacy = WindowStatesManager.autoRestoreDefaultsKey
        let domain = fixture.minibrain.preferencesDomain
        fixture.preferences.domains["com.repoprompt.ce"] = [policy: WindowStartupRestorePolicy.allSavedWindows.rawValue, legacy: true]
        try fixture.publish()
        fixture.preferences.domains[domain] = [legacy: false]
        XCTAssertThrowsError(try fixture.finish()) { XCTAssertEqual($0 as? MinibrainImportFailure, .preferenceConflict([legacy])) }
        XCTAssertEqual(try fixture.receipt()?.phase, .pendingPreferences)
        try fixture.finish(keepsExisting: true)
        XCTAssertEqual(fixture.preferences.domains[domain] as NSDictionary?, [legacy: false], "The pair is never mixed")
        XCTAssertEqual(try fixture.receipt()?.phase, .ready)
    }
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
