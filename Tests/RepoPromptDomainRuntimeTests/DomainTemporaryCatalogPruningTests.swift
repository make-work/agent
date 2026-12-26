import Darwin
import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainTemporaryCatalogPruningTests: XCTestCase {
    func testPruneAtomicallyReplacesCatalogAndDoesNotRecoverCleanJournal() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let paths = try fixture.temporarySpellings().map { $0 + "/missing-\(UUID().uuidString)" }
        let documents = try paths.map { try fixture.workspace([$0]) }
        let survivor = try fixture.workspace(["/Users/missing-\(UUID().uuidString)"])
        try fixture.seedCatalog(documents + [survivor])
        try fixture.writeJournal(documents[0], dirty: false)
        let journalBefore = try Data(contentsOf: fixture.journalURL(documents[0]))
        for document in [documents[1], documents[3]] {
            try FileManager.default.createDirectory(at: fixture.sessions(document), withIntermediateDirectories: false)
        }
        let oldBytes = try Data(contentsOf: fixture.catalogURL)
        let oldHandle = try FileHandle(forReadingFrom: fixture.catalogURL)
        defer { try? oldHandle.close() }

        let loaded = await fixture.coordinator().bootstrap()
        let removedIDs = Set(documents.map(\.workspaceID))
        XCTAssertEqual(loaded.workspaces.map(\.document.workspaceID), [survivor.workspaceID])
        XCTAssertEqual(loaded.deletedWorkspaceIDs, removedIDs)
        XCTAssertEqual(loaded.catalogRevision, Fixture.originalRevision + 1)
        // An open handle still sees the old bytes after the catalog path has been replaced.
        XCTAssertEqual(try oldHandle.readToEnd(), oldBytes)
        let prunedBytes = try Data(contentsOf: fixture.catalogURL)
        let catalog = try JSONDecoder().decode(DomainPersistenceCoordinator.RuntimeWorkspaceCatalog.self, from: prunedBytes)
        XCTAssertEqual(catalog.entries.map(\.workspaceID), [survivor.workspaceID])
        XCTAssertEqual(catalog.revision, loaded.catalogRevision)
        XCTAssertEqual(Set((catalog.deletions ?? []).map(\.workspaceID)), removedIDs)
        XCTAssertEqual(try Data(contentsOf: fixture.journalURL(documents[0])), journalBefore)
        for document in documents {
            XCTAssertEqual(try Data(contentsOf: document.fileURL), document.documentBytes)
        }

        let reopened = await fixture.coordinator().bootstrap()
        XCTAssertEqual(reopened.workspaces.map(\.document.workspaceID), [survivor.workspaceID])
        XCTAssertEqual(reopened.deletedWorkspaceIDs, removedIDs)
        XCTAssertEqual(reopened.catalogRevision, loaded.catalogRevision)
        XCTAssertEqual(try Data(contentsOf: fixture.catalogURL), prunedBytes)
    }

    func testKeepsRootsThatAreNotAllStrictlyTemporaryAndProvenAbsent() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let existing = fixture.root.appendingPathComponent("exists", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let dangling = fixture.root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: fixture.root.appendingPathComponent("absent"))
        let missing = fixture.missingRoot
        let userRoot = "/Users/missing-\(UUID().uuidString)"
        let volumeRoot = "/Volumes/missing-\(UUID().uuidString)"
        let darwinTemp = try fixture.temporarySpellings()[0]
        let roots = [
            [existing.path], [dangling.appendingPathComponent("child").path],
            [userRoot], [volumeRoot], [missing, userRoot], [],
            ["/tmp"], ["/var/folders"], [darwinTemp], ["/tmp/../\(userRoot.dropFirst())"]
        ]
        let documents = try roots.map { try fixture.workspace($0) }
        try await assertCatalogUnchanged(fixture, documents: documents)
    }

    func testTemporaryMatchingStandardizesSpellingWithoutFollowingTraversal() throws {
        let fixture = Fixture()
        let roots = try fixture.temporarySpellings()
        for root in roots {
            let matched = try XCTUnwrap(DomainTemporaryWorkspaceProbe.temporaryPath(root + "//./descendant/"))
            XCTAssertEqual(matched.root, root)
            XCTAssertEqual(matched.path, root + "/descendant")
            XCTAssertNil(DomainTemporaryWorkspaceProbe.temporaryPath(root))
            XCTAssertNil(DomainTemporaryWorkspaceProbe.temporaryPath(root + "/../outside"))
        }
        XCTAssertNil(DomainTemporaryWorkspaceProbe.temporaryPath("/tmp-other/descendant"))
        XCTAssertNil(DomainTemporaryWorkspaceProbe.temporaryPath("/var/folders/ab/owner/C/descendant"))
    }

    func testKeepsSavedSessionsAndUnknownSessionLayout() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let valid = try fixture.workspace([fixture.missingRoot])
        let malformed = try fixture.workspace([fixture.missingRoot])
        let asFile = try fixture.workspace([fixture.missingRoot])
        let asLink = try fixture.workspace([fixture.missingRoot])
        for (document, name) in [(valid, "AgentSession-\(UUID().uuidString).json"), (malformed, "AgentSession-incomplete")] {
            let folder = fixture.sessions(document)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("{}".utf8).write(to: folder.appendingPathComponent(name))
        }
        try Data().write(to: fixture.sessions(asFile))
        try FileManager.default.createSymbolicLink(at: fixture.sessions(asLink), withDestinationURL: fixture.root.appendingPathComponent("unavailable"))
        try await assertCatalogUnchanged(fixture, documents: [valid, malformed, asFile, asLink])
    }

    func testKeepsUnreadableSessionDirectoryAndWorkspaceDocument() async throws {
        try XCTSkipIf(geteuid() == 0, "Root can read mode 000 paths")
        let fixture = Fixture()
        defer { fixture.remove() }
        let unreadableDocument = try fixture.workspace([fixture.missingRoot])
        let unreadableSessions = try fixture.workspace([fixture.missingRoot])
        let sessions = fixture.sessions(unreadableSessions)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(sessions.path, 0), 0)
        defer { _ = chmod(sessions.path, 0o700) }
        XCTAssertEqual(chmod(unreadableDocument.fileURL.path, 0), 0)
        defer { _ = chmod(unreadableDocument.fileURL.path, 0o600) }
        try await assertCatalogUnchanged(fixture, documents: [unreadableSessions, unreadableDocument], unavailable: [unreadableDocument.workspaceID])
    }

    func testKeepsDirtyWorkingJournalAndCorruptWorkspaceDocument() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let dirty = try fixture.workspace([fixture.missingRoot])
        let corrupt = try fixture.workspace([fixture.missingRoot])
        try fixture.writeJournal(dirty, dirty: true)
        try Data("{".utf8).write(to: corrupt.fileURL)
        try await assertCatalogUnchanged(fixture, documents: [dirty, corrupt], unavailable: [corrupt.workspaceID])
    }

    func testCustomStorageMustAlsoProveNoSavedSessions() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let missingCustom = fixture.root.appendingPathComponent("missing-custom with space", isDirectory: true)
        let emptyCustom = fixture.root.appendingPathComponent("empty-custom", isDirectory: true)
        let populatedCustom = fixture.root.appendingPathComponent("populated-custom", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyCustom, withIntermediateDirectories: true)
        let populatedSessions = populatedCustom.appendingPathComponent("AgentSessions", isDirectory: true)
        try FileManager.default.createDirectory(at: populatedSessions, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: populatedSessions.appendingPathComponent("AgentSession-\(UUID().uuidString).json"))

        let removed = try [missingCustom.path, missingCustom.absoluteString, emptyCustom.path].map {
            try fixture.workspace([fixture.missingRoot], customStoragePath: $0)
        }
        let retained = try [populatedCustom.path, "/Volumes/offline-\(UUID().uuidString)/workspace", "https://example.invalid/workspace", "file:///invalid%zz"].map {
            try fixture.workspace([fixture.missingRoot], customStoragePath: $0)
        }
        try fixture.seedCatalog(removed + retained)
        let result = await fixture.coordinator().bootstrap()
        XCTAssertEqual(result.deletedWorkspaceIDs, Set(removed.map(\.workspaceID)))
        XCTAssertEqual(Set(result.workspaces.map(\.document.workspaceID)), Set(retained.map(\.workspaceID)))
        XCTAssertTrue(result.unavailableWorkspaces.isEmpty)
    }

    func testUnsentTextKeepsTheWorkspaceAcrossLaunches() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        func unsentText(in folder: URL) -> URL { folder.appendingPathComponent("UnsentText.json") }
        let custom = fixture.root.appendingPathComponent("custom", isDirectory: true)
        try files.createDirectory(at: custom, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: unsentText(in: custom))

        let empty = try fixture.workspace([fixture.missingRoot])
        let inCustom = try fixture.workspace([fixture.missingRoot], customStoragePath: custom.path)
        let beside = try (0 ..< 4).map { _ in try fixture.workspace([fixture.missingRoot]) }
        let urls = beside.map { unsentText(in: $0.fileURL.deletingLastPathComponent()) }
        try Data("{}".utf8).write(to: urls[0])
        try Data("{}".utf8).write(to: urls[1])
        XCTAssertEqual(chmod(urls[1].path, 0), 0)
        try files.createDirectory(at: urls[2], withIntermediateDirectories: false)
        try files.createSymbolicLink(at: urls[3], withDestinationURL: fixture.root.appendingPathComponent("unavailable"))
        try fixture.seedCatalog(beside + [inCustom, empty])

        let kept = Set((beside + [inCustom]).map(\.workspaceID))
        for launch in 1 ... 2 {
            let full = await fixture.coordinator().bootstrap()
            XCTAssertEqual(Set(full.workspaces.map(\.document.workspaceID)), kept, "launch \(launch)")
            XCTAssertEqual(full.deletedWorkspaceIDs, [empty.workspaceID], "launch \(launch)")
            let fast = await fixture.coordinator().loadFastCatalogSummary()
            XCTAssertEqual(Set(fast.entries.map(\.workspaceID)), kept, "launch \(launch)")
        }
    }

    func testOracleChatsKeepTheWorkspaceButAnEmptyChatsFolderDoesNot() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let documents = try (0 ..< 4).map { _ in try fixture.workspace([fixture.missingRoot]) }
        let chats = documents.map { $0.fileURL.deletingLastPathComponent().appendingPathComponent("Chats", isDirectory: true) }
        for folder in chats.dropLast() {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let missing = fixture.root.appendingPathComponent("unavailable")
        try Data("{}".utf8).write(to: chats[1].appendingPathComponent("ChatSession-\(UUID().uuidString).json"))
        try files.createSymbolicLink(at: chats[2].appendingPathComponent("linked"), withDestinationURL: missing)
        try files.createSymbolicLink(at: chats[3], withDestinationURL: missing)
        try fixture.seedCatalog(documents)

        let kept = Set(documents.dropFirst().map(\.workspaceID))
        for launch in 1 ... 2 {
            let result = await fixture.coordinator().bootstrap()
            XCTAssertEqual(Set(result.workspaces.map(\.document.workspaceID)), kept, "launch \(launch)")
            XCTAssertEqual(result.deletedWorkspaceIDs, [documents[0].workspaceID], "launch \(launch)")
        }
    }

    func testTextInTheWorkspaceDocumentKeepsItButAnEmptyDocumentDoesNot() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        /// The tab and document the app writes for a new workspace, with single fields replaced.
        func tab(_ changes: [String: Any?] = [:]) -> [String: Any] {
            let fresh: [String: Any?] = [
                "id": UUID().uuidString, "name": "T1", "lastModified": 800_000_000.5, "isPinned": false,
                "selection": [
                    "selectedPaths": [String](), "manualCodemapPaths": [String](), "autoCodemapPaths": [String](),
                    "slices": [String: Any](), "codemapAutoEnabled": true
                ] as [String: Any],
                "expandedFolders": [String](), "promptText": "", "selectedMetaPromptIDs": [String](),
                "contextOverrides": ["useOverridePrompt": false, "overridePromptText": ""] as [String: Any],
                "discover": ["instructions": "", "selectedContextBuilderPromptIDs": [String]()] as [String: Any]
            ]
            return fresh.merging(changes) { $1 }.compactMapValues { $0 }
        }
        func document(_ changes: [String: Any] = [:]) throws -> DomainWorkspaceDocument {
            let firstID = UUID().uuidString
            let fresh: [String: Any] = [
                "schemaVersion": 1, "dateModified": 800_000_000.5, "lastUsed": 800_000_000.5,
                "isSystemWorkspace": false, "isHiddenInMenus": false, "presets": [String](),
                "selectedMetaPromptIDs": [String](), "composeTabs": [tab(["id": firstID])],
                "activeComposeTabID": firstID, "stashedTabs": [String]()
            ]
            return try fixture.workspace([fixture.missingRoot], extra: fresh.merging(changes) { $1 })
        }

        let empty = try [
            document(),
            document(["currentPromptText": ""]),
            document(["composeTabs": [tab(["contextOverrides": nil, "discover": nil])]])
        ]
        let keptChanges: [(String, [String: Any])] = [
            ("workspace prompt", ["currentPromptText": "typed"]),
            ("tab prompt", ["composeTabs": [tab(), tab(["promptText": "typed"])]]),
            ("instructions", ["composeTabs": [tab(["discover": ["instructions": "typed", "selectedContextBuilderPromptIDs": [String]()] as [String: Any]])]]),
            ("override that is off", ["composeTabs": [tab(["contextOverrides": ["useOverridePrompt": false, "overridePromptText": "typed"] as [String: Any]])]]),
            ("stashed tab", ["stashedTabs": [["id": UUID().uuidString, "tab": tab(), "stashedAt": 800_000_000.5] as [String: Any]]]),
            ("preset", ["presets": [["id": UUID().uuidString, "name": "Mine"]]]),
            ("tab without prompt", ["composeTabs": [tab(["promptText": nil])]]),
            ("tab with malformed prompt", ["composeTabs": [tab(["promptText": 7])]])
        ]
        let kept = try keptChanges.map { try (name: $0.0, document: document($0.1)) }
        try fixture.seedCatalog(empty + kept.map { $0.document })

        let result = await fixture.coordinator().bootstrap()
        XCTAssertEqual(result.deletedWorkspaceIDs, Set(empty.map(\.workspaceID)))
        let remaining = Set(result.workspaces.map(\.document.workspaceID))
        for workspace in kept {
            XCTAssertTrue(remaining.contains(workspace.document.workspaceID), workspace.name)
        }
    }

    private func assertCatalogUnchanged(
        _ fixture: Fixture,
        documents: [DomainWorkspaceDocument],
        unavailable: Set<UUID> = []
    ) async throws {
        try fixture.seedCatalog(documents)
        let before = try Data(contentsOf: fixture.catalogURL)
        let result = await fixture.coordinator().bootstrap()
        XCTAssertEqual(result.catalogRevision, Fixture.originalRevision)
        XCTAssertTrue(result.deletedWorkspaceIDs.isEmpty)
        XCTAssertEqual(Set(result.unavailableWorkspaces.map(\.workspaceID)), unavailable)
        XCTAssertEqual(Set(result.workspaces.map(\.document.workspaceID)), Set(documents.map(\.workspaceID)).subtracting(unavailable))
        XCTAssertEqual(try Data(contentsOf: fixture.catalogURL), before)
    }

    private struct Fixture {
        static let originalRevision: UInt64 = 41
        private static let profile = "catalog-prune-fixture"
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("CatalogPruning-\(UUID().uuidString)", isDirectory: true)

        var missingRoot: String { root.appendingPathComponent("missing-repo").path }
        var runtimeRoot: URL {
            root.appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: Self.profile), isDirectory: true)
        }
        var catalogURL: URL { runtimeRoot.appendingPathComponent("workspace-catalog.json") }

        func temporarySpellings() throws -> [String] {
            let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
            XCTAssertGreaterThan(size, 0)
            var buffer = [CChar](repeating: 0, count: size)
            let canonical = try buffer.withUnsafeMutableBufferPointer { buffer in
                guard confstr(_CS_DARWIN_USER_TEMP_DIR, buffer.baseAddress, buffer.count) > 0 else {
                    throw CocoaError(.fileReadUnknown)
                }
                let physical = try XCTUnwrap(realpath(buffer.baseAddress, nil))
                defer { free(physical) }
                return String(cString: physical)
            }
            XCTAssertTrue(canonical.hasPrefix("/private/var/folders/"), canonical)
            return [String(canonical.dropFirst("/private".count)), canonical, "/tmp", "/private/tmp"]
        }

        func workspace(
            _ paths: [String],
            customStoragePath: String? = nil,
            extra: [String: Any] = [:]
        ) throws -> DomainWorkspaceDocument {
            let id = UUID()
            var object = extra
            object.merge(["id": id.uuidString, "name": "Catalog Fixture", "repoPaths": paths]) { $1 }
            if let customStoragePath { object["customStoragePath"] = customStoragePath }
            let bytes = try JSONSerialization.data(withJSONObject: object)
            let url = root.appendingPathComponent("Workspaces/\(id.uuidString)/workspace.json")
            try write(bytes, to: url)
            return try DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: url)
        }

        func sessions(_ document: DomainWorkspaceDocument) -> URL {
            document.fileURL.deletingLastPathComponent().appendingPathComponent("AgentSessions", isDirectory: true)
        }

        func journalURL(_ document: DomainWorkspaceDocument) -> URL {
            runtimeRoot.appendingPathComponent("working-journals/\(document.workspaceID.uuidString).json")
        }

        func writeJournal(_ document: DomainWorkspaceDocument, dirty: Bool) throws {
            let journal = DomainWorkingJournal(
                workspaceID: document.workspaceID,
                fileURL: document.fileURL,
                revisions: .init(workingRevision: dirty ? 2 : 1, savedRevision: 1, dirtyRevision: dirty ? 2 : nil),
                savedDigest: document.contentDigest,
                workingDocument: dirty ? document.documentBytes : nil,
                contextRevisions: [:], contextDigests: [:], contextTombstones: [:], operations: [], updatedAt: Date()
            )
            try write(JSONEncoder().encode(journal), to: journalURL(document))
        }

        func seedCatalog(_ documents: [DomainWorkspaceDocument]) throws {
            let catalog = DomainPersistenceCoordinator.RuntimeWorkspaceCatalog(
                version: 1, revision: Self.originalRevision,
                entries: documents.map { .init(workspaceID: $0.workspaceID, fileURL: $0.fileURL) },
                updatedAt: Date()
            )
            try write(JSONEncoder().encode(catalog), to: catalogURL)
        }

        func coordinator() -> DomainPersistenceCoordinator {
            DomainPersistenceCoordinator(
                configuration: .init(
                    mode: .standalone, profileIdentifier: Self.profile, storageDirectory: root,
                    eventDirectory: root.appendingPathComponent("Events"), temporaryDirectory: root,
                    externalReloadInterval: nil
                ),
                identity: .init(runtimeID: UUID(), lifecycleGeneration: 1, processID: getpid(), mode: .standalone, createdAt: Date())
            )
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        private func write(_ bytes: Data, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
    }
}
