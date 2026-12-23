import Foundation

extension DomainWorkingJournal {
    /// Whether an interrupted save had already replaced the document with the bytes it meant to write.
    func pendingSaveReached(_ savedBytes: Data) -> Bool {
        pendingSave?.documentDigest == DomainContentDigest.sha256(savedBytes)
    }
}

extension DomainPersistenceCoordinator.LegacyWorkspaceIndexEntry {
    func documentURL(workspaceRoot: URL) -> URL {
        let directory = customStoragePath
            ?? workspaceRoot.appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: name, id: id), isDirectory: true)
        return directory.appendingPathComponent("workspace.json")
    }
}

/// Decides which workspaces a closed profile holds, and which bytes are current for each, from
/// captured records alone. It follows the order the runtime uses when it opens the same profile, but
/// where the runtime would open a damaged record read-only, this refuses it.
package enum DomainWorkspaceCapture {
    package static let catalogFileName = "workspace-catalog.json"
    package static let legacyIndexFileName = "workspacesIndex.json"
    package static let journalDirectoryName = "working-journals"
    package static let tombstoneDirectoryName = "deletion-tombstones"

    package enum Failure: Error, Equatable {
        case unreadable
        case unsupportedVersion(Int)
        /// Two records claim one workspace, or a record disagrees with where it was found.
        case conflicting(UUID)
        /// Two versions of one document remain, and nothing says which is current.
        case diverged(UUID)
        /// A location that is not a plain absolute path on this Mac.
        case unsafeLocation(String)
    }

    package struct Catalog {
        package let documents: [UUID: URL]
        package let deletedIDs: Set<UUID>

        package static let empty = Catalog(documents: [:], deletedIDs: [])
    }

    package struct Journal {
        fileprivate let record: DomainWorkingJournal

        package var workspaceID: UUID {
            record.workspaceID
        }

        package var fileURL: URL {
            record.fileURL
        }

        package var workingDocument: Data? {
            record.workingDocument
        }
    }

    private struct Header: Decodable { let version: Int }

    package static func catalog(_ data: Data) throws -> Catalog {
        typealias Record = DomainPersistenceCoordinator.RuntimeWorkspaceCatalog
        let record = try decode(Record.self, from: data, supported: Record.schemaVersion)
        return try Catalog(
            documents: unique(record.entries.map { ($0.workspaceID, $0.fileURL) }),
            deletedIDs: Set((record.deletions ?? []).map(\.workspaceID))
        )
    }

    /// The index of a profile that has no catalog yet.
    package static func legacyIndex(_ data: Data, workspaceRoot: URL) throws -> Catalog {
        guard let entries = try? JSONDecoder().decode([DomainPersistenceCoordinator.LegacyWorkspaceIndexEntry].self, from: data) else {
            throw Failure.unreadable
        }
        // Before a file name is added to them.
        for folder in entries.compactMap(\.customStoragePath) {
            try requirePlainLocation(folder)
        }
        return try Catalog(documents: unique(entries.map { ($0.id, $0.documentURL(workspaceRoot: workspaceRoot)) }), deletedIDs: [])
    }

    package static func deletedWorkspaceID(tombstone data: Data) throws -> UUID {
        try decode(DomainDeletionTombstone.self, from: data, supported: DomainDeletionTombstone.schemaVersion).workspaceID
    }

    package static func journal(_ data: Data) throws -> Journal {
        let record = try decode(DomainWorkingJournal.self, from: data, supported: DomainWorkingJournal.schemaVersion)
        try requirePlainLocation(record.fileURL)
        return Journal(record: record)
    }

    /// The current document of one workspace, or nil when neither record holds one.
    package static func document(id: UUID, fileURL: URL, saved: Data?, journal: Journal?) throws -> DomainWorkspaceDocument? {
        func decoded(_ bytes: Data) throws -> DomainWorkspaceDocument {
            guard let document = try? DomainWorkspaceDocument.decode(documentBytes: bytes, fileURL: fileURL) else { throw Failure.unreadable }
            guard document.workspaceID == id else { throw Failure.conflicting(id) }
            return document
        }
        if let record = journal?.record {
            guard record.workspaceID == id, record.fileURL.standardizedFileURL == fileURL.standardizedFileURL else {
                throw Failure.conflicting(id)
            }
            if let saved, record.pendingSaveReached(saved) { return try decoded(saved) }
            if let working = record.workingDocument {
                // The runtime would report bytes it did not save as a conflict for the user to settle.
                if let saved, saved != working, DomainContentDigest.sha256(saved) != record.savedDigest { throw Failure.diverged(id) }
                return try decoded(working)
            }
            // A save was under way, but neither its bytes nor the working copy remain.
            guard record.pendingSave == nil else { throw Failure.diverged(id) }
        }
        return try saved.map(decoded)
    }

    /// Checks the location exactly as it was recorded. Afterwards it may be normalized, which hides
    /// another host and resolves `..` without regard to links.
    private static func requirePlainLocation(_ url: URL) throws {
        guard url.isFileURL, ["", "localhost"].contains(url.host(percentEncoded: false) ?? ""), url.query == nil, url.fragment == nil,
              isPlainAbsolutePath(url.path(percentEncoded: false))
        else { throw Failure.unsafeLocation(url.absoluteString) }
    }

    package static func isPlainAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func decode<Record: Decodable>(_ type: Record.Type, from data: Data, supported: Int) throws -> Record {
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else { throw Failure.unreadable }
        guard header.version <= supported else { throw Failure.unsupportedVersion(header.version) }
        guard let record = try? JSONDecoder().decode(type, from: data) else { throw Failure.unreadable }
        return record
    }

    private static func unique(_ entries: [(UUID, URL)]) throws -> [UUID: URL] {
        try entries.reduce(into: [:]) { result, entry in
            try requirePlainLocation(entry.1)
            guard result.updateValue(entry.1, forKey: entry.0) == nil else { throw Failure.conflicting(entry.0) }
        }
    }
}
