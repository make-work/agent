import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptShared
import XCTest

final class AgentSessionAutoEditPreferenceTests: XCTestCase {
    private let isMinibrain = MCPFilesystemIdentity.current.product == .minibrainAgent
    private var workspace: AgentSessionWorkspaceDescriptor!
    private var savedDefaults: [String: Any?] = [:]

    override func setUp() {
        let plain = AgentSessionAutoEditPreference.defaultsKey
        for key in Set([plain, MCPFilesystemIdentity.current.authorityPreferenceKey(plain)]) {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionAutoEditPreferenceTests-\(UUID().uuidString)", isDirectory: true)
        workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Auto Edit", customStoragePath: folder)
    }

    override func tearDownWithError() throws {
        for (key, value) in savedDefaults {
            UserDefaults.standard.set(value, forKey: key)
        }
        let folder = try XCTUnwrap(workspace.customStoragePath)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    /// The old importer's files have an "off" and no mark. RepoPrompt CE's own files look the same.
    func testUnmarkedOffLoadsAsOnInMinibrainAndStaysOffInRepoPromptCE() async throws {
        let file = try await saveOffChat()
        try removeMark(from: file)
        let bytes = try Data(contentsOf: file)

        let values = try await loadedValues(from: file)
        XCTAssertEqual(values, Array(repeating: isMinibrain, count: 2))
        XCTAssertEqual(try Data(contentsOf: file), bytes, "Reading a chat does not rewrite it")

        let recordData = try JSONEncoder().encode(makeRecord())
        XCTAssertEqual(
            try JSONDecoder().decode(AgentSessionMetadataRecord.self, from: withoutMark(recordData)).autoEditEnabled, isMinibrain
        )
    }

    func testOffSavedByThisBuildStaysOffAfterReload() async throws {
        let service = AgentSessionDataService.shared
        var file = try await saveOffChat()
        for _ in 0 ..< 2 {
            let values = try await loadedValues(from: file)
            XCTAssertEqual(values, [false, false])
            let reloaded = try await service.loadAgentSession(from: file)
            file = try await service.saveAgentSession(reloaded, for: workspace)
        }

        let recordData = try JSONEncoder().encode(makeRecord())
        XCTAssertFalse(try JSONDecoder().decode(AgentSessionMetadataRecord.self, from: recordData).autoEditEnabled)
    }

    func testUnmarkedOffFollowsTheAppDefault() throws {
        let suite = "AgentSessionAutoEditPreferenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func loaded(_ saved: Bool, isSettled: Bool? = nil, _ identity: MCPFilesystemIdentity) -> Bool {
            AgentSessionAutoEditPreference.loaded(saved, isSettled: isSettled, identity: identity, defaults: defaults)
        }
        let minibrain = MCPFilesystemIdentity.minibrainAgent(.release)
        let release = MCPFilesystemIdentity.repoPromptCE(.release)

        XCTAssertTrue(loaded(false, minibrain))
        XCTAssertFalse(loaded(false, isSettled: true, minibrain))
        XCTAssertFalse(loaded(false, release))

        defaults.set(false, forKey: minibrain.authorityPreferenceKey(AgentSessionAutoEditPreference.defaultsKey))
        XCTAssertFalse(loaded(false, minibrain), "Someone who turned Auto Edit off for new chats keeps their reviews")
        XCTAssertTrue(loaded(true, minibrain), "A saved on is not affected by the default")
    }

    // MARK: - Helpers

    private func saveOffChat() async throws -> URL {
        try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(workspaceID: workspace.id, name: "Chat", autoEditEnabled: false), for: workspace
        )
    }

    /// The full chat, then the lightweight copy used for lists.
    private func loadedValues(from file: URL) async throws -> [Bool] {
        let service = AgentSessionDataService.shared
        let session = try await service.loadAgentSession(from: file)
        let stub = try await service.loadAgentSessionStub(from: file)
        return [session.autoEditEnabled, stub.autoEditEnabled]
    }

    private func makeRecord() -> AgentSessionMetadataRecord {
        .record(
            from: AgentSession(name: "Chat", autoEditEnabled: false),
            fileURL: URL(fileURLWithPath: "AgentSession-chat.json"), observedFileSize: nil, observedFileModificationDate: nil
        )
    }

    private func removeMark(from file: URL) throws {
        try withoutMark(Data(contentsOf: file)).write(to: file)
    }

    private func withoutMark(_ data: Data) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object.removeValue(forKey: "autoEditSettled") as? Bool, isMinibrain ? true : nil)
        return try JSONSerialization.data(withJSONObject: object)
    }
}
