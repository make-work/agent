import Foundation
import RepoPromptDomainRuntime
import RepoPromptPersistence

/// Reads the records that say which workspaces a profile holds.
extension MinibrainImportPlanBuilder {
    static func readTombstones(_ state: MinibrainSourceTree, _ runtime: String) throws -> Set<UUID> {
        let directory = runtime + "/" + DomainWorkspaceCapture.tombstoneDirectoryName
        return try Set(state.names(in: directory).filter { $0.hasSuffix(".json") }.map {
            try record(state, directory + "/" + $0, DomainWorkspaceCapture.deletedWorkspaceID)
        })
    }

    static func readJournals(
        _ state: MinibrainSourceTree, _ runtime: String
    ) throws -> [UUID: (path: String, record: DomainWorkspaceCapture.Journal)] {
        let directory = runtime + "/" + DomainWorkspaceCapture.journalDirectoryName
        return try state.names(in: directory).filter { $0.hasSuffix(".json") }.reduce(into: [:]) { result, name in
            let path = directory + "/" + name
            let journal = try record(state, path, DomainWorkspaceCapture.journal)
            guard UUID(uuidString: String(name.dropLast(5))) == journal.workspaceID,
                  result.updateValue((path, journal), forKey: journal.workspaceID) == nil
            else { throw MinibrainImportFailure.conflicting(state.path(path)) }
        }
    }

    static func record<T>(_ tree: MinibrainSourceTree, _ path: String, _ body: (Data) throws -> T) throws -> T {
        try MinibrainImportFailure.explaining(tree.path(path)) { try body(tree.read(path)) }
    }

    static func document(
        id: UUID, url: URL, tree: MinibrainSourceTree, directory: String, journal: DomainWorkspaceCapture.Journal?
    ) throws -> DomainWorkspaceDocument? {
        let path = join(directory, "workspace.json")
        let saved = try tree.exists(path) ? tree.read(path) : nil
        return try MinibrainImportFailure.explaining(tree.path(path)) {
            try DomainWorkspaceCapture.document(id: id, fileURL: url, saved: saved, journal: journal)
        }
    }
}
