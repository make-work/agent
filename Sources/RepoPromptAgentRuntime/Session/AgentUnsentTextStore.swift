import CryptoKit
import Foundation
import os
import RepoPromptDomainRuntime

/// Owns composer input that was never sent, by workspace and tab. Memory is always current;
/// `UnsentText.json` next to the workspace document follows it, off the main thread.
package actor AgentUnsentTextStore {
    package static let shared = AgentUnsentTextStore()
    package static let filename = DomainWorkspaceStoragePath.unsentTextFilename
    package typealias Locate = @Sendable () async -> WorkspaceSessionLocation?
    private static let log = Logger(subsystem: "com.repoprompt.agent", category: "unsent-text")

    /// One composer's input. A tab can have several: another window's, or text no composer has shown yet.
    package struct Entry {
        package fileprivate(set) var draft: AgentQueuedDraft
        package fileprivate(set) var takenOverRecoveredIDs: Set<UUID> = []
        /// Attached files whose copies are gone. They are no longer part of `draft`.
        package var missingFiles = 0
        package weak var owner: AgentSessionDraftRuntime?
        /// The same owner can reopen a tab with a fresh composer before the chat is saved.
        fileprivate weak var shownIn: AgentTabSession?
    }

    private struct Workspace {
        /// Oldest input first. An empty list marks a deleted tab or chat, so a later read cannot bring it back.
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

    /// For a workspace without a host. One that was opened keeps its own `locate`.
    package nonisolated func openIfNeeded(_ workspaceID: UUID, locate: @escaping Locate) {
        workspaces.withLockUnchecked { if $0[workspaceID] == nil { $0[workspaceID] = Workspace(locate: locate) } }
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
                if owner != nil, entry.takenOverRecoveredIDs.isEmpty { entry.draft.queuedID = nil }
                return entry
            }
            return claimed
        }
    }

    /// Replaces what `owner` had in this tab, and nothing else; `nil` removes it. Only the file write waits.
    /// A queued or sent message's copy is added instead. It stays until `drop`, or until it `isReturned` and cleared.
    package nonisolated func record(
        _ draft: AgentQueuedDraft?, for tabID: UUID, in workspaceID: UUID, by owner: AgentSessionDraftRuntime,
        shownIn session: AgentTabSession? = nil, preservingTakeoverID: UUID? = nil,
        replacing isReturned: (UUID) -> Bool = { _ in false }
    ) {
        let delay = workspaces.withLockUnchecked { workspaces -> Duration? in
            guard var workspace = workspaces[workspaceID] else { return nil }
            let entries = workspace.tabs[tabID] ?? []
            var takeoverIDs: Set<UUID> = []
            var previousTakeoverID: UUID?
            var kept = entries.filter { entry in
                guard entry.owner === owner, draft?.queuedID == nil else { return true }
                if !entry.takenOverRecoveredIDs.isEmpty {
                    // Typing while the disk write is outstanding cannot replace recovery nobody has shown yet.
                    guard session == nil || entry.shownIn === session else { return true }
                    guard draft != nil else {
                        // Only the editor itself can clear an unconfirmed takeover, not chat-save cleanup.
                        return session == nil || entry.draft.queuedID.map { !isReturned($0) } != false
                    }
                    takeoverIDs.formUnion(entry.takenOverRecoveredIDs)
                    previousTakeoverID = previousTakeoverID ?? entry.draft.queuedID
                    return false
                }
                return entry.draft.queuedID.map { !isReturned($0) } == true
            }
            if var draft {
                if !takeoverIDs.isEmpty { draft.queuedID = preservingTakeoverID ?? previousTakeoverID }
                kept.append(Entry(draft: draft, takenOverRecoveredIDs: takeoverIDs, owner: owner, shownIn: session))
            } else if kept.count == entries.count {
                return nil
            }
            // Sent text must not wait: a force-quit would bring it back.
            let needsImmediateWrite = draft == nil || draft?.queuedID != nil || !takeoverIDs.isEmpty
            let delay: Duration? = needsImmediateWrite ? .zero : workspace.isWriteScheduled ? nil : writeDelay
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

    package static func recoveredTakeoverID(for draft: AgentQueuedDraft, occurrence: Int = 0, sessionID: UUID?) -> UUID {
        if let id = draft.queuedID { return id }
        var fields: [String?] = ["recovered-draft", sessionID?.uuidString, String(occurrence), draft.text, String(draft.attachments.count)]
        for file in draft.attachments {
            switch file.source {
            case let .localFile(path): fields += ["file", path]
            case let .url(url): fields += ["url", url]
            }
        }
        fields.append(String(draft.tags.count))
        for tag in draft.tags {
            fields += [tag.relativePath, tag.displayName]
        }
        fields += [draft.workflowID, draft.workflowName]
        return takeoverUUID(fields)
    }

    package static func recoveredTakeoverBatchID(for drafts: [AgentQueuedDraft], sessionID: UUID?) -> UUID {
        let ids = drafts.enumerated().map { recoveredTakeoverID(for: $0.element, occurrence: $0.offset, sessionID: sessionID) }
        return recoveredTakeoverBatchID(ids, sessionID: sessionID)
    }

    private static func recoveredTakeoverBatchID(_ ids: [UUID], sessionID: UUID?) -> UUID {
        if ids.count == 1, let id = ids.first { return id }
        let fields: [String?] = ["recovered-batch", sessionID?.uuidString]
        return takeoverUUID(fields + ids.map(\.uuidString))
    }

    private static func takeoverUUID(_ fields: [String?]) -> UUID {
        var hash = SHA256()
        for field in fields {
            // Length prefixes distinguish delimiters in text, empty strings, and nil.
            hash.update(data: Data("\(field?.utf8.count ?? -1):".utf8))
            if let field { hash.update(data: Data(field.utf8)) }
        }
        var bytes = Array(hash.finalize().prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80 // Custom UUID (version 8).
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0],
            bytes[1],
            bytes[2],
            bytes[3],
            bytes[4],
            bytes[5],
            bytes[6],
            bytes[7],
            bytes[8],
            bytes[9],
            bytes[10],
            bytes[11],
            bytes[12],
            bytes[13],
            bytes[14],
            bytes[15]
        ))
    }

    package nonisolated func recordRecoveredTakeover(
        _ drafts: [AgentQueuedDraft], for tabID: UUID, in workspaceID: UUID, sessionID: UUID?, by owner: AgentSessionDraftRuntime
    ) -> (takeoverIDs: Set<UUID>, batchID: UUID?) {
        guard !drafts.isEmpty else { return ([], nil) }
        let ids = drafts.enumerated().map { Self.recoveredTakeoverID(for: $0.element, occurrence: $0.offset, sessionID: sessionID) }
        let takeoverIDs = Set(ids)
        let batchID = Self.recoveredTakeoverBatchID(ids, sessionID: sessionID)
        return workspaces.withLockUnchecked { workspaces in
            guard var workspace = workspaces[workspaceID] else { return ([], nil) }
            var entries = workspace.tabs[tabID] ?? []
            if let index = entries.firstIndex(where: { $0.draft.queuedID == batchID }) {
                entries[index].takenOverRecoveredIDs.formUnion(takeoverIDs.union([batchID]))
            } else {
                var missing: [Entry] = []
                var seen = Set(entries.compactMap(\.draft.queuedID))
                for index in entries.indices {
                    if let id = entries[index].draft.queuedID, takeoverIDs.contains(id) {
                        entries[index].takenOverRecoveredIDs.insert(id)
                    }
                }
                for (var draft, id) in zip(drafts, ids) where seen.insert(id).inserted {
                    draft.queuedID = id
                    missing.append(Entry(draft: draft, takenOverRecoveredIDs: [id], owner: owner))
                }
                if !missing.isEmpty {
                    entries.insert(contentsOf: missing, at: 0)
                    workspace.isChanged = true
                    workspace.isWriteScheduled = true
                }
            }
            workspace.tabs[tabID] = entries
            workspaces[workspaceID] = workspace
            return (takeoverIDs, batchID)
        }
    }

    package nonisolated func completeRecoveredTakeover(_ takeoverIDs: Set<UUID>, for tabID: UUID, in workspaceID: UUID) {
        let changed = workspaces.withLockUnchecked { workspaces in
            guard var entries = workspaces[workspaceID]?.tabs[tabID] else { return false }
            var changed = false
            for index in entries.indices {
                let matchesID = entries[index].draft.queuedID.map(takeoverIDs.contains) == true
                guard matchesID || !entries[index].takenOverRecoveredIDs.isDisjoint(with: takeoverIDs) else { continue }
                entries[index].takenOverRecoveredIDs.removeAll()
                if matchesID { entries[index].draft.queuedID = nil }
                changed = true
            }
            guard changed else { return false }
            workspaces[workspaceID]?.tabs[tabID] = entries
            workspaces[workspaceID]?.isChanged = true
            workspaces[workspaceID]?.isWriteScheduled = true
            return true
        }
        if changed { Task(priority: .utility) { await synchronize(workspaceID) } }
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

    /// Keeps text of a chat that no composer can take now. A tab can change chats, so the chat's ID is the key.
    package nonisolated func keep(_ text: String, ofChat sessionID: UUID, in workspaceID: UUID) {
        guard text.contains(where: { !$0.isWhitespace }) else { return }
        workspaces.withLockUnchecked { workspaces in
            var workspace = workspaces[workspaceID] ?? Workspace(locate: { nil })
            guard workspace.tabs[sessionID]?.isEmpty != true else { return } // The chat was deleted.
            workspace.tabs[sessionID, default: []].append(Entry(draft: .init(text: text, tags: [], workflow: nil, queuedID: UUID())))
            workspace.isChanged = true
            workspaces[workspaceID] = workspace
        }
        Task(priority: .utility) { await synchronize(workspaceID) }
    }

    /// Hands over what `keep` has, oldest first.
    package nonisolated func takeKept(ofChat sessionID: UUID, in workspaceID: UUID) -> [String] {
        let kept = workspaces.withLockUnchecked { workspaces in
            guard let kept = workspaces[workspaceID]?.tabs[sessionID], !kept.isEmpty else { return [Entry]() }
            workspaces[workspaceID]?.tabs[sessionID] = nil
            workspaces[workspaceID]?.isChanged = true
            return kept
        }
        if !kept.isEmpty { Task(priority: .utility) { await synchronize(workspaceID) } }
        return kept.map(\.draft.text)
    }

    /// Moves what `keep` has to the chat's tab, where the next `claim` finds it. False if there is nothing.
    package nonisolated func moveKept(ofChat sessionID: UUID, to tabID: UUID, in workspaceID: UUID) -> Bool {
        workspaces.withLockUnchecked { workspaces in
            guard let kept = workspaces[workspaceID]?.tabs[sessionID], !kept.isEmpty else { return false }
            workspaces[workspaceID]?.tabs[sessionID] = nil
            workspaces[workspaceID]?.tabs[tabID, default: []] += kept
            workspaces[workspaceID]?.isChanged = true
            return true
        }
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
        openIfNeeded(workspaceID, locate: locate)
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
        _ = await synchronizeConfirmingWrite(workspaceID)
    }

    package func synchronizeConfirmingWrite(_ workspaceID: UUID) async -> Bool {
        let locate = workspaces.withLockUnchecked { workspaces in
            workspaces[workspaceID]?.isWriteScheduled = false
            return workspaces[workspaceID]?.locate
        }
        guard let locate else { return false }
        let located = await locate()
        if let located { locations[workspaceID] = located }
        // Nothing below suspends, so reads and writes of one file never overlap.
        guard let location = locations[workspaceID] else { return false }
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
            guard let changed else { return located != nil }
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
            return located != nil
        } catch {
            // Memory still has it. The next change or quitting tries again.
            workspaces.withLockUnchecked { $0[workspaceID]?.isChanged = true }
            Self.log.error("Unsent text was not saved: \(String(describing: type(of: error)), privacy: .public)")
            return false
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
