import Combine
import Foundation
import OSLog

package struct WorkspaceSelectionIdentity: Hashable {
    package let workspaceID: UUID
    package let tabID: UUID

    package init(workspaceID: UUID, tabID: UUID) {
        self.workspaceID = workspaceID
        self.tabID = tabID
    }
}

package struct WorkspaceSelectionWorkspace {
    package let id: UUID
    package let activeComposeTabID: UUID?
    package let firstComposeTabID: UUID?
    package init(
        id: UUID,
        activeComposeTabID: UUID?,
        firstComposeTabID: UUID?
    ) {
        self.id = id
        self.activeComposeTabID = activeComposeTabID
        self.firstComposeTabID = firstComposeTabID
    }
}

package struct WorkspaceSelectionTab {
    package let id: UUID
    package let selection: StoredSelection
    package init(
        id: UUID,
        selection: StoredSelection
    ) {
        self.id = id
        self.selection = selection
    }
}

package struct MCPSelectionPropagationRegistration: Equatable {
    package let sourceRevision: UInt64
    package let peerHostIDs: Set<UUID>
    package init(
        sourceRevision: UInt64,
        peerHostIDs: Set<UUID>
    ) {
        self.sourceRevision = sourceRevision
        self.peerHostIDs = peerHostIDs
    }
}

package struct MCPSelectionPeerPropagation: Equatable {
    package let identity: WorkspaceSelectionIdentity
    package let selection: StoredSelection
    package let sourceRevision: UInt64
    package let peerHostIDs: Set<UUID>
    package let mirrorToUIIfActive: Bool
}

/// Identifies the exact peer manager generation allowed to receive one propagation.
/// The host revalidates registration and closing state at each commit/apply boundary.
package struct MCPSelectionPeerMutationFence: Equatable {
    package let hostID: UUID
    package init(
        hostID: UUID
    ) {
        self.hostID = hostID
    }
}

@MainActor
package protocol WorkspaceSelectionHost: AnyObject {
    var activeSelectionWorkspace: WorkspaceSelectionWorkspace? { get }
    var liveUISelectionRevision: UInt64 { get }
    func selectionTab(for identity: WorkspaceSelectionIdentity) -> WorkspaceSelectionTab?
    func publishActiveComposeTabSnapshot(commitToMemory: Bool, touchModified: Bool)
    @discardableResult
    func storeSelection(_ selection: StoredSelection, modifiedAt: Date, for identity: WorkspaceSelectionIdentity) -> Bool
    func updateComposeTabSelectionPresentation(_ selection: StoredSelection, for identity: WorkspaceSelectionIdentity)
    func committedSelectionRevision(for identity: WorkspaceSelectionIdentity) -> UInt64
    func registerMCPSelectionSourceMutation(
        for identity: WorkspaceSelectionIdentity
    ) -> MCPSelectionPropagationRegistration
    func acceptMCPPeerSelectionRevision(_ revision: UInt64, for identity: WorkspaceSelectionIdentity) -> Bool
    func canCommitMCPSelectionPeerMutation(_ fence: MCPSelectionPeerMutationFence) -> Bool
    func propagateMCPSelectionToPeerHosts(_ propagation: MCPSelectionPeerPropagation) async
}

extension WorkspaceSelectionHost {
    var liveUISelectionRevision: UInt64 {
        0
    }

    func updateComposeTabSelectionPresentation(_: StoredSelection, for _: WorkspaceSelectionIdentity) {}

    func committedSelectionRevision(for _: WorkspaceSelectionIdentity) -> UInt64 {
        0
    }

    func registerMCPSelectionSourceMutation(
        for _: WorkspaceSelectionIdentity
    ) -> MCPSelectionPropagationRegistration {
        MCPSelectionPropagationRegistration(sourceRevision: 0, peerHostIDs: [])
    }

    func acceptMCPPeerSelectionRevision(_: UInt64, for _: WorkspaceSelectionIdentity) -> Bool {
        true
    }

    func canCommitMCPSelectionPeerMutation(_: MCPSelectionPeerMutationFence) -> Bool {
        false
    }

    func propagateMCPSelectionToPeerHosts(_: MCPSelectionPeerPropagation) async {}
}

/// Window-scoped coordinator that owns canonical compose-tab `StoredSelection`
/// persistence and direct change publication without a main-actor TREE mirror.
@MainActor
package final class WorkspaceSelectionCoordinator {
    private enum SelectionPersistenceResult {
        case committed(StoredSelection)
        case conflict(current: StoredSelection)
        case targetUnavailable
    }

    private enum SelectionMutationKind: String {
        case remove
        case slices
    }

    private static let logger = Logger(
        subsystem: "com.repoprompt.workspace",
        category: "SelectionPersistence"
    )

    package struct Snapshot: Equatable {
        package let tabID: UUID?
        package let selection: StoredSelection
        package let isVirtual: Bool
    }

    package struct Change: Equatable {
        package let tabID: UUID?
        package let selection: StoredSelection
        package let source: Source
    }

    package struct TransactionResult: Equatable {
        package let identity: WorkspaceSelectionIdentity
        let before: StoredSelection
        package let after: StoredSelection
        package let revision: UInt64
    }

    package enum Source: String, Equatable {
        case uiFlush
        case runtimeMutation
        case virtual
        case mcpTabContext
        case mcpPeerContext
        case mirror

        package var isMCPSelectionSource: Bool {
            self == .mcpTabContext || self == .mcpPeerContext
        }
    }

    private weak var workspaceManager: (any WorkspaceSelectionHost)?
    private(set) var store: WorkspaceFileContextStore
    private(set) var mutationService: WorkspaceSelectionMutationService

    package func bindFileStore(_ store: WorkspaceFileContextStore) {
        guard self.store !== store else { return }
        self.store = store
        mutationService = WorkspaceSelectionMutationService(store: store)
    }

    private let changeSubject = PassthroughSubject<Change, Never>()
    private var applyingSelectionMirrorDepth = 0
    package enum SelectionMirrorOutcome: Equatable {
        case converged
        case deferred
        case invalidated
        case cancelled
    }

    private struct DeferredUISelectionFence {
        let selection: StoredSelection
        let liveUISelectionRevision: UInt64
    }

    private var nextSelectionRevision: UInt64 = 0
    private var selectionRevisionByIdentity: [WorkspaceSelectionIdentity: UInt64] = [:]
    private var deferredUISelectionFenceByIdentity: [WorkspaceSelectionIdentity: DeferredUISelectionFence] = [:]

    package var changes: AnyPublisher<Change, Never> {
        changeSubject.eraseToAnyPublisher()
    }

    package var isApplyingSelectionMirror: Bool {
        applyingSelectionMirrorDepth > 0
    }

    package init(
        workspaceManager: (any WorkspaceSelectionHost)? = nil,
        store: WorkspaceFileContextStore,
        mutationService: WorkspaceSelectionMutationService? = nil
    ) {
        self.workspaceManager = workspaceManager
        self.store = store
        self.mutationService = mutationService ?? WorkspaceSelectionMutationService(store: store)
    }

    func attachWorkspaceManager(_ workspaceManager: any WorkspaceSelectionHost) {
        self.workspaceManager = workspaceManager
    }

    package func activeSelectionIdentity() -> WorkspaceSelectionIdentity? {
        guard let workspace = workspaceManager?.activeSelectionWorkspace,
              let tabID = workspace.activeComposeTabID ?? workspace.firstComposeTabID
        else { return nil }
        return WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tabID)
    }

    package func activeTabID() -> UUID? {
        activeSelectionIdentity()?.tabID
    }

    package func activeSelectionSnapshot(flushPendingUI: Bool = true) -> Snapshot {
        if flushPendingUI {
            flushPendingUISelectionToActiveTab()
        }
        guard let workspaceManager, let identity = activeSelectionIdentity() else {
            return Snapshot(tabID: nil, selection: StoredSelection(), isVirtual: false)
        }
        return Snapshot(
            tabID: identity.tabID,
            selection: workspaceManager.selectionTab(for: identity)?.selection ?? StoredSelection(),
            isVirtual: false
        )
    }

    func virtualSelectionSnapshot(tabID: UUID, selection: StoredSelection) -> Snapshot {
        Snapshot(tabID: tabID, selection: selection, isVirtual: true)
    }

    /// Keeps a canonical MCP selection authoritative while an already-enqueued UI snapshot
    /// still reflects the pre-mutation file-tree state. A genuinely newer UI mutation advances
    /// `liveUISelectionRevision` and is allowed to become canonical, including ABA transitions.
    package func selectionForActiveUISnapshot(_ liveUISelection: StoredSelection, tabID: UUID) -> StoredSelection {
        guard let workspaceManager,
              let identity = activeSelectionIdentity(),
              identity.tabID == tabID,
              let fence = deferredUISelectionFenceByIdentity[identity]
        else { return liveUISelection }

        guard workspaceManager.selectionTab(for: identity)?.selection == fence.selection else {
            deferredUISelectionFenceByIdentity.removeValue(forKey: identity)
            return liveUISelection
        }

        guard workspaceManager.liveUISelectionRevision == fence.liveUISelectionRevision else {
            deferredUISelectionFenceByIdentity.removeValue(forKey: identity)
            return liveUISelection
        }

        return fence.selection
    }

    /// Advances an existing fence after the app programmatically reapplies tab UI state.
    /// This keeps tab-switch/restore work from masquerading as a newer manual UI mutation.
    package func refreshDeferredUISelectionFence(forTabID tabID: UUID) {
        guard let workspaceManager,
              let identity = activeSelectionIdentity(),
              identity.tabID == tabID,
              let fence = deferredUISelectionFenceByIdentity[identity],
              workspaceManager.selectionTab(for: identity)?.selection == fence.selection
        else { return }
        deferredUISelectionFenceByIdentity[identity] = DeferredUISelectionFence(
            selection: fence.selection,
            liveUISelectionRevision: workspaceManager.liveUISelectionRevision
        )
    }

    /// Protects an already-persisted MCP selection from UI snapshots that were queued before
    /// the canonical write. This is the generic presentation fence used when a caller has
    /// already written canonical tab state outside `persistSelection`.
    package func protectCanonicalMCPSelectionFromDeferredUISnapshots(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity
    ) {
        guard let workspaceManager,
              workspaceManager.selectionTab(for: identity)?.selection == selection
        else { return }
        updateSelectionPresentation(
            selection,
            for: identity,
            workspaceManager: workspaceManager
        )
    }

    package func selectionSnapshot(
        for identity: WorkspaceSelectionIdentity,
        flushPendingUIIfActive: Bool = true
    ) -> Snapshot? {
        if identity == activeSelectionIdentity() {
            return activeSelectionSnapshot(flushPendingUI: flushPendingUIIfActive)
        }
        guard let selection = workspaceManager?.selectionTab(for: identity)?.selection else { return nil }
        return Snapshot(tabID: identity.tabID, selection: selection, isVirtual: true)
    }

    package func selectionSnapshot(for tabID: UUID, flushPendingUIIfActive: Bool = true) -> Snapshot? {
        guard let workspaceID = workspaceManager?.activeSelectionWorkspace?.id else { return nil }
        return selectionSnapshot(
            for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID),
            flushPendingUIIfActive: flushPendingUIIfActive
        )
    }

    func flushPendingUISelectionToActiveTab() {
        guard !isApplyingSelectionMirror, let workspaceManager else { return }
        let previousIdentity = activeSelectionIdentity()
        let previousSelection = previousIdentity.flatMap { workspaceManager.selectionTab(for: $0)?.selection } ?? StoredSelection()
        workspaceManager.publishActiveComposeTabSnapshot(commitToMemory: true, touchModified: false)
        let snapshot = activeSelectionSnapshot(flushPendingUI: false)
        guard snapshot.tabID != previousIdentity?.tabID || snapshot.selection != previousSelection else { return }
        if let identity = activeSelectionIdentity() {
            recordSelectionRevision(for: identity)
        }
        changeSubject.send(Change(tabID: snapshot.tabID, selection: snapshot.selection, source: .uiFlush))
    }

    @discardableResult
    package func persistActiveSelection(
        _ selection: StoredSelection,
        source: Source = .runtimeMutation,
        mirrorToUI: Bool = true
    ) async -> StoredSelection {
        guard let identity = activeSelectionIdentity() else { return selection }
        return await persistSelection(
            selection,
            for: identity,
            source: source,
            mirrorToUIIfActive: mirrorToUI
        )
    }

    @discardableResult
    package func persistSelection(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity,
        source: Source = .runtimeMutation,
        mirrorToUIIfActive: Bool = true,
        expectedCurrentSelection: StoredSelection? = nil,
        peerSourceRevision: UInt64? = nil,
        peerMutationFence: MCPSelectionPeerMutationFence? = nil
    ) async -> StoredSelection {
        switch await persistSelectionResult(
            selection,
            for: identity,
            source: source,
            mirrorToUIIfActive: mirrorToUIIfActive,
            expectedCurrentSelection: expectedCurrentSelection,
            peerSourceRevision: peerSourceRevision,
            peerMutationFence: peerMutationFence
        ) {
        case let .committed(committed):
            committed
        case let .conflict(current):
            current
        case .targetUnavailable:
            selection
        }
    }

    private func persistSelectionResult(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity,
        source: Source = .runtimeMutation,
        mirrorToUIIfActive: Bool = true,
        expectedCurrentSelection: StoredSelection? = nil,
        peerSourceRevision: UInt64? = nil,
        peerMutationFence: MCPSelectionPeerMutationFence? = nil
    ) async -> SelectionPersistenceResult {
        guard let workspaceManager,
              let currentSelection = workspaceManager.selectionTab(for: identity)?.selection
        else { return .targetUnavailable }
        if let expectedCurrentSelection,
           currentSelection != expectedCurrentSelection
        {
            return .conflict(current: currentSelection)
        }
        if source == .mcpPeerContext {
            guard let peerSourceRevision,
                  let peerMutationFence,
                  workspaceManager.canCommitMCPSelectionPeerMutation(peerMutationFence),
                  workspaceManager.acceptMCPPeerSelectionRevision(peerSourceRevision, for: identity)
            else { return .conflict(current: currentSelection) }
        }

        let propagationRegistration = source == .mcpTabContext
            ? workspaceManager.registerMCPSelectionSourceMutation(for: identity)
            : nil
        let isActive = identity == activeSelectionIdentity()
        let mirrorToUI = isActive && mirrorToUIIfActive

        if currentSelection == selection {
            guard canCommitPeerMutation(
                peerMutationFence,
                source: source,
                workspaceManager: workspaceManager
            ) else { return .conflict(current: currentSelection) }
            if shouldUpdateSelectionPresentation(source: source, mirrorToUI: mirrorToUI) {
                updateSelectionPresentation(
                    selection,
                    for: identity,
                    workspaceManager: workspaceManager
                )
            }
            if mirrorToUI, source.isMCPSelectionSource {
                recordSelectionRevision(for: identity)
                await applySelectionMirror {
                    changeSubject.send(Change(tabID: identity.tabID, selection: selection, source: source))
                }
                refreshDeferredUISelectionFence(forTabID: identity.tabID)
            }
            if let propagationRegistration {
                await workspaceManager.propagateMCPSelectionToPeerHosts(
                    MCPSelectionPeerPropagation(
                        identity: identity,
                        selection: selection,
                        sourceRevision: propagationRegistration.sourceRevision,
                        peerHostIDs: propagationRegistration.peerHostIDs,
                        mirrorToUIIfActive: mirrorToUIIfActive
                    )
                )
            }
            return .committed(selection)
        }

        let requiredPeerMutationFence = source == .mcpPeerContext ? peerMutationFence : nil
        guard persist(
            selection,
            for: identity,
            peerMutationFence: requiredPeerMutationFence
        ) != nil else { return .targetUnavailable }
        guard canCommitPeerMutation(
            peerMutationFence,
            source: source,
            workspaceManager: workspaceManager
        ) else { return .committed(selection) }
        if shouldUpdateSelectionPresentation(source: source, mirrorToUI: mirrorToUI) {
            updateSelectionPresentation(
                selection,
                for: identity,
                workspaceManager: workspaceManager
            )
        }
        let change = Change(tabID: identity.tabID, selection: selection, source: source)
        if mirrorToUI {
            await applySelectionMirror {
                changeSubject.send(change)
            }
            if source.isMCPSelectionSource {
                refreshDeferredUISelectionFence(forTabID: identity.tabID)
            }
        } else {
            changeSubject.send(change)
        }
        if let propagationRegistration {
            await workspaceManager.propagateMCPSelectionToPeerHosts(
                MCPSelectionPeerPropagation(
                    identity: identity,
                    selection: selection,
                    sourceRevision: propagationRegistration.sourceRevision,
                    peerHostIDs: propagationRegistration.peerHostIDs,
                    mirrorToUIIfActive: mirrorToUIIfActive
                )
            )
        }
        return .committed(selection)
    }

    /// Applies a synchronous transform to the latest canonical tab selection and stores the
    /// result before any actor suspension. Peer propagation happens only after the canonical
    /// commit, so callers never replace a concurrently advanced selection. A tool selection is
    /// shown separately; its caller does not wait for the window.
    @discardableResult
    package func transformSelection(
        for identity: WorkspaceSelectionIdentity,
        source: Source = .runtimeMutation,
        mirrorToUIIfActive: Bool = true,
        _ transform: (StoredSelection) throws -> StoredSelection
    ) async rethrows -> TransactionResult? {
        guard let workspaceManager,
              let before = workspaceManager.selectionTab(for: identity)?.selection
        else { return nil }

        let after = try transform(before)
        let propagationRegistration = source == .mcpTabContext
            ? workspaceManager.registerMCPSelectionSourceMutation(for: identity)
            : nil
        let isActive = identity == activeSelectionIdentity()
        let mirrorToUI = isActive && mirrorToUIIfActive
        let canonicalRevision: UInt64

        if after == before {
            canonicalRevision = workspaceManager.committedSelectionRevision(for: identity)
            if selectionRevisionByIdentity[identity] == nil {
                recordSelectionRevision(for: identity)
            }
        } else {
            guard persist(after, for: identity) != nil else { return nil }
            canonicalRevision = workspaceManager.committedSelectionRevision(for: identity)
        }

        if shouldUpdateSelectionPresentation(source: source, mirrorToUI: mirrorToUI) {
            updateSelectionPresentation(after, for: identity, workspaceManager: workspaceManager)
        }
        if mirrorToUI {
            if after != before || source.isMCPSelectionSource {
                await applySelectionMirror {
                    changeSubject.send(Change(tabID: identity.tabID, selection: after, source: source))
                }
                if source.isMCPSelectionSource {
                    refreshDeferredUISelectionFence(forTabID: identity.tabID)
                }
            }
        } else if after != before {
            changeSubject.send(Change(tabID: identity.tabID, selection: after, source: source))
        }

        if let propagationRegistration {
            await workspaceManager.propagateMCPSelectionToPeerHosts(
                MCPSelectionPeerPropagation(
                    identity: identity,
                    selection: after,
                    sourceRevision: propagationRegistration.sourceRevision,
                    peerHostIDs: propagationRegistration.peerHostIDs,
                    mirrorToUIIfActive: mirrorToUIIfActive
                )
            )
        }

        return TransactionResult(
            identity: identity,
            before: before,
            after: after,
            revision: canonicalRevision
        )
    }

    @discardableResult
    func persistVirtualSelection(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity,
        source: Source = .virtual
    ) async -> StoredSelection {
        await persistSelection(
            selection,
            for: identity,
            source: source,
            mirrorToUIIfActive: false
        )
    }

    @discardableResult
    func replaceActiveSelection(_ selection: StoredSelection) async -> StoredSelection {
        await persistActiveSelection(selection, source: .runtimeMutation)
    }

    @discardableResult
    func removePathsFromActiveSelection(
        paths: [String],
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) async -> WorkspaceRemoveSelectionResult {
        let current = activeSelectionSnapshot(flushPendingUI: true).selection
        let result = await mutationService.removePaths(
            existing: current,
            paths: paths,
            rawPaths: paths,
            rootScope: rootScope
        )
        if result.mutated {
            _ = await persistActiveSelection(result.selection, source: .runtimeMutation)
        }
        return result
    }

    private func mutationPersistenceOutcome(
        _ result: SelectionPersistenceResult,
        sourceSelection: StoredSelection,
        identity: WorkspaceSelectionIdentity,
        kind: SelectionMutationKind
    ) -> (selection: StoredSelection, mutated: Bool) {
        switch result {
        case let .committed(selection):
            return (selection, true)
        case let .conflict(current):
            Self.logger.debug(
                """
                Selection mutation conflict kind=\(kind.rawValue, privacy: .public) \
                workspaceID=\(identity.workspaceID.uuidString, privacy: .public) \
                tabID=\(identity.tabID.uuidString, privacy: .public)
                """
            )
            return (current, false)
        case .targetUnavailable:
            Self.logger.debug(
                """
                Selection mutation target unavailable kind=\(kind.rawValue, privacy: .public) \
                workspaceID=\(identity.workspaceID.uuidString, privacy: .public) \
                tabID=\(identity.tabID.uuidString, privacy: .public)
                """
            )
            return (sourceSelection, false)
        }
    }

    @discardableResult
    func removePathsInActiveSelection(
        paths: [String],
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        lookupContext explicitLookupContext: WorkspaceLookupContext? = nil
    ) async -> WorkspaceRemoveSelectionResult {
        guard let identity = activeSelectionIdentity() else {
            return WorkspaceRemoveSelectionResult(selection: StoredSelection(), invalidPaths: [], resolvedMap: [:], mutated: false)
        }
        let lookupContext = explicitLookupContext ?? WorkspaceLookupContext(rootScope: rootScope, bindingProjection: nil)
        let currentSelection = activeSelectionSnapshot(flushPendingUI: true).selection
        let current = lookupContext.physicalizeSelection(currentSelection)
        let translatedPaths = lookupContext.translateInputPaths(paths)
        let result = await mutationService.removePaths(
            existing: current,
            paths: translatedPaths,
            rawPaths: paths,
            rootScope: lookupContext.rootScope
        )
        let logicalSelection = lookupContext.logicalizeSelection(result.selection)
        guard result.mutated else {
            return WorkspaceRemoveSelectionResult(
                selection: logicalSelection,
                invalidPaths: result.invalidPaths,
                resolvedMap: result.resolvedMap,
                mutated: false
            )
        }
        let persistenceResult = await persistSelectionResult(
            logicalSelection,
            for: identity,
            source: .runtimeMutation,
            expectedCurrentSelection: currentSelection
        )
        let outcome = mutationPersistenceOutcome(
            persistenceResult,
            sourceSelection: currentSelection,
            identity: identity,
            kind: .remove
        )
        return WorkspaceRemoveSelectionResult(
            selection: outcome.selection,
            invalidPaths: result.invalidPaths,
            resolvedMap: result.resolvedMap,
            mutated: outcome.mutated
        )
    }

    @discardableResult
    func clearSlicesInActiveSelection(
        paths: [String],
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        lookupContext explicitLookupContext: WorkspaceLookupContext? = nil
    ) async -> WorkspaceSliceSelectionMutationResult {
        guard let identity = activeSelectionIdentity() else {
            return WorkspaceSliceSelectionMutationResult(
                selection: StoredSelection(),
                invalidPaths: [],
                resolvedMap: [:],
                mutated: false
            )
        }
        let currentSelection = activeSelectionSnapshot(flushPendingUI: true).selection
        return await clearSlicesInSelection(
            paths: paths,
            for: identity,
            expectedCurrentSelection: currentSelection,
            rootScope: rootScope,
            lookupContext: explicitLookupContext
        )
    }

    @discardableResult
    package func clearSlicesInSelection(
        paths: [String],
        for identity: WorkspaceSelectionIdentity,
        expectedCurrentSelection: StoredSelection,
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace,
        lookupContext explicitLookupContext: WorkspaceLookupContext? = nil
    ) async -> WorkspaceSliceSelectionMutationResult {
        let lookupContext = explicitLookupContext ?? WorkspaceLookupContext(rootScope: rootScope, bindingProjection: nil)
        let current = lookupContext.physicalizeSelection(expectedCurrentSelection)
        let entries = lookupContext.translateSliceInputs(
            paths.map { WorkspaceSelectionSliceInput(path: $0, ranges: []) }
        )
        let result = await mutationService.mutateSlices(
            base: current,
            entries: entries,
            mode: .remove,
            rootScope: lookupContext.rootScope
        )
        let logicalSelection = lookupContext.logicalizeSelection(result.selection)
        guard result.mutated else {
            return WorkspaceSliceSelectionMutationResult(
                selection: logicalSelection,
                invalidPaths: result.invalidPaths,
                resolvedMap: result.resolvedMap,
                mutated: false
            )
        }
        let persistenceResult = await persistSelectionResult(
            logicalSelection,
            for: identity,
            source: .runtimeMutation,
            expectedCurrentSelection: expectedCurrentSelection
        )
        let outcome = mutationPersistenceOutcome(
            persistenceResult,
            sourceSelection: expectedCurrentSelection,
            identity: identity,
            kind: .slices
        )
        return WorkspaceSliceSelectionMutationResult(
            selection: outcome.selection,
            invalidPaths: result.invalidPaths,
            resolvedMap: result.resolvedMap,
            mutated: outcome.mutated
        )
    }

    package func withApplyingSelectionMirror<T>(_ operation: () async throws -> T) async rethrows -> T {
        applyingSelectionMirrorDepth += 1
        defer { applyingSelectionMirrorDepth = max(0, applyingSelectionMirrorDepth - 1) }
        return try await operation()
    }

    private func applySelectionMirror(_ operation: () async -> Void) async {
        await withApplyingSelectionMirror {
            await operation()
        }
    }

    @discardableResult
    package func mirrorSelectionToActiveUI(
        _ selection: StoredSelection,
        forTabID tabID: UUID
    ) async -> SelectionMirrorOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard let workspaceManager,
              let identity = activeSelectionIdentity(),
              identity.tabID == tabID,
              workspaceManager.selectionTab(for: identity)?.selection == selection
        else { return .invalidated }
        updateSelectionPresentation(selection, for: identity, workspaceManager: workspaceManager)
        await applySelectionMirror {
            changeSubject.send(Change(tabID: tabID, selection: selection, source: .mirror))
        }
        refreshDeferredUISelectionFence(forTabID: tabID)
        return .converged
    }

    private func canCommitPeerMutation(
        _ fence: MCPSelectionPeerMutationFence?,
        source: Source,
        workspaceManager: any WorkspaceSelectionHost
    ) -> Bool {
        guard source == .mcpPeerContext else { return true }
        guard let fence else { return false }
        return workspaceManager.canCommitMCPSelectionPeerMutation(fence)
    }

    private func canApplyPeerMirror(
        _ fence: MCPSelectionPeerMutationFence?,
        workspaceManager: any WorkspaceSelectionHost
    ) -> Bool {
        guard let fence else { return true }
        return workspaceManager.canCommitMCPSelectionPeerMutation(fence)
    }

    private func shouldUpdateSelectionPresentation(source: Source, mirrorToUI: Bool) -> Bool {
        source.isMCPSelectionSource || (source == .runtimeMutation && mirrorToUI)
    }

    private func updateSelectionPresentation(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity,
        workspaceManager: any WorkspaceSelectionHost
    ) {
        // Fence already-enqueued UI snapshots before a canonical update finishes
        // propagating. A genuinely newer UI mutation advances the live revision
        // and is still allowed to replace canonical selection.
        deferredUISelectionFenceByIdentity[identity] = DeferredUISelectionFence(
            selection: selection,
            liveUISelectionRevision: workspaceManager.liveUISelectionRevision
        )
        workspaceManager.updateComposeTabSelectionPresentation(selection, for: identity)
    }

    @discardableResult
    private func recordSelectionRevision(for identity: WorkspaceSelectionIdentity) -> UInt64 {
        nextSelectionRevision &+= 1
        selectionRevisionByIdentity[identity] = nextSelectionRevision
        return nextSelectionRevision
    }

    private func persist(
        _ selection: StoredSelection,
        for identity: WorkspaceSelectionIdentity,
        peerMutationFence: MCPSelectionPeerMutationFence? = nil
    ) -> UInt64? {
        guard let workspaceManager, let tab = workspaceManager.selectionTab(for: identity) else { return nil }
        guard tab.selection != selection else { return nil }
        guard canApplyPeerMirror(peerMutationFence, workspaceManager: workspaceManager) else { return nil }
        guard workspaceManager.storeSelection(selection, modifiedAt: Date(), for: identity) else { return nil }
        return recordSelectionRevision(for: identity)
    }
}
