import Darwin
import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainUnavailableDocumentProofTests: XCTestCase {
    func testProofIsReadOnlyAndGatedCreationRetainsUnavailableCatalogEntries() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let first = try await fixture.seedMissing()
        let second = try await fixture.seedMissing()
        let ids: Set<UUID> = [first.workspaceID, second.workspaceID]
        try FileManager.default.removeItem(at: fixture.journal(second))
        let store = fixture.store()
        let cold = await store.unavailableWorkspacesAreProvenAbsent(ids)
        XCTAssertFalse(cold)
        let before = await store.snapshot()
        XCTAssertEqual(before.unavailableWorkspaceIDs, ids)
        let catalog = try Data(contentsOf: fixture.catalog)
        let journal = try Data(contentsOf: fixture.journal(first))
        let proven = await store.unavailableWorkspacesAreProvenAbsent(ids)
        XCTAssertTrue(proven)
        let after = await store.snapshot()
        XCTAssertEqual(after.publicationSequence, before.publicationSequence)
        XCTAssertEqual(after.unavailableWorkspaceIDs, ids)
        XCTAssertEqual(try Data(contentsOf: fixture.catalog), catalog)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(first)), journal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal(second).path))
        for document in [first, second] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: document.fileURL.deletingLastPathComponent().path))
        }

        let added = try fixture.document()
        let created = await store.createAgentWorkspace(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(added))) {
            await store.unavailableWorkspacesAreProvenAbsent(ids)
        }
        XCTAssertEqual(created.disposition, .applied)
        let restarted = await fixture.store().snapshot()
        XCTAssertEqual(restarted.unavailableWorkspaceIDs, ids)
        XCTAssertEqual(restarted.workspaces.map(\.document.workspaceID), [added.workspaceID])
        let live = await store.snapshot()
        XCTAssertEqual(live.unavailableWorkspaceIDs, ids)
        let loaded = await store.unavailableWorkspacesAreProvenAbsent([added.workspaceID])
        XCTAssertFalse(loaded)
    }

    func testProofRequiresCurrentUnavailableIDsAndWritableHealth() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        let empty = await store.unavailableWorkspacesAreProvenAbsent([])
        XCTAssertTrue(empty)
        _ = await store.snapshot()
        let unknown = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID, UUID()])
        XCTAssertFalse(unknown)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        }.value
        XCTAssertFalse(cancelled)
        var catalog = try fixture.json(fixture.catalog)
        catalog["version"] = 2
        try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.catalog)
        _ = await store.reloadExternalChanges()
        let snapshot = await store.snapshot()
        XCTAssertFalse(snapshot.health.acceptsMutations)
        XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [document.workspaceID])
        let degraded = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(degraded)
    }

    func testExistingParentMalformedAndUnreadableDocumentsBlockProof() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        _ = await store.snapshot()
        try FileManager.default.createDirectory(at: document.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let emptyParent = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(emptyParent)
        try Data("{".utf8).write(to: document.fileURL)
        let malformed = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(malformed)
        try document.documentBytes.write(to: document.fileURL)
        XCTAssertEqual(chmod(document.fileURL.path, 0), 0)
        let unreadable = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(unreadable)
    }

    func testDanglingParentAncestorAndInaccessibleDirectoryBlockProof() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        _ = await store.snapshot()
        let parent = document.fileURL.deletingLastPathComponent()
        let ancestor = parent.deletingLastPathComponent()
        let missing = fixture.root.appendingPathComponent("missing")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: parent, withDestinationURL: missing)
        let linkedParent = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(linkedParent)
        try fm.removeItem(at: ancestor)
        try fm.createSymbolicLink(at: ancestor, withDestinationURL: missing)
        let linkedAncestor = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(linkedAncestor)
        try fm.removeItem(at: ancestor)
        try fm.createDirectory(at: ancestor, withIntermediateDirectories: false)
        try XCTSkipIf(geteuid() == 0, "Root can traverse mode 000 directories")
        XCTAssertEqual(chmod(ancestor.path, 0), 0)
        defer { _ = chmod(ancestor.path, 0o700) }
        let denied = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(denied)
    }

    func testJournalMustBeAbsentOrCleanCurrentAndMatching() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        let store = fixture.store()
        _ = await store.snapshot()
        let url = fixture.journal(document)
        let clean = try fixture.json(url)
        let revisions = try XCTUnwrap(clean["revisions"] as? [String: Any])
        var dirty = revisions
        dirty["dirtyRevision"] = 1
        var unequal = revisions
        unequal["workingRevision"] = try XCTUnwrap(revisions["savedRevision"] as? Int) + 1
        let changes: [(String, Any)] = [
            ("workingDocument", document.documentBytes.base64EncodedString()),
            ("pendingSave", ["operationID": UUID().uuidString, "documentDigest": document.contentDigest]),
            ("revisions", dirty),
            ("revisions", unequal),
            ("version", 2),
            ("workspaceID", UUID().uuidString),
            ("fileURL", try fixture.document().fileURL.absoluteString)
        ]
        for (key, value) in changes {
            var changed = clean
            changed[key] = value
            let bytes = try JSONSerialization.data(withJSONObject: changed)
            _ = try JSONDecoder().decode(DomainWorkingJournal.self, from: bytes)
            try bytes.write(to: url)
            let proven = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
            XCTAssertFalse(proven, key)
        }
        try Data("{".utf8).write(to: url)
        let corrupt = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(corrupt)
        try FileManager.default.removeItem(at: url)
        let target = fixture.root.appendingPathComponent("linked-journal")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let dangling = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(dangling)
        try JSONSerialization.data(withJSONObject: clean).write(to: target)
        let linked = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
        XCTAssertFalse(linked)
    }

    func testTemporaryDocumentMustBeAdmittedByMetadataPolicy() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        let document = try await fixture.seedMissing()
        for admitted in [true, false] {
            let store = fixture.store(policyRoot: admitted ? fixture.root : fixture.storage)
            let snapshot = await store.snapshot()
            XCTAssertEqual(snapshot.unavailableWorkspaceIDs, [document.workspaceID])
            let proven = await store.unavailableWorkspacesAreProvenAbsent([document.workspaceID])
            XCTAssertEqual(proven, admitted)
        }
    }

    func testOnlyLocalAbsoluteTemporaryURLsQualify() async throws {
        let fixture = ProofFixture()
        defer { fixture.remove() }
        _ = try await fixture.seedMissing()
        let persistence = fixture.persistence()
        let unique = UUID().uuidString
        var roots = ["/tmp", "/private/tmp"]
        // /var/folders itself may be searchable but not readable. Probe below the existing fixture instead.
        let parent = fixture.root.path
        let alias = parent.hasPrefix("/private/") ? String(parent.dropFirst("/private".count)) : parent
        if alias.hasPrefix("/var/folders/") {
            roots += [alias, "/private" + alias]
        }
        for root in roots {
            let url = URL(fileURLWithPath: "\(root)/\(unique)/gone/workspace.json", isDirectory: false)
            let result = await persistence.unavailableDocumentsAreProvenAbsent([.init(
                workspaceID: UUID(), fileURL: url, reason: "workspace_document_unavailable", fileMetadata: .missing
            )])
            XCTAssertTrue(result, root)
        }
        for raw in [
            "file:///Volumes/\(unique)/gone/workspace.json", "file://server/tmp/\(unique)/workspace.json",
            "file:tmp/\(unique)/workspace.json", "file:///tmp/\(unique)/../gone/workspace.json",
            "file:///tmp/\(unique)%00/workspace.json", "file:///tmp/\(unique)/workspace.json?query"
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            let result = await persistence.unavailableDocumentsAreProvenAbsent([.init(
                workspaceID: UUID(), fileURL: url, reason: "workspace_document_unavailable", fileMetadata: .missing
            )])
            XCTAssertFalse(result, raw)
        }
    }
}

private struct ProofFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Proof Tests-\(UUID())", isDirectory: true)
    let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .app, createdAt: Date())
    var storage: URL { root.appendingPathComponent("storage", isDirectory: true) }
    var runtime: URL { storage.appendingPathComponent(DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: "proof")) }
    var catalog: URL { runtime.appendingPathComponent("workspace-catalog.json") }

    func journal(_ document: DomainWorkspaceDocument) -> URL {
        runtime.appendingPathComponent("working-journals/\(document.workspaceID.uuidString).json")
    }

    func persistence(policyRoot: URL? = nil) -> DomainPersistenceCoordinator {
        let configuration = DomainRuntimeConfiguration(
            mode: .app, profileIdentifier: "proof", storageDirectory: storage,
            eventDirectory: root.appendingPathComponent("events"), temporaryDirectory: root,
            externalReloadInterval: nil,
            metadataPathPolicy: policyRoot.map { admitted in
                .init(locations: .init(identity: .repoPromptCE(.debug), homeDirectory: root, releaseCustomStorageRoots: []), roots: [admitted])
            }
        )
        return .init(configuration: configuration, identity: identity)
    }

    func store(policyRoot: URL? = nil) -> DomainWorkspaceStore {
        .init(authority: .init(identity: identity, persistence: persistence(policyRoot: policyRoot), metrics: .disabled))
    }

    func document() throws -> DomainWorkspaceDocument {
        let id = UUID()
        return try DomainWorkspaceDocument.decode(
            documentBytes: JSONSerialization.data(withJSONObject: ["id": id.uuidString, "name": "Proof", "repoPaths": []] as [String: Any]),
            fileURL: root.appendingPathComponent("documents/\(id.uuidString)/workspace.json")
        )
    }

    func seedMissing() async throws -> DomainWorkspaceDocument {
        let document = try document()
        let created = await store().execute(.init(operationID: UUID(), origin: .standalone, command: .createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        try FileManager.default.removeItem(at: document.fileURL.deletingLastPathComponent())
        return document
    }

    func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
