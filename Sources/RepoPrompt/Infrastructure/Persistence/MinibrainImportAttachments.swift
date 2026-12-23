import Foundation
import RepoPromptDomainRuntime

/// Keeps attachment references and copied files in step. A reference moves only to a file the import
/// copies. Any other one into the old profile is pointed at a place that stays empty.
final class MinibrainImportAttachments {
    /// What RepoPrompt CE keeps beside a workspace document, even in a folder that the user chose.
    private static let ownFolders: Set<String> = ["AgentSessions", "Chats", "agent_attachments", "_git_data", "Backups", "locks", "claims"]

    /// Folders that hold nothing but the old profile.
    private let profileFolders: [URL]
    private let customFolder: URL?
    private let chosenFolders: [URL]
    private let state: URL
    /// Copied attachment files by their place in the new profile.
    private let planned: [String: Int64]
    private var referenced = Set<String>()
    private var missing: [String] = []

    init(_ plan: MinibrainImportPlan, state: URL) throws {
        self.state = state.standardizedFileURL
        let profile = [plan.source.locations.applicationSupportRoot, plan.source.locations.savedPromptsRoot]
        profileFolders = Self.spellings(profile)
        customFolder = try plan.source.customFolder()
        chosenFolders = Self.spellings(plan.workspaces.map { $0.fileURL.deletingLastPathComponent() }.filter { folder in
            !profile.contains { MinibrainImportPlanBuilder.contains($0, folder) }
        })
        planned = Dictionary(plan.files.compactMap { file in
            if case .attachment = file.content { (file.destination, file.bytes) } else { nil }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The folders as they are recorded, and as they are named without links on the way.
    static func spellings(_ folders: [URL]) -> [URL] {
        folders + folders.map { $0.resolvingSymlinksInPath() }
    }

    /// Whether RepoPrompt CE put the file where it is. Folders that the user chose may hold their own files too.
    func isFromProfile(_ url: URL) -> Bool {
        func first(_ folder: URL) -> Substring? {
            guard MinibrainImportPlanBuilder.contains(folder, url) else { return nil }
            return MinibrainImportPlanBuilder.relative(url, in: folder).split(separator: "/").first
        }
        return profileFolders.contains { first($0) != nil }
            || Self.spellings(customFolder.map { [$0] } ?? []).contains { first($0).map(Self.isWorkspaceFolder) == true }
            || chosenFolders.contains { first($0).map { Self.ownFolders.contains(String($0)) } == true }
    }

    /// The app ends the names of its own workspace folders with the ID, so other folders are the user's.
    private static func isWorkspaceFolder(_ name: Substring) -> Bool {
        name.hasPrefix("Workspace-") && name.dropLast(36).hasSuffix("-") && UUID(uuidString: String(name.suffix(36))) != nil
    }

    /// `destination` is where the file at `source` would be in the new profile, if its folder has a place there.
    func location(of attachment: AgentFileAttachment, from source: URL, to destination: URL?) -> URL {
        if let destination {
            let relative = String(destination.standardizedFileURL.path.dropFirst(state.path.count + 1))
            if planned[relative] != nil {
                referenced.insert(relative)
                return destination
            }
        }
        let name = source.lastPathComponent
        if !missing.contains(name) { missing.append(name) }
        return state.appendingPathComponent("Not Imported/\(attachment.id.uuidString)/\(name)")
    }

    /// Names of attachments that were left without a file since the last call.
    func takeMissing() -> [String] {
        defer { missing = [] }
        return missing
    }

    /// Every reference that was moved leads to a file of the expected size.
    func verify(in stage: MinibrainProfileImporter.Stage) throws {
        for relative in referenced {
            guard try stage.size(of: relative) == planned[relative] else { throw MinibrainImportFailure.incomplete }
        }
    }
}
