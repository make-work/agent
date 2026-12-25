import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AppSettingsMCPServiceUnavailableKeyTests: XCTestCase {
    func testRetiredCodeMapKeysAreRejected() async throws {
        let service = AppSettingsMCPService()
        for key in ["code_maps.globally_disabled", "code_maps.non_git_enabled"] {
            do {
                _ = try await service.handleForTesting(["op": .string("set"), "key": .string(key), "value": .bool(true)])
                XCTFail("Expected \(key) to be rejected")
            } catch let MCPError.invalidParams(message) {
                XCTAssertTrue(message?.contains(key) == true, message ?? "")
            }
        }
    }

    func testAppSettingsToolDoesNotOfferFeatureSwitches() async throws {
        let listed = try await AppSettingsMCPService().handleForTesting(["op": .string("list")])
        let settings = try XCTUnwrap(listed.objectValue?["settings"]?.arrayValue)
        XCTAssertFalse(settings.isEmpty)
        XCTAssertFalse(settings.contains { $0.objectValue?["key"]?.stringValue?.hasPrefix("features.") == true })
        do {
            _ = try await AppSettingsMCPService().handleForTesting([
                "op": .string("set"), "key": .string("features.context_builder"), "value": .bool(false)
            ])
            XCTFail("An agent must not be able to switch an app feature")
        } catch {}
        XCTAssertTrue(GlobalSettingsStore.shared.optionalFeatures().isOn(.contextBuilder))
    }
}
