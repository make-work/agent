import Combine
import Foundation
@testable import RepoPromptSettingsCore
import XCTest

@MainActor
final class OptionalFeatureSettingsTests: XCTestCase {
    private var root: URL!
    private var suite: String!
    private var defaults: UserDefaults!

    private var fileURL: URL {
        root.appendingPathComponent("globalSettings.json")
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OptionalFeatureSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "OptionalFeatureSettingsTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    func testExistingProfileKeepsEveryProviderOnAndStoresNothing() throws {
        try writeSettings(features: nil)
        let store = makeStore()
        XCTAssertEqual(providersOn(store), providers)
        XCTAssertTrue(store.optionalFeatures().isOn(.operatorPresence))
        XCTAssertFalse(store.optionalFeatures().isOn(.mobileRemote))

        store.setMCPAutoStart(false)
        XCTAssertNil(try savedFeatures())
        XCTAssertEqual(providersOn(makeStore()), providers)
    }

    func testFreshProfileKeepsOnboardingConnectorsAfterOtherChanges() throws {
        let store = makeStore()
        XCTAssertEqual(providersOn(store), onboarding)
        XCTAssertTrue(store.optionalFeatures().isOn(.contextBuilder))

        store.setMCPAutoStart(false)
        let restarted = makeStore()
        XCTAssertEqual(providersOn(restarted), onboarding)
        XCTAssertEqual(try savedFeatures(), Dictionary(uniqueKeysWithValues: providers.subtracting(onboarding).union(["compatibleBackends"]).map { ($0, false) }))

        restarted.setFeatures([.cursor: true])
        XCTAssertEqual(providersOn(makeStore()), onboarding.union(["cursor"]))
    }

    func testPresenceStaysOffForUsersWhoTurnedItOff() throws {
        let key = "agentModeOperatorPresenceEnabled"
        defaults.set(false, forKey: key)
        let store = makeStore()
        XCTAssertFalse(store.optionalFeatures().isOn(.operatorPresence))

        store.setFeatures([.operatorPresence: true])
        XCTAssertTrue(store.optionalFeatures().isOn(.operatorPresence))
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, true)
        XCTAssertNil(try savedFeatures()?["operatorPresence"], "The value must stay in one place, where older builds read it")
    }

    func testRemoteKeepsItsLegacyValueAndKey() throws {
        let key = try XCTUnwrap(GlobalSettingsStore.legacyFeatureDefaultsKey(.mobileRemote))
        XCTAssertTrue(key.hasSuffix("RepoPrompt.remote.gatewayEnabled"))
        defaults.set(true, forKey: key)
        let store = makeStore()
        XCTAssertTrue(store.optionalFeatures().isOn(.mobileRemote))

        store.setFeatures([.mobileRemote: false])
        XCTAssertFalse(store.optionalFeatures().isOn(.mobileRemote))
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        XCTAssertNil(try savedFeatures()?["mobileRemote"])
        XCTAssertFalse(makeStore().optionalFeatures().isOn(.mobileRemote))
    }

    func testReloadAppliesChoicesSavedElsewhere() {
        let store = makeStore()
        XCTAssertTrue(store.optionalFeatures().isOn(.spotlight))
        makeStore().setFeatures([.spotlight: false])
        XCTAssertTrue(store.reloadFromDisk())
        XCTAssertFalse(store.optionalFeatures().isOn(.spotlight))
    }

    func testUnknownFeatureNameSurvivesSaves() throws {
        try writeSettings(features: ["futureFeature": true, "spotlight": false])
        let store = makeStore()
        XCTAssertNil(store.persistenceBlockReason)
        XCTAssertFalse(store.optionalFeatures().isOn(.spotlight))

        store.setFeatures([.spotlight: true, .history: false])
        XCTAssertEqual(try savedFeatures(), ["futureFeature": true, "spotlight": true, "history": false])
    }

    func testSeveralChoicesMakeOneWriteAndOnlyRealChangesPublish() {
        var writes = 0
        let store = makeStore(GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { data, destination in
            writes += 1
            try data.write(to: destination, options: .atomic)
        }))
        var published: [UInt64] = []
        let subscription = store.optionalFeatureChanges.sink { published.append($0.revision) }
        defer { subscription.cancel() }
        let initial = store.optionalFeatures().revision
        writes = 0

        store.setFeatures([.spotlight: false, .history: false, .operatorPresence: false])
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(published, [initial + 1])

        store.setFeatures([.spotlight: false, .operatorPresence: false])
        XCTAssertEqual(writes, 1, "Repeating a choice must not write")
        store.setFeatures([.contextBuilder: true])
        XCTAssertEqual(writes, 2, "Confirming a default is still saved")
        store.setMCPAutoStart(false)
        XCTAssertEqual(published, [initial + 1])
        XCTAssertEqual(store.optionalFeatures().revision, initial + 1)
    }

    func testBlockedPersistenceKeepsAnswersForThisProcessAndLeavesTheFileAlone() throws {
        let original = Data("invalid settings fixture".utf8)
        try original.write(to: fileURL)
        let store = makeStore()
        XCTAssertNotNil(store.persistenceBlockReason)

        XCTAssertEqual(providersOn(store), providers)
        store.setFeatures([.spotlight: false, .azure: false])
        XCTAssertFalse(store.optionalFeatures().isOn(.spotlight))
        XCTAssertFalse(store.optionalFeatures().isOn(.azure))
        XCTAssertNotNil(store.persistenceBlockReason)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testSplitKeepsSiblingsAndHonorsSubsequentLegacyOff() throws {
        for legacy in [true, false] {
            try writeSettings(features: ["compatibleBackends": legacy, "future": true])
            let store = makeStore()
            XCTAssertEqual(store.optionalFeatures().isOn(.glmZAI), legacy)
            XCTAssertTrue(store.setFeatures([.kimiCode: !legacy]))
            let reopened = makeStore(GlobalSettingsFileStore(fileURL: fileURL, now: { Date(timeIntervalSince1970: 123_456) }))
            XCTAssertEqual(reopened.optionalFeatures().isOn(.kimiCode), !legacy)
            reopened.setMCPAutoStart(false)
            let mixed = makeStore()
            XCTAssertEqual(mixed.optionalFeatures().isOn(.glmZAI), legacy)
            XCTAssertEqual(mixed.optionalFeatures().isOn(.kimiCode), !legacy)
            XCTAssertEqual(mixed.optionalFeatures().isOn(.customClaudeCompatible), legacy)
            let saved = try XCTUnwrap(savedFeatures())
            XCTAssertEqual(saved["compatibleBackends"], false)
            XCTAssertEqual(saved["future"], true)
            let original = try Data(contentsOf: fileURL)
            try legacySave(shared: true, timestamp: 123_456)
            try legacySave(shared: false, timestamp: 123_456)
            // An old On→Off cycle can leave exactly the same document as an ordinary restart.
            XCTAssertEqual(try Data(contentsOf: fileURL), original)
            let unchanged = makeStore().optionalFeatures()
            XCTAssertEqual(unchanged.isOn(.glmZAI), legacy)
            XCTAssertEqual(unchanged.isOn(.kimiCode), !legacy)
            XCTAssertEqual(unchanged.isOn(.customClaudeCompatible), legacy)
            try legacySave(shared: true, timestamp: 123_457)
            try legacySave(shared: false, timestamp: 123_458)
            let returned = makeStore()
            XCTAssertFalse(returned.optionalFeatures().isOn(.glmZAI) || returned.optionalFeatures().isOn(.kimiCode) || returned.optionalFeatures().isOn(.customClaudeCompatible))
            returned.setFeatures([.customClaudeCompatible: true])
            let explicit = makeStore().optionalFeatures()
            XCTAssertTrue(explicit.isOn(.customClaudeCompatible))
            XCTAssertFalse(explicit.isOn(.glmZAI) || explicit.isOn(.kimiCode))
        }
    }

    /// Use the older writer's typed projection and the real unknown-field merge.
    /// It keeps all feature keys, drops the new scalar from its projection, and
    /// always replaces the header, even for an unrelated edit in the same second.
    private func legacySave(shared: Bool?, timestamp: TimeInterval) throws {
        let raw = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var document = try decoder.decode(GlobalSettingsDocument.self, from: raw)
        document.scalarPreferences?.compatibleSplitSavedAt = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let baseline = try encoder.encode(document)
        document.updatedAt = Date(timeIntervalSince1970: timestamp)
        if let shared {
            document.scalarPreferences?.features?["compatibleBackends"] = shared
        } else {
            document.scalarPreferences?.features?["spotlight"] = false
        }
        let saved = try GlobalSettingsJSONPreservation.applyingChanges(from: baseline, to: encoder.encode(document), preserving: raw)
        try saved.write(to: fileURL, options: .atomic)
    }

    func testLegacyOffOverridesAllEnabledChildrenEvenWithinSameSecond() throws {
        let store = makeStore(GlobalSettingsFileStore(fileURL: fileURL, now: { Date(timeIntervalSince1970: 123_456) }))
        store.setFeatures([.glmZAI: true, .kimiCode: true, .customClaudeCompatible: true])
        XCTAssertEqual(try savedFeatures()?["compatibleBackends"], true)
        try legacySave(shared: false, timestamp: 123_456)
        let returned = makeStore().optionalFeatures()
        XCTAssertFalse(returned.isOn(.glmZAI) || returned.isOn(.kimiCode) || returned.isOn(.customClaudeCompatible))
    }

    func testLegacyUnrelatedWriteCannotReviveMixedChoicesOnLaterSave() throws {
        let store = makeStore(GlobalSettingsFileStore(fileURL: fileURL, now: { Date(timeIntervalSince1970: 123_456) }))
        store.setFeatures([.kimiCode: true])
        try legacySave(shared: nil, timestamp: 123_457)
        let returned = makeStore()
        XCTAssertFalse(returned.optionalFeatures().isOn(.kimiCode))
        returned.setMCPAutoStart(true)
        XCTAssertFalse(makeStore().optionalFeatures().isOn(.kimiCode))
    }

    func testFailedConnectorWriteDoesNotPublishOrChangeLegacyState() throws {
        try writeSettings(features: ["compatibleBackends": false])
        let store = makeStore(GlobalSettingsFileStore(fileURL: fileURL, atomicWriter: { _, _ in
            throw CocoaError(.fileWriteUnknown)
        }))
        let before = store.optionalFeatures()
        XCTAssertFalse(store.setFeatures([.kimiCode: true]))
        XCTAssertEqual(store.optionalFeatures(), before)
        XCTAssertEqual(try savedFeatures(), ["compatibleBackends": false])
    }

    private let onboarding: Set = ["codex", "claudeCode", "antigravity"]
    private let providers: Set = [
        "openCode", "cursor", "devin", "grokBuild", "glmZAI", "kimiCode", "customClaudeCompatible",
        "codex", "claudeCode", "antigravity", "openRouter", "customEndpoint", "azure", "otherHTTP"
    ]

    private func providersOn(_ store: GlobalSettingsStore) -> Set<String> {
        let features = store.optionalFeatures()
        return providers.filter { features.isOn(.init(rawValue: $0)!) }
    }

    private func makeStore(_ fileStore: GlobalSettingsFileStore? = nil) -> GlobalSettingsStore {
        GlobalSettingsStore(defaults: defaults, fileStore: fileStore ?? GlobalSettingsFileStore(fileURL: fileURL))
    }

    private func writeSettings(features: [String: Bool]?) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let document = GlobalSettingsDocument(
            schemaVersion: GlobalSettingsDocument.baselineSchemaVersion,
            scalarPreferences: GlobalScalarPreferences(mcp: .init(autoStart: true))
        )
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(document)) as? [String: Any])
        var scalar = try XCTUnwrap(object["scalarPreferences"] as? [String: Any])
        scalar["features"] = features
        object["scalarPreferences"] = scalar
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL)
    }

    private func savedFeatures() throws -> [String: Bool]? {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        let scalar = try XCTUnwrap(object["scalarPreferences"] as? [String: Any])
        return scalar["features"] as? [String: Bool]
    }
}
