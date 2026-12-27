import Foundation
import os
import RepoPromptDomainRuntime

private let placementLog = Logger(subsystem: "com.repoprompt.ce", category: "SessionLinkPlacement")

/// Where every saved Agent session lives, read from the workspace store rather than from windows.
///
/// Compare-only: the snapshot is checked against open windows and mismatches are logged. Nothing
/// may use it to establish, route, or authorize a link until those comparisons prove clean.
@MainActor
final class SessionLinkPlacementIndex {
    struct Placement: Hashable {
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let isOpen: Bool
    }

    struct Entry: Equatable {
        let contentDigest: String?
        /// Every placement, duplicates included. Last known values when the entry is unreadable.
        let placements: [Placement]
        /// False means this workspace could hide a duplicate of any session.
        let isReadable: Bool
    }

    struct Snapshot: Equatable {
        var entries: [UUID: Entry] = [:]
        /// False until the whole catalog is known; a missing workspace then proves nothing.
        var isCatalogComplete = false
    }

    struct WindowReport {
        let windowID: Int
        let workspaceID: UUID
        let placements: [Placement]
        /// False while the window is switching, holds an unsaved edit, or shows another revision.
        /// It may then disagree with the index without either being wrong.
        let isSettled: Bool
    }

    struct Difference: Hashable {
        enum Kind: String {
            case workspaceNotIndexed = "workspace_not_indexed"
            case missingFromIndex = "missing_from_index"
            case missingFromWindow = "missing_from_window"
        }

        let kind: Kind
        let windowID: Int
        let workspaceID: UUID
        var placement: Placement?
    }

    struct Comparison: Equatable {
        var differences: Set<Difference> = []
        /// Windows that disagree but are not settled, so the disagreement proves nothing yet.
        var unsettledWindowIDs: Set<Int> = []
        var unknownWorkspaceIDs: Set<UUID> = []
        /// Sessions open in more than one place, counting each window that shows the workspace.
        var duplicateOpenCounts: [UUID: Int] = [:]
    }

    typealias Reader = @Sendable (DomainWorkspaceSnapshot) async -> [DormantOversightObservation.SessionTab]?

    private(set) var snapshot = Snapshot()
    /// The last store event whose change is fully read into `snapshot`.
    private(set) var sequence: UInt64 = 0
    private var catalogRevision: UInt64 = 0
    private let read: Reader
    private let report: (Set<Difference>, Comparison) -> Void
    private let sampleInterval: Duration
    private var store: DomainWorkspaceStore?
    private var windowReports: ((Snapshot) -> [WindowReport]?)?
    private var updates: Task<Void, Never>?
    private var comparison: Task<Void, Never>?
    private var remainingSamples = 0
    private var unconfirmed: Set<Difference> = []
    private var reported: Set<Difference> = []
    private var loggedCounts: [Int] = []
    private static let reportLimit = 64

    init(
        sampleInterval: Duration = .seconds(2),
        read: @escaping Reader = { await DormantOversightObservation.readSessionTabs($0) },
        report: @escaping (Set<Difference>, Comparison) -> Void = SessionLinkPlacementIndex.log
    ) {
        self.sampleInterval = sampleInterval
        self.read = read
        self.report = report
    }

    // MARK: - Incremental updates

    func start(
        store: @autoclosure () -> DomainWorkspaceStore,
        windowReports: @escaping (Snapshot) -> [WindowReport]?
    ) {
        guard updates == nil else { return }
        let store = store()
        self.store = store
        self.windowReports = windowReports
        updates = Task(priority: .utility) { [weak self] in
            guard let events = await self?.load(from: store) else { return }
            for await event in events {
                guard !Task.isCancelled, let self else { return }
                await consume(event, from: store)
            }
        }
    }

    func stop() {
        updates?.cancel()
        comparison?.cancel()
        updates = nil
        comparison = nil
        store = nil
        windowReports = nil
    }

    /// Returns only the stream, so the subscription's full documents are released after the first read.
    func load(from store: DomainWorkspaceStore) async -> AsyncStream<DomainWorkspaceEvent> {
        let subscription = await store.subscribe()
        await reconcile(subscription.snapshot)
        scheduleComparison()
        return subscription.events
    }

    func consume(_ event: DomainWorkspaceEvent, from store: DomainWorkspaceStore) async {
        guard event.sequence > sequence else { return }
        // The store can gain or lose an unavailable workspace without an event of its own. The
        // catalog revision still moves, so the next event reveals it.
        let missedChange = event.sequence != sequence &+ 1 || event.catalogRevision != catalogRevision
        if !missedChange, let workspaceID = event.workspaceID {
            if event.kind != .operationDeduplicated {
                await refresh(workspaceID, from: store.canonicalWorkspaceSnapshot(workspaceID))
            }
            guard !Task.isCancelled else { return }
            sequence = event.sequence
        } else {
            await reconcile(store.snapshot())
        }
        scheduleComparison()
    }

    /// Catalog-wide changes and dropped events do not name what changed. Compare digests, and
    /// still decode only the workspaces that differ.
    private func reconcile(_ catalog: DomainWorkspaceCatalogSnapshot) async {
        guard !Task.isCancelled else { return }
        let known = catalog.unavailableWorkspaceIDs.union(catalog.workspaces.map(\.document.workspaceID))
        snapshot.entries = snapshot.entries.filter { known.contains($0.key) }
        for row in catalog.workspaces {
            await refresh(row.document.workspaceID, from: row)
        }
        guard !Task.isCancelled else { return }
        for id in catalog.unavailableWorkspaceIDs {
            markUnreadable(id, contentDigest: nil)
        }
        snapshot.isCatalogComplete = catalog.isBootstrapped && catalog.health.acceptsMutations
        sequence = catalog.publicationSequence
        catalogRevision = catalog.catalogRevision
    }

    /// The previous entry stays visible until the replacement read finishes.
    private func refresh(_ id: UUID, from row: DomainWorkspaceSnapshot?) async {
        guard !Task.isCancelled else { return }
        guard let row else {
            snapshot.entries[id] = nil
            return
        }
        let digest = row.document.contentDigest
        if let entry = snapshot.entries[id], entry.isReadable, entry.contentDigest == digest, row.health == .writable { return }
        // A new workspace is unknown, not missing, until its first read finishes.
        if snapshot.entries[id] == nil { markUnreadable(id, contentDigest: nil) }
        let tabs = await read(row)
        // A cancelled read also returns nil, and says nothing about the document.
        guard !Task.isCancelled else { return }
        guard let tabs else {
            markUnreadable(id, contentDigest: digest)
            return
        }
        snapshot.entries[id] = Entry(contentDigest: digest, placements: tabs.map {
            Placement(workspaceID: id, tabID: $0.tabID, sessionID: $0.sessionID, isOpen: $0.isOpen)
        }, isReadable: true)
    }

    private func markUnreadable(_ id: UUID, contentDigest: String?) {
        snapshot.entries[id] = Entry(
            contentDigest: contentDigest, placements: snapshot.entries[id]?.placements ?? [], isReadable: false
        )
    }

    // MARK: - Shadow comparison

    /// Stashed tabs and workspaces without a window are expected to be absent from every report.
    /// - Parameter isCurrent: False while the index is behind the store. A workspace it lacks may
    ///   then only be unread, so its absence proves nothing yet.
    nonisolated static func compare(_ snapshot: Snapshot, windows: [WindowReport], isCurrent: Bool = true) -> Comparison {
        var result = Comparison()
        result.unknownWorkspaceIDs = Set(snapshot.entries.filter { !$0.value.isReadable }.keys)
        for window in windows {
            let indexed = snapshot.entries[window.workspaceID]
            if indexed == nil, !snapshot.isCatalogComplete { result.unknownWorkspaceIDs.insert(window.workspaceID) }
            guard !result.unknownWorkspaceIDs.contains(window.workspaceID) else { continue }
            func record(_ kind: Difference.Kind, _ placement: Placement? = nil) {
                guard window.isSettled else {
                    result.unsettledWindowIDs.insert(window.windowID)
                    return
                }
                result.differences.insert(.init(
                    kind: kind, windowID: window.windowID, workspaceID: window.workspaceID, placement: placement
                ))
            }
            guard let indexed else {
                if isCurrent { record(.workspaceNotIndexed) } else { result.unsettledWindowIDs.insert(window.windowID) }
                continue
            }
            // Counted, not collected into sets, so a duplicate on only one side still differs.
            var balance: [Placement: Int] = [:]
            for placement in window.placements {
                balance[placement, default: 0] += 1
            }
            for placement in indexed.placements where placement.isOpen {
                balance[placement, default: 0] -= 1
            }
            for (placement, count) in balance where count != 0 {
                record(count > 0 ? .missingFromIndex : .missingFromWindow, placement)
            }
        }
        let viewers = Dictionary(grouping: windows, by: \.workspaceID).mapValues(\.count)
        var openCounts: [UUID: Int] = [:]
        for placement in snapshot.entries.values.filter(\.isReadable).flatMap(\.placements) where placement.isOpen {
            openCounts[placement.sessionID, default: 0] += viewers[placement.workspaceID, default: 1]
        }
        result.duplicateOpenCounts = openCounts.filter { $0.value > 1 }
        return result
    }

    /// Bursts of changes share one pass of at most one sample per interval.
    func scheduleComparison() {
        remainingSamples = 3
        guard comparison == nil, windowReports != nil else { return }
        unconfirmed = []
        comparison = Task { [weak self, sampleInterval] in
            while await (try? Task.sleep(for: sampleInterval)) != nil {
                guard await self?.takeSample() == true else { return }
            }
        }
    }

    private func takeSample() async -> Bool {
        remainingSamples -= 1
        let samplesLeft = remainingSamples
        let (indexed, indexedSequence) = (snapshot, sequence)
        if let store, let reports = windowReports?(indexed) {
            // Asked after the windows were read: if nothing newer exists even now, the index had
            // already seen everything those windows could show.
            let isCurrent = await store.latestPublicationSequence() == indexedSequence
            guard !Task.isCancelled else { return false }
            let result = Self.compare(indexed, windows: reports, isCurrent: isCurrent)
            let needsAnotherSample = record(result)
            // A comparison requested during the wait is about a change this sample did not see.
            if remainingSamples > samplesLeft { return true }
            // A mismatch first seen by the last sample still gets one more to confirm it.
            if needsAnotherSample, remainingSamples > 0 || (remainingSamples == 0 && !unconfirmed.isEmpty) { return true }
            // An absent mismatch only counts as evidence when the windows were actually compared.
            let counts = [
                reports.count, result.unsettledWindowIDs.count, result.unknownWorkspaceIDs.count, result.differences.count
            ]
            if counts != loggedCounts {
                loggedCounts = counts
                placementLog.info("""
                placements compared windows=\(counts[0], privacy: .public) \
                unsettled=\(counts[1], privacy: .public) \
                unknown_workspaces=\(counts[2], privacy: .public) \
                mismatches=\(counts[3], privacy: .public)
                """)
            }
        }
        comparison = nil
        return false
    }

    /// Reports each difference once, and only after two consecutive samples agree: windows and the
    /// index consume the same store events independently. Returns whether another sample is needed.
    func record(_ comparison: Comparison) -> Bool {
        let candidates = comparison.differences.subtracting(reported)
        let confirmed = candidates.intersection(unconfirmed)
        unconfirmed = candidates.subtracting(confirmed)
        let admitted = Set(confirmed.prefix(max(0, Self.reportLimit - reported.count)))
        if !admitted.isEmpty {
            reported.formUnion(admitted)
            report(admitted, comparison)
        }
        return !unconfirmed.isEmpty || !comparison.unsettledWindowIDs.isEmpty
    }

    nonisolated static func log(_ differences: Set<Difference>, in comparison: Comparison) {
        for difference in differences {
            placementLog.warning("""
            placement mismatch kind=\(difference.kind.rawValue, privacy: .public) \
            window=\(difference.windowID, privacy: .public) \
            workspace=\(difference.workspaceID.uuidString, privacy: .private(mask: .hash)) \
            tab=\(difference.placement?.tabID.uuidString ?? "none", privacy: .private(mask: .hash)) \
            session=\(difference.placement?.sessionID.uuidString ?? "none", privacy: .private(mask: .hash)) \
            unknown_workspaces=\(comparison.unknownWorkspaceIDs.count, privacy: .public) \
            duplicate_sessions=\(comparison.duplicateOpenCounts.count, privacy: .public)
            """)
        }
    }
}
