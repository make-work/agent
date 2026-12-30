import Darwin
import Foundation
@testable import RepoPromptMCPCore
@testable import RepoPromptShared
import XCTest

/// Who may open, create or replace a Minibrain profile, and which folders it may never touch.
final class MinibrainProfileTests: XCTestCase {
    private var sandbox = URL(fileURLWithPath: "/")
    private var home: URL {
        sandbox.appendingPathComponent("home", isDirectory: true)
    }

    private var support: URL {
        home.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    private var release: AppProfileLocations {
        locations(.minibrainAgent(.release))
    }

    private var debug: AppProfileLocations {
        locations(.minibrainAgent(.debug))
    }

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("mba-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: sandbox)
    }

    private func locations(_ identity: MCPFilesystemIdentity) -> AppProfileLocations {
        AppProfileLocations(identity: identity, homeDirectory: home)
    }

    // MARK: - Admission

    func testFirstLaunchCreatesOnePrivateReadyProfileAndLeavesNoStage() throws {
        for profile in [release, debug] {
            let lease = try MinibrainProfileAdmission.open(profile)
            let receipt = try MinibrainProfileReceipt.requireReady(in: profile.applicationSupportRoot, domain: profile.preferencesDomain)
            XCTAssertEqual(receipt.version, 1)
            XCTAssertEqual(receipt.kind, .fresh)
            XCTAssertEqual(receipt.setupPending, true)
            XCTAssertNil(receipt.chooserPending)
            XCTAssertEqual(receipt.domain, profile.preferencesDomain)
            XCTAssertEqual(try contents(profile.applicationSupportRoot), ["profile.json"])
            XCTAssertEqual(try mode(profile.applicationSupportRoot), 0o700)
            XCTAssertEqual(try mode(profile.applicationSupportRoot.appendingPathComponent("profile.json")), 0o600)
            withExtendedLifetime(lease) {}

            // A second launch keeps the same profile.
            _ = try MinibrainProfileAdmission.open(profile) { XCTFail("An existing profile was set up again") }
            XCTAssertEqual(try MinibrainProfileReceipt.load(from: profile.applicationSupportRoot, domain: profile.preferencesDomain), receipt)
        }
        XCTAssertEqual(try contents(support), [
            ".minibrain-agent-debug-seed.lock", ".minibrain-agent-profile.lock", "Minibrain Agent", "Minibrain Agent Debug"
        ])
    }

    func testHelperJoinsButNeverCreatesAProfile() throws {
        XCTAssertThrowsError(try MinibrainProfileAdmission.joinReady(release)) {
            XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .missing(self.release.applicationSupportRoot.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.applicationSupportRoot.path))
        let app = try MinibrainProfileAdmission.open(release)
        let helper = try MinibrainProfileAdmission.joinReady(release)
        withExtendedLifetime((app, helper)) {}
    }

    /// An app and helper share a profile. Replacing it needs every one of them gone.
    func testArchiveWaitsForEveryReaderAndThenKeepsTheOldState() throws {
        var lease: DebugProfileAccessLease? = try MinibrainProfileAdmission.open(debug)
        let sentinel = debug.applicationSupportRoot.appendingPathComponent("sentinel")
        try Data("mine".utf8).write(to: sentinel)
        XCTAssertThrowsError(try MinibrainProfileAdmission.archive(debug, preferences: [:]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
        withExtendedLifetime(lease) {}
        lease = nil

        let archive = try XCTUnwrap(try MinibrainProfileAdmission.archive(debug, preferences: ["choice": true]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: debug.applicationSupportRoot.path))
        XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent("state/sentinel")), Data("mine".utf8))
        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: archive.appendingPathComponent("preferences.plist")), format: nil)
        XCTAssertEqual(saved as? [String: Bool], ["choice": true])
    }

    /// Holding a lock is worth nothing once other processes lock a different file.
    func testExclusiveAdmissionIsProvenAgainstTheLockOthersFind() throws {
        let file = support.appendingPathComponent(release.identity.debugSeedLockFileName)
        let lease = try DebugProfileAccessLease.acquire(locations: release, exclusive: true)
        XCTAssertNoThrow(try lease.requireExclusive(over: release))
        XCTAssertThrowsError(try lease.requireExclusive(over: debug), "Another profile's lock")

        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try lease.requireExclusive(over: release), "Removed")
        let other = try DebugProfileAccessLease.acquire(locations: release, exclusive: true)
        XCTAssertThrowsError(try lease.requireExclusive(over: release), "Replaced")
        XCTAssertNoThrow(try other.requireExclusive(over: release))

        try other.allowWriters()
        let reader = try DebugProfileAccessLease.acquire(locations: release, exclusive: false)
        XCTAssertThrowsError(try other.requireExclusive(over: release), "Shared with a reader")
        reader.release()
        other.release()
        XCTAssertThrowsError(try other.requireExclusive(over: release), "Released")
    }

    func testRefusedSetupPublishesNothingAndCanBeRetried() throws {
        struct Refused: Error {}
        XCTAssertThrowsError(try MinibrainProfileAdmission.open(release) { throw Refused() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: release.applicationSupportRoot.path))
        XCTAssertNoThrow(try MinibrainProfileAdmission.open(release))
    }

    func testDirectoryThatAppearsDuringSetupIsNotAdopted() throws {
        let state = release.applicationSupportRoot
        XCTAssertThrowsError(try MinibrainProfileAdmission.open(release) {
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            try Data("foreign".utf8).write(to: state.appendingPathComponent("settings.json"))
        }) { XCTAssertEqual($0 as? MinibrainProfileAdmission.Failure, .appearedDuringSetup(state.path)) }
        XCTAssertEqual(try contents(state), ["settings.json"])
    }

    /// Every launch of a first run races for one profile. Losers must join it or report it busy.
    func testConcurrentFirstLaunchesAgreeOnOneProfile() throws {
        let profile = release
        let lock = NSLock()
        var leases: [DebugProfileAccessLease] = []
        var unexpected: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                let lease = try MinibrainProfileAdmission.open(profile)
                lock.withLock { leases.append(lease) }
            } catch DebugProfileAccessLease.Failure.busy {
            } catch {
                lock.withLock { unexpected.append(error) }
            }
        }
        XCTAssertTrue(unexpected.isEmpty, "\(unexpected)")
        XCTAssertFalse(leases.isEmpty && FileManager.default.fileExists(atPath: profile.applicationSupportRoot.path) == false)
        leases.removeAll()
        XCTAssertNoThrow(try MinibrainProfileAdmission.open(profile))
        XCTAssertEqual(try contents(profile.applicationSupportRoot), ["profile.json"])
    }

    // MARK: - Receipt

    func testAnythingButThisProductsReadyReceiptStaysClosed() throws {
        let state = release.applicationSupportRoot
        let file = state.appendingPathComponent("profile.json")
        let domain = release.preferencesDomain
        func json(version: Int = 1, domain: String = "dev.minibrain.agent", kind: String = "fresh", phase: String = "ready", _ more: String = "") -> String {
            """
            {"version": \(version), "transactionID": "\(UUID().uuidString)", "kind": "\(kind)",
             "createdAt": "2026-12-23T00:00:00Z", "domain": "\(domain)", "phase": "\(phase)"\(more)}
            """
        }
        let cases: [(String, MinibrainProfileReceipt.Failure)] = [
            (json(version: 2), .unsupportedVersion(2)),
            (json(domain: "dev.minibrain.agent.debug"), .wrongDomain("dev.minibrain.agent.debug")),
            (json(kind: "imported", phase: "pendingPreferences", #", "pendingPreferences": {}, "chooserPending": true"#), .pending),
            // Recovery would open these without the preferences or the chooser they still owe.
            (json(kind: "imported", phase: "pendingPreferences", #", "pendingPreferences": {}"#), .unreadable(file.path)),
            (json(kind: "imported", phase: "pendingPreferences", #", "pendingPreferences": {}, "chooserPending": false"#), .unreadable(file.path)),
            (json(kind: "imported", phase: "pendingPreferences", #", "chooserPending": true"#), .unreadable(file.path)),
            (json(phase: "pendingPreferences", #", "pendingPreferences": {}, "chooserPending": true"#), .unreadable(file.path)),
            (json(#", "chooserPending": true"#), .unreadable(file.path)),
            (json(phase: "future"), .unreadable(file.path)),
            ("{}", .unreadable(file.path)),
            (String(repeating: " ", count: 64 * 1024 + 1), .unreadable(file.path))
        ]
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (text, failure) in cases {
            try writePrivately(text, to: file)
            XCTAssertThrowsError(try MinibrainProfileAdmission.open(release) { XCTFail("Setup must not run over existing data") }) {
                XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, failure)
            }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        }
        try writePrivately(json(), to: file)
        XCTAssertNoThrow(try MinibrainProfileReceipt.requireReady(in: state, domain: domain))
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try MinibrainProfileAdmission.open(release)) {
            XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .unclassified(state.path))
        }
    }

    /// Finishing an import and showing the chooser are separate steps that a crash can separate.
    func testReceiptAdvancesInPlaceForItsOwnTransactionOnly() throws {
        let state = release.applicationSupportRoot
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pending = MinibrainProfileReceipt(
            kind: .imported, domain: release.preferencesDomain, phase: .pendingPreferences,
            pendingPreferences: ["flag": .bool(true), "policy": .string("all")], chooserPending: true
        )
        func stored() throws -> MinibrainProfileReceipt? {
            try MinibrainProfileReceipt.load(from: state, domain: release.preferencesDomain)
        }
        try pending.create(in: state)
        XCTAssertEqual(try stored(), pending)

        let ready = pending.finishingPreferences()
        try ready.replace(in: state)
        XCTAssertEqual(try stored(), ready)
        XCTAssertEqual(ready.phase, .ready)
        XCTAssertNil(ready.pendingPreferences)
        XCTAssertEqual(ready.chooserPending, true)
        try ready.acknowledgingChooser().replace(in: state)
        XCTAssertNil(try stored()?.chooserPending)
        XCTAssertEqual(try mode(state.appendingPathComponent("profile.json")), 0o600)
        XCTAssertEqual(try contents(state), ["profile.json"])

        let stranger = MinibrainProfileReceipt(kind: .imported, domain: release.preferencesDomain, phase: .ready)
        XCTAssertThrowsError(try stranger.replace(in: state))
        XCTAssertEqual(try stored(), ready.acknowledgingChooser())

        // A ready receipt that still lists values would replay them over the user's own.
        let url = state.appendingPathComponent("profile.json")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        record["pendingPreferences"] = ["flag": true]
        try JSONSerialization.data(withJSONObject: record).write(to: url)
        chmod(url.path, 0o600)
        XCTAssertThrowsError(try stored()) { XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .unreadable(url.path)) }
    }

    func testSetupAcknowledgmentCannotDropFutureReceiptFields() throws {
        let state = release.applicationSupportRoot
        _ = try MinibrainProfileAdmission.open(release)
        let file = state.appendingPathComponent(MinibrainProfileReceipt.fileName)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        record["futureSetup"] = ["pending": true]
        let bytes = try JSONSerialization.data(withJSONObject: record)
        try bytes.write(to: file)
        chmod(file.path, 0o600)
        let receipt = try MinibrainProfileReceipt.requireReady(in: state, domain: release.preferencesDomain)
        XCTAssertThrowsError(try receipt.acknowledgingSetup().replace(in: state)) {
            XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .unknownFields)
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testImportedReceiptCannotClaimFreshSetup() throws {
        let state = release.applicationSupportRoot
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let both = MinibrainProfileReceipt(kind: .imported, domain: release.preferencesDomain, phase: .ready, chooserPending: true, setupPending: true)
        try both.create(in: state)
        XCTAssertThrowsError(try MinibrainProfileReceipt.load(from: state, domain: release.preferencesDomain)) {
            XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .unreadable(state.appendingPathComponent(MinibrainProfileReceipt.fileName).path))
        }
    }

    func testReceiptMustBeOnePrivateRegularFile() throws {
        let state = release.applicationSupportRoot
        _ = try MinibrainProfileAdmission.open(release)
        let file = state.appendingPathComponent("profile.json")
        let bytes = try Data(contentsOf: file)
        func assertUnsafe(_ message: String) {
            XCTAssertThrowsError(try MinibrainProfileReceipt.load(from: state, domain: release.preferencesDomain), message) {
                XCTAssertEqual($0 as? MinibrainProfileReceipt.Failure, .unsafe(file.path), message)
            }
        }
        chmod(file.path, 0o620)
        assertUnsafe("writable by others")
        chmod(file.path, 0o600)
        let other = sandbox.appendingPathComponent("other.json")
        XCTAssertEqual(link(file.path, other.path), 0)
        assertUnsafe("hard link")
        unlink(file.path)
        XCTAssertEqual(symlink(other.path, file.path), 0)
        assertUnsafe("symlink")
        unlink(file.path)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        assertUnsafe("pipe")
        XCTAssertEqual(try Data(contentsOf: other), bytes)
    }

    // MARK: - Containment

    func testOtherProfilesAreRefusedUnderEverySpelling() throws {
        let ce = support.appendingPathComponent("RepoPrompt CE", isDirectory: true)
        try FileManager.default.createDirectory(at: ce, withIntermediateDirectories: true)
        let alias = sandbox.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: ce)
        var spellings = [ce, ce.appendingPathComponent("New/Folder"), alias, alias.appendingPathComponent("New"), support, home]
        // Not created yet, so only the volume's own case rule can match it.
        spellings.append(support.appendingPathComponent("RepoPrompt CE Debug"))
        if pathconf(support.path, _PC_CASE_SENSITIVE) != 1 {
            spellings += [support.appendingPathComponent("repoprompt ce"), support.appendingPathComponent("REPOPROMPT CE DEBUG/x")]
        }
        // Temporary folders and home folders both live on the volume this path exposes a second time.
        let resolved = try XCTUnwrap(realpath(ce.path, nil).map { pointer in defer { free(pointer) }
            return String(cString: pointer)
        })
        let firmlink = URL(fileURLWithPath: "/System/Volumes/Data" + resolved, isDirectory: true)
        if FileManager.default.fileExists(atPath: firmlink.path) { spellings.append(firmlink) }
        for profile in [release, debug] {
            for url in spellings {
                XCTAssertThrowsError(try profile.validateWritableRoot(url), url.path)
            }
            XCTAssertNoThrow(try profile.validateWritableRoot(profile.applicationSupportRoot))
        }
        XCTAssertThrowsError(try release.validateWritableRoot(debug.applicationSupportRoot))
        XCTAssertThrowsError(try debug.validateWritableRoot(release.applicationSupportRoot))
        XCTAssertEqual(try contents(ce), [])
    }

    func testUnicodeFormsNameTheSameFolder() throws {
        let composed = "Caf\u{E9}", decomposed = "Cafe\u{301}"
        let parent = try ProfilePathIdentity(sandbox.appendingPathComponent(composed))
        XCTAssertTrue(try parent.contains(ProfilePathIdentity(sandbox.appendingPathComponent(decomposed).appendingPathComponent("child"))))
        XCTAssertFalse(try parent.contains(ProfilePathIdentity(sandbox.appendingPathComponent("Cafe"))))
        XCTAssertFalse(try parent.contains(ProfilePathIdentity(sandbox.appendingPathComponent(composed + "s"))), "A longer sibling name")
    }

    /// Another task can create a workspace folder while its chats folder is being checked.
    func testFolderCreatedDuringTheCheckIsAcceptedButALinkOutIsRefused() throws {
        let outside = sandbox.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let workspaces = release.workspaceRoot
        try FileManager.default.createDirectory(at: workspaces, withIntermediateDirectories: true)

        func check(_ name: String, whenFolderAppears create: (URL) throws -> Void) throws {
            let folder = workspaces.appendingPathComponent(name, isDirectory: true)
            let resolvedBefore = try ProfilePathIdentity(folder)
            try create(folder)
            try release.validateMetadataURL(
                folder.appendingPathComponent("AgentSessions"), within: folder, rootIdentity: resolvedBefore, protected: []
            )
        }
        XCTAssertNoThrow(try check("Created") {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false)
        })
        XCTAssertThrowsError(try check("Linked") {
            try FileManager.default.createSymbolicLink(at: $0, withDestinationURL: outside)
        })
        XCTAssertThrowsError(try check("LinkedInside") {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: $0.appendingPathComponent("AgentSessions"), withDestinationURL: outside)
        })
    }

    // MARK: - Custom storage

    func testSelectedFolderGetsOneOwnedChildThatOnlyThisProfileReopens() throws {
        _ = try MinibrainProfileAdmission.open(release)
        let parent = sandbox.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let root = try release.admitCustomWorkspaceRoot(selectedDirectory: parent)
        XCTAssertEqual(root.path, parent.appendingPathComponent("Minibrain Agent").path)
        XCTAssertEqual(try release.admitCustomWorkspaceRoot(selectedDirectory: root), root, "Selecting the child must not nest it")
        XCTAssertEqual(try release.customWorkspaceRoot(selectedDirectory: parent), root)

        // The same folder under a new profile was never given to that profile.
        XCTAssertNotNil(try MinibrainProfileAdmission.archive(release, preferences: [:]))
        _ = try MinibrainProfileAdmission.open(release)
        XCTAssertThrowsError(try release.customWorkspaceRoot(selectedDirectory: parent)) {
            XCTAssertEqual($0 as? ProfileLocationError, .outsideOwnedRoot(root.path))
        }
        XCTAssertThrowsError(try release.admitCustomWorkspaceRoot(selectedDirectory: parent))
        XCTAssertEqual(try contents(root), ["profile.json"])
    }

    func testCustomStorageRefusesForeignContentAndMissingFolders() throws {
        _ = try MinibrainProfileAdmission.open(release)
        let parent = sandbox.appendingPathComponent("Work", isDirectory: true)
        let occupied = parent.appendingPathComponent("Minibrain Agent", isDirectory: true)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        let index = occupied.appendingPathComponent("workspacesIndex.json")
        try Data("[]".utf8).write(to: index)
        XCTAssertThrowsError(try release.admitCustomWorkspaceRoot(selectedDirectory: parent))
        XCTAssertEqual(try contents(occupied), ["workspacesIndex.json"])
        // An unplugged volume must not turn into a new empty folder.
        let gone = sandbox.appendingPathComponent("Gone", isDirectory: true)
        XCTAssertThrowsError(try release.customWorkspaceRoot(selectedDirectory: gone))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
        XCTAssertThrowsError(try release.admitCustomWorkspaceRoot(selectedDirectory: release.applicationSupportRoot))
    }

    /// Each of these could already hold another product's workspaces. Preference domains are shared
    /// with the developer's own apps, so the test supplies their values instead of writing them.
    func testCustomStorageRefusesEveryOtherProductsSelection() throws {
        _ = try MinibrainProfileAdmission.open(release)
        let taken = Dictionary(uniqueKeysWithValues: release.identity.protectedCustomStorageSelections.map {
            ("\($0.domain) \($0.key)", sandbox.appendingPathComponent($0.domain, isDirectory: true))
        })
        XCTAssertEqual(taken.count, 5)
        let roots = AppProfileLocations.foreignCustomRoots(identity: release.identity) { taken["\($0) \($1)"]?.path }
        XCTAssertEqual(Set(roots.map(\.path)), Set(taken.values.map(\.path)))
        let guarded = AppProfileLocations(identity: release.identity, homeDirectory: home, releaseCustomStorageRoots: roots)
        for folder in taken.values {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for selected in [folder, folder.appendingPathComponent("Nested", isDirectory: true)] {
                XCTAssertThrowsError(try guarded.admitCustomWorkspaceRoot(selectedDirectory: selected), selected.path) {
                    XCTAssertEqual($0 as? ProfileLocationError, .releaseAlias(selected.appendingPathComponent("Minibrain Agent").path))
                }
            }
            XCTAssertEqual(try contents(folder), [])
        }
    }

    // MARK: - Device identity

    func testDeviceIdentityHasOneWinner() throws {
        let url = support.appendingPathComponent(release.identity.deviceIdentityRelativePath)
        let lock = NSLock()
        var identifiers: [String] = []
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            guard let id = try? DeviceIdentityFile.loadOrCreate(at: url) else { return }
            lock.withLock { identifiers.append(id) }
        }
        XCTAssertEqual(identifiers.count, 16)
        XCTAssertEqual(Set(identifiers).count, 1)
        XCTAssertEqual(try contents(url.deletingLastPathComponent()), ["device-id"])
        XCTAssertEqual(try mode(url), 0o600)
    }

    func testDamagedOrLinkedDeviceIdentityIsNeitherReplacedNorFollowed() throws {
        let url = sandbox.appendingPathComponent("device-id")
        try Data("not a uuid".utf8).write(to: url)
        XCTAssertThrowsError(try DeviceIdentityFile.loadOrCreate(at: url))
        XCTAssertEqual(try Data(contentsOf: url), Data("not a uuid".utf8))
        let real = sandbox.appendingPathComponent("real")
        try Data(UUID().uuidString.utf8).write(to: real)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)
        XCTAssertThrowsError(try DeviceIdentityFile.loadOrCreate(at: url))
    }

    func testUnusualDeviceIdentityIsKeptByRepoPromptCEAndRefusedByMinibrain() throws {
        let url = sandbox.appendingPathComponent("ids/device-id")
        XCTAssertNotNil(try UUID(uuidString: XCTUnwrap(DeviceIdentityFile.identifier(for: .repoPromptCE, at: url))), "Created on first use")
        for (text, kept) in [("mac-studio\n", "mac-studio"), ("  \n", nil)] {
            try Data(text.utf8).write(to: url)
            XCTAssertNil(DeviceIdentityFile.identifier(for: .minibrainAgent, at: url), text)
            XCTAssertEqual(try Data(contentsOf: url), Data(text.utf8))

            let first = try XCTUnwrap(DeviceIdentityFile.identifier(for: .repoPromptCE, at: url))
            if let kept { XCTAssertEqual(first, kept) } else { XCTAssertNotNil(UUID(uuidString: first), "An empty file is replaced") }
            XCTAssertEqual(DeviceIdentityFile.identifier(for: .repoPromptCE, at: url), first, "The same on the next launch")
        }
    }

    // MARK: - Launching the app from the helper

    func testMissingProcessPathRejectsLaunchInsteadOfUsingArgv() {
        XCTAssertThrowsError(try runningExecutable(pid: -1)) { error in
            XCTAssertEqual(error as? AppLaunchError, .executablePathUnavailable)
        }
    }

    func testHelperOpensOnlyTheIntactAppAroundIt() throws {
        let identity = MCPFilesystemIdentity.minibrainAgent(.release)
        func app(_ name: String, bundle: String = "dev.minibrain.agent", executable: String = "MinibrainAgent") throws -> URL {
            let app = sandbox.appendingPathComponent("\(UUID().uuidString)/\(name)", isDirectory: true)
            let binaries = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": bundle, "CFBundleExecutable": executable]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            let main = binaries.appendingPathComponent(executable)
            try Data("#!/bin/sh\n".utf8).write(to: main)
            chmod(main.path, 0o755)
            return binaries.appendingPathComponent("minibrain-agent-mcp")
        }
        XCTAssertEqual(identity.productDisplayName, "minibrain Agent")
        XCTAssertEqual(identity.applicationStateDirectoryName, "Minibrain Agent")
        XCTAssertEqual(identity.cliClientNamePrefix, "Minibrain Agent CLI")
        let helper = try app("Minibrain Agent.app")
        let opened = try verifiedEnclosingApp(executableURL: helper, identity: identity)
        XCTAssertEqual(opened.lastPathComponent, "Minibrain Agent.app")
        // Build 67 has the same bundle identifier, so asking Launch Services could open it instead.
        for wrong in try [
            helper.deletingLastPathComponent().appendingPathComponent("repoprompt-mcp"),
            app("minibrain Agent.app"),
            app("RepoPrompt CE.app", executable: "RepoPrompt"),
            app("Minibrain Agent.app", executable: "RepoPrompt"),
            app("Minibrain Agent.app", bundle: "dev.minibrain.agent.candidate"),
            sandbox.appendingPathComponent("bin/minibrain-agent")
        ] {
            XCTAssertThrowsError(try verifiedEnclosingApp(executableURL: wrong, identity: identity), wrong.path)
        }
    }

    // MARK: - Helpers

    private func contents(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func mode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func writePrivately(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
        chmod(url.path, 0o600)
    }
}
