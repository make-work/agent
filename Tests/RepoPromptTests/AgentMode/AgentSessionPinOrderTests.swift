import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class AgentSessionPinOrderTests: XCTestCase {
    func testExplicitPinRanksPrecedeAlphabeticalPins() {
        let now = Date(timeIntervalSince1970: 1000)
        let legacyNew = tab("Build 10", modified: now, pinned: true)
        let legacyOld = tab("build 2", modified: now.addingTimeInterval(-100), pinned: true)
        let manualSecond = tab("Alpha", modified: now.addingTimeInterval(-200), pinned: true, order: 1)
        let manualFirst = tab("Zulu", modified: now.addingTimeInterval(-300), pinned: true, order: 0)
        let unpinned = tab("Unpinned", modified: now.addingTimeInterval(100), pinned: false)
        let tabs = [legacyNew, legacyOld, manualSecond, manualFirst, unpinned]
        let rows = AgentModeSidebarSessionBuilder(
            allTabs: tabs,
            rowTabs: tabs,
            sessions: [:],
            authoritativeSessionIDByTabID: Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.activeAgentSessionID!) }),
            sessionIndex: [:],
            sessionListSortDates: [:],
            restoreBaseline: nil,
            mcpControlledTabIDs: []
        ).build()

        XCTAssertEqual(rows.map(\.title), [
            "Zulu", "Alpha", "build 2", "Build 10", "Unpinned"
        ])
    }

    func testPinOrderRoundTripsAndLegacyTabDecodesWithoutOrder() throws {
        let original = tab("Pinned", modified: Date(timeIntervalSince1970: 100), pinned: true, order: 3)
        let encoded = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(ComposeTabState.self, from: encoded).pinnedOrder, 3)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "pinnedOrder")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertNil(try JSONDecoder().decode(ComposeTabState.self, from: legacyData).pinnedOrder)

        legacy["pinnedOrder"] = "future-format"
        let malformedData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertNil(try JSONDecoder().decode(ComposeTabState.self, from: malformedData).pinnedOrder)
    }

    private func tab(
        _ name: String,
        modified: Date,
        pinned: Bool,
        order: Int? = nil
    ) -> ComposeTabState {
        ComposeTabState(
            name: name,
            lastModified: modified,
            isPinned: pinned,
            pinnedOrder: order,
            activeAgentSessionID: UUID()
        )
    }
}

/// W1 characterized the pre-change frozen-map policy through these fixtures and real consumers: the
/// owner install jumped to raw persisted-array order (stage rows 2,3,4,1 → 1,2,3,4), batches relabelled
/// headings under the frozen order (stages 3, 4a, 6), index completion released before selected
/// hydration (1,3,4,2) and the final projection moved again (1,2,3,4); one uncovered bound row disabled
/// freezing entirely. The expectations below are the deliberately updated baseline contract (§5.4).
@MainActor
final class AgentSidebarRestoreCharacterizationTests: XCTestCase {
    private typealias Row = AgentModeViewModel.SidebarSession

    // D = 2026-09-29 12:00:00 UTC. All dates below are minutes relative to D.
    private let day = Date(timeIntervalSince1970: 1_790_683_200)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        value.locale = Locale(identifier: "en_US_POSIX")
        return value
    }

    private var owner: AgentModeViewModel.SessionIndexOwner {
        AgentModeViewModel.SessionIndexOwner(workspaceID: id(900), activationEpoch: 1)
    }

    func testSevenRestoreStagesKeepBaselinePositionsAndHeadingsUntilRelease() async {
        let tabs = baseTabs()
        let baseline = makeBaseline(tabs)
        let selected = entry(2, interaction: -7200)
        let parent = entry(1, interaction: 0)
        // T3 remains index-less throughout this base scenario.
        let full = [parent, selected]
        let stableGroups = "2:today:2;3:yesterday:3;4:previous:4;1:previous:1"
        let stableSections = "2:today:2;3:yesterday:3;4:previous:4,1"
        // Before owner installation the owner-validated inputs are empty (unchanged settled policy).
        assertProjection(
            "1 pre-owner",
            build(tabs),
            rows: "2/102/-/0/0/-/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        // The metadata-only baseline reproduces the pre-owner order: no raw-array jump at install.
        assertProjection(
            "2 installed owner empty index",
            build(tabs, baseline: baseline),
            rows: "2/102/-/0/0/-/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        // Non-positional metadata keeps arriving; placement and headings do not move.
        assertProjection(
            "3 prioritized selected T2",
            build(tabs, entries: [selected], baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        assertProjection(
            "4a first full batch parent",
            build(tabs, entries: [selected, parent], baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/0/0/-",
            groups: stableGroups,
            sections: stableSections
        )
        assertProjection(
            "4b subsequent full batch duplicate metadata",
            build(tabs, entries: full, baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/0/0/-",
            groups: stableGroups,
            sections: stableSections
        )
        let live = await hydratedSelectedSessionSnapshot()
        assertProjection(
            "6 selected hydration before index complete",
            build(tabs, entries: [selected], sessionSnapshots: [id(2): live], baseline: baseline),
            rows: "2/102/-/0/-1440/-1440/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: stableGroups,
            sections: stableSections
        )
        // One release: both completion orders consume the same final authoritative inputs.
        assertProjection(
            "7 final newer selected transcript",
            build(tabs, entries: full, sessionSnapshots: [id(2): live]),
            rows: "1/101/-/0/0/0/-;2/102/-/0/-1440/-1440/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-",
            groups: "1:today:1;2:yesterday:2;3:yesterday:3;4:previous:4",
            sections: "1:today:1;2:yesterday:2,3;4:previous:4"
        )
    }

    func testCapturedBucketsSurviveMidnightAndCalendarChangeDuringOneRestore() {
        let tabs = baseTabs()
        let rows = build(tabs, entries: [entry(1, interaction: 0)], baseline: makeBaseline(tabs))
        var shifted = calendar
        shifted.timeZone = TimeZone(secondsFromGMT: -6 * 3600)!
        for (now, calendar) in [(day.addingTimeInterval(86400), calendar), (day, shifted)] {
            let sections = AgentSidebarDateSectionBuilder.activeSections(for: rows, now: now, calendar: calendar)
            XCTAssertEqual(
                sections.map { "\(label($0.groups.first?.id)):\($0.bucket)" }.joined(separator: ";"),
                "2:today;3:yesterday;4:previous"
            )
        }
    }

    func testUncoveredRowFollowsCoveredPeersWithoutDisablingStability() {
        let tabs = baseTabs()
        // T3 is missing from the baseline; previously one missing bound row disabled freezing globally.
        let baseline = makeBaseline(tabs.filter { $0.id != id(3) })
        assertProjection(
            "missing T3 coverage",
            build(tabs, entries: [entry(2, interaction: -7200), entry(3, interaction: 0)], baseline: baseline),
            rows: "2/102/-/0/-7200/-7200/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-;3/103/-/0/0/0/-",
            groups: "2:today:2;4:previous:4;1:previous:1;3:yesterday:3",
            sections: "2:today:2;4:previous:4,1;3:yesterday:3"
        )
        // Admission appends without renumbering; a reappearing row keeps its reservation.
        var admitted = baseline
        XCTAssertTrue(admitted.admit([tab(3, modified: -1440), tab(2, modified: 0)]))
        XCTAssertFalse(admitted.admit([tab(3, modified: 0)]))
        XCTAssertEqual(admitted.entries[id(3)]?.ordinal, 3)
        XCTAssertEqual(admitted.entries[id(2)]?.ordinal, baseline.entries[id(2)]?.ordinal)
    }

    func testStashedTabRetainsCoverageWhenItBecomesActive() {
        let tabs = baseTabs()
        let stashed = StashedTab(id: id(500), tab: tab(5, modified: 0), stashedAt: date(-60))
        let all = tabs + [stashed.tab]
        let baseline = makeBaseline(all)
        assertProjection(
            "stashed not active",
            build(all, visible: tabs, baseline: baseline),
            rows: "2/102/-/0/0/-/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: "2:today:2;3:yesterday:3;4:previous:4;1:previous:1",
            sections: "2:today:2;3:yesterday:3;4:previous:4,1"
        )
        assertProjection(
            "stashed becomes active",
            build(all, entries: [entry(5, interaction: -7200)], baseline: baseline),
            rows: "2/102/-/0/0/-/-;5/105/-/0/-7200/-7200/-;3/103/-/0/-1440/-/-;4/-/-/0/-2880/-/-;1/101/-/0/-4320/-/-",
            groups: "2:today:2;5:today:5;3:yesterday:3;4:previous:4;1:previous:1",
            sections: "2:today:2,5;3:yesterday:3;4:previous:4,1"
        )
    }

    func testManualAndAlphabeticalPinsIgnoreActivityAndRestoreOrdinals() {
        let tabs = [
            tab(5, modified: -4320, pinned: true, order: 1),
            tab(6, modified: -7200, pinned: true, order: 0),
            tab(7, modified: -60, pinned: true),
            tab(8, modified: -1440, pinned: true),
            tab(9, modified: 0)
        ]
        let baseline = makeBaseline(tabs)
        let entries = [entry(7, interaction: -60), entry(8, interaction: 0)]
        for state in [baseline, nil] {
            assertProjection(
                state == nil ? "settled pins" : "restoring pins",
                build(tabs, entries: entries, baseline: state),
                rows: "6/106/-/0/-7200/-/-;5/105/-/0/-4320/-/-;7/107/-/0/-60/-60/-;8/108/-/0/0/0/-;9/109/-/0/0/-/-",
                groups: "6:pinned:6;5:pinned:5;7:pinned:7;8:pinned:8;9:today:9",
                sections: "6:pinned:6,5,7,8;9:today:9"
            )
        }
        var newPin = tab(10, modified: -7200, pinned: true)
        newPin.name = "Notes"
        let expanded = tabs + [newPin]
        XCTAssertEqual(
            build(expanded, baseline: baseline).map { label($0.id) },
            ["6", "5", "7", "8", "10", "9"], "Both blank tabs display New Chat before Notes"
        )
        XCTAssertEqual(
            build(expanded, entries: entries, baseline: baseline).map { label($0.id) },
            ["6", "5", "10", "7", "8", "9"], "Notes precedes the restored titles T7 and T8"
        )
    }

    func testPinnedRootsShareOneAlphabeticalSectionAboveDatedThreads() {
        var tabs = [
            tab(1, modified: 0, pinned: true), tab(2, modified: -4320, pinned: true),
            tab(3, modified: -60, pinned: true), tab(4, modified: -1440, pinned: true),
            tab(5, modified: 0, pinned: true), tab(6, modified: -10),
            tab(7, modified: -30), tab(8, modified: -4320), tab(9, modified: -2880, pinned: true)
        ]
        let names = ["Willow", "Harbor", "Violet", "river", "Apple", "Child", "Today row", "Old row", "Berry"]
        for index in tabs.indices {
            tabs[index].name = names[index]
        }
        let children = [
            entry(5, interaction: 0, parent: 101), entry(6, interaction: -10, parent: 102),
            entry(9, interaction: -2880, parent: 108)
        ]
        let rows = build(tabs, entries: children)
        let rendered = AgentSidebarDateSectionBuilder.renderedActiveRowsWithGroups(
            for: rows, collapsedGroups: [], now: day, calendar: calendar
        )
        XCTAssertEqual(rendered.filter(\.showsHeader).map(\.headerTitle), ["Pinned", "Today", "Previous"])
        XCTAssertEqual(rendered.map(\.session.title), [
            "Harbor", "Child", "river", "Violet", "Willow", "Apple", "Today row", "Old row", "Berry"
        ])
        XCTAssertEqual(rendered.map(\.session.depth), [0, 1, 0, 0, 0, 1, 0, 0, 1])
    }

    func testParentChildArrivalPermutationsStayFlatUntilReleaseThenThread() {
        let tabs = [tab(1, modified: -4320), tab(3, modified: -1440)]
        let parent = entry(1, interaction: -4320)
        let child = entry(3, interaction: -1440, parent: 101)
        let baseline = makeBaseline(tabs)
        for entries in [[parent], [child], [parent, child], [child, parent]] {
            let rows = build(tabs, entries: entries, baseline: baseline)
            XCTAssertEqual(rows.map { label($0.id) }, ["3", "1"])
            XCTAssertEqual(rows.map(\.depth), [0, 0], "flat restore layout retains parent metadata only")
        }
        XCTAssertEqual(build(tabs, entries: [child], baseline: baseline).first?.parentSessionID, id(101))
        for entries in [[parent, child], [child, parent]] {
            assertProjection(
                "both metadata settled",
                build(tabs, entries: entries),
                rows: "1/101/-/0/-4320/-4320/-;3/103/101/1/-1440/-1440/-",
                groups: "1:yesterday:1,3",
                sections: "1:yesterday:1,3"
            )
        }
        let malformed = [tab(5, modified: 0), tab(6, modified: -1440), tab(7, modified: -2880)]
        let entries = [entry(5, interaction: 0, parent: 999), entry(6, interaction: -1440, parent: 107), entry(7, interaction: -2880, parent: 106)]
        assertProjection(
            "missing parent and cycle settled",
            build(malformed, entries: entries),
            rows: "5/105/999/0/0/0/-;6/106/107/0/-1440/-1440/-;7/107/106/0/-2880/-2880/-",
            groups: "5:today:5;6:yesterday:6;7:previous:7",
            sections: "5:today:5;6:yesterday:6;7:previous:7"
        )
        assertProjection(
            "cycle under baseline stays flat",
            build(malformed, entries: entries, baseline: makeBaseline(malformed)),
            rows: "5/105/999/0/0/0/-;6/106/107/0/-1440/-1440/-;7/107/106/0/-2880/-2880/-",
            groups: "5:today:5;6:yesterday:6;7:previous:7",
            sections: "5:today:5;6:yesterday:6;7:previous:7"
        )
    }

    func testCollapsePreferenceUsesRealFilteredRowsAndPreservesThreadDate() {
        let viewModel = makeViewModel()
        let tabs = [tab(1, modified: -4320), tab(3, modified: -1440)]
        let entries = [entry(1, interaction: -4320), entry(3, interaction: -1440, parent: 101)]
        let workspace = WorkspaceModel(id: id(900), dateModified: day, name: "W1", repoPaths: [], lastUsed: day, composeTabs: tabs)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }), owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let key = AgentSidebarThreadKey.session(id(101))
        viewModel.ui.sessionSidebar.setThreadCollapsed(true, for: key)
        let collapsed = viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: "")
        assertProjection(
            "collapsed filtered consumer",
            collapsed,
            rows: "1/101/-/0/-4320/-4320/-1440",
            groups: "1:yesterday:1",
            sections: "1:yesterday:1"
        )
        XCTAssertEqual(collapsed.map(\.hiddenThreadDescendantCount), [1])
        XCTAssertEqual(collapsed.map(\.isThreadCollapsed), [true])
        assertProjection(
            "selected descendant prevents collapse",
            viewModel.filteredSidebarSessions(for: tabs, currentTabID: id(3), searchText: ""),
            rows: "1/101/-/0/-4320/-4320/-1440;3/103/101/1/-1440/-1440/-1440",
            groups: "1:yesterday:1,3",
            sections: "1:yesterday:1,3"
        )
        viewModel.ui.sessionSidebar.setThreadCollapsed(false, for: key)
        assertProjection(
            "explicit expansion",
            viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: ""),
            rows: "1/101/-/0/-4320/-4320/-1440;3/103/101/1/-1440/-1440/-1440",
            groups: "1:yesterday:1,3",
            sections: "1:yesterday:1,3"
        )
    }

    func testFirstProjectionAppliesEffectiveDefaultCollapseBeforeSeedingTask() {
        let viewModel = makeViewModel()
        // T1 → T3 → T5: T3 is a nested thread parent, eligible for default collapse.
        let tabs = [tab(1, modified: -4320), tab(3, modified: -1440), tab(5, modified: -60)]
        let entries = [entry(1, interaction: -4320), entry(3, interaction: -1440, parent: 101), entry(5, interaction: -60, parent: 103)]
        let workspace = WorkspaceModel(id: id(900), dateModified: day, name: "W1", repoPaths: [], lastUsed: day, composeTabs: tabs)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot(Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }), owner: owner, latestOwner: owner, activeWorkspace: workspace)
        let defaultKeys = viewModel.defaultCollapsedSidebarThreadKeys(for: tabs, searchText: "")
        XCTAssertEqual(defaultKeys, [.session(id(103))])
        let firstFrame = viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: "")
        XCTAssertEqual(firstFrame.map { label($0.id) }, ["1", "3"], "no expanded frame before the seeding task")
        XCTAssertEqual(firstFrame.map(\.isThreadCollapsed), [false, true])
        // The view's later seeding task only records the handled set; rows cannot move.
        viewModel.ui.sessionSidebar.seedDefaultCollapsedThreads(eligibleKeys: defaultKeys)
        XCTAssertEqual(viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: ""), firstFrame)
        viewModel.ui.sessionSidebar.setThreadCollapsed(false, for: .session(id(103)))
        XCTAssertEqual(
            viewModel.filteredSidebarSessions(for: tabs, currentTabID: nil, searchText: "").map { label($0.id) },
            ["1", "3", "5"],
            "explicit expansion remains respected"
        )
    }

    /// Serializers only: no sorting, date-bucket, threading, or collapse policy.
    /// Section UUIDs encode bucket/ordinal; snapshots label the first rendered thread group instead.
    private func assertProjection(
        _ stage: String,
        _ rows: [Row],
        rows expectedRows: String,
        groups expectedGroups: String,
        sections expectedSections: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let rowText = rows.map { row in
            [label(row.id), label(row.sessionID), label(row.parentSessionID), String(row.depth), minutes(row.activityDate), minutes(row.lastUserMessageAt), minutes(row.threadActivityDate)].joined(separator: "/")
        }.joined(separator: ";")
        let groups = AgentSidebarDateSectionBuilder.activeGroups(for: rows, now: day, calendar: calendar)
        let groupText = groups.map { "\(label($0.id)):\($0.bucket):\($0.rows.map { label($0.id) }.joined(separator: ","))" }.joined(separator: ";")
        let sections = AgentSidebarDateSectionBuilder.activeSections(for: rows, now: day, calendar: calendar)
        let sectionText = sections.map { "\(label($0.groups.first?.id)):\($0.bucket):\($0.groups.flatMap(\.rows).map { label($0.id) }.joined(separator: ","))" }.joined(separator: ";")
        print("SIDEBAR_RESTORE_STAGE | \(stage) | \(rowText) | \(groupText) | \(sectionText)")
        XCTAssertEqual(rowText, expectedRows, stage, file: file, line: line)
        XCTAssertEqual(groupText, expectedGroups, stage, file: file, line: line)
        XCTAssertEqual(sectionText, expectedSections, stage, file: file, line: line)
    }

    private func build(
        _ allTabs: [ComposeTabState],
        visible: [ComposeTabState]? = nil,
        entries: [AgentSessionIndexEntry] = [],
        sessionSnapshots: [UUID: AgentSidebarLiveSessionSnapshot] = [:],
        baseline: AgentSidebarRestoreBaseline? = nil
    ) -> [Row] {
        AgentModeSidebarSessionBuilder(
            allTabs: allTabs,
            rowTabs: visible ?? allTabs,
            sessionSnapshots: sessionSnapshots,
            authoritativeSessionIDByTabID: Dictionary(uniqueKeysWithValues: allTabs.compactMap { tab in tab.activeAgentSessionID.map { (tab.id, $0) } }),
            sessionIndex: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
            sessionListSortDates: [:],
            restoreBaseline: baseline,
            mcpControlledTabIDs: []
        ).build()
    }

    /// Production capture seam: metadata-only order and buckets at D.
    private func makeBaseline(_ persistedTabs: [ComposeTabState]) -> AgentSidebarRestoreBaseline {
        AgentModeSidebarSessionBuilder.makeRestoreBaseline(for: persistedTabs, owner: owner, now: day, calendar: calendar)
    }

    private func baseTabs() -> [ComposeTabState] {
        [tab(1, modified: -4320), tab(2, modified: 0), tab(3, modified: -1440), tab(4, modified: -2880, bound: false)]
    }

    private func tab(_ number: Int, modified: Int, bound: Bool = true, pinned: Bool = false, order: Int? = nil) -> ComposeTabState {
        ComposeTabState(id: id(number), name: "T\(number)", lastModified: date(modified), isPinned: pinned, pinnedOrder: order, activeAgentSessionID: bound ? id(100 + number) : nil)
    }

    private func entry(_ number: Int, interaction: Int, parent: Int? = nil) -> AgentSessionIndexEntry {
        AgentSessionIndexEntry(
            id: id(100 + number), tabID: id(number), name: "T\(number)",
            lastUserMessageAt: date(interaction), savedAt: date(interaction), lastRunStateRaw: nil,
            itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            autoEditEnabled: false, parentSessionID: parent.map(id), hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
    }

    private func hydratedSelectedSessionSnapshot() async -> AgentSidebarLiveSessionSnapshot {
        let tabID = id(2)
        let sessionID = id(102)
        let itemID = id(1000)
        let activityDate = date(-1440)
        let staleLastUserMessageAt = date(-7200)
        return await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: tabID)
            session.installPersistentSessionBinding(AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: sessionID))
            session.hasLoadedPersistedState = true
            session.lastActivityAt = activityDate
            // Deliberately leave the cached last-user date stale: the actual source
            // item interaction, not a fixture-computed sort date, must win.
            session.lastUserMessageAt = staleLastUserMessageAt
            session.items = [AgentChatItem(id: itemID, timestamp: activityDate, kind: .user, text: "Selected restored interaction")]
            return session.w25SidebarLiveSessionSnapshot()
        }
    }

    private func makeViewModel() -> AgentModeViewModel {
        AgentModeViewModel(
            testWindowID: -1112,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("W1 must not start a provider") },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
    }

    private func date(_ minutes: Int) -> Date {
        day.addingTimeInterval(Double(minutes) * 60)
    }

    private func minutes(_ date: Date?) -> String {
        date.map { String(Int($0.timeIntervalSince(day) / 60)) } ?? "-"
    }

    private func label(_ id: UUID?) -> String {
        id.map { String(Int($0.uuidString.suffix(12))!) } ?? "-"
    }

    private func id(_ number: Int) -> UUID {
        UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", number))")!
    }
}

private actor PinRaceGate {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func pauseOnce() async {
        if opened { return }
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                openWaiters.append(continuation)
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            if entered {
                continuation.resume()
            } else {
                enteredWaiters.append(continuation)
            }
        }
    }

    func open() {
        opened = true
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

@AgentSessionActor
final class AgentSessionPinDuringInitTests: XCTestCase {
    private struct Harness {
        let host: AgentSessionRuntimeHost
        let session: AgentTabSession
        let links: AgentSessionLinkExecutionRuntime
        let provider: AgentSessionLinkCapturingACPProvider
        let authority: DomainWorkspaceAuthorityClient
        let workspaceID: UUID
        let tabID: UUID
        let fileURL: URL
        let files: WorkspaceFileContextStore
        let domain: MCPDomainRuntime
        let settingsLease: APISettingsRuntimeLease
        let activations: AgentWorkspaceSessionIndexStore
    }

    func testPinDuringFreshCreationPreservesPinAndCompletesBinding() async throws {
        let gate = PinRaceGate()
        let harness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await gate.pauseOnce()
                }
            }
        )
        let submission = try claimFreshSubmission(in: harness)
        defer { _ = harness.host.scope.submissions.release(submission) }

        let pending = Task {
            try await harness.host.prepareFreshCreation(submission: submission)
        }
        await gate.waitUntilEntered()
        let createdSessionID = try XCTUnwrap(harness.session.activeAgentSessionID)

        // Simulate PromptViewModel.setComposeTabsPinned -> workspace save landing while
        // prepareFreshCreation is between canonical snapshot capture and carrier write.
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
            workspace.composeTabs[index].isPinned = true
            workspace.composeTabs[index].pinnedOrder = 0
            workspace.composeTabs[index].lastModified = Date().addingTimeInterval(5)
            workspace.dateModified = Date().addingTimeInterval(5)
        }

        await gate.open()

        let prepared = try await pending.value
        XCTAssertTrue(prepared.command.isCurrent)
        XCTAssertEqual(prepared.command.writer.identity.sessionID, createdSessionID)
        XCTAssertTrue(prepared.stopFence.permitsStart(of: harness.session))
        XCTAssertTrue(harness.session.permitsBoundOperationAndSave)

        let latestSnapshot = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let snapshot = try XCTUnwrap(latestSnapshot)
        let persistedWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        let persistedTab = try XCTUnwrap(persistedWorkspace.composeTabs.first(where: { $0.id == harness.tabID }))
        XCTAssertEqual(persistedTab.activeAgentSessionID, createdSessionID)
        XCTAssertTrue(persistedTab.isPinned, "Fresh creation rebase must preserve the concurrent pin state")
        XCTAssertEqual(persistedTab.pinnedOrder, 0)
    }

    func testPinDuringRunStartDoesNotAbortFirstMessage() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try harness.host.scope.admit(session: harness.session)
        let resources = try await harness.host.captureStartupResources(for: command)
        let gate = PinRaceGate()
        var validationCalls = 0
        resources.test_beforeValidation = {
            validationCalls += 1
            if validationCalls == 1 {
                await gate.pauseOnce()
            }
        }
        let environment = try harness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let runTask = Task {
            _ = await harness.host.scope.startup.start(
                session: harness.session,
                initialMessage: "First message while pinning",
                startOutcome: outcome,
                claudeCoordinator: harness.host.claudeCoordinator,
                links: harness.links,
                environment: environment
            )
        }
        await gate.waitUntilEntered()

        let captured = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let canonical = try XCTUnwrap(captured)
        var overlay = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
        let overlayTab = try XCTUnwrap(overlay.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
        overlay.composeTabs[overlayTab].promptText = "Transient read overlay prompt"
        let overlayDocument = try DomainWorkspaceDocument.decode(
            documentBytes: JSONEncoder().encode(overlay), fileURL: canonical.document.fileURL
        )
        let registration = await harness.authority.store.registerReadDocument(overlayDocument)
        XCTAssertGreaterThan(registration.executionRevision, canonical.executionRevision)

        // Pin the initializing tab while RunStart awaits validation after a transient read registration.
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
            workspace.composeTabs[index].isPinned = true
            workspace.composeTabs[index].pinnedOrder = 0
            workspace.composeTabs[index].sidebarGroup = "Active"
            workspace.composeTabs[index].sidebarGroupOrder = 0
            workspace.dateModified = Date().addingTimeInterval(5)
        }

        let pinned = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        XCTAssertEqual(pinned?.executionRevision, canonical.executionRevision)
        let routed = await harness.authority.store.workspaceSnapshot(harness.workspaceID)
        XCTAssertGreaterThanOrEqual(routed?.executionRevision ?? 0, registration.executionRevision)

        await gate.open()
        await runTask.value
        XCTAssertTrue(outcome.outcome.didStart, "Pinning during run start must not cancel or abort the first message")
        try await routeScriptedHostProvider(harness.session)
        await harness.session.agentTask?.value

        XCTAssertEqual(harness.provider.promptedMessages.count, 1)
        XCTAssertTrue(harness.provider.promptedMessages.first?.userMessage.contains("First message while pinning") == true)
    }

    func testPromptEditAfterTheAttemptBeginsSaysWhyTheRunEnded() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try harness.host.scope.admit(session: harness.session)
        let resources = try await harness.host.captureStartupResources(for: command)
        let gate = PinRaceGate()
        resources.test_beforeValidation = {
            if harness.session.activeRunOwnership != nil { await gate.pauseOnce() }
        }
        let environment = try harness.host.makeStartupEnvironment(resources: resources)
        let runTask = Task {
            _ = await harness.host.scope.startup.start(
                session: harness.session,
                initialMessage: "Never sent",
                startOutcome: AgentRunStartOutcomeRecorder(),
                claudeCoordinator: harness.host.claudeCoordinator,
                links: harness.links,
                environment: environment
            )
        }
        await gate.waitUntilEntered()
        try await mutateCanonicalWorkspace(in: harness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == harness.tabID }))
            workspace.composeTabs[index].promptText = "Changed prompt during launch"
        }
        await gate.open()
        await runTask.value
        await harness.session.agentTask?.value

        XCTAssertTrue(harness.provider.promptedMessages.isEmpty)
        XCTAssertEqual(harness.session.runState, .cancelled)
        XCTAssertEqual(
            harness.session.items.filter { $0.kind == .error }.map(\.text), [AgentRunStartEndReason.workspaceChanged.message]
        )
    }

    func testProviderLaunchSharesOnlyTheExactStartupValidation() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try harness.host.scope.admit(session: harness.session)
        let resources = try await harness.host.captureStartupResources(for: command)
        let borrowedSource = try await resources.inputWorkspace(for: harness.session)
        let borrowed = try XCTUnwrap(borrowedSource)
        var startupChecks = 0
        resources.test_beforeValidation = { startupChecks += 1 }
        var independentChecks = 0
        var independentAllowsDispatch = true
        let independent = AgentSessionProviderInputRuntime.WorkspaceSource(
            store: harness.files, lookupSource: nil,
            validation: .captured(isCurrent: { true }, validate: {
                independentChecks += 1
                return independentAllowsDispatch
            })
        )

        let launch = try await resources.captureProviderLaunchInput(for: command, inputSources: [borrowed, borrowed, independent])
        XCTAssertEqual(startupChecks, 1)
        XCTAssertEqual(independentChecks, 1)

        let validated = await launch.validate(for: harness.session)
        XCTAssertTrue(validated)
        XCTAssertEqual(startupChecks, 2)
        XCTAssertEqual(independentChecks, 2)

        independentAllowsDispatch = false
        let rejected = await launch.validate(for: harness.session)
        XCTAssertFalse(rejected)
    }

    func testRealConflictDuringFreshCreationAndRunStartStillFailsClosed() async throws {
        // 1. Fresh creation fails closed when execution-relevant tab content changes concurrently.
        let creationGate = PinRaceGate()
        let creationHarness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await creationGate.pauseOnce()
                }
            }
        )
        let submission = try claimFreshSubmission(in: creationHarness)
        defer { _ = creationHarness.host.scope.submissions.release(submission) }

        let pendingCreation = Task {
            try await creationHarness.host.prepareFreshCreation(submission: submission)
        }
        await creationGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == creationHarness.tabID }))
            workspace.composeTabs[index].promptText = "Conflicting prompt edit"
        }

        await creationGate.open()
        do {
            _ = try await pendingCreation.value
            XCTFail("Real content conflict during fresh creation must still fail closed")
        } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}

        // 2. Run start fails closed when execution-relevant tab content changes concurrently.
        let runHarness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try runHarness.host.scope.admit(session: runHarness.session)
        let resources = try await runHarness.host.captureStartupResources(for: command)
        let runGate = PinRaceGate()
        var validations = 0
        resources.test_beforeValidation = {
            validations += 1
            if validations == 1 {
                await runGate.pauseOnce()
            }
        }
        let environment = try runHarness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let pendingRun = Task {
            _ = await runHarness.host.scope.startup.start(
                session: runHarness.session,
                initialMessage: "Should abort on prompt conflict",
                startOutcome: outcome,
                claudeCoordinator: runHarness.host.claudeCoordinator,
                links: runHarness.links,
                environment: environment
            )
        }
        await runGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == runHarness.tabID }))
            workspace.composeTabs[index].promptText = "Changed prompt during start"
        }

        await runGate.open()
        await pendingRun.value

        XCTAssertFalse(outcome.outcome.didStart)
        XCTAssertTrue(runHarness.provider.promptedMessages.isEmpty)
    }

    func testChangeThenRevertWithoutIntermediateValidationInvalidatesLeaseAndFreshCreation() async throws {
        // 1. Run start lease must stay permanently invalidated across an A -> B -> A' change-then-revert
        //    even when validate() is never called while B is active.
        let runHarness = try await makeHarness(boundCanonicalCarrier: true)
        let command = try runHarness.host.scope.admit(session: runHarness.session)
        let resources = try await runHarness.host.captureStartupResources(for: command)
        let rawOriginalSnapshot = await runHarness.authority.canonicalWorkspaceSnapshot(runHarness.workspaceID)
        let originalSnapshot = try XCTUnwrap(rawOriginalSnapshot)
        let originalWorkspace = try JSONDecoder().decode(
            WorkspaceModel.self,
            from: originalSnapshot.document.documentBytes
        )
        let runGate = PinRaceGate()
        var validations = 0
        resources.test_beforeValidation = {
            validations += 1
            if validations == 1 {
                await runGate.pauseOnce()
            }
        }
        let environment = try runHarness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()

        let pendingRun = Task {
            _ = await runHarness.host.scope.startup.start(
                session: runHarness.session,
                initialMessage: "Should abort after ABA change-then-revert",
                startOutcome: outcome,
                claudeCoordinator: runHarness.host.claudeCoordinator,
                links: runHarness.links,
                environment: environment
            )
        }
        await runGate.waitUntilEntered()

        // Mutate A -> B (execution-relevant prompt change) and immediately revert B -> A'
        // with matching bytes, with zero intermediate validate() calls.
        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == runHarness.tabID }))
            workspace.composeTabs[index].promptText = "Transient real edit"
        }
        try await mutateCanonicalWorkspace(in: runHarness) { workspace in
            workspace = originalWorkspace
        }

        await runGate.open()
        await pendingRun.value

        XCTAssertFalse(outcome.outcome.didStart, "An A -> B -> A' revert must permanently invalidate an in-flight run start")
        XCTAssertTrue(runHarness.provider.promptedMessages.isEmpty)
        let stillValid = await resources.validate()
        XCTAssertFalse(stillValid, "A stale lease cannot become current again through matching bytes")

        // 2. Fresh creation must also fail closed across an A -> B -> A' change-then-revert.
        let creationGate = PinRaceGate()
        let creationHarness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command {
                    await creationGate.pauseOnce()
                }
            }
        )
        let rawCreationOriginalSnapshot = await creationHarness.authority.canonicalWorkspaceSnapshot(creationHarness.workspaceID)
        let creationOriginalSnapshot = try XCTUnwrap(rawCreationOriginalSnapshot)
        let creationOriginalWorkspace = try JSONDecoder().decode(
            WorkspaceModel.self,
            from: creationOriginalSnapshot.document.documentBytes
        )
        let submission = try claimFreshSubmission(in: creationHarness)
        defer { _ = creationHarness.host.scope.submissions.release(submission) }

        let pendingCreation = Task {
            try await creationHarness.host.prepareFreshCreation(submission: submission)
        }
        await creationGate.waitUntilEntered()

        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            let index = try XCTUnwrap(workspace.composeTabs.firstIndex(where: { $0.id == creationHarness.tabID }))
            workspace.composeTabs[index].promptText = "Transient real edit"
        }
        try await mutateCanonicalWorkspace(in: creationHarness) { workspace in
            workspace = creationOriginalWorkspace
        }

        await creationGate.open()
        do {
            _ = try await pendingCreation.value
            XCTFail("Fresh creation must fail closed across an A -> B -> A' change-then-revert")
        } catch AgentHostWorkspaceResources.Failure.contextUnavailable {}
    }

    func testAnotherChatsEditDuringLaunchStillSends() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let didStart = try await start(harness, whileEditing: [
            { workspace, tabID in try Self.editAnotherChat(in: &workspace, besides: tabID) }
        ])
        XCTAssertTrue(didStart, "Another chat's file selection must not end this start")
        try await routeScriptedHostProvider(harness.session)
        await harness.session.agentTask?.value
        XCTAssertEqual(harness.provider.promptedMessages.count, 1)
    }

    func testNamingAndPinningThisChatDoNotLetAnotherChatsEditEndTheStart() async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        let didStart = try await start(harness, whileEditing: [
            { workspace, tabID in
                let index = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id == tabID })
                workspace.composeTabs[index].name = "Named after its first message"
                workspace.composeTabs[index].isPinned = true
                workspace.composeTabs[index].pinnedOrder = 0
                workspace.composeTabs[index].lastModified = Date().addingTimeInterval(5)
            },
            { workspace, tabID in try Self.editAnotherChat(in: &workspace, besides: tabID) }
        ])
        XCTAssertTrue(didStart)
        try await routeScriptedHostProvider(harness.session)
        await harness.session.agentTask?.value
        XCTAssertEqual(harness.provider.promptedMessages.count, 1)
    }

    func testThisChatsOwnEditsDuringLaunchStillRefuseAfterAnotherChatsEdit() async throws {
        typealias Edit = (inout WorkspaceModel, UUID) throws -> Void
        func own(_ change: @escaping (inout ComposeTabState) -> Void) -> Edit {
            { workspace, tabID in
                let index = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id == tabID })
                change(&workspace.composeTabs[index])
            }
        }
        var removed: ComposeTabState?
        let cases: [(String, [Edit])] = [
            ("prompt", [own { $0.promptText = "Changed" }]),
            ("selection", [own { $0.selection = StoredSelection(selectedPaths: ["/project/Own.swift"]) }]),
            ("prompt changed and undone", [
                own { XCTAssertEqual($0.promptText, "Initial prompt", "The undo must restore the real prompt")
                    $0.promptText = "Changed"
                },
                own { $0.promptText = "Initial prompt" }
            ]),
            ("folders", [{ workspace, _ in workspace.repoPaths = ["/project/added"] }]),
            // The chat's record is still at its first revision here, the one a restarted count would repeat.
            ("removed and added back", [
                { workspace, tabID in
                    let index = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id == tabID })
                    removed = workspace.composeTabs.remove(at: index)
                },
                { workspace, _ in try workspace.composeTabs.append(XCTUnwrap(removed)) }
            ])
        ]
        for (name, edits) in cases {
            let harness = try await makeHarness(boundCanonicalCarrier: true)
            let didStart = try await start(harness, whileEditing: [
                { workspace, tabID in try Self.editAnotherChat(in: &workspace, besides: tabID) }
            ] + edits)
            XCTAssertFalse(didStart, name)
            XCTAssertTrue(harness.provider.promptedMessages.isEmpty, name)
        }
    }

    func testAnotherChatsEditDuringFreshCreationStillCompletesBinding() async throws {
        let gate = PinRaceGate()
        let harness = try await makeHarness(
            boundCanonicalCarrier: false,
            commandWillExecute: { envelope in
                if case .replaceWorkingDocument = envelope.command { await gate.pauseOnce() }
            }
        )
        let submission = try claimFreshSubmission(in: harness)
        defer { _ = harness.host.scope.submissions.release(submission) }
        // No draft carrier: a draft is matched on placement alone and would pass without the fix.
        let pending = Task { try await harness.host.prepareFreshCreation(submission: submission, draftCarrier: nil) }
        await gate.waitUntilEntered()
        try await mutateCanonicalWorkspace(in: harness) { try Self.editAnotherChat(in: &$0, besides: harness.tabID) }
        await gate.open()

        let prepared = try await pending.value
        XCTAssertTrue(prepared.command.isCurrent)
        let latest = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(latest).document.documentBytes)
        XCTAssertEqual(
            workspace.composeTabs.first { $0.id != harness.tabID }?.selection.selectedPaths, ["/project/Other.swift"],
            "The new chat's binding must keep the other chat's edit"
        )
    }

    func testDraftPublishedAndRemovedDuringFirstSendIsNotAddedBack() async throws {
        for removedDuringSend in [true, false] {
            let gate = PinRaceGate()
            let harness = try await makeHarness(
                boundCanonicalCarrier: false,
                commandWillExecute: { envelope in
                    if case .replaceWorkingDocument = envelope.command { await gate.pauseOnce() }
                }
            )
            let draft = try await canonicalDraft(in: harness)
            // The send starts from a draft that is not in the workspace. This earlier removal must not refuse it.
            try await mutateCanonicalWorkspace(in: harness) { $0.composeTabs.removeAll { $0.id == draft.id } }
            let submission = try claimFreshSubmission(in: harness)
            defer { _ = harness.host.scope.submissions.release(submission) }
            harness.session.initializeUnboundConversation(isForegroundDraft: true)
            let pending = Task {
                try await harness.host.prepareFreshCreation(submission: submission, draftCarrier: draft)
            }
            await gate.waitUntilEntered()
            if removedDuringSend {
                try await mutateCanonicalWorkspace(in: harness) { $0.composeTabs.append(draft) }
                try await mutateCanonicalWorkspace(in: harness) { $0.composeTabs.removeAll { $0.id == draft.id } }
            } else {
                try await mutateCanonicalWorkspace(in: harness) { try Self.editAnotherChat(in: &$0, besides: draft.id) }
            }
            await gate.open()

            do {
                let prepared = try await pending.value
                XCTAssertFalse(removedDuringSend, "A removed draft must not come back")
                XCTAssertTrue(prepared.command.isCurrent)
            } catch AgentHostWorkspaceResources.Failure.contextUnavailable {
                XCTAssertTrue(removedDuringSend, "Another chat's edit must not refuse an unpublished draft")
                XCTAssertNil(harness.session.activeAgentSessionID)
                XCTAssertTrue(harness.session.isUnsentForegroundComposer, "The draft must stay ready to send")
            }
            let latest = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
            let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(latest).document.documentBytes)
            XCTAssertEqual(workspace.composeTabs.contains { $0.id == draft.id }, !removedDuringSend)
        }
    }

    func testAnotherChatsEditDuringHostSetupKeepsTheFolderLease() async throws {
        try await assertAnotherChatsEditKeepsTheLease { try await $0.retainHostFileResources(rootIDs: []) }
    }

    func testAnotherChatsEditWhileAWindowPreparesItsWorkspaceKeepsTheLease() async throws {
        let fileSystemSettings = await MainActor.run { GlobalSettingsStore.shared.fileSystemSettingsSnapshot() }
        try await assertAnotherChatsEditKeepsTheLease {
            try await $0.prepareVisibleWorkspace(fileSystemSettings: fileSystemSettings)
        }
    }

    private func assertAnotherChatsEditKeepsTheLease(
        _ prepare: (AgentSessionHostWorkspaceActivation) async throws -> AgentHostWorkspaceResources.Lease
    ) async throws {
        let harness = try await makeHarness(boundCanonicalCarrier: true)
        var edits = 0
        let (resources, settingsLease) = try await MainActor.run {
            var resources = AgentHostWorkspaceResources(files: harness.files, contexts: harness.domain.contextStore)
            resources.test_afterRetainRootsBeforeRecheck = {
                do {
                    try await self.mutateCanonicalWorkspace(in: harness) {
                        try Self.editAnotherChat(in: &$0, besides: harness.tabID)
                    }
                    await AgentSessionActor.run {
                        edits += 1
                    }
                } catch { XCTFail("\(error)") }
            }
            let lease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: harness.settingsLease.settings))
            return (resources, lease)
        }
        let activation = try AgentSessionHostWorkspaceActivation(
            windowID: harness.host.routeID + 1,
            authority: DomainWorkspaceAuthorityClient(store: harness.domain.workspaceStore, windowID: harness.host.routeID + 1),
            activations: harness.activations, resources: resources,
            settings: settingsLease
        )
        addTeardownBlock { await activation.release() }

        let lease = try await prepare(activation)
        XCTAssertEqual(edits, 1)
        XCTAssertTrue(lease.rootsAreCurrent)
    }

    // MARK: - Helpers

    private nonisolated static func editAnotherChat(in workspace: inout WorkspaceModel, besides tabID: UUID) throws {
        let index = try XCTUnwrap(workspace.composeTabs.firstIndex { $0.id != tabID })
        workspace.composeTabs[index].selection = StoredSelection(selectedPaths: ["/project/Other.swift"])
    }

    /// Commits each edit separately while the start waits on its first validation.
    private func start(
        _ harness: Harness, whileEditing edits: [(inout WorkspaceModel, UUID) throws -> Void]
    ) async throws -> Bool {
        let command = try harness.host.scope.admit(session: harness.session)
        let resources = try await harness.host.captureStartupResources(for: command)
        let gate = PinRaceGate()
        resources.test_beforeValidation = { await gate.pauseOnce() }
        let environment = try harness.host.makeStartupEnvironment(resources: resources)
        let outcome = AgentRunStartOutcomeRecorder()
        let runTask = Task {
            _ = await harness.host.scope.startup.start(
                session: harness.session,
                initialMessage: "First message",
                startOutcome: outcome,
                claudeCoordinator: harness.host.claudeCoordinator,
                links: harness.links,
                environment: environment
            )
        }
        await gate.waitUntilEntered()
        for edit in edits {
            try await mutateCanonicalWorkspace(in: harness) { try edit(&$0, harness.tabID) }
        }
        await gate.open()
        await runTask.value
        return outcome.outcome.didStart
    }

    private func routeScriptedHostProvider(_ session: AgentTabSession) async throws {
        let runID = try XCTUnwrap(session.runID)
        let controller = try XCTUnwrap(session.acpController)
        let controllerHost = await controller.hostForRoutingHandoff(expectedRunID: runID)
        let appHost = try XCTUnwrap(controllerHost as? ACPAgentSessionAppHost)
        var captured: MCPRunRoutingCleanupReceipt?
        try await AsyncTestWait.waitUntil("original ACP controller routing receipt") {
            captured = appHost.test_originatingRoutingCleanupReceipt()
            return captured != nil
        }
        let receipt = try XCTUnwrap(captured)
        XCTAssertEqual(receipt.runID, runID)
        XCTAssertFalse(receipt.isConsumed)
        let generation = try XCTUnwrap(receipt.routingWaitGeneration)
        await MCPRoutingWaiter.notifyRouted(runID: runID, generation: generation)
    }

    private func claimFreshSubmission(in harness: Harness) throws -> AgentSessionComposerSubmitClaim {
        let session = harness.session
        session.installPersistentSessionBinding(nil)
        if let runID = session.runID {
            session.clearRunID(ifCurrent: runID)
        }
        let target = AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .createAgentSessionFromSourceTab,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: nil,
            expectedPersistentBindingIdentity: nil,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: .idle,
            expectedRunID: nil,
            expectedRunAttemptID: nil,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: .local
        )
        guard case let .claimed(submission) = harness.host.scope.submissions.claim(
            .init(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: "first message"),
            publishesPresentation: false
        ) else {
            throw NSError(domain: "AgentSessionPinDuringInitTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Expected local fresh-creation claim"
            ])
        }
        return submission
    }

    private func canonicalDraft(in harness: Harness) async throws -> ComposeTabState {
        let snapshot = await harness.authority.canonicalWorkspaceSnapshot(harness.workspaceID)
        let workspace = try JSONDecoder().decode(WorkspaceModel.self, from: XCTUnwrap(snapshot).document.documentBytes)
        return try XCTUnwrap(workspace.composeTabs.first { $0.id == harness.tabID })
    }

    private func mutateCanonicalWorkspace(
        in harness: Harness,
        mutate: (inout WorkspaceModel) throws -> Void
    ) async throws {
        // Use an independent authority client so we don't trigger the host client's test gate.
        let writer = DomainWorkspaceAuthorityClient(store: harness.domain.workspaceStore, windowID: harness.host.routeID + 1)
        let current = await writer.canonicalWorkspaceSnapshot(harness.workspaceID)
        let snapshot = try XCTUnwrap(current)
        var workspace = try JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes)
        try mutate(&workspace)
        let result = try await writer.replaceWorkingFailClosed(
            workspace,
            fileURL: snapshot.document.fileURL,
            expectedWorkspaceRevision: snapshot.revisions.workingRevision
        )
        XCTAssertTrue(
            result.disposition == .applied || result.disposition == .unchanged || result.disposition == .deduplicated,
            "Expected concurrent workspace mutation to apply, got \(result.disposition) (\(String(describing: result.errorCode)))"
        )
    }

    private func makeHarness(
        boundCanonicalCarrier: Bool,
        commandWillExecute: (@Sendable (DomainWorkspaceCommandEnvelope) async -> Void)? = nil
    ) async throws -> Harness {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PinDuringInit-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let domain = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "pin-init-\(UUID())",
            storageDirectory: directory,
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await domain.start()
        addTeardownBlock {
            _ = await domain.shutdown()
            try? FileManager.default.removeItem(at: directory)
        }

        let script = try AgentSessionLinkACPServerScript.write(to: directory)
        let provider = AgentSessionLinkCapturingACPProvider(
            providerID: .openCode,
            commandPath: script.path,
            environment: [:]
        )
        let routeIdentity = MCPRouteIdentityAllocator.allocateHost()
        let route = MCPHostRouteResources(identity: routeIdentity, coordinator: nil)
        let policy: AgentRunExecutionContracts.ConnectionPolicyInstaller = { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
            if let runID {
                await MCPRoutingWaiter.notifyRouted(runID: runID)
            }
        }
        let globalSettings = await MainActor.run { GlobalSettingsStore.shared }
        let codex = CodexAgentModeCoordinator(
            windowID: route.identity.routeID,
            runtimeWorkspacePathsProvider: { _ in .uniform(nil) },
            codexControllerFactory: { _, _, _, _, _, _, _, _, _ in preconditionFailure("ACP must not construct Codex") },
            connectionPolicyInstaller: policy,
            shouldManageCodexTooling: false,
            codexHookApprovalSettings: globalSettings
        )
        let host = await MainActor.run {
            AgentSessionRuntimeHost(
                route: route,
                codexCoordinator: codex,
                claudeCoordinator: .init(windowID: route.identity.routeID, workspacePathProvider: { _ in directory.path }),
                providerResources: .init(
                    headless: { _, _ in preconditionFailure("ACP must not construct headless provider") },
                    acp: { _, _ in provider },
                    controller: {
                        try ACPAgentSessionController(provider: $0, runRequest: $1, allowsProviderProcessLaunchForTesting: true)
                    }
                ),
                runRoutingCleaner: { _, _, _ in },
                runToolCanceller: { _, _ in 0 }
            )
        }

        var workspace = WorkspaceModel(
            name: "Pin during init",
            repoPaths: [],
            customStoragePath: directory.appendingPathComponent("saved")
        )
        let sessionID = UUID()
        var tab = ComposeTabState()
        tab.activeAgentSessionID = boundCanonicalCarrier ? sessionID : nil
        tab.promptText = "Initial prompt"
        let unrelated = ComposeTabState()
        workspace.composeTabs = [unrelated, tab]
        let workspaceSnapshot = workspace
        let fileURL = try await MainActor.run {
            try CanonicalSavedWorkspaceFixture.documentURL(for: workspaceSnapshot)
        }

        var authority = DomainWorkspaceAuthorityClient(store: domain.workspaceStore, windowID: host.routeID)
        let created = try await authority.create(workspace, fileURL: fileURL)
        XCTAssertTrue(created.disposition == .applied || created.disposition == .unchanged || created.disposition == .deduplicated)

        let files = WorkspaceFileContextStore()
        let (settingsLease, activations, resources, fileSystemSettings) = try await MainActor.run {
            let keys = KeyManager()
            let settings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keys),
                keyManager: keys,
                loadStoredDataOnInit: false
            )
            settings.isOpenCodeConnected = true
            // A start reads a copy that otherwise changes in a later main queue block.
            settings.refreshAgentAvailability()
            let settingsLease = try XCTUnwrap(APISettingsRuntimeLease.acquire(from: settings))
            let activations = AgentWorkspaceSessionIndexStore()
            activations.receiveWorkspaceSwitchNotification(workspaceSnapshot)
            let resources = AgentHostWorkspaceResources(files: files, contexts: domain.contextStore)
            let fileSystemSettings = GlobalSettingsStore.shared.fileSystemSettingsSnapshot()
            return (settingsLease, activations, resources, fileSystemSettings)
        }
        addTeardownBlock {
            await MainActor.run { settingsLease.release() }
        }

        authority.commandWillExecuteForTesting = commandWillExecute
        let activation = try AgentSessionHostWorkspaceActivation(
            windowID: host.routeID,
            authority: authority,
            activations: activations,
            resources: resources,
            settings: settingsLease
        )
        try await host.installWorkspaceActivation(
            activation,
            attachmentWorkspaceDirectory: directory,
            suppressesAttachmentPersistence: false
        )
        _ = try await activation.prepareVisibleWorkspace(fileSystemSettings: fileSystemSettings)

        let links = try host.installCanonicalLinkExecution(
            skillCatalog: AgentSkillCatalog(),
            perfRecorder: NoopAgentModePerfRecorder(),
            diagnostics: NoopAgentSessionLinkCatalogEventSink()
        )

        let session = AgentTabSession(tabID: tab.id)
        if boundCanonicalCarrier {
            session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: sessionID, workspaceID: workspace.id))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true
        }
        session.selectedAgent = .openCode
        session.oversight.autoWakeOnUpdates = false
        session.oversight.routineWakeIntervalEnabled = false
        host.scope.replaceSessions([session.tabID: session])

        host.scope.persistence.composition = AgentSessionStorageInputs(
            workspaceID: workspace.id,
            workspaceWithID: { $0 == workspace.id ? workspace : nil },
            displayName: { _ in "Pin during init" },
            isSuppressed: { false },
            attachmentWorkspaceDirectory: { directory }
        ).persistenceComposition(
            scope: host.scope,
            canonicalStorage: .init(workspaceID: workspace.id, contexts: domain.contextStore)
        )
        _ = host.scope.interactions(routeID: host.routeID, approvalStore: ApplyEditsApprovalStore())
        let execution = host.makeExecution(
            dependencies: .init(
                windowID: host.routeID,
                connectionPolicyInstaller: policy,
                expectedPIDPolicyArmer: { _ in true },
                mcpServerEnabler: { true },
                codexCoordinator: codex,
                claudeCoordinator: host.claudeCoordinator,
                shouldManageCodexTooling: false,
                providerRuntimePermissionResolver: { [binding = host.providerBindingService] in
                    binding.runtimePermission(for: $0, profile: $1)
                },
                bindPendingOracleReviewContext: { _, _ in },
                cancelMCPToolsForRun: { _, _ in },
                awaitNoActiveMCPTools: { _ in },
                activeAgentRunWaitQuery: { _ in false },
                childAgentRunWaitDrainTimeoutSeconds: 0.01
            ),
            inputEnvironmentForSession: { _ in host.canonicalInputEnvironment(for: session) },
            sessionTitle: { _ in "Pin during init" },
            prepareLaunch: { nil },
            perfRecorder: NoopAgentModePerfRecorder()
        )
        host.scope.installExecution(execution)

        addTeardownBlock { @AgentSessionActor in
            await session.agentTask?.value
            await session.acpController?.shutdown()
            await host.scope.persistence.flushSave(for: session.tabID)
            await host.workspaceActivation?.release()
            await route.close()
        }

        return Harness(
            host: host,
            session: session,
            links: links,
            provider: provider,
            authority: authority,
            workspaceID: workspace.id,
            tabID: tab.id,
            fileURL: fileURL,
            files: files,
            domain: domain,
            settingsLease: settingsLease,
            activations: activations
        )
    }
}
