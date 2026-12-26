import Foundation

struct WindowSessionSnapshot: Codable, Equatable {
    var version: Int
    var windows: [WindowSessionEntry]
}

/// How the saved window session loaded. Only `.missing`, `.loaded`, and a backed-up `.unreadable`
/// file may lead to the session file being written; a file this build cannot safely replace is
/// never overwritten.
enum WindowSessionLoadResult: Equatable {
    enum UnreadableKind: Equatable {
        case readFailure
        case decodeFailure
    }

    case missing
    case loaded(WindowSessionSnapshot)
    /// Unreadable or undecodable. The file was moved aside to `backupURL` (restore starts empty);
    /// when it could not be moved, `backupURL` is nil and this run never writes the session.
    case unreadable(backupURL: URL?, kind: UnreadableKind = .decodeFailure)
    /// Written by a newer build. Left untouched, and this run never writes the session.
    case unsupportedVersion(Int)

    var snapshot: WindowSessionSnapshot? {
        if case let .loaded(snapshot) = self { snapshot } else { nil }
    }

    var suppressesSessionWrites: Bool {
        switch self {
        case .unreadable(nil, _), .unsupportedVersion: true
        case .missing, .loaded, .unreadable(.some, _): false
        }
    }

    /// Corrupt JSON on first inspection preserves bytes on Launch 1 and acknowledges `ready -> done`
    /// so Launch 2 quarantines non-destructively and resumes normal saving. Transient I/O read
    /// failures and future versions leave `ready` unconsumed so Launch 2 retries cleanly.
    var acknowledgesFirstInspection: Bool {
        switch self {
        case .missing, .loaded, .unreadable(_, .decodeFailure): true
        case .unreadable(_, .readFailure), .unsupportedVersion: false
        }
    }

    /// Failed or unsupported snapshot loads cannot prove saved windows are absent.
    var isInventoryUnknown: Bool {
        switch self {
        case .missing, .loaded: false
        case .unreadable, .unsupportedVersion: true
        }
    }
}

struct WindowSessionEntry: Codable, Equatable {
    var sceneID: UUID?
    var windowKind: WindowKind
    var workspaceID: UUID?
    var workspaceName: String?
    var isSystemWorkspace: Bool
    var isEphemeral: Bool
    var primaryRepoPath: String?
    var lastFocused: Bool
    /// Sticky instance number for this workspace in this window (for deterministic restore)
    var workspaceInstanceNumber: Int?
    /// This window's "Enable MCP tools for this window" switch. `nil` (legacy snapshots) keeps
    /// the new-window seeding from the global default; an explicit value is restored per window
    /// and never written back to that default (#143).
    var mcpToolsEnabled: Bool?
    /// Serialized `NSWindow.frame` string (`NSStringFromRect`); optional for backward compatibility.
    var frame: String?
    /// Absent on older snapshots, which restore as visible.
    var isMiniaturized: Bool?
    /// Snapshot-local tab-group identifier for windows that were native tabs of one window.
    var tabGroup: Int?
    /// The visible member of a native group, independent of which window last had focus.
    var isSelectedTab: Bool?
    /// Durable timestamp of when the user last focused this window (survives app deactivation before quit).
    var lastFocusedAt: Date?
    /// Number of consecutive launches on which this entry failed to reopen.
    var restoreFailureCount: Int?

    init(
        windowKind: WindowKind,
        workspaceID: UUID?,
        workspaceName: String?,
        isSystemWorkspace: Bool = false,
        isEphemeral: Bool,
        primaryRepoPath: String?,
        lastFocused: Bool,
        workspaceInstanceNumber: Int? = nil,
        mcpToolsEnabled: Bool? = nil,
        frame: String? = nil,
        isMiniaturized: Bool? = nil,
        tabGroup: Int? = nil,
        lastFocusedAt: Date? = nil,
        restoreFailureCount: Int? = nil
    ) {
        self.windowKind = windowKind
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.isSystemWorkspace = isSystemWorkspace
        self.isEphemeral = isEphemeral
        self.primaryRepoPath = primaryRepoPath
        self.lastFocused = lastFocused
        self.workspaceInstanceNumber = workspaceInstanceNumber
        self.mcpToolsEnabled = mcpToolsEnabled
        self.frame = frame
        self.isMiniaturized = isMiniaturized
        self.tabGroup = tabGroup
        self.lastFocusedAt = lastFocusedAt
        self.restoreFailureCount = restoreFailureCount
    }
}

struct WindowSessionCaptureCandidate {
    let windowID: Int
    let entry: WindowSessionEntry?
    var awaitingTabPlacement = false
    var preservesRestore = false

    /// Retained restore and outgoing switch identities yield to a live presentation,
    /// even when the retained entry has a later focus timestamp.
    static func surviving(_ candidates: [Self], excluding closed: Set<Int>) -> [Self] {
        let open = candidates.filter { !closed.contains($0.windowID) }
        let liveIDs = Set(open.compactMap { $0.preservesRestore ? nil : $0.entry?.workspaceID })
        return open.filter { !$0.preservesRestore || $0.entry?.workspaceID.map(liveIDs.contains) != true }
    }
}

enum WindowSessionSnapshotBuilder {
    /// v6 adds the optional SwiftUI scene key. Earlier sessions seed it on recovery.
    static let currentVersion = 6

    /// Keeps `items` in order, except that members of one tab group are moved together to the
    /// position of the group's first member, ordered by their tab index.
    static func orderedByTabGroup<Item, Group: Hashable>(
        _ items: [Item],
        group: (Item) -> Group?,
        tabIndex: (Item) -> Int?
    ) -> [Item] {
        var members: [Group: [(offset: Int, item: Item)]] = [:]
        for (offset, item) in items.enumerated() {
            if let key = group(item) {
                members[key, default: []].append((offset, item))
            }
        }
        var emitted = Set<Group>()
        var result: [Item] = []
        result.reserveCapacity(items.count)
        for item in items {
            guard let key = group(item) else {
                result.append(item)
                continue
            }
            guard emitted.insert(key).inserted else { continue }
            let ordered = (members[key] ?? []).sorted {
                (tabIndex($0.item) ?? Int.max, $0.offset) < (tabIndex($1.item) ?? Int.max, $1.offset)
            }
            result.append(contentsOf: ordered.map(\.item))
        }
        return result
    }

    static func build(
        version: Int = currentVersion,
        candidates: [WindowSessionCaptureCandidate],
        excludedWindowIDs: Set<Int>,
        unclaimedRestoreEntries: [WindowSessionEntry] = []
    ) -> WindowSessionSnapshot {
        var entries = WindowSessionCaptureCandidate.surviving(candidates, excluding: excludedWindowIDs).compactMap(\.entry)
        let liveIDs = Set(entries.compactMap(\.workspaceID))
        entries.append(contentsOf: unclaimedRestoreEntries.filter { $0.workspaceID.map(liveIDs.contains) != true })
        return WindowSessionSnapshot(version: version, windows: WindowRestoreCoordinator.uniqueRestoreEntries(entries))
    }
}
