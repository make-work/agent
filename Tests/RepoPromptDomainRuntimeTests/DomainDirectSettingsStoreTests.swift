import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainDirectSettingsStoreTests: XCTestCase {
    func testChangingASettingKeepsTheSavedValueOfARemovedOne() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DomainDirectSettingsStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = DomainPersistenceCoordinator(
            configuration: .init(
                mode: .standalone, profileIdentifier: "profile", storageDirectory: root,
                eventDirectory: root.appendingPathComponent("Events"),
                temporaryDirectory: root.appendingPathComponent("Temporary"), externalReloadInterval: nil
            ),
            identity: .init(runtimeID: UUID(), lifecycleGeneration: 1, processID: 42, mode: .standalone, createdAt: Date())
        )
        let removedKey = "code_maps.globally_disabled"
        let saved = #"{"version":2,"profileIdentifier":"profile","revision":1,"updatedAt":0,"values":{"\#(removedKey)":{"bool":{"_0":true}}}}"#
        try await persistence.compareAndSwapDirectSettingsData(expectedDigest: nil, data: Data(saved.utf8))
        let before = try await savedValues(in: persistence)

        let store = DomainDirectSettingsStore(persistence: persistence, profileIdentifier: "profile")
        _ = try await store.set(key: "ui.show_tooltips", value: .bool(false))

        let after = try await savedValues(in: persistence)
        XCTAssertEqual(Set(after.keys), [removedKey, "ui.show_tooltips"])
        XCTAssertEqual(after[removedKey], before[removedKey])

        // It is saved, but nothing can read or change it.
        do {
            _ = try await store.effectiveValue(for: removedKey)
            XCTFail("A removed setting must stay unknown")
        } catch {
            XCTAssertEqual(error as? DomainDirectSettingsError, .unknownKey(removedKey))
        }
        let visible = await store.effectiveValues(for: DomainAppSettingsCatalog.descriptors)
        XCTAssertNil(visible[removedKey])
    }

    private func savedValues(in persistence: DomainPersistenceCoordinator) async throws -> [String: NSDictionary] {
        let snapshot = try await persistence.loadDirectSettingsData()
        let document = try JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.data)) as? [String: Any]
        return try XCTUnwrap(document?["values"] as? [String: NSDictionary])
    }
}
