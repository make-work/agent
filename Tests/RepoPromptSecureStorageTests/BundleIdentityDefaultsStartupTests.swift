import Foundation
import RepoPromptSecureStorage
import XCTest

final class BundleIdentityDefaultsStartupTests: XCTestCase {
    private static let testKeys = [
        "GlobalCustomStorageURL",
        "agentOnboardingHasSeen",
        "agentModeShowComposeTabsWithoutAgentSessions",
        "startupRestorePolicy_v1",
        "autoRestoreWorkspacesEnabled_v2"
    ]

    private static func testNormalize(_ raw: [String: Any]) -> [String: MakeWorkDefaultsMigration.PreferenceValue] {
        var result: [String: MakeWorkDefaultsMigration.PreferenceValue] = [:]
        if let path = raw["GlobalCustomStorageURL"] as? String,
           !path.isEmpty, path.hasPrefix("/"), !path.hasPrefix("//"), !path.utf8.contains(0)
        {
            result["GlobalCustomStorageURL"] = .string(path)
        }
        if let seen = MakeWorkDefaultsMigration.exactBool(raw["agentOnboardingHasSeen"]) {
            result["agentOnboardingHasSeen"] = .bool(seen)
        }
        if let showCompose = MakeWorkDefaultsMigration.exactBool(raw["agentModeShowComposeTabsWithoutAgentSessions"]) {
            result["agentModeShowComposeTabsWithoutAgentSessions"] = .bool(showCompose)
        }
        let validPolicies = Set(["allSavedWindows", "lastActiveWindow", "workspaceChooser"])
        if let policy = raw["startupRestorePolicy_v1"] as? String, validPolicies.contains(policy) {
            result["startupRestorePolicy_v1"] = .string(policy)
            result["autoRestoreWorkspacesEnabled_v2"] = .bool(policy != "workspaceChooser")
        } else if let legacy = MakeWorkDefaultsMigration.exactBool(raw["autoRestoreWorkspacesEnabled_v2"]) {
            result["startupRestorePolicy_v1"] = .string(legacy ? "allSavedWindows" : "workspaceChooser")
            result["autoRestoreWorkspacesEnabled_v2"] = .bool(legacy)
        }
        return result
    }

    private static func testCoherentPair(_ domain: [String: Any]) -> Bool {
        let rawPolicy = domain["startupRestorePolicy_v1"]
        let rawLegacy = domain["autoRestoreWorkspacesEnabled_v2"]
        if rawPolicy == nil, rawLegacy == nil { return true }
        guard let policy = rawPolicy as? String,
              ["allSavedWindows", "lastActiveWindow", "workspaceChooser"].contains(policy),
              let legacy = MakeWorkDefaultsMigration.exactBool(rawLegacy)
        else { return false }
        return (policy != "workspaceChooser") == legacy
    }

    private final class MockPreferencesStore: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: [String: [String: Any]] = [:]
        private var persisted: [String: [String: Any]] = [:]
        private var readCounts: [String: Int] = [:]
        private var writeCounts: [String: Int] = [:]
        private var syncCounts: [String: Int] = [:]
        private var writeLog: [(domain: String, key: String)] = []
        var readHook: ((_ domain: String, _ keys: [String]?, _ readIndex: Int, _ current: [String: Any]) -> [String: Any]?)?
        var syncHook: ((_ domain: String, _ syncIndex: Int) -> Bool)?

        func seed(_ domain: String, values: [String: Any]) {
            lock.lock()
            cached[domain] = values
            persisted[domain] = values
            lock.unlock()
        }

        func clearCacheToPersisted(_ domain: String) {
            lock.lock()
            cached[domain] = persisted[domain] ?? [:]
            lock.unlock()
        }

        func domain(_ name: String) -> [String: Any] {
            lock.lock()
            defer { lock.unlock() }
            return cached[name] ?? [:]
        }

        func persistedDomain(_ name: String) -> [String: Any] {
            lock.lock()
            defer { lock.unlock() }
            return persisted[name] ?? [:]
        }

        func reads(for domain: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return readCounts[domain] ?? 0
        }

        func writes(for domain: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return writeCounts[domain] ?? 0
        }

        func syncs(for domain: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return syncCounts[domain] ?? 0
        }

        func writtenKeys(for domain: String) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return writeLog.filter { $0.domain == domain }.map(\.key)
        }

        var store: MakeWorkDefaultsMigration.Store {
            MakeWorkDefaultsMigration.Store(
                readDomain: { [weak self] domain, keys in
                    guard let self else { return nil }
                    lock.lock()
                    let count = (readCounts[domain] ?? 0) + 1
                    readCounts[domain] = count
                    let full = cached[domain] ?? [:]
                    let filtered = keys.map { keyList in
                        let set = Set(keyList)
                        return full.filter { set.contains($0.key) }
                    } ?? full
                    let hook = readHook
                    lock.unlock()
                    if let hook {
                        return hook(domain, keys, count, filtered)
                    }
                    return filtered
                },
                setValue: { [weak self] key, value, domain in
                    guard let self else { return }
                    lock.lock()
                    var current = cached[domain] ?? [:]
                    if let value {
                        current[key] = value
                    } else {
                        current.removeValue(forKey: key)
                    }
                    cached[domain] = current
                    writeCounts[domain] = (writeCounts[domain] ?? 0) + 1
                    writeLog.append((domain, key))
                    lock.unlock()
                },
                synchronize: { [weak self] domain in
                    guard let self else { return false }
                    lock.lock()
                    let count = (syncCounts[domain] ?? 0) + 1
                    syncCounts[domain] = count
                    let hook = syncHook
                    lock.unlock()
                    let ok = hook?(domain, count) ?? true
                    if ok {
                        lock.lock()
                        persisted[domain] = cached[domain] ?? [:]
                        lock.unlock()
                    }
                    return ok
                }
            )
        }
    }

    /// The real preference system, with a domain in a temporary folder so that nothing is left in the
    /// user's preferences.
    func testLiveStoreReadsAnEmptyDomainAndItsValuesReachAnotherProcess() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("mba-defaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let domain = folder.appendingPathComponent("dev.example.test").path
        func defaults(_ arguments: String...) throws -> Data {
            let (process, pipe) = (Process(), Pipe())
            process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { process.waitUntilExit() }
            return try pipe.fileHandleForReading.readToEnd() ?? Data()
        }
        let wanted: [String: Any] = ["policy": "all", "flag": true]
        let store = MakeWorkDefaultsMigration.Store.live
        XCTAssertEqual(store.readDomain(domain, nil) as NSDictionary?, [:], "Empty, not unavailable")

        for (key, value) in wanted {
            store.setValue(key, value, domain)
        }
        XCTAssertTrue(store.synchronize(domain))
        XCTAssertEqual(store.readDomain(domain, nil) as NSDictionary?, wanted as NSDictionary)
        // A named suite also searches the global domain, so ask for the domain itself.
        XCTAssertEqual(UserDefaults.standard.persistentDomain(forName: domain) as NSDictionary?, wanted as NSDictionary)
        let cold = try PropertyListSerialization.propertyList(from: defaults("export", domain, "-"), format: nil)
        XCTAssertEqual(cold as? NSDictionary, wanted as NSDictionary)
    }

    func testMigrationPersistsBeforeStartupCanReadItAndSurvivesAbruptExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let domain = "com.repoprompt.ce.tests.defaults.\(UUID().uuidString)"
        let executable = try compileFixture(Self.fixture, domain: domain, in: root)

        defer { try? run(executable, ["cleanup", domain]) }
        try run(executable, ["seed", domain])
        try run(executable, ["migrate", domain])
        try run(executable, ["restart", domain])
    }

    func testMakeWorkFirstLaunchPersistsAcrossAbruptExitAndNeverReimports() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let domain = "com.repoprompt.ce.tests.makework.\(UUID().uuidString)"
        let executable = try compileFixture(Self.makeWorkFixture, domain: domain, in: root)

        defer { try? run(executable, ["cleanup", domain]) }
        // 1. All five keys with lastActiveWindow (overriding disagreeing legacy false), primed UserDefaults, _exit after ready.
        try run(executable, ["seed-last-active", domain])
        try run(executable, ["prepare-and-exit", domain])
        try run(executable, ["verify-last-active-and-ack", domain])
        try run(executable, ["verify-no-reimport", domain])

        // 2. Explicit opt-out (workspaceChooser + explicit false onboarding) survives abrupt exit.
        try run(executable, ["cleanup", domain])
        try run(executable, ["seed-opt-out", domain])
        try run(executable, ["prepare-and-exit", domain])
        try run(executable, ["verify-opt-out-and-ack", domain])

        // 3. Absent RPCE source followed by later RPCE install never triggers import.
        try run(executable, ["cleanup", domain])
        try run(executable, ["prepare-empty-and-ack", domain])
        try run(executable, ["seed-last-active", domain])
        try run(executable, ["verify-absent-stays-unimported", domain])
    }

    func testMakeWorkExistingUserStrictNoOpAndAdmissionGating() {
        let source = "test.rpce"
        let dest = "test.makework"
        let conflictingRPCE: [String: Any] = [
            "GlobalCustomStorageURL": "/Volumes/RPCE/Workspaces",
            "agentOnboardingHasSeen": true,
            "agentModeShowComposeTabsWithoutAgentSessions": true,
            "startupRestorePolicy_v1": "allSavedWindows",
            "autoRestoreWorkspacesEnabled_v2": true
        ]

        // Existing user populations: B=62, B=63, false-only, build-only, updater-only,
        // single policy key (both forms), and unknown markers.
        let existingDestinations: [(String, [String: Any])] = [
            ("b62", ["SUHasLaunchedBefore": true, "startupRestorePolicy_v1": "workspaceChooser", "autoRestoreWorkspacesEnabled_v2": false]),
            ("b63", ["lastSeenChangelogVersion": "1.63.0", "GlobalCustomStorageURL": "/Users/existing/Workspaces", "agentOnboardingHasSeen": true]),
            ("false-only", ["agentOnboardingHasSeen": false]),
            ("build-only", ["lastSeenChangelogVersion": "1.62.0"]),
            ("updater-only", ["SUHasLaunchedBefore": true]),
            ("policy-key-only", ["startupRestorePolicy_v1": "workspaceChooser"]),
            ("legacy-bool-only", ["autoRestoreWorkspacesEnabled_v2": false]),
            ("unknown-marker-string", [MakeWorkDefaultsMigration.markerKey: "v0"]),
            ("unknown-marker-bool", [MakeWorkDefaultsMigration.markerKey: true]),
            ("unknown-marker-dict", [MakeWorkDefaultsMigration.markerKey: ["phase": "future"]])
        ]

        for (label, initialDest) in existingDestinations {
            let mock = MockPreferencesStore()
            mock.seed(source, values: conflictingRPCE)
            mock.seed(dest, values: initialDest)

            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isAdmittedBuild: true,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )

            guard case .normal = result else {
                XCTFail("Expected strict no-op for \(label)")
                continue
            }
            XCTAssertEqual(mock.reads(for: source), 0, "Zero source reads for \(label)")
            XCTAssertEqual(mock.writes(for: dest), 0, "Zero destination writes for \(label)")
            XCTAssertEqual(mock.syncs(for: dest), 0, "Zero destination syncs for \(label)")
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), initialDest), "Destination unchanged for \(label)")
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(source), conflictingRPCE), "Source unchanged for \(label)")
        }

        // Rejected bundles and suppressed launches perform zero domain reads and evaluate signing lazily.
        for bundle in [nil, "com.repoprompt.ce", "com.repoprompt.ce.debug"] as [String?] {
            let mock = MockPreferencesStore()
            mock.seed(source, values: conflictingRPCE)
            var signingEvaluated = false
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: bundle,
                isAdmittedBuild: true,
                isMakeWorkSigned: { signingEvaluated = true
                    return true
                },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .normal = result else { XCTFail("Expected .normal for rejected bundle")
                return
            }
            XCTAssertFalse(signingEvaluated, "Rejected bundle must not evaluate code signing")
            XCTAssertEqual(mock.reads(for: dest), 0)
            XCTAssertEqual(mock.reads(for: source), 0)
        }

        for (admitted, signed) in [(false, true), (true, false)] {
            let mock = MockPreferencesStore()
            mock.seed(source, values: conflictingRPCE)
            var signingEvaluated = false
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isAdmittedBuild: admitted,
                isMakeWorkSigned: { signingEvaluated = true
                    return signed
                },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .normal = result else { XCTFail("Expected .normal for suppressed/unsigned launch")
                return
            }
            XCTAssertEqual(signingEvaluated, admitted)
            XCTAssertEqual(mock.reads(for: dest), 0)
            XCTAssertEqual(mock.reads(for: source), 0)
        }
    }

    func testMakeWorkInterruptionAndFaultInjectionAtEachStage() {
        let source = "test.rpce"
        let dest = "test.makework"
        let stagedValues: [String: Any] = [
            "GlobalCustomStorageURL": "/Volumes/Frozen/Workspaces",
            "agentOnboardingHasSeen": NSNumber(value: true),
            "startupRestorePolicy_v1": "lastActiveWindow",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
        ]
        let pendingMarker: [String: Any] = ["phase": "pending", "values": stagedValues]
        let mutatedSource: [String: Any] = [
            "GlobalCustomStorageURL": "/Volumes/Mutated/Workspaces",
            "startupRestorePolicy_v1": "workspaceChooser",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: false)
        ]

        // 1. Resume from pending-only, policy-half, legacy-half, and complete-before-ready without reading mutated source.
        let resumptionSeeds: [(String, [String: Any])] = [
            ("pending-only", [MakeWorkDefaultsMigration.markerKey: pendingMarker]),
            ("policy-half", [MakeWorkDefaultsMigration.markerKey: pendingMarker, "startupRestorePolicy_v1": "lastActiveWindow"]),
            ("legacy-half", [MakeWorkDefaultsMigration.markerKey: pendingMarker, "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)]),
            ("complete-before-ready", stagedValues.merging([MakeWorkDefaultsMigration.markerKey: pendingMarker]) { _, rhs in rhs })
        ]
        for (label, seedDest) in resumptionSeeds {
            let mock = MockPreferencesStore()
            mock.seed(source, values: mutatedSource)
            mock.seed(dest, values: seedDest)
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = result else {
                XCTFail("Expected .inspectionDue resuming \(label)")
                continue
            }
            XCTAssertEqual(mock.reads(for: source), 0, "Pending recovery must never consult source (\(label))")
            XCTAssertEqual(mock.domain(dest)["startupRestorePolicy_v1"] as? String, "lastActiveWindow")
            XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(mock.domain(dest)["autoRestoreWorkspacesEnabled_v2"]), true)
            XCTAssertEqual(mock.domain(dest)["GlobalCustomStorageURL"] as? String, "/Volumes/Frozen/Workspaces")
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "ready")
            if label == "pending-only" {
                // Storage and optional keys precede the enum, followed by legacy bool.
                let written = mock.writtenKeys(for: dest)
                XCTAssertEqual(written, [
                    "GlobalCustomStorageURL",
                    "agentOnboardingHasSeen",
                    "startupRestorePolicy_v1",
                    "autoRestoreWorkspacesEnabled_v2",
                    MakeWorkDefaultsMigration.markerKey
                ])
            }
            XCTAssertTrue(ack())
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
        }

        // 2. Ready before inspection resumes at inspectionDue without reading source.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: mutatedSource)
            mock.seed(dest, values: [MakeWorkDefaultsMigration.markerKey: "ready"])
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = result else { XCTFail("Expected .inspectionDue for ready")
                return
            }
            XCTAssertEqual(mock.reads(for: source), 0)
            XCTAssertTrue(ack())
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
        }

        // 3. Inject failed sync at each stage (1 = stagePending, 2 = publishValues, 3 = markReady).
        for (failingSync, expectedStage) in [
            (1, MakeWorkDefaultsMigration.Stage.stagePending),
            (2, MakeWorkDefaultsMigration.Stage.publishValues),
            (3, MakeWorkDefaultsMigration.Stage.markReady)
        ] {
            let mock = MockPreferencesStore()
            mock.seed(source, values: stagedValues)
            mock.syncHook = { _, count in count != failingSync }
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, _) = result else {
                XCTFail("Expected failure at sync \(failingSync)")
                continue
            }
            XCTAssertEqual(failure.stage, expectedStage)
            XCTAssertEqual(failure.reason, .syncFailed)
        }

        // 4. Inject wrong-type readback (int 1 instead of CFBoolean true) at verifyPublished — never accepts unverified pair.
        do {
            let mock = MockPreferencesStore()
            mock.seed(dest, values: [MakeWorkDefaultsMigration.markerKey: pendingMarker])
            mock.readHook = { domain, _, readCount, current in
                guard domain == dest, readCount == 2 else { return current }
                var corrupted = current
                corrupted["autoRestoreWorkspacesEnabled_v2"] = NSNumber(value: 1) // integer lookalike, not CFBoolean!
                return corrupted
            }
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, _) = result else {
                XCTFail("Wrong-type integer readback must fail verification")
                return
            }
            XCTAssertEqual(failure.stage, .verifyPublished)
            XCTAssertEqual(failure.reason, .verificationFailed)
            XCTAssertEqual(failure.keys, ["autoRestoreWorkspacesEnabled_v2"])
        }

        // 5. Surviving true from lastActiveWindow + changed path conflicts before publishing;
        // decline removes the migration-owned true while preserving the externally changed path.
        do {
            let mock = MockPreferencesStore()
            mock.seed(dest, values: [
                MakeWorkDefaultsMigration.markerKey: pendingMarker,
                "GlobalCustomStorageURL": "/Volumes/ChangedByUser/Workspaces",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ])
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, decline) = result else {
                XCTFail("Changed path must conflict before publishing policy")
                return
            }
            XCTAssertEqual(failure.stage, .publishValues)
            XCTAssertEqual(failure.reason, .destinationConflict)
            XCTAssertEqual(failure.keys, ["GlobalCustomStorageURL"])
            XCTAssertNil(mock.domain(dest)["startupRestorePolicy_v1"])
            XCTAssertTrue(decline())
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "declined")
            XCTAssertEqual(mock.domain(dest)["GlobalCustomStorageURL"] as? String, "/Volumes/ChangedByUser/Workspaces")
            XCTAssertNil(mock.domain(dest)["autoRestoreWorkspacesEnabled_v2"])
            XCTAssertNil(mock.domain(dest)["startupRestorePolicy_v1"])
            let relaunch = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .normal = relaunch else {
                XCTFail("Decline cleaned migration-owned legacy true; relaunch should use clean local settings")
                return
            }
            XCTAssertNil(mock.domain(dest)["autoRestoreWorkspacesEnabled_v2"])
        }

        // 5b. A pre-existing torn legacy true under declined still enforces protectedChooser.
        do {
            let mock = MockPreferencesStore()
            mock.seed(dest, values: [
                MakeWorkDefaultsMigration.markerKey: "declined",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ])
            let relaunch = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .protectedChooser = relaunch else {
                XCTFail("Torn legacy true under declined must keep protected chooser")
                return
            }
        }

        // 6. Staged allSavedWindows + newer false must fail and never auto-enable.
        do {
            let stagedAll: [String: Any] = [
                "phase": "pending",
                "values": [
                    "startupRestorePolicy_v1": "allSavedWindows",
                    "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
                ]
            ]
            let mock = MockPreferencesStore()
            mock.seed(dest, values: [
                MakeWorkDefaultsMigration.markerKey: stagedAll,
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: false)
            ])
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, _) = result else {
                XCTFail("Newer false must block staged allSavedWindows")
                return
            }
            XCTAssertEqual(failure.stage, .publishValues)
            XCTAssertEqual(failure.reason, .destinationConflict)
            XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(mock.domain(dest)["autoRestoreWorkspacesEnabled_v2"]), false)
            XCTAssertNil(mock.domain(dest)["startupRestorePolicy_v1"])
        }
    }

    func testMakeWorkEscapePathsDeclineRetryAndUnwritablePreferences() {
        let source = "test.rpce"
        let dest = "test.makework"
        let rpceSource: [String: Any] = [
            "startupRestorePolicy_v1": "allSavedWindows",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
        ]

        // 1. Malformed pending records (partial pair, contradictory pair, extra field, non-allowlisted key).
        let malformedPendingRecords: [[String: Any]] = [
            ["phase": "pending", "values": ["startupRestorePolicy_v1": "allSavedWindows"]],
            ["phase": "pending", "values": ["startupRestorePolicy_v1": "workspaceChooser", "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)]],
            ["phase": "pending", "values": ["agentOnboardingHasSeen": NSNumber(value: true)], "extra": "bad"],
            ["phase": "pending", "values": ["SUFeedURL": "https://evil.example/appcast.xml"]],
            ["phase": "pending", "values": [String: Any]()]
        ]
        for record in malformedPendingRecords {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.seed(dest, values: [MakeWorkDefaultsMigration.markerKey: record])
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, decline) = result else {
                XCTFail("Malformed pending record must fail")
                continue
            }
            XCTAssertEqual(failure.stage, .validatePending)
            XCTAssertEqual(failure.reason, .malformedPending)
            XCTAssertEqual(mock.reads(for: source), 0)
            XCTAssertTrue(decline())
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "declined")
            // Subsequent launch reads zero source keys.
            let next = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .normal = next else { XCTFail("Clean declined without torn pair returns .normal")
                continue
            }
            XCTAssertEqual(mock.reads(for: source), 0)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(source), rpceSource))
        }

        // 2. Permanent sync failure during staging and publishing: decline fails (run-only), second launch still offers escape.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, _ in false }
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, decline) = first else { XCTFail("Expected sync failure")
                return
            }
            XCTAssertEqual(failure.stage, .stagePending)
            XCTAssertFalse(decline(), "Unwritable preferences must report run-only decline")

            // Fresh process sees durable empty disk (cache cleared to persisted) and can still continue.
            mock.clearCacheToPersisted(dest)
            let second = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(_, secondDecline) = second else { XCTFail("Second launch must still offer failure escape")
                return
            }
            XCTAssertFalse(secondDecline())
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(source), rpceSource))
        }

        // 3. Competing profile arriving before decline must never be overwritten.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.readHook = { domain, _, _, current in
                domain == source ? nil : current
            }
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, decline) = first else { XCTFail("Expected source read failure")
                return
            }
            XCTAssertEqual(failure.stage, .readSource)
            mock.seed(dest, values: ["existingCompetingKey": "keep-me"])
            XCTAssertFalse(decline(), "Decline must refuse to overwrite a competing profile")
            XCTAssertNil(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey])
            XCTAssertEqual(mock.domain(dest)["existingCompetingKey"] as? String, "keep-me")
        }

        // 4. Retry synchronizes before rereading cached marker and succeeds once sync recovers.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count > 1 } // Fail first sync (stagePending), succeed on retry.
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(failure, _) = first else { XCTFail("Expected first attempt failure")
                return
            }
            XCTAssertEqual(failure.stage, .stagePending)
            let syncsBeforeRetry = mock.syncs(for: dest)

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = retry else { XCTFail("Expected retry success")
                return
            }
            XCTAssertGreaterThan(mock.syncs(for: dest), syncsBeforeRetry)
            XCTAssertTrue(ack())
            XCTAssertEqual(mock.domain(dest)["startupRestorePolicy_v1"] as? String, "allSavedWindows")
            XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(mock.domain(dest)["autoRestoreWorkspacesEnabled_v2"]), true)
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
        }
    }

    func testMakeWorkDeclineAfterPublicationCleansStagedKeysPreservesExternalAndRejectsStaleReady() {
        let source = "test.rpce"
        let dest = "test.makework"
        let rpceSource: [String: Any] = [
            "GlobalCustomStorageURL": "/Volumes/Imported/Workspaces",
            "agentOnboardingHasSeen": NSNumber(value: true),
            "startupRestorePolicy_v1": "allSavedWindows",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
        ]

        // 1. Failed sync after partial publication (publishValues) or full publication (markReady)
        // -> decline removes all migration-owned keys, preserves unrelated/modified keys, and relaunch is clean.
        for (failingSync, expectedStage) in [
            (2, MakeWorkDefaultsMigration.Stage.publishValues),
            (3, MakeWorkDefaultsMigration.Stage.markReady)
        ] {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count != failingSync }
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, decline) = result else {
                XCTFail("Expected failure at \(expectedStage)")
                continue
            }
            XCTAssertEqual(failure.stage, expectedStage)
            XCTAssertTrue(decline(), "Decline after \(expectedStage) must succeed once sync works")
            let afterDecline = mock.domain(dest)
            XCTAssertEqual(afterDecline[MakeWorkDefaultsMigration.markerKey] as? String, "declined")
            for key in rpceSource.keys {
                XCTAssertNil(afterDecline[key], "Staged key \(key) must be removed after decline from \(expectedStage)")
            }

            // Relaunch never runs with imported settings and never re-reads RPCE.
            let readsBeforeRelaunch = mock.reads(for: source)
            let relaunch = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .normal = relaunch else {
                XCTFail("Clean declined relaunch should return .normal")
                continue
            }
            XCTAssertEqual(mock.reads(for: source), readsBeforeRelaunch)
            for key in rpceSource.keys {
                XCTAssertNil(mock.domain(dest)[key])
            }
        }

        // 2. Failed retry (`isRetry: true` sync failure) preserves staged ownership for subsequent decline.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            // Fail sync #2 (publishValues) AND sync #3 (retry synchronize), then allow sync #4 (decline).
            mock.syncHook = { _, count in count != 2 && count != 3 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case .failed = first else {
                XCTFail("Expected publishValues failure")
                return
            }
            let failedRetry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = failedRetry else {
                XCTFail("Expected retry sync failure")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .syncFailed)
            XCTAssertTrue(retryDecline(), "Decline after failed retry must still own staged pending record and clean keys")
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "declined")
            for key in rpceSource.keys {
                XCTAssertNil(mock.domain(dest)[key])
            }
        }

        // 3. Unverifiable cleanup (removed key still reads back) must return false (run-only opt-out).
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count != 2 }
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(_, decline) = result else {
                XCTFail("Expected publishValues failure")
                return
            }
            mock.readHook = { domain, keys, _, current in
                guard domain == dest, keys != nil else { return current }
                var stale = current
                stale["GlobalCustomStorageURL"] = "/Volumes/Imported/Workspaces"
                return stale
            }
            XCTAssertFalse(decline(), "Unverified key removal must report run-only decline")
        }

        // 4. Stale `.exactMarkerOrReady` decline callback must NEVER wipe a competing migration's `ready` domain.
        let competingReadyDomains: [(String, [String: Any])] = [
            ("empty-ready", [MakeWorkDefaultsMigration.markerKey: "ready"]),
            ("different-values", [
                MakeWorkDefaultsMigration.markerKey: "ready",
                "GlobalCustomStorageURL": "/Volumes/OtherMigration/Workspaces",
                "agentOnboardingHasSeen": NSNumber(value: true),
                "startupRestorePolicy_v1": "allSavedWindows",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ]),
            ("extra-key", [
                MakeWorkDefaultsMigration.markerKey: "ready",
                "GlobalCustomStorageURL": "/Volumes/Imported/Workspaces",
                "agentOnboardingHasSeen": NSNumber(value: true),
                "startupRestorePolicy_v1": "allSavedWindows",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true),
                "unrelatedCompetingKey": "preserve-me"
            ])
        ]
        for (label, competingDomain) in competingReadyDomains {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count != 3 } // Fail markReady -> produces .exactMarkerOrReady decline callback.
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, staleDecline) = result else {
                XCTFail("Expected markReady failure for \(label)")
                continue
            }
            XCTAssertEqual(failure.stage, .markReady)
            mock.seed(dest, values: competingDomain)
            XCTAssertFalse(staleDecline(), "Stale ready decline must reject competing domain (\(label))")
            XCTAssertTrue(
                MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingDomain),
                "Competing ready domain must remain untouched (\(label))"
            )
        }

        // 5. Failed markReady sync (#3) -> failed Retry sync (#4) -> Continue Without Import
        // retains `.exactMarkerOrReady` ownership, cleans all migration-owned keys, sets declined,
        // and leaves the next launch clean (while still rejecting a competing domain).
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            // Fail sync #3 (markReady) AND sync #4 (Retry synchronize), then allow sync #5 (decline).
            mock.syncHook = { _, count in count != 3 && count != 4 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected markReady sync failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .markReady)
            XCTAssertEqual(firstFailure.reason, .syncFailed)
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "ready")

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Expected Retry sync failure")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .syncFailed)
            XCTAssertTrue(retryDecline(), "Decline after markReady failure + failed Retry must clean all migration-owned keys")
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "declined")
            for key in rpceSource.keys {
                XCTAssertNil(mock.domain(dest)[key], "Staged key \(key) must be removed after post-retry decline")
            }

            let relaunch = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case .normal = relaunch else {
                XCTFail("Relaunch after clean post-retry decline must return .normal")
                return
            }
            for key in rpceSource.keys {
                XCTAssertNil(mock.domain(dest)[key])
            }
        }

        // 6. Competing pending B arriving between failed markReady sync (#3) and failed Retry sync (#4)
        // must never be adopted: Continue returns false with zero writes to B's domain.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count != 3 && count != 4 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected markReady sync failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .markReady)

            let competingValues: [String: Any] = [
                "GlobalCustomStorageURL": "/Volumes/CompetingB/Workspaces",
                "startupRestorePolicy_v1": "lastActiveWindow",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ]
            let competingPendingB: [String: Any] = [
                MakeWorkDefaultsMigration.markerKey: [
                    "phase": "pending",
                    "values": competingValues
                ],
                "GlobalCustomStorageURL": "/Volumes/CompetingB/Workspaces",
                "startupRestorePolicy_v1": "lastActiveWindow",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ]
            mock.seed(dest, values: competingPendingB)
            let writesBeforeRetry = mock.writes(for: dest)

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Expected Retry sync failure")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertFalse(retryDecline(), "Continue must reject competing pending B instead of adopting it")
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry, "Zero writes permitted to competing pending B")
            XCTAssertTrue(
                MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingPendingB),
                "Competing pending B domain must remain untouched"
            )
        }
    }

    func testMakeWorkRetryAndRecheckRejectCompetingPendingAndPreserveLegitimateResume() {
        let source = "test.rpce"
        let dest = "test.makework"
        let rpceSource: [String: Any] = [
            "GlobalCustomStorageURL": "/Volumes/ImportedA/Workspaces",
            "agentOnboardingHasSeen": NSNumber(value: true),
            "startupRestorePolicy_v1": "allSavedWindows",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
        ]

        // 1. Failed A markReady (#3) -> competing valid pending B -> Retry sync #4 succeeds (sync #5 armed to fail):
        // Retry must refuse with .destinationConflict (0 writes, never adopts B), and Continue must return false (0 writes).
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count != 3 && count != 5 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected markReady sync failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .markReady)

            let competingValuesB: [String: Any] = [
                "GlobalCustomStorageURL": "/Volumes/CompetingB/Workspaces",
                "agentOnboardingHasSeen": NSNumber(value: false),
                "startupRestorePolicy_v1": "lastActiveWindow",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ]
            let competingPendingB: [String: Any] = [
                MakeWorkDefaultsMigration.markerKey: [
                    "phase": "pending",
                    "values": competingValuesB
                ],
                "GlobalCustomStorageURL": "/Volumes/CompetingB/Workspaces",
                "agentOnboardingHasSeen": NSNumber(value: false),
                "startupRestorePolicy_v1": "lastActiveWindow",
                "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
            ]
            mock.seed(dest, values: competingPendingB)
            let writesBeforeRetry = mock.writes(for: dest)
            let syncsBeforeRetry = mock.syncs(for: dest)

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Expected competing pending B to be refused on Retry")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .destinationConflict)
            XCTAssertEqual(retryFailure.keys, [MakeWorkDefaultsMigration.markerKey])
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry, "Retry must perform zero writes when refusing competing pending B")
            XCTAssertEqual(mock.syncs(for: dest), syncsBeforeRetry + 1, "Retry must stop after sync #4 without advancing to markReady")
            XCTAssertFalse(retryDecline(), "Continue must reject competing pending B instead of adopting it")
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry, "Continue must perform zero writes to competing pending B")
            XCTAssertTrue(
                MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingPendingB),
                "Competing pending B marker, GlobalCustomStorageURL, and onboarding must remain untouched"
            )
        }

        // 2. Failed A markReady (#3) -> competing pending B with conflicting onboarding (no later I/O fault):
        // Retry sync #4 succeeds and must refuse with .destinationConflict (0 writes), and Continue returns false (0 writes).
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in count != 3 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected markReady sync failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .markReady)

            let conflictingPendingB: [String: Any] = [
                MakeWorkDefaultsMigration.markerKey: [
                    "phase": "pending",
                    "values": [
                        "GlobalCustomStorageURL": "/Volumes/CompetingB/Workspaces",
                        "agentOnboardingHasSeen": NSNumber(value: true)
                    ]
                ],
                "GlobalCustomStorageURL": "/Volumes/CompetingB/Workspaces",
                "agentOnboardingHasSeen": NSNumber(value: false)
            ]
            mock.seed(dest, values: conflictingPendingB)
            let writesBeforeRetry = mock.writes(for: dest)

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Expected conflicting competing pending B to be refused on Retry")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .destinationConflict)
            XCTAssertEqual(retryFailure.keys, [MakeWorkDefaultsMigration.markerKey])
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry)
            XCTAssertFalse(retryDecline(), "Continue must reject competing pending B even with no later I/O fault")
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry)
            XCTAssertTrue(
                MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), conflictingPendingB),
                "Competing pending B must remain untouched"
            )
        }

        // 3. Recheck race: Attempt 1 reads empty destination -> competing pending B arrives before rechecked:
        // Recheck must refuse with .destinationConflict (0 writes), and both initial Continue and subsequent Retry/Continue leave B untouched.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            let competingPendingB: [String: Any] = [
                MakeWorkDefaultsMigration.markerKey: [
                    "phase": "pending",
                    "values": [
                        "GlobalCustomStorageURL": "/Volumes/RecheckRaceB/Workspaces",
                        "agentOnboardingHasSeen": NSNumber(value: true)
                    ]
                ],
                "GlobalCustomStorageURL": "/Volumes/RecheckRaceB/Workspaces"
            ]
            mock.readHook = { domain, _, _, current in
                if domain == source {
                    mock.seed(dest, values: competingPendingB)
                }
                return current
            }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, firstDecline) = first else {
                XCTFail("Expected recheck race to refuse competing pending B")
                return
            }
            XCTAssertEqual(firstFailure.stage, .readDestination)
            XCTAssertEqual(firstFailure.reason, .destinationConflict)
            XCTAssertEqual(firstFailure.keys, [MakeWorkDefaultsMigration.markerKey])
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertFalse(firstDecline(), "Continue after recheck race must leave competing pending B untouched")
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingPendingB))

            mock.readHook = nil
            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Expected Retry after recheck race to keep refusing competing pending B")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .destinationConflict)
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertFalse(retryDecline())
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingPendingB))
        }

        // 4. Control: unobserved initial readDestination failure still allows Retry to resume a crashed prior launch's pending record.
        do {
            let mock = MockPreferencesStore()
            let crashedPending: [String: Any] = [
                MakeWorkDefaultsMigration.markerKey: [
                    "phase": "pending",
                    "values": [
                        "GlobalCustomStorageURL": "/Volumes/PriorCrash/Workspaces",
                        "agentOnboardingHasSeen": NSNumber(value: true)
                    ]
                ]
            ]
            mock.seed(dest, values: crashedPending)
            mock.readHook = { domain, _, count, current in
                domain == dest && count == 1 ? nil : current
            }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected initial readDestination failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .readDestination)
            XCTAssertEqual(firstFailure.reason, .readFailed)

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = retry else {
                XCTFail("Expected Retry after unobserved initial read failure to resume crashed pending record")
                return
            }
            XCTAssertTrue(ack())
            XCTAssertEqual(mock.domain(dest)["GlobalCustomStorageURL"] as? String, "/Volumes/PriorCrash/Workspaces")
            XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(mock.domain(dest)["agentOnboardingHasSeen"]), true)
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
        }

        // 5. Control: legitimate Retry of own pending A after publishValues failure succeeds, or declines cleanly on repeated failure.
        for declineOnRetryFailure in [false, true] {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSource)
            mock.syncHook = { _, count in
                if declineOnRetryFailure {
                    return count != 2 && count != 4
                }
                return count != 2
            }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected publishValues failure")
                continue
            }
            XCTAssertEqual(firstFailure.stage, .publishValues)

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            if declineOnRetryFailure {
                guard case let .failed(retryFailure, retryDecline) = retry else {
                    XCTFail("Expected repeated markReady failure on own pending A")
                    continue
                }
                XCTAssertEqual(retryFailure.stage, .markReady)
                XCTAssertTrue(retryDecline(), "Declining own pending A after repeated failure must succeed")
                XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "declined")
                for key in rpceSource.keys {
                    XCTAssertNil(mock.domain(dest)[key])
                }
            } else {
                guard case let .inspectionDue(ack) = retry else {
                    XCTFail("Expected legitimate Retry of own pending A to succeed")
                    continue
                }
                XCTAssertTrue(ack())
                XCTAssertEqual(mock.domain(dest)["GlobalCustomStorageURL"] as? String, "/Volumes/ImportedA/Workspaces")
                XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
            }
        }

        // 6. Fail-closed: `isRetry: true` with nil or uninitialized `retryState` refuses a foreign pending record.
        for retryState in [nil, MakeWorkDefaultsMigration.RetryState()] as [MakeWorkDefaultsMigration.RetryState?] {
            let mock = MockPreferencesStore()
            let foreignPending: [String: Any] = [
                MakeWorkDefaultsMigration.markerKey: [
                    "phase": "pending",
                    "values": [
                        "GlobalCustomStorageURL": "/Volumes/Foreign/Workspaces",
                        "agentOnboardingHasSeen": NSNumber(value: true)
                    ]
                ],
                "GlobalCustomStorageURL": "/Volumes/Foreign/Workspaces"
            ]
            mock.seed(dest, values: foreignPending)
            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Expected retry without recorded ownership to refuse foreign pending record")
                continue
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .destinationConflict)
            XCTAssertEqual(retryFailure.keys, [MakeWorkDefaultsMigration.markerKey])
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertFalse(retryDecline())
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), foreignPending))
        }
    }

    func testMakeWorkReadyOwnershipAndAcknowledgmentRevalidation() {
        let source = "test.rpce"
        let dest = "test.makework"
        let rpceSourceA: [String: Any] = [
            "GlobalCustomStorageURL": "/Volumes/ProfileA/Workspaces",
            "agentOnboardingHasSeen": NSNumber(value: true),
            "startupRestorePolicy_v1": "allSavedWindows",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
        ]
        let competingReadyB: [String: Any] = [
            MakeWorkDefaultsMigration.markerKey: "ready",
            "GlobalCustomStorageURL": "/Volumes/ProfileB/Workspaces",
            "agentOnboardingHasSeen": NSNumber(value: false),
            "startupRestorePolicy_v1": "lastActiveWindow",
            "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true)
        ]

        // 1. Retry after failed A markReady (#3) encountering competing ready profile B
        // refuses with .readDestination/.destinationConflict (0 writes), decline returns false (0 writes), B stays ready.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSourceA)
            mock.syncHook = { _, count in count != 3 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected markReady failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .markReady)

            mock.seed(dest, values: competingReadyB)
            let writesBeforeRetry = mock.writes(for: dest)
            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(retryFailure, retryDecline) = retry else {
                XCTFail("Retry must refuse competing ready profile B")
                return
            }
            XCTAssertEqual(retryFailure.stage, .readDestination)
            XCTAssertEqual(retryFailure.reason, .destinationConflict)
            XCTAssertEqual(retryFailure.keys, [MakeWorkDefaultsMigration.markerKey])
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry)
            XCTAssertFalse(retryDecline())
            XCTAssertEqual(mock.writes(for: dest), writesBeforeRetry)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingReadyB))
        }

        // 2. Recheck after observing empty destination encountering competing ready profile B
        // refuses with .readDestination/.destinationConflict (0 writes), leaving B untouched.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSourceA)
            mock.readHook = { domain, _, _, current in
                if domain == source {
                    mock.seed(dest, values: competingReadyB)
                }
                return current
            }
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .failed(failure, decline) = first else {
                XCTFail("Recheck must refuse competing ready profile B")
                return
            }
            XCTAssertEqual(failure.stage, .readDestination)
            XCTAssertEqual(failure.reason, .destinationConflict)
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertFalse(decline())
            XCTAssertEqual(mock.writes(for: dest), 0)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingReadyB))
        }

        // 3. Legitimate .inspectionDue for A, replaced by competing ready profile B before acknowledge()
        // -> acknowledge() returns false with 0 writes, leaving B ready and untouched.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSourceA)
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = result else {
                XCTFail("Expected .inspectionDue for profile A")
                return
            }
            mock.seed(dest, values: competingReadyB)
            let writesBeforeAck = mock.writes(for: dest)
            XCTAssertFalse(ack(), "Acknowledgment must refuse to consume competing ready profile B")
            XCTAssertEqual(mock.writes(for: dest), writesBeforeAck)
            XCTAssertTrue(MakeWorkDefaultsMigration.propertyListEqual(mock.domain(dest), competingReadyB))
        }

        // 4. Positive control: unrelated startup key (NSWindow Frame Main) added before acknowledge()
        // still allows acknowledge() to transition ready -> done.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSourceA)
            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = result else {
                XCTFail("Expected .inspectionDue for profile A")
                return
            }
            var withAppKitKey = mock.domain(dest)
            withAppKitKey["NSWindow Frame Main"] = "0 0 1280 900 0 0 2560 1440"
            mock.seed(dest, values: withAppKitKey)
            XCTAssertTrue(ack(), "Unrelated AppKit/SwiftUI/Sparkle startup keys must not block acknowledgment")
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
            XCTAssertEqual(mock.domain(dest)["NSWindow Frame Main"] as? String, "0 0 1280 900 0 0 2560 1440")
        }

        // 5. Positive control: legitimate Retry after failed A markReady where A's own ready persisted
        // returns .inspectionDue and acknowledge() succeeds.
        do {
            let mock = MockPreferencesStore()
            mock.seed(source, values: rpceSourceA)
            mock.syncHook = { _, count in count != 3 }
            let retryState = MakeWorkDefaultsMigration.RetryState()
            let first = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                retryState: retryState,
                store: mock.store
            )
            guard case let .failed(firstFailure, _) = first else {
                XCTFail("Expected markReady failure")
                return
            }
            XCTAssertEqual(firstFailure.stage, .markReady)
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "ready")

            let retry = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: Self.testKeys,
                normalize: Self.testNormalize,
                isLocalRestorePairCoherent: Self.testCoherentPair,
                isRetry: true,
                retryState: retryState,
                store: mock.store
            )
            guard case let .inspectionDue(ack) = retry else {
                XCTFail("Legitimate Retry observing own persisted ready profile A must return .inspectionDue")
                return
            }
            XCTAssertTrue(ack())
            XCTAssertEqual(mock.domain(dest)[MakeWorkDefaultsMigration.markerKey] as? String, "done")
            XCTAssertEqual(mock.domain(dest)["GlobalCustomStorageURL"] as? String, "/Volumes/ProfileA/Workspaces")
        }
    }

    private func compileFixture(_ source: String, domain: String, in root: URL) throws -> URL {
        let app = root.appendingPathComponent("StartupFixture.app/Contents")
        let executable = app.appendingPathComponent("MacOS/StartupFixture")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": domain,
            "CFBundleExecutable": "StartupFixture",
            "CFBundlePackageType": "APPL"
        ], format: .xml, options: 0)
        try info.write(to: app.appendingPathComponent("Info.plist"))

        let main = root.appendingPathComponent("main.swift")
        try source.write(to: main, atomically: true, encoding: .utf8)
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RepoPromptSecureStorage")
        let migrationSources = [
            "BundleIdentityDefaultsMigration.swift", "RuntimeCodeSigningPolicy.swift",
            "RuntimeCodeSigningDetector.swift", "LocalSigningIdentityRegistry.swift"
        ]
        try run(URL(fileURLWithPath: "/usr/bin/swiftc"), [
            "-package-name", "RepoPromptCE", "-module-cache-path", root.appendingPathComponent("cache").path,
            "-o", executable.path, main.path
        ] + migrationSources.map { sources.appendingPathComponent($0).path })
        return executable
    }

    private func run(_ executable: URL, _ arguments: [String]) throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let diagnostics = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.executableLoad, userInfo: [
                NSLocalizedDescriptionKey: String(decoding: diagnostics, as: UTF8.self)
            ])
        }
    }

    private static let fixture = #"""
    import CoreFoundation
    import Darwin
    import Foundation

    enum SecureStorageIdentityMigrationBootstrap {
        static let phaseInfoKey = "RepoPromptIdentityMigrationPhase"

        enum Phase: String {
            case disabled
        }
    }

    let successor = CommandLine.arguments[2]
    precondition(successor.hasPrefix("com.repoprompt.ce.tests.defaults."))
    precondition(Bundle.main.bundleIdentifier == successor)
    let legacy = successor + ".legacy"
    let defaults = UserDefaults.standard
    let customPath = "/opt/homebrew/bin/codex"
    let marker = BundleIdentityDefaultsMigration.completionMarker
    // Older SwiftUI windows used their nested view type as the frame autosave name.
    let frameKey = "NSWindow Frame " + String(repeating: "Nested<Content>", count: 90)
    let frame = "0 0 1280 900 0 0 3840 2135"
    let legacySettings: [String: Any] = [
        "CodexCLIConnected": true, "ClaudeCodeConnected": true, "agentOnboardingHasSeen": true,
        "codexRuntimeSelectionMode": "bundled", "overlap": "legacy",
        frameKey: frame,
        marker: true
    ]
    let successorSettings: [String: Any] = [
        "codexRuntimeSelectionMode": "external", "codexRuntimeExecutablePath": customPath,
        "overlap": "successor", "successorOnly": ["selected", "retained"]
    ]

    func flush(_ domain: String) {
        precondition(CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
    }

    func seed(_ settings: [String: Any], domain: String) {
        for (key, value) in settings {
            CFPreferencesSetValue(key as CFString, value as CFPropertyList, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        flush(domain)
    }

    func verifySettings() {
        precondition(defaults.bool(forKey: marker))
        precondition(defaults.bool(forKey: "CodexCLIConnected"))
        precondition(defaults.bool(forKey: "ClaudeCodeConnected"))
        precondition(defaults.bool(forKey: "agentOnboardingHasSeen"))
        precondition(defaults.string(forKey: "codexRuntimeSelectionMode") == "external")
        precondition(defaults.string(forKey: "codexRuntimeExecutablePath") == customPath)
        precondition(defaults.string(forKey: "overlap") == "successor")
        precondition(defaults.stringArray(forKey: "successorOnly") == ["selected", "retained"])
        precondition(defaults.string(forKey: frameKey) == frame)
        precondition(NSDictionary(dictionary: legacySettings).isEqual(to: defaults.persistentDomain(forName: legacy) ?? [:]))
    }

    switch CommandLine.arguments[1] {
    case "seed":
        seed(legacySettings, domain: legacy)
        seed(successorSettings, domain: successor)
    case "migrate", "restart":
        let firstLaunch = CommandLine.arguments[1] == "migrate"
        precondition(defaults.bool(forKey: marker) != firstLaunch)
        precondition(defaults.string(forKey: "overlap") == "successor")
        let report = BundleIdentityDefaultsMigration.migrateIfNeeded(
            bundleIdentifier: RuntimeCodeSigningPolicy.successorDeveloperIDBundleIdentifier,
            legacyDomainName: legacy,
            successorDomainName: successor
        )
        precondition(report.outcome == (firstLaunch ? .migrated : .alreadyCompleted))
        precondition(report.copiedKeyCount == (firstLaunch ? 4 : 0))
        verifySettings()
        _exit(EXIT_SUCCESS)
    case "cleanup":
        for domain in [legacy, successor] {
            let keys = defaults.persistentDomain(forName: domain)?.keys.map { $0 } ?? []
            for key in keys {
                CFPreferencesSetValue(key as CFString, nil, domain as CFString,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            flush(domain)
        }
    default:
        preconditionFailure("Unexpected fixture command")
    }
    """#

    private static let makeWorkFixture = #"""
    import CoreFoundation
    import Darwin
    import Foundation

    enum SecureStorageIdentityMigrationBootstrap {
        static let phaseInfoKey = "RepoPromptIdentityMigrationPhase"

        enum Phase: String {
            case disabled
        }
    }

    let destination = CommandLine.arguments[2]
    precondition(destination.hasPrefix("com.repoprompt.ce.tests.makework."))
    precondition(Bundle.main.bundleIdentifier == destination)
    let source = destination + ".rpce"
    let defaults = UserDefaults.standard
    let markerKey = MakeWorkDefaultsMigration.markerKey
    let eligibleKeys = [
        "GlobalCustomStorageURL",
        "agentOnboardingHasSeen",
        "agentModeShowComposeTabsWithoutAgentSessions",
        "startupRestorePolicy_v1",
        "autoRestoreWorkspacesEnabled_v2"
    ]
    let excludedKeys = [
        "SUFeedURL", "SUHasLaunchedBefore", "SUSkippedVersion", "RepoPromptUpdateChannel",
        "RepoPromptPassiveAppcastChecksEnabled", "NSWindow Frame Main",
        BundleIdentityDefaultsMigration.completionMarker, "CodexCLIConnected"
    ]

    func normalize(_ raw: [String: Any]) -> [String: MakeWorkDefaultsMigration.PreferenceValue] {
        var out: [String: MakeWorkDefaultsMigration.PreferenceValue] = [:]
        if let path = raw["GlobalCustomStorageURL"] as? String,
           !path.isEmpty, path.hasPrefix("/"), !path.hasPrefix("//"), !path.utf8.contains(0)
        {
            out["GlobalCustomStorageURL"] = .string(path)
        }
        if let seen = MakeWorkDefaultsMigration.exactBool(raw["agentOnboardingHasSeen"]) {
            out["agentOnboardingHasSeen"] = .bool(seen)
        }
        if let compose = MakeWorkDefaultsMigration.exactBool(raw["agentModeShowComposeTabsWithoutAgentSessions"]) {
            out["agentModeShowComposeTabsWithoutAgentSessions"] = .bool(compose)
        }
        if let policy = raw["startupRestorePolicy_v1"] as? String,
           ["allSavedWindows", "lastActiveWindow", "workspaceChooser"].contains(policy)
        {
            out["startupRestorePolicy_v1"] = .string(policy)
            out["autoRestoreWorkspacesEnabled_v2"] = .bool(policy != "workspaceChooser")
        } else if let legacy = MakeWorkDefaultsMigration.exactBool(raw["autoRestoreWorkspacesEnabled_v2"]) {
            out["startupRestorePolicy_v1"] = .string(legacy ? "allSavedWindows" : "workspaceChooser")
            out["autoRestoreWorkspacesEnabled_v2"] = .bool(legacy)
        }
        return out
    }

    func coherent(_ domain: [String: Any]) -> Bool {
        let p = domain["startupRestorePolicy_v1"]
        let l = domain["autoRestoreWorkspacesEnabled_v2"]
        if p == nil, l == nil { return true }
        guard let ps = p as? String, let lb = MakeWorkDefaultsMigration.exactBool(l) else { return false }
        return (ps != "workspaceChooser") == lb
    }

    func flush(_ domain: String) {
        precondition(CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
    }

    func readExact(_ domain: String) -> [String: Any] {
        CFPreferencesCopyMultiple(nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
    }

    func seed(_ values: [String: Any], domain: String) {
        for (key, value) in values {
            CFPreferencesSetValue(key as CFString, value as CFPropertyList, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        flush(domain)
    }

    func clearDomain(_ domain: String) {
        for key in readExact(domain).keys {
            CFPreferencesSetValue(key as CFString, nil, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        flush(domain)
    }

    func runPrepare() -> MakeWorkDefaultsMigration.PreparationResult {
        MakeWorkDefaultsMigration.prepare(
            bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
            isAdmittedBuild: true,
            isMakeWorkSigned: { true },
            sourceDomainName: source,
            destinationDomainName: destination,
            eligibleKeys: eligibleKeys,
            normalize: normalize,
            isLocalRestorePairCoherent: coherent
        )
    }

    let lastActiveSource: [String: Any] = [
        "GlobalCustomStorageURL": "/Volumes/OfflineDrive/Workspaces",
        "agentOnboardingHasSeen": NSNumber(value: true),
        "agentModeShowComposeTabsWithoutAgentSessions": NSNumber(value: true),
        "startupRestorePolicy_v1": "lastActiveWindow",
        "autoRestoreWorkspacesEnabled_v2": NSNumber(value: false),
        "SUFeedURL": "https://rpce.example/appcast.xml",
        "SUHasLaunchedBefore": NSNumber(value: true),
        "SUSkippedVersion": "9.9.9",
        "RepoPromptUpdateChannel": "tip",
        "RepoPromptPassiveAppcastChecksEnabled": NSNumber(value: false),
        "NSWindow Frame Main": "0 0 1000 700 0 0 1920 1080",
        BundleIdentityDefaultsMigration.completionMarker: NSNumber(value: true),
        "CodexCLIConnected": NSNumber(value: true)
    ]

    let optOutSource: [String: Any] = [
        "GlobalCustomStorageURL": "/Users/example/Workspaces",
        "agentOnboardingHasSeen": NSNumber(value: false),
        "agentModeShowComposeTabsWithoutAgentSessions": NSNumber(value: false),
        "startupRestorePolicy_v1": "workspaceChooser",
        "autoRestoreWorkspacesEnabled_v2": NSNumber(value: true),
        "SUHasLaunchedBefore": NSNumber(value: true)
    ]

    switch CommandLine.arguments[1] {
    case "seed-last-active":
        seed(lastActiveSource, domain: source)
    case "seed-opt-out":
        seed(optOutSource, domain: source)
    case "prepare-and-exit":
        // Prime UserDefaults.standard before transfer.
        for key in eligibleKeys + [markerKey] { _ = defaults.object(forKey: key) }
        guard case .inspectionDue = runPrepare() else { preconditionFailure("Expected .inspectionDue") }
        _exit(EXIT_SUCCESS)
    case "verify-last-active-and-ack":
        // Verify in fresh process BEFORE calling prepare.
        let exact = readExact(destination)
        precondition(exact[markerKey] as? String == "ready")
        precondition(exact["GlobalCustomStorageURL"] as? String == "/Volumes/OfflineDrive/Workspaces")
        precondition(MakeWorkDefaultsMigration.exactBool(exact["agentOnboardingHasSeen"]) == true)
        precondition(MakeWorkDefaultsMigration.exactBool(exact["agentModeShowComposeTabsWithoutAgentSessions"]) == true)
        precondition(exact["startupRestorePolicy_v1"] as? String == "lastActiveWindow")
        precondition(MakeWorkDefaultsMigration.exactBool(exact["autoRestoreWorkspacesEnabled_v2"]) == true)
        precondition(defaults.string(forKey: "startupRestorePolicy_v1") == "lastActiveWindow")
        for excluded in excludedKeys { precondition(exact[excluded] == nil) }
        precondition(MakeWorkDefaultsMigration.propertyListEqual(readExact(source), lastActiveSource))
        guard case let .inspectionDue(ack) = runPrepare() else { preconditionFailure("Expected .inspectionDue on ready") }
        precondition(ack())
        precondition(readExact(destination)[markerKey] as? String == "done")
        // Remove a copied destination key and mutate source to verify no reimport next launch.
        CFPreferencesSetValue("GlobalCustomStorageURL" as CFString, nil, destination as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        flush(destination)
        seed(["GlobalCustomStorageURL": "/Volumes/Later/Workspaces", "startupRestorePolicy_v1": "allSavedWindows"], domain: source)
        _exit(EXIT_SUCCESS)
    case "verify-no-reimport":
        guard case .normal = runPrepare() else { preconditionFailure("Expected .normal after done") }
        let exact = readExact(destination)
        precondition(exact["GlobalCustomStorageURL"] == nil)
        precondition(exact["startupRestorePolicy_v1"] as? String == "lastActiveWindow")
        _exit(EXIT_SUCCESS)
    case "verify-opt-out-and-ack":
        let exact = readExact(destination)
        precondition(exact[markerKey] as? String == "ready")
        precondition(exact["GlobalCustomStorageURL"] as? String == "/Users/example/Workspaces")
        precondition(MakeWorkDefaultsMigration.exactBool(exact["agentOnboardingHasSeen"]) == false)
        precondition(MakeWorkDefaultsMigration.exactBool(exact["agentModeShowComposeTabsWithoutAgentSessions"]) == false)
        precondition(exact["startupRestorePolicy_v1"] as? String == "workspaceChooser")
        precondition(MakeWorkDefaultsMigration.exactBool(exact["autoRestoreWorkspacesEnabled_v2"]) == false)
        for excluded in excludedKeys { precondition(exact[excluded] == nil) }
        precondition(MakeWorkDefaultsMigration.propertyListEqual(readExact(source), optOutSource))
        guard case let .inspectionDue(ack) = runPrepare() else { preconditionFailure("Expected .inspectionDue on ready") }
        precondition(ack())
        precondition(readExact(destination)[markerKey] as? String == "done")
        _exit(EXIT_SUCCESS)
    case "prepare-empty-and-ack":
        guard case let .inspectionDue(ack) = runPrepare() else { preconditionFailure("Expected .inspectionDue for empty source") }
        precondition(readExact(destination)[markerKey] as? String == "ready")
        precondition(ack())
        precondition(readExact(destination)[markerKey] as? String == "done")
        _exit(EXIT_SUCCESS)
    case "verify-absent-stays-unimported":
        guard case .normal = runPrepare() else { preconditionFailure("Expected .normal when RPCE installed later") }
        let exact = readExact(destination)
        precondition(exact.count == 1 && exact[markerKey] as? String == "done")
        _exit(EXIT_SUCCESS)
    case "cleanup":
        clearDomain(source)
        clearDomain(destination)
    default:
        preconditionFailure("Unexpected Make Work fixture command")
    }
    """#
}
