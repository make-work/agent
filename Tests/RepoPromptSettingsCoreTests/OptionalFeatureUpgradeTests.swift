import Foundation
@testable import RepoPromptSettingsCore
import XCTest

@MainActor
final class OptionalFeatureUpgradeTests: XCTestCase {
    /// A settings file from a release without these switches keeps every other value, both when it is
    /// first loaded and after every feature has been off and on again.
    func testEarlierProfileKeepsItsSettingsThroughEverySwitch() throws {
        let suite = "OptionalFeatureUpgradeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let url = root.appendingPathComponent("globalSettings.json")
        func makeStore() -> GlobalSettingsStore {
            GlobalSettingsStore(defaults: defaults, fileStore: GlobalSettingsFileStore(fileURL: url))
        }
        /// The saved settings without the switches and the save time.
        func savedSettings() throws -> NSDictionary {
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var scalar = try XCTUnwrap(document["scalarPreferences"] as? [String: Any])
            scalar["features"] = nil
            document["scalarPreferences"] = scalar
            document["updatedAt"] = nil
            return document as NSDictionary
        }

        let earlier = makeStore()
        earlier.setMCPAutoStart(false)
        earlier.setModelResponsesOverrides(["saved-model": true])
        earlier.updateNotificationSettings { $0.agentTurnComplete = false }
        let expected = try savedSettings()
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var scalar = try XCTUnwrap(document["scalarPreferences"] as? [String: Any])
        scalar["features"] = nil
        document["scalarPreferences"] = scalar
        try JSONSerialization.data(withJSONObject: document).write(to: url)

        let upgraded = makeStore()
        XCTAssertNil(upgraded.persistenceBlockReason)
        XCTAssertEqual(try savedSettings(), expected)
        for isOn in [false, true] {
            upgraded.setFeatures([
                .mobileRemote: isOn, .contextBuilder: isOn, .spotlight: isOn, .operatorPresence: isOn, .history: isOn,
                .agentsMapLiveState: isOn, .branchSwitcher: isOn, .openCode: isOn, .cursor: isOn, .devin: isOn, .grokBuild: isOn,
                .codex: isOn,
                .claudeCode: isOn,
                .antigravity: isOn,
                .glmZAI: isOn,
                .kimiCode: isOn,
                .customClaudeCompatible: isOn, .openRouter: isOn, .customEndpoint: isOn, .azure: isOn, .otherHTTP: isOn
            ])
            XCTAssertEqual(try savedSettings(), expected)
        }

        let restarted = makeStore().optionalFeatures()
        XCTAssertTrue(restarted.isOn(.mobileRemote) && restarted.isOn(.history) && restarted.isOn(.cursor))
        XCTAssertEqual(try savedSettings(), expected)
    }
}
