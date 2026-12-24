import Foundation
import os
import RepoPromptDomainRuntime

/// Owns composer input that was never sent, by workspace and tab. Memory is always current;
/// `UnsentText.json` next to the workspace document follows it, off the main thread.
package actor AgentUnsentTextStore {
    package static let shared = AgentUnsentTextStore()
    package static let filename = "UnsentText.json"
    package typealias Locate = @Sendable () async -> WorkspaceSessionLocation?
    private static let log = Logger(subsystem: "com.repoprompt.agent", category: "unsent-text")

    package struct Entry {
        package let draft: AgentQueuedDraft
        /// Attached files whose copies are gone. They are no longer part of `draft`.
        package var missingFiles = 0
    }

    private struct Workspace {
        /// `nil` marks input that was sent, cleared or deleted, so a later read cannot bring it back.
        var entries: [UUID: Entry?] = [:]
        var locate: Locate
        var isRead = false
        var isChanged = false
        var isWriteScheduled = false
    }

    private nonisolated let workspaces = OSAllocatedUnfairLock(uncheckedState: [UUID: Workspace]())
    private let writeDelay: Duration
    /// Still valid for a last write after the window that knew the folder is gone.
    private var locations: [UUID: WorkspaceSessionLocation] = [:]

    package init(writeDelay: Duration = .milliseconds(500)) {
        self.writeDelay = writeDelay
    }

    /// `locate` is asked at every write, because a workspace's folder can move while it is open.
    package nonisolated func open(_ workspaceID: UUID, locate: @escaping Locate) {
        workspaces.withLockUnchecked { $0[workspaceID, default: Workspace(locate: locate)].locate = locate }
    }

    package nonisolated func entry(for tabID: UUID, in workspaceID: UUID) -> Entry? {
        workspaces.withLockUnchecked { $0[workspaceID]?.entries[tabID] ?? nil }
    }

    /// Takes the tab's newest input; `nil` removes the entry. Only the file write waits.
    package nonisolated func record(_ draft: AgentQueuedDraft?, for tabID: UUID, in workspaceID: UUID) {
        let isScheduled = workspaces.withLockUnchecked { workspaces in
            workspaces[workspaceID]?.entries.updateValue(draft.map { Entry(draft: $0) }, forKey: tabID)
            workspaces[workspaceID]?.isChanged = true
            defer { workspaces[workspaceID]?.isWriteScheduled = true }
            return workspaces[workspaceID]?.isWriteScheduled != false
        }
        // Sent text must not wait: a force-quit would bring it back.
        guard !isScheduled || draft == nil else { return }
        Task(priority: .utility) {
            if draft != nil { try? await Task.sleep(for: writeDelay) }
            await synchronize(workspaceID)
        }
    }

    /// Before the app quits.
    package func flushAll() async {
        for workspaceID in workspaces.withLockUnchecked({ Array($0.keys) }) {
            await synchronize(workspaceID)
        }
    }

    /// Reads the file once per workspace, then writes what changed.
    package func synchronize(_ workspaceID: UUID) async {
        let locate = workspaces.withLockUnchecked { workspaces in
            workspaces[workspaceID]?.isWriteScheduled = false
            return workspaces[workspaceID]?.locate
        }
        guard let locate else { return }
        if let location = await locate() { locations[workspaceID] = location }
        // Nothing below suspends, so reads and writes of one file never overlap.
        guard let location = locations[workspaceID] else { return }
        do {
            // Refuses a folder that was removed, moved, or now belongs to another workspace.
            try location.validate(folder: "AgentSessions")
            let url = location.directory.appendingPathComponent(Self.filename)
            if workspaces.withLockUnchecked({ $0[workspaceID]?.isRead == false }) {
                let saved = try read(url)
                workspaces.withLockUnchecked {
                    $0[workspaceID]?.entries.merge(saved) { newer, _ in newer }
                    $0[workspaceID]?.isRead = true
                }
            }
            let changed = workspaces.withLockUnchecked { workspaces -> [UUID: Entry?]? in
                defer { workspaces[workspaceID]?.isChanged = false }
                return workspaces[workspaceID]?.isChanged == true ? workspaces[workspaceID]?.entries : nil
            }
            guard let changed else { return }
            let drafts = Dictionary(uniqueKeysWithValues: changed.compactMap { tabID, entry in
                entry.map { (tabID.uuidString, $0.draft) }
            })
            if !drafts.isEmpty {
                try JSONEncoder().encode(drafts).write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            // Memory still has it. The next change or quitting tries again.
            workspaces.withLockUnchecked { $0[workspaceID]?.isChanged = true }
            Self.log.error("Unsent text was not saved: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    private func read(_ url: URL) throws -> [UUID: Entry?] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        guard let saved = try? JSONDecoder().decode([String: AgentQueuedDraft].self, from: data) else {
            // Perhaps written by a newer version. Keep its bytes and start a new file.
            let kept = url.deletingLastPathComponent().appendingPathComponent("UnsentText-unreadable-\(UUID().uuidString).json")
            try FileManager.default.moveItem(at: url, to: kept)
            return [:]
        }
        var entries: [UUID: Entry?] = [:]
        for (key, saved) in saved {
            guard let tabID = UUID(uuidString: key) else { continue }
            var draft = saved
            let missing = AgentQueuedDraft.unavailableFiles(saved.attachments)
            draft.removeUnavailableFiles(missing)
            entries[tabID] = .some(Entry(draft: draft, missingFiles: missing.count))
        }
        return entries
    }
}
