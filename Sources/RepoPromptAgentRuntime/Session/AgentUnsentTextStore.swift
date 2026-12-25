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

    /// One composer's input. A tab can have several: another window's, or text no composer has shown yet.
    package struct Entry {
        package fileprivate(set) var draft: AgentQueuedDraft
        /// Attached files whose copies are gone. They are no longer part of `draft`.
        package var missingFiles = 0
        package weak var owner: AgentSessionDraftRuntime?
        /// The same owner can reopen a tab with a fresh composer before the chat is saved.
        fileprivate weak var shownIn: AgentTabSession?
    }

    private struct Workspace {
        /// Oldest input first. An empty list marks a deleted tab, so a later read cannot bring it back.
        var tabs: [UUID: [Entry]] = [:]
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

    package nonisolated func isRead(_ workspaceID: UUID) -> Bool {
        workspaces.withLockUnchecked { $0[workspaceID]?.isRead == true }
    }

    /// Gives `owner` the tab's input that is free to take. The result still names the previous owners.
    package nonisolated func claim(
        _ tabID: UUID, in workspaceID: UUID, for owner: AgentSessionDraftRuntime?,
        showingIn session: AgentTabSession? = nil, where isFree: (Entry) -> Bool
    ) -> [Entry] {
        workspaces.withLockUnchecked { workspaces in
            var claimed: [Entry] = []
            guard let entries = workspaces[workspaceID]?.tabs[tabID] else { return [] }
            workspaces[workspaceID]?.tabs[tabID] = entries.map { entry in
                if let session, entry.shownIn === session { return entry }
                guard isFree(entry) else { return entry }
                claimed.append(entry)
                var entry = entry
                entry.owner = owner
                entry.shownIn = session
                // A composer that takes a queued message's copy owns it as ordinary text.
                if owner != nil { entry.draft.queuedID = nil }
                return entry
            }
            return claimed
        }
    }

    /// Replaces what `owner` had in this tab, and nothing else; `nil` removes it. Only the file write waits.
    /// A queued or sent message's copy is added instead. It stays until `drop`, or until it `isReturned` and cleared.
    package nonisolated func record(
        _ draft: AgentQueuedDraft?, for tabID: UUID, in workspaceID: UUID, by owner: AgentSessionDraftRuntime,
        shownIn session: AgentTabSession? = nil, replacing isReturned: (UUID) -> Bool = { _ in false }
    ) {
        let delay = workspaces.withLockUnchecked { workspaces -> Duration? in
            guard var workspace = workspaces[workspaceID] else { return nil }
            let entries = workspace.tabs[tabID] ?? []
            var kept = entries.filter { entry in
                entry.owner !== owner || draft?.queuedID != nil || entry.draft.queuedID.map { !isReturned($0) } == true
            }
            if let draft {
                kept.append(Entry(draft: draft, owner: owner, shownIn: session))
            } else if kept.count == entries.count {
                return nil
            }
            // Sent text must not wait: a force-quit would bring it back.
            let delay: Duration? = draft == nil || draft?.queuedID != nil ? .zero : workspace.isWriteScheduled ? nil : writeDelay
            workspace.tabs[tabID] = kept.isEmpty ? nil : kept
            workspace.isChanged = true
            workspace.isWriteScheduled = true
            workspaces[workspaceID] = workspace
            return delay
        }
        guard let delay else { return }
        Task(priority: .utility) {
            try? await Task.sleep(for: delay)
            await synchronize(workspaceID)
        }
    }

    /// Removes copies the chat's own file has replaced.
    package nonisolated func drop(_ tabID: UUID, in workspaceID: UUID, where isReplaced: (Entry) -> Bool) {
        let didDrop = workspaces.withLockUnchecked { workspaces in
            let entries = workspaces[workspaceID]?.tabs[tabID] ?? []
            let kept = entries.filter { !isReplaced($0) }
            guard kept.count < entries.count else { return false }
            workspaces[workspaceID]?.tabs[tabID] = kept.isEmpty ? nil : kept
            workspaces[workspaceID]?.isChanged = true
            return true
        }
        if didDrop { Task(priority: .utility) { await synchronize(workspaceID) } }
    }

    /// For a deleted tab or chat.
    package nonisolated func discard(_ tabID: UUID, in workspaceID: UUID) {
        workspaces.withLockUnchecked {
            $0[workspaceID]?.tabs[tabID] = []
            $0[workspaceID]?.isChanged = true
        }
        Task(priority: .utility) { await synchronize(workspaceID) }
    }

    package nonisolated func hasRecordedInput(for tabID: UUID, in workspaceID: UUID) -> Bool {
        workspaces.withLockUnchecked { $0[workspaceID]?.tabs[tabID]?.isEmpty == false }
    }

    /// Whether a tab has input that was never sent. `locate` serves a workspace that no window has opened.
    package func hasInput(for tabID: UUID, in workspaceID: UUID, locate: @escaping Locate) async throws -> Bool {
        workspaces.withLockUnchecked { if $0[workspaceID] == nil { $0[workspaceID] = Workspace(locate: locate) } }
        await synchronize(workspaceID)
        let known = workspaces.withLockUnchecked { (isRead: $0[workspaceID]?.isRead == true, entries: $0[workspaceID]?.tabs[tabID] ?? []) }
        if !known.isRead, let folder = locations[workspaceID]?.directory,
           FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.filename).path)
        {
            throw CocoaError(.fileReadUnknown)
        }
        return !known.entries.isEmpty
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
                    $0[workspaceID]?.tabs.merge(saved) { newer, saved in newer.isEmpty ? [] : saved + newer }
                    $0[workspaceID]?.isRead = true
                }
            }
            let changed = workspaces.withLockUnchecked { workspaces -> [UUID: [Entry]]? in
                defer { workspaces[workspaceID]?.isChanged = false }
                return workspaces[workspaceID]?.isChanged == true ? workspaces[workspaceID]?.tabs : nil
            }
            guard let changed else { return }
            let drafts = Dictionary(uniqueKeysWithValues: changed.filter { !$0.value.isEmpty }.map { tabID, entries in
                (tabID.uuidString, entries.map(\.draft))
            })
            // Also keeps the attached files out of the weekly cleanup.
            try AgentSessionAttachmentStore.commitQueuedFiles(drafts.values.joined().flatMap(\.attachments), sessionURL: url) {
                if !drafts.isEmpty {
                    try JSONEncoder().encode(drafts).write(to: url, options: .atomic)
                } else if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
        } catch {
            // Memory still has it. The next change or quitting tries again.
            workspaces.withLockUnchecked { $0[workspaceID]?.isChanged = true }
            Self.log.error("Unsent text was not saved: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    private func read(_ url: URL) throws -> [UUID: [Entry]] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }
        guard let saved = try? JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: data) else {
            // Perhaps written by a newer version. Keep its bytes and start a new file.
            let kept = url.deletingLastPathComponent().appendingPathComponent("UnsentText-unreadable-\(UUID().uuidString).json")
            try FileManager.default.moveItem(at: url, to: kept)
            return [:]
        }
        var tabs: [UUID: [Entry]] = [:]
        for (key, drafts) in saved {
            guard let tabID = UUID(uuidString: key) else { continue }
            tabs[tabID] = drafts.map { draft in
                var draft = draft
                let missing = AgentQueuedDraft.unavailableFiles(draft.attachments)
                draft.removeUnavailableFiles(missing)
                return Entry(draft: draft, missingFiles: missing.count)
            }
        }
        return tabs
    }
}
