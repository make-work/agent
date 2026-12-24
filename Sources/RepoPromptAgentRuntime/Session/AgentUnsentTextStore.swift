import Foundation
import os
import RepoPromptDomainRuntime

package extension AgentQueuedDraft {
    /// A chosen workflow alone is not input the user would miss.
    var hasInput: Bool {
        text.contains { !$0.isWhitespace } || !attachments.isEmpty || !tags.isEmpty
    }
}

/// The only writer of `UnsentText.json`, which keeps composer input that was never sent next to
/// the workspace document, keyed by tab. Files are read and written here, off the main thread.
package actor AgentUnsentTextStore {
    package static let shared = AgentUnsentTextStore()
    package static let filename = "UnsentText.json"
    private static let log = Logger(subsystem: "com.repoprompt.agent", category: "unsent-text")

    package struct Entry {
        package let draft: AgentQueuedDraft
        /// Attached files whose copies are gone. They are no longer part of `draft`.
        package let missingFiles: Int
    }

    private struct Changes {
        var location: WorkspaceSessionLocation
        /// A `nil` value removes the tab's entry.
        var drafts: [UUID: AgentQueuedDraft?] = [:]
    }

    private struct State {
        var changes: [UUID: Changes] = [:]
        /// Another window's workspace copy can lag behind a tab that was just created here.
        var savedTabs: Set<UUID> = []
    }

    private nonisolated let state = OSAllocatedUnfairLock(uncheckedState: State())

    package init() {}

    /// Takes the tab's newest input and returns at once; `nil` removes the entry.
    /// Nothing here depends on the window that made the change, so closing it loses nothing.
    package nonisolated func record(_ draft: AgentQueuedDraft?, tabID: UUID, at location: WorkspaceSessionLocation) {
        let workspaceID = location.workspaceID
        state.withLockUnchecked { state in
            var changes = state.changes[workspaceID] ?? Changes(location: location)
            changes.location = location
            changes.drafts.updateValue(draft, forKey: tabID)
            state.changes[workspaceID] = changes
            if draft != nil { state.savedTabs.insert(tabID) }
        }
        Task(priority: .utility) { await flush(workspaceID) }
    }

    /// Before the app quits.
    package func flushAll() {
        for workspaceID in state.withLockUnchecked({ Array($0.changes.keys) }) {
            flush(workspaceID)
        }
    }

    /// Reads the saved input and drops entries of tabs that are not in `tabs`. Pass `nil` when
    /// the workspace's list of tabs is incomplete.
    package func load(at location: WorkspaceSessionLocation, keeping tabs: Set<UUID>?) -> [UUID: Entry] {
        flush(location.workspaceID)
        let savedTabs = state.withLockUnchecked { $0.savedTabs }
        var loaded: [UUID: Entry] = [:]
        do {
            try edit(at: location) { entries in
                for (key, saved) in entries {
                    guard let tabID = UUID(uuidString: key) else { continue }
                    if let tabs, !tabs.contains(tabID), !savedTabs.contains(tabID) {
                        entries[key] = nil
                        continue
                    }
                    var draft = saved
                    let missing = AgentQueuedDraft.unavailableFiles(saved.attachments)
                    draft.removeUnavailableFiles(missing)
                    entries[key] = draft.hasInput ? draft : nil
                    loaded[tabID] = Entry(draft: draft, missingFiles: missing.count)
                }
            }
        } catch {
            Self.log.error("Unsent text could not be read: \(String(describing: type(of: error)), privacy: .public)")
        }
        return loaded
    }

    private func flush(_ workspaceID: UUID) {
        guard let taken = state.withLockUnchecked({ $0.changes.removeValue(forKey: workspaceID) }) else { return }
        do {
            try edit(at: taken.location) { entries in
                for (tabID, draft) in taken.drafts {
                    entries[tabID.uuidString] = draft
                }
            }
        } catch {
            // Keep it for the next change or for quit, without replacing anything newer.
            state.withLockUnchecked { state in
                var changes = state.changes[workspaceID] ?? taken
                changes.drafts = taken.drafts.merging(changes.drafts) { _, newer in newer }
                state.changes[workspaceID] = changes
            }
            Self.log.error("Unsent text was not saved: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    private func edit(at location: WorkspaceSessionLocation, _ change: (inout [String: AgentQueuedDraft]) -> Void) throws {
        // Refuses a folder that was removed, moved, or now belongs to another workspace.
        try location.validate(folder: "AgentSessions")
        let url = location.directory.appendingPathComponent(Self.filename)
        let saved = try read(url)
        var entries = saved
        change(&entries)
        guard entries != saved else { return }
        if entries.isEmpty {
            try FileManager.default.removeItem(at: url)
        } else {
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        }
    }

    private func read(_ url: URL) throws -> [String: AgentQueuedDraft] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        do {
            return try JSONDecoder().decode([String: AgentQueuedDraft].self, from: data)
        } catch {
            // Perhaps written by a newer version. Keep its bytes and start a new file.
            let kept = url.deletingLastPathComponent().appendingPathComponent("UnsentText-unreadable-\(UUID().uuidString).json")
            try FileManager.default.moveItem(at: url, to: kept)
            return [:]
        }
    }
}
