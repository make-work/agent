import Combine
import Foundation
@testable import RepoPromptApp
import RepoPromptFoundation
@testable import RepoPromptWorkspaceContext
import XCTest

/// Record-only `StoredSelection` parity coverage replacing the removed async TREE selection mirror.
@MainActor
final class WorkspaceSelectionMirrorRecoveryTests: XCTestCase {
    func testPersistSelectionCommitsCanonicalRecordAndProtectsAgainstStaleUISnapshot() async {
        let host = RecordOnlySelectionHost()
        let store = WorkspaceFileContextStore()
        let coordinator = WorkspaceSelectionCoordinator(workspaceManager: host, store: store)

        var observedChanges: [WorkspaceSelectionCoordinator.Change] = []
        let cancellable = coordinator.changes.sink { observedChanges.append($0) }
        defer { cancellable.cancel() }

        let initial = StoredSelection(selectedPaths: ["/repo/A.swift"])
        let updated = StoredSelection(
            selectedPaths: ["/repo/B.swift"],
            slices: ["/repo/B.swift": [LineRange(start: 4, end: 9)]],
            codemapAutoEnabled: false
        )
        host.setSelection(initial, for: host.primaryIdentity)

        let committed = await coordinator.persistSelection(
            updated,
            for: host.primaryIdentity,
            source: .mcpTabContext
        )

        XCTAssertEqual(committed, updated)
        XCTAssertEqual(host.selection(for: host.primaryIdentity), updated)
        XCTAssertEqual(host.presentedSelections[host.primaryIdentity], updated)
        XCTAssertEqual(observedChanges.count, 1)
        XCTAssertEqual(observedChanges.first?.selection, updated)
        XCTAssertEqual(observedChanges.first?.source, .mcpTabContext)
        XCTAssertFalse(coordinator.isApplyingSelectionMirror)

        // A stale UI snapshot captured before the tool write must not revoke the canonical record.
        XCTAssertEqual(
            coordinator.selectionForActiveUISnapshot(initial, tabID: host.primaryIdentity.tabID),
            updated
        )

        // A genuinely newer user edit advances liveUISelectionRevision and is accepted.
        host.advanceLiveUISelectionRevision()
        let manual = StoredSelection(selectedPaths: ["/repo/C.swift"])
        XCTAssertEqual(
            coordinator.selectionForActiveUISnapshot(manual, tabID: host.primaryIdentity.tabID),
            manual
        )
    }

    func testTransformSelectionAppliesAtomicallyAndPropagatesToPeers() async {
        let peerID = UUID()
        let host = RecordOnlySelectionHost(peerHostIDs: [peerID])
        let store = WorkspaceFileContextStore()
        let coordinator = WorkspaceSelectionCoordinator(workspaceManager: host, store: store)

        let base = StoredSelection(selectedPaths: ["/repo/A.swift"])
        host.setSelection(base, for: host.primaryIdentity)

        let tx = await coordinator.transformSelection(
            for: host.primaryIdentity,
            source: .mcpTabContext
        ) { current in
            StoredSelection(
                selectedPaths: current.selectedPaths + ["/repo/B.swift"],
                manualCodemapPaths: current.manualCodemapPaths,
                slices: current.slices,
                codemapAutoEnabled: current.codemapAutoEnabled
            )
        }

        XCTAssertEqual(tx?.before, base)
        XCTAssertEqual(tx?.after.selectedPaths, ["/repo/A.swift", "/repo/B.swift"])
        XCTAssertEqual(host.selection(for: host.primaryIdentity)?.selectedPaths, ["/repo/A.swift", "/repo/B.swift"])
        XCTAssertEqual(host.propagations.count, 1)
        XCTAssertEqual(host.propagations.first?.identity, host.primaryIdentity)
        XCTAssertEqual(host.propagations.first?.selection.selectedPaths, ["/repo/A.swift", "/repo/B.swift"])
        XCTAssertEqual(host.propagations.first?.peerHostIDs, [peerID])
    }

    func testBackgroundTabSelectionMutationLeavesDisplayedTabSelectionIsolated() async {
        let host = RecordOnlySelectionHost()
        let store = WorkspaceFileContextStore()
        let coordinator = WorkspaceSelectionCoordinator(workspaceManager: host, store: store)
        let files = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        files.setActiveTabID(host.primaryIdentity.tabID)
        files.attachSelectionCoordinator(coordinator)

        let displayed = StoredSelection(selectedPaths: ["/repo/Displayed.swift"])
        let oldChatInitial = StoredSelection(selectedPaths: ["/repo/OldA.swift"])
        let oldChatUpdated = StoredSelection(selectedPaths: ["/repo/OldB.swift"])

        host.setSelection(displayed, for: host.primaryIdentity)
        host.setSelection(oldChatInitial, for: host.backgroundIdentity)
        await files.applyStoredSelection(displayed)

        let committed = await coordinator.persistSelection(
            oldChatUpdated,
            for: host.backgroundIdentity,
            source: .mcpTabContext
        )

        XCTAssertEqual(committed, oldChatUpdated)
        XCTAssertEqual(host.selection(for: host.backgroundIdentity), oldChatUpdated)
        XCTAssertEqual(host.selection(for: host.primaryIdentity), displayed)
        XCTAssertEqual(files.snapshotSelection(), displayed)
        XCTAssertEqual(files.selectedFiles.map(\.fullPath), ["/repo/Displayed.swift"])
    }

    func testMirrorSelectionToActiveUIConvergesDirectlyOrInvalidatesWhenTargetMoves() async {
        let host = RecordOnlySelectionHost()
        let store = WorkspaceFileContextStore()
        let coordinator = WorkspaceSelectionCoordinator(workspaceManager: host, store: store)
        let files = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        files.setActiveTabID(host.primaryIdentity.tabID)
        files.attachSelectionCoordinator(coordinator)

        let canonical = StoredSelection(selectedPaths: ["/repo/Canonical.swift"])
        host.setSelection(canonical, for: host.primaryIdentity)

        let activeOutcome = await coordinator.mirrorSelectionToActiveUI(
            canonical,
            forTabID: host.primaryIdentity.tabID
        )
        XCTAssertEqual(activeOutcome, .converged)
        XCTAssertEqual(files.snapshotSelection(), canonical)
        XCTAssertEqual(files.selectedFiles.map(\.fullPath), ["/repo/Canonical.swift"])

        let staleOutcome = await coordinator.mirrorSelectionToActiveUI(
            StoredSelection(selectedPaths: ["/repo/Stale.swift"]),
            forTabID: host.primaryIdentity.tabID
        )
        XCTAssertEqual(staleOutcome, .invalidated)

        let inactiveOutcome = await coordinator.mirrorSelectionToActiveUI(
            canonical,
            forTabID: host.backgroundIdentity.tabID
        )
        XCTAssertEqual(inactiveOutcome, .invalidated)
    }
}

@MainActor
private final class RecordOnlySelectionHost: WorkspaceSelectionHost {
    let workspaceID = UUID()
    let primaryIdentity: WorkspaceSelectionIdentity
    let backgroundIdentity: WorkspaceSelectionIdentity
    let peerHostIDs: Set<UUID>

    private var activeTabID: UUID
    private var selectionsByIdentity: [WorkspaceSelectionIdentity: StoredSelection] = [:]
    private var revisionsByIdentity: [WorkspaceSelectionIdentity: UInt64] = [:]
    private var nextSourceRevision: UInt64 = 0
    private(set) var liveUISelectionRevision: UInt64 = 0
    private(set) var presentedSelections: [WorkspaceSelectionIdentity: StoredSelection] = [:]
    private(set) var propagations: [MCPSelectionPeerPropagation] = []

    init(peerHostIDs: Set<UUID> = []) {
        let primaryTabID = UUID()
        let backgroundTabID = UUID()
        primaryIdentity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: primaryTabID)
        backgroundIdentity = WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: backgroundTabID)
        activeTabID = primaryTabID
        self.peerHostIDs = peerHostIDs
        selectionsByIdentity[primaryIdentity] = StoredSelection()
        selectionsByIdentity[backgroundIdentity] = StoredSelection()
    }

    var activeSelectionWorkspace: WorkspaceSelectionWorkspace? {
        WorkspaceSelectionWorkspace(
            id: workspaceID,
            activeComposeTabID: activeTabID,
            firstComposeTabID: primaryIdentity.tabID
        )
    }

    func selection(for identity: WorkspaceSelectionIdentity) -> StoredSelection? {
        selectionsByIdentity[identity]
    }

    func setSelection(_ selection: StoredSelection, for identity: WorkspaceSelectionIdentity) {
        selectionsByIdentity[identity] = selection
    }

    func advanceLiveUISelectionRevision() {
        liveUISelectionRevision &+= 1
    }

    func selectionTab(for identity: WorkspaceSelectionIdentity) -> WorkspaceSelectionTab? {
        guard let selection = selectionsByIdentity[identity] else { return nil }
        return WorkspaceSelectionTab(id: identity.tabID, selection: selection)
    }

    func publishActiveComposeTabSnapshot(commitToMemory _: Bool, touchModified _: Bool) {}

    @discardableResult
    func storeSelection(
        _ selection: StoredSelection,
        modifiedAt _: Date,
        for identity: WorkspaceSelectionIdentity
    ) -> Bool {
        guard selectionsByIdentity[identity] != nil else { return false }
        selectionsByIdentity[identity] = selection
        revisionsByIdentity[identity, default: 0] &+= 1
        return true
    }

    func updateComposeTabSelectionPresentation(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity
    ) {
        presentedSelections[identity] = selection
    }

    func committedSelectionRevision(for identity: WorkspaceSelectionIdentity) -> UInt64 {
        revisionsByIdentity[identity, default: 0]
    }

    func registerMCPSelectionSourceMutation(
        for _: WorkspaceSelectionIdentity
    ) -> MCPSelectionPropagationRegistration {
        nextSourceRevision &+= 1
        return MCPSelectionPropagationRegistration(
            sourceRevision: nextSourceRevision,
            peerHostIDs: peerHostIDs
        )
    }

    func propagateMCPSelectionToPeerHosts(_ propagation: MCPSelectionPeerPropagation) async {
        propagations.append(propagation)
    }
}
