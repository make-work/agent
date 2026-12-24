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

    func testUntouchedFileUsesDefaultsAndStoresNothing() throws {
        try writeSettings(features: nil)
        let store = makeStore()
        let snapshot = store.optionalFeatures()
        XCTAssertTrue(snapshot.isOn(.contextBuilder))
        XCTAssertTrue(snapshot.isOn(.operatorPresence))
        XCTAssertFalse(snapshot.isOn(.mobileRemote))
        XCTAssertFalse(snapshot.isOn(.openRouter))

        store.setMCPAutoStart(false)
        XCTAssertNil(try savedFeatures())
        XCTAssertNil(store.storedFeatureChoice(.operatorPresence))
        XCTAssertNil(store.storedFeatureChoice(.openRouter))
    }

    func testPresenceStaysOffForUsersWhoTurnedItOff() throws {
        let key = "agentModeOperatorPresenceEnabled"
        defaults.set(false, forKey: key)
        let store = makeStore()
        XCTAssertFalse(store.optionalFeatures().isOn(.operatorPresence))

        store.setFeatures([.operatorPresence: true])
        XCTAssertTrue(store.optionalFeatures().isOn(.operatorPresence))
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, true)
        XCTAssertNil(try savedFeatures(), "The value must stay in one place, where older builds read it")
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
        XCTAssertNil(try savedFeatures())
        XCTAssertFalse(makeStore().optionalFeatures().isOn(.mobileRemote))
    }

    func testStoredChoiceBeatsEvidenceAfterRestart() {
        makeStore().setFeatures([.openRouter: false])
        let restarted = makeStore()
        restarted.recordEvidence([.openRouter: true, .azure: true])
        XCTAssertFalse(restarted.optionalFeatures().isOn(.openRouter))
        XCTAssertTrue(restarted.optionalFeatures().isOn(.azure))
    }

    func testEvidenceSurvivesReloadButIsNeverSaved() throws {
        let store = makeStore()
        store.recordEvidence([.cursor: true])
        store.recordEvidence([.devin: true])
        XCTAssertTrue(store.reloadFromDisk())
        XCTAssertTrue(store.optionalFeatures().isOn(.cursor))
        XCTAssertTrue(store.optionalFeatures().isOn(.devin))

        store.setMCPAutoStart(false)
        XCTAssertNil(try savedFeatures())
        XCTAssertFalse(makeStore().optionalFeatures().isOn(.cursor))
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
        store.recordEvidence([.azure: false])
        XCTAssertEqual(published, [initial + 1])

        store.recordEvidence([.azure: true])
        XCTAssertEqual(published, [initial + 1, initial + 2])
        XCTAssertEqual(store.optionalFeatures().revision, initial + 2)
    }

    func testBlockedPersistenceKeepsAnswersForThisProcessAndLeavesTheFileAlone() throws {
        let original = Data("invalid settings fixture".utf8)
        try original.write(to: fileURL)
        let store = makeStore()
        XCTAssertNotNil(store.persistenceBlockReason)

        store.recordEvidence([.openRouter: true])
        store.setFeatures([.spotlight: false, .azure: true])
        XCTAssertTrue(store.optionalFeatures().isOn(.openRouter))
        XCTAssertFalse(store.optionalFeatures().isOn(.spotlight))
        XCTAssertTrue(store.optionalFeatures().isOn(.azure))
        XCTAssertNotNil(store.persistenceBlockReason)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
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
