import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AgentSessionSidebarUIStoreTests: XCTestCase {
    func testDefaultCollapseSeedingIsOneShotAndPreservesUserIntent() {
        let store = AgentSessionSidebarUIStore()
        let root = AgentSidebarThreadKey.session(id(1))
        let nested = AgentSidebarThreadKey.session(id(2))
        let later = AgentSidebarThreadKey.session(id(3))

        store.seedDefaultCollapsedThreads(eligibleKeys: [root, nested])
        XCTAssertEqual(store.snapshot.collapsedThreadKeys, [root, nested])
        XCTAssertEqual(store.snapshot.defaultCollapsedThreadKeysHandled, [root, nested])

        store.setThreadCollapsed(false, for: nested)
        XCTAssertEqual(store.snapshot.collapsedThreadKeys, [root])
        XCTAssertTrue(store.snapshot.defaultCollapsedThreadKeysHandled.contains(nested))

        store.seedDefaultCollapsedThreads(eligibleKeys: [root, nested])
        XCTAssertEqual(store.snapshot.collapsedThreadKeys, [root])

        store.expandAllSidebarThreads(eligibleKeys: [root, nested])
        XCTAssertTrue(store.snapshot.collapsedThreadKeys.isEmpty)
        XCTAssertEqual(store.snapshot.defaultCollapsedThreadKeysHandled, [root, nested])

        store.seedDefaultCollapsedThreads(eligibleKeys: [root, nested])
        XCTAssertTrue(store.snapshot.collapsedThreadKeys.isEmpty)

        store.seedDefaultCollapsedThreads(eligibleKeys: [root, nested, later])
        XCTAssertEqual(store.snapshot.collapsedThreadKeys, [later])
        XCTAssertEqual(store.snapshot.defaultCollapsedThreadKeysHandled, [root, nested, later])
    }

    func testSelectionGesturesMatchFinderSemantics() {
        let store = AgentSessionSidebarUIStore()
        let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let second = AgentSidebarSelectionIdentity.active(tabID: id(2))
        let archived = AgentSidebarSelectionIdentity.archived(stashedTabID: id(30), tabID: id(3))
        let order = [first, second, archived]

        XCTAssertEqual(store.handleSelectionGesture(.primary, identity: first, renderedOrder: order, workspaceID: id(99)), .activate)
        XCTAssertEqual(store.handleSelectionGesture(.toggle, identity: first, renderedOrder: order, workspaceID: id(99)), .selectionChanged)
        XCTAssertEqual(store.selectionState.selectedIdentities, [first])
        XCTAssertEqual(store.handleSelectionGesture(.range, identity: archived, renderedOrder: order, workspaceID: id(99)), .selectionChanged)
        XCTAssertEqual(store.selectionState.selectedIdentities, Set(order))

        XCTAssertEqual(store.handleSelectionGesture(.primary, identity: second, renderedOrder: order, workspaceID: id(99)), .selectionChanged)
        XCTAssertEqual(store.selectionState.selectedIdentities, [second])
    }

    func testShiftWithMissingAnchorStartsSingletonSelection() {
        let store = AgentSessionSidebarUIStore()
        let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let second = AgentSidebarSelectionIdentity.active(tabID: id(2))
        _ = store.handleSelectionGesture(.toggle, identity: first, renderedOrder: [first, second], workspaceID: id(99))

        XCTAssertEqual(store.handleSelectionGesture(.range, identity: second, renderedOrder: [second], workspaceID: id(99)), .selectionChanged)
        XCTAssertEqual(store.selectionState.selectedIdentities, [second])
        XCTAssertEqual(store.selectionState.anchor, second)
    }

    func testSelectAllAndReconcileUseRenderedRowsOnly() {
        let store = AgentSessionSidebarUIStore()
        let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let second = AgentSidebarSelectionIdentity.active(tabID: id(2))
        store.selectAll(renderedOrder: [first, second], workspaceID: id(99))
        XCTAssertEqual(store.selectionState.selectedIdentities, [first, second])

        store.reconcileSelection(renderedOrder: [second], workspaceID: id(99))
        XCTAssertEqual(store.selectionState.selectedIdentities, [second])
        XCTAssertNil(store.selectionState.anchor)
    }

    func testCommandOriginWithoutSelectionUsesCommandProgressPolicy() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let target = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let token = try XCTUnwrap(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))

        XCTAssertEqual(store.selectionState.inFlightAction, AgentSidebarBulkActionOperation(
            token: token,
            workspaceID: workspaceID,
            kind: .delete,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row
        ))
        XCTAssertTrue(store.selectionState.isMutationInFlight)
        XCTAssertFalse(store.selectionState.showsSelectionPresentation)
        XCTAssertEqual(
            store.selectionState.commandRowProgressOperation(for: target, workspaceID: workspaceID),
            store.selectionState.inFlightAction
        )
        XCTAssertNil(store.selectionState.commandRowProgressOperation(
            for: .active(tabID: id(2)),
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.commandRowProgressOperation(for: target, workspaceID: id(98)))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [target],
            workspaceID: workspaceID
        ))
        XCTAssertEqual(
            store.selectionState.commandFallbackProgressOperation(
                existingIdentities: [target],
                renderedIdentities: [],
                workspaceID: workspaceID
            ),
            store.selectionState.inFlightAction
        )
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [.active(tabID: id(2))],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [],
            workspaceID: id(98)
        ))
        XCTAssertNil(store.selectionState.archivedHeaderCommandProgressOperation)

        store.finishBulkAction(token: token, workspaceID: workspaceID, notice: nil)

        XCTAssertFalse(store.selectionState.isMutationInFlight)
        XCTAssertFalse(store.selectionState.showsSelectionPresentation)
        XCTAssertNil(store.selectionState.commandRowProgressOperation(for: target, workspaceID: workspaceID))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))
    }

    func testCommandRowProgressRetirementIsMonotonicAndPreventsSameIdentityReattachment() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let target = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let token = try XCTUnwrap(store.beginBulkAction(
            kind: .stash,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))

        let initialRevision = store.selectionState.revision
        store.retireCommandRowProgress(token: token, forRemovedTabIDs: [id(2)], workspaceID: workspaceID)
        store.retireCommandRowProgress(token: token, forRemovedTabIDs: [id(1)], workspaceID: id(98))
        XCTAssertEqual(store.selectionState.revision, initialRevision)

        store.retireCommandRowProgress(token: token, forRemovedTabIDs: [id(1)], workspaceID: workspaceID)

        let retiredOperation = try XCTUnwrap(store.selectionState.inFlightAction)
        XCTAssertTrue(retiredOperation.commandRowProgressRetired)
        XCTAssertEqual(store.selectionState.revision, initialRevision + 1)
        XCTAssertNil(store.selectionState.commandRowProgressOperation(for: target, workspaceID: workspaceID))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [target],
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))

        store.retireCommandRowProgress(token: token, forRemovedTabIDs: [id(1)], workspaceID: workspaceID)
        XCTAssertEqual(store.selectionState.revision, initialRevision + 1)

        store.finishBulkAction(token: token, workspaceID: workspaceID, notice: nil)
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [target],
            workspaceID: workspaceID
        ))
    }

    func testStaleCommandRowRetirementCannotMutateNewOperationGeneration() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let target = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let tokenA = try XCTUnwrap(store.beginBulkAction(
            kind: .stash,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))

        store.invalidateSelectionForWorkspaceChange()

        let tokenB = try XCTUnwrap(store.beginBulkAction(
            kind: .stash,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))
        XCTAssertNotEqual(tokenA, tokenB)
        let revision = store.selectionState.revision

        store.retireCommandRowProgress(token: tokenA, forRemovedTabIDs: [target.tabID], workspaceID: workspaceID)
        store.finishBulkAction(token: tokenA, workspaceID: workspaceID, notice: nil)

        let currentOperation = try XCTUnwrap(store.selectionState.inFlightAction)
        XCTAssertEqual(currentOperation.token, tokenB)
        XCTAssertFalse(currentOperation.commandRowProgressRetired)
        XCTAssertEqual(store.selectionState.revision, revision)
        XCTAssertEqual(
            store.selectionState.commandRowProgressOperation(for: target, workspaceID: workspaceID),
            currentOperation
        )

        store.retireCommandRowProgress(token: tokenB, forRemovedTabIDs: [target.tabID], workspaceID: workspaceID)
        let retiredOperation = try XCTUnwrap(store.selectionState.inFlightAction)
        XCTAssertEqual(retiredOperation.token, tokenB)
        XCTAssertTrue(retiredOperation.commandRowProgressRetired)
        XCTAssertEqual(store.selectionState.revision, revision + 1)

        store.finishBulkAction(token: tokenB, workspaceID: workspaceID, notice: nil)
        XCTAssertNil(store.selectionState.inFlightAction)
    }

    func testArchivedRowUsesFallbackOnlyWhenItsRowIsAbsent() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let target = AgentSidebarSelectionIdentity.archived(stashedTabID: id(10), tabID: id(1))
        _ = try XCTUnwrap(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))

        XCTAssertNotNil(store.selectionState.commandRowProgressOperation(for: target, workspaceID: workspaceID))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [target],
            workspaceID: workspaceID
        ))
        XCTAssertNotNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [target],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [.archived(stashedTabID: id(11), tabID: target.tabID)],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))
    }

    func testSelectionOriginSurvivesEmptyReconciliationUntilFinish() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
        _ = store.handleSelectionGesture(.toggle, identity: first, renderedOrder: [first], workspaceID: workspaceID)
        let token = try XCTUnwrap(store.beginBulkAction(
            kind: .stash,
            origin: .selection,
            presentationTargets: [first],
            commandProgressPlacement: nil,
            workspaceID: workspaceID
        ))

        XCTAssertTrue(store.selectionState.isMutationInFlight)
        XCTAssertTrue(store.selectionState.showsSelectionPresentation)
        XCTAssertNil(store.selectionState.commandRowProgressOperation(for: first, workspaceID: workspaceID))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [first],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.archivedHeaderCommandProgressOperation)

        store.reconcileSelection(renderedOrder: [], workspaceID: workspaceID)

        XCTAssertTrue(store.selectionState.selectedIdentities.isEmpty)
        XCTAssertTrue(store.selectionState.showsSelectionPresentation)
        XCTAssertEqual(store.selectionState.inFlightAction, .init(
            token: token,
            workspaceID: workspaceID,
            kind: .stash,
            origin: .selection,
            presentationTargets: [first],
            commandProgressPlacement: nil
        ))

        store.finishBulkAction(token: token, workspaceID: workspaceID, notice: nil)

        XCTAssertFalse(store.selectionState.isMutationInFlight)
        XCTAssertFalse(store.selectionState.showsSelectionPresentation)
    }

    func testBulkActionLocksSelectionMutationsAndRejectsReentryForBothOrigins() throws {
        for origin in [AgentSidebarBulkActionOrigin.selection, .command] {
            let store = AgentSessionSidebarUIStore()
            let workspaceID = id(99)
            let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
            let second = AgentSidebarSelectionIdentity.active(tabID: id(2))
            if origin == .selection {
                _ = store.handleSelectionGesture(
                    .toggle,
                    identity: first,
                    renderedOrder: [first, second],
                    workspaceID: workspaceID
                )
            }
            let token = try XCTUnwrap(store.beginBulkAction(
                kind: .delete,
                origin: origin,
                presentationTargets: [first],
                commandProgressPlacement: origin == .command ? .row : nil,
                workspaceID: workspaceID
            ))
            let frozenState = store.selectionState

            XCTAssertNil(store.beginBulkAction(
                kind: .stash,
                origin: origin,
                presentationTargets: [first],
                commandProgressPlacement: origin == .command ? .row : nil,
                workspaceID: workspaceID
            ))
            XCTAssertEqual(store.handleSelectionGesture(
                .toggle,
                identity: second,
                renderedOrder: [first, second],
                workspaceID: workspaceID
            ), .ignored)
            store.selectAll(renderedOrder: [first, second], workspaceID: workspaceID)
            store.clearSelection()

            XCTAssertEqual(store.selectionState, frozenState)
            store.finishBulkAction(token: token, workspaceID: workspaceID, notice: nil)
        }
    }

    func testDirectBulkActionRetainsWorkspaceOwnerWithoutSelection() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let target = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let token = try XCTUnwrap(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [target],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))

        store.reconcileSelection(renderedOrder: [], workspaceID: workspaceID)

        XCTAssertEqual(store.selectionState.workspaceID, workspaceID)
        XCTAssertTrue(store.isCurrentBulkAction(token: token, workspaceID: workspaceID))
    }

    func testWorkspaceInvalidationClearsBothOriginsAndRejectsStaleFinish() throws {
        for origin in [AgentSidebarBulkActionOrigin.selection, .command] {
            let store = AgentSessionSidebarUIStore()
            let workspaceID = id(99)
            let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
            if origin == .selection {
                _ = store.handleSelectionGesture(
                    .toggle,
                    identity: first,
                    renderedOrder: [first],
                    workspaceID: workspaceID
                )
            }
            let token = try XCTUnwrap(store.beginBulkAction(
                kind: .delete,
                origin: origin,
                presentationTargets: [first],
                commandProgressPlacement: origin == .command ? .row : nil,
                workspaceID: workspaceID
            ))

            store.invalidateSelectionForWorkspaceChange()
            store.finishBulkAction(
                token: token,
                workspaceID: workspaceID,
                notice: .init(severity: .error, title: "Stale", message: "Stale")
            )

            XCTAssertNil(store.selectionState.inFlightAction)
            XCTAssertNil(store.selectionState.commandRowProgressOperation(for: first, workspaceID: workspaceID))
            XCTAssertNil(store.selectionState.archivedHeaderCommandProgressOperation)
            XCTAssertFalse(store.selectionState.isMutationInFlight)
            XCTAssertFalse(store.selectionState.showsSelectionPresentation)
            XCTAssertNil(store.selectionState.notice)
            XCTAssertNil(store.selectionState.workspaceID)
            XCTAssertTrue(store.selectionState.selectedIdentities.isEmpty)
        }
    }

    func testWorkspaceMismatchReconciliationClearsBothOriginsAndRejectsStaleFinish() throws {
        for origin in [AgentSidebarBulkActionOrigin.selection, .command] {
            let store = AgentSessionSidebarUIStore()
            let originalWorkspaceID = id(98)
            let nextWorkspaceID = id(99)
            let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
            if origin == .selection {
                _ = store.handleSelectionGesture(
                    .toggle,
                    identity: first,
                    renderedOrder: [first],
                    workspaceID: originalWorkspaceID
                )
            }
            let token = try XCTUnwrap(store.beginBulkAction(
                kind: .delete,
                origin: origin,
                presentationTargets: [first],
                commandProgressPlacement: origin == .command ? .row : nil,
                workspaceID: originalWorkspaceID
            ))

            store.reconcileSelection(renderedOrder: [], workspaceID: nextWorkspaceID)
            store.finishBulkAction(
                token: token,
                workspaceID: originalWorkspaceID,
                notice: .init(severity: .error, title: "Stale", message: "Stale")
            )

            XCTAssertNil(store.selectionState.inFlightAction)
            XCTAssertNil(store.selectionState.commandRowProgressOperation(for: first, workspaceID: originalWorkspaceID))
            XCTAssertNil(store.selectionState.archivedHeaderCommandProgressOperation)
            XCTAssertFalse(store.selectionState.isMutationInFlight)
            XCTAssertFalse(store.selectionState.showsSelectionPresentation)
            XCTAssertNil(store.selectionState.notice)
            XCTAssertNil(store.selectionState.workspaceID)
            XCTAssertTrue(store.selectionState.selectedIdentities.isEmpty)
        }
    }

    func testCommandBulkActionRequiresEmptySelection() {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let first = AgentSidebarSelectionIdentity.active(tabID: id(1))
        _ = store.handleSelectionGesture(.toggle, identity: first, renderedOrder: [first], workspaceID: workspaceID)
        let selectedState = store.selectionState

        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [first],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))
        XCTAssertEqual(store.selectionState, selectedState)

        store.clearSelection()
        XCTAssertNotNil(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [first],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))
    }

    func testSelectionBulkActionRequiresNonemptySelectionOwnedByWorkspace() {
        let store = AgentSessionSidebarUIStore()
        let selectionWorkspaceID = id(98)
        let otherWorkspaceID = id(99)
        let first = AgentSidebarSelectionIdentity.active(tabID: id(1))

        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .selection,
            presentationTargets: [first],
            commandProgressPlacement: nil,
            workspaceID: selectionWorkspaceID
        ))

        _ = store.handleSelectionGesture(
            .toggle,
            identity: first,
            renderedOrder: [first],
            workspaceID: selectionWorkspaceID
        )
        let selectedState = store.selectionState

        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .selection,
            presentationTargets: [first],
            commandProgressPlacement: nil,
            workspaceID: otherWorkspaceID
        ))
        XCTAssertEqual(store.selectionState, selectedState)
        XCTAssertNotNil(store.beginBulkAction(
            kind: .delete,
            origin: .selection,
            presentationTargets: [first],
            commandProgressPlacement: nil,
            workspaceID: selectionWorkspaceID
        ))
    }

    func testArchivedHeaderCommandFreezesTargetsWithoutRowProgress() throws {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let first = AgentSidebarSelectionIdentity.archived(stashedTabID: id(10), tabID: id(1))
        let second = AgentSidebarSelectionIdentity.archived(stashedTabID: id(20), tabID: id(2))

        let token = try XCTUnwrap(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [first, second],
            commandProgressPlacement: .archivedHeader,
            workspaceID: workspaceID
        ))

        let operation = try XCTUnwrap(store.selectionState.archivedHeaderCommandProgressOperation)
        XCTAssertEqual(operation.token, token)
        XCTAssertEqual(operation.targetCount, 2)
        XCTAssertEqual(operation.presentationTargets, [first, second])
        XCTAssertNil(store.selectionState.commandRowProgressOperation(for: first, workspaceID: workspaceID))
        XCTAssertNil(store.selectionState.commandFallbackProgressOperation(
            existingIdentities: [first, second],
            renderedIdentities: [],
            workspaceID: workspaceID
        ))

        let revision = store.selectionState.revision
        store.retireCommandRowProgress(token: token, forRemovedTabIDs: [first.tabID], workspaceID: workspaceID)
        XCTAssertEqual(store.selectionState.revision, revision)
        XCTAssertEqual(store.selectionState.archivedHeaderCommandProgressOperation, operation)
    }

    func testBulkActionRejectsInvalidOriginAndProgressPlacementCombinations() {
        let store = AgentSessionSidebarUIStore()
        let workspaceID = id(99)
        let active = AgentSidebarSelectionIdentity.active(tabID: id(1))
        let otherActive = AgentSidebarSelectionIdentity.active(tabID: id(2))

        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [active, otherActive],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .command,
            presentationTargets: [active],
            commandProgressPlacement: .archivedHeader,
            workspaceID: workspaceID
        ))

        _ = store.handleSelectionGesture(.toggle, identity: active, renderedOrder: [active], workspaceID: workspaceID)
        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .selection,
            presentationTargets: [active],
            commandProgressPlacement: .row,
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.beginBulkAction(
            kind: .delete,
            origin: .selection,
            presentationTargets: [otherActive],
            commandProgressPlacement: nil,
            workspaceID: workspaceID
        ))
        XCTAssertNil(store.selectionState.inFlightAction)
    }

    func testBulkMutationTargetsMapOnlyTheRequestedAction() {
        let workspaceID = id(99)
        let activeDelete = id(1)
        let stashed = id(10)
        let archivedTab = id(2)
        let stash = id(3)
        let pin = id(4)
        let unpin = id(5)
        let targets = AgentModeViewModel.SidebarBulkMutationTargets(
            workspaceID: workspaceID,
            activeDeleteTabIDs: [activeDelete],
            archivedDeleteTargets: [.init(stashedTabID: stashed, tabID: archivedTab)],
            stashTabIDs: [stash],
            pinTabIDs: [pin],
            unpinTabIDs: [unpin]
        )

        XCTAssertEqual(targets.presentationTargets(for: .delete), [
            .active(tabID: activeDelete),
            .archived(stashedTabID: stashed, tabID: archivedTab)
        ])
        XCTAssertEqual(targets.presentationTargets(for: .stash), [.active(tabID: stash)])
        XCTAssertEqual(targets.presentationTargets(for: .pin), [.active(tabID: pin)])
        XCTAssertEqual(targets.presentationTargets(for: .unpin), [.active(tabID: unpin)])
    }

    func testModifierMappingGivesShiftPrecedence() {
        XCTAssertEqual(AgentSidebarSelectionGesture(modifiers: []), .primary)
        XCTAssertEqual(AgentSidebarSelectionGesture(modifiers: [.command]), .toggle)
        XCTAssertEqual(AgentSidebarSelectionGesture(modifiers: [.command, .shift]), .range)
    }

    /// `rowContentRevision` is the only content term of `SidebarSessionRowsCacheKey`,
    /// so bumping it discards every built sidebar row. Thread collapse and attention
    /// badges are applied downstream of row construction, so they must advance
    /// `revision` (re-projection) without advancing `rowContentRevision` (rebuild).
    func testPresentationOnlyChangesAdvanceRevisionWithoutInvalidatingRowContent() {
        let store = AgentSessionSidebarUIStore()
        let thread = AgentSidebarThreadKey.session(id(1))
        let tabID = id(2)

        XCTAssertEqual(store.snapshot.rowContentRevision, 0)

        store.setThreadCollapsed(true, for: thread)
        store.clearCollapsedThreads()
        store.seedDefaultCollapsedThreads(eligibleKeys: [AgentSidebarThreadKey.session(id(3))])
        store.expandAllSidebarThreads(eligibleKeys: [thread])
        XCTAssertTrue(store.markRunStateAttention(tabID: tabID, state: .completed))
        XCTAssertTrue(store.clearRunStateAttention(tabID: tabID))
        XCTAssertTrue(store.markRunStateAttention(tabID: tabID, state: .failed))
        XCTAssertTrue(store.clearRunStateAttention(for: [tabID]))

        XCTAssertEqual(
            store.snapshot.rowContentRevision,
            0,
            "presentation-only sidebar state must not force a row rebuild"
        )
        XCTAssertGreaterThan(
            store.snapshot.revision,
            0,
            "presentation-only sidebar state must still re-project"
        )
    }

    /// `update(searchText:...)` and `refresh()` are the two remaining publish paths.
    /// Search/pagination stays presentation-only; `refresh()` is the single
    /// row-content invalidation path, used only after its caller's content
    /// fingerprint has already proven sidebar-visible content changed.
    func testSearchAndPaginationStayPresentationOnlyWhileRefreshInvalidatesRowContent() {
        let store = AgentSessionSidebarUIStore()

        store.update(searchText: "query", visibleSessionCount: 25, archivedVisibleSessionCount: 10)
        XCTAssertEqual(store.snapshot.searchText, "query")
        XCTAssertEqual(store.snapshot.rowContentRevision, 0)

        let revisionBeforeRefresh = store.snapshot.revision
        store.refresh()
        XCTAssertEqual(store.snapshot.rowContentRevision, 1)
        XCTAssertEqual(store.snapshot.revision, revisionBeforeRefresh + 1)

        // `refresh()` is a forced publish, so repeated calls keep invalidating.
        store.refresh()
        XCTAssertEqual(store.snapshot.rowContentRevision, 2)
    }

    private func id(_ value: Int) -> UUID {
        let suffix = String(format: "%012d", value)
        return UUID(uuidString: "00000000-0000-0000-0000-\(suffix)")!
    }
}

/// Sidebar filter tabs: All is the unchanged sidebar; the others narrow it.
@MainActor
final class AgentSidebarTabFilterTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    /// Live writer identities are process-global. Independent sidebar fixtures must not
    /// contend with sessions still draining from another test's view model.
    private let identityPrefix = String(UUID().uuidString.prefix(24))

    private func id(_ value: Int) -> UUID {
        UUID(uuidString: identityPrefix + String(format: "%012d", value))!
    }

    private func row(
        _ number: Int,
        parent: Int? = nil,
        depth: Int = 0,
        pinned: Bool = false,
        runState: AgentSessionRunState = .idle,
        laneCreator: Int? = nil
    ) -> AgentModeViewModel.SidebarSession {
        AgentModeViewModel.SidebarSession(
            id: id(number), tabID: id(number), title: "Session \(number)", lastUserMessageAt: base,
            activityDate: base, isPinned: pinned, sessionID: id(100 + number),
            parentSessionID: parent.map { id(100 + $0) }, createdByOverseerSessionID: laneCreator.map { id(100 + $0) },
            depth: depth, isMCPControlled: false,
            searchFieldSource: AgentSessionSearchFieldSource(title: "Session \(number)", runState: runState)
        )
    }

    func testAllTabReturnsRowsUnchanged() {
        let rows = [row(1), row(2, parent: 1, depth: 1), row(3, pinned: true)]
        let filtered = AgentModeViewModel.sidebarRows(rows, in: .all, needsUserTabIDs: [], overseerSessionIDs: [])
        XCTAssertEqual(filtered.map(\.id), rows.map(\.id))
    }

    func testPinnedTabKeepsPinnedRowsWithTheirParents() {
        let rows = [row(1), row(2, parent: 1, depth: 1, pinned: true), row(3), row(4, pinned: true)]
        let filtered = AgentModeViewModel.sidebarRows(rows, in: .pinned, needsUserTabIDs: [], overseerSessionIDs: [])
        XCTAssertEqual(filtered.map(\.id), [id(1), id(2), id(4)])
    }

    func testActiveTabKeepsRunningWaitingAndSessionsThatNeedTheUser() {
        let rows = [
            row(1, runState: .running), row(2, runState: .waitingForApproval), row(3, runState: .failed),
            row(4), row(5, parent: 4, depth: 1, runState: .waitingForUser)
        ]
        let filtered = AgentModeViewModel.sidebarRows(rows, in: .active, needsUserTabIDs: [id(3)], overseerSessionIDs: [])
        // 3 failed while the user was away; idle 4 stays as the parent of waiting 5.
        XCTAssertEqual(filtered.map(\.id), [id(1), id(2), id(3), id(4), id(5)])
        XCTAssertTrue(AgentModeViewModel.sidebarRows([row(6)], in: .active, needsUserTabIDs: [], overseerSessionIDs: []).isEmpty)
    }

    func testOverseersTabKeepsSessionsOverseeingOthers() {
        let rows = [row(1), row(2, laneCreator: 1), row(3), row(4)]
        let filtered = AgentModeViewModel.sidebarRows(rows, in: .overseers, needsUserTabIDs: [], overseerSessionIDs: [id(101), id(103)])
        XCTAssertEqual(filtered.map(\.id), [id(1), id(3)])
    }

    func testSelectingATabPublishesWithoutRebuildingRows() {
        let store = AgentSessionSidebarUIStore()
        let before = store.snapshot
        store.setSidebarTab(.active)
        XCTAssertEqual(store.snapshot.sidebarTab, .active)
        XCTAssertEqual(store.snapshot.rowContentRevision, before.rowContentRevision)
        XCTAssertGreaterThan(store.snapshot.revision, before.revision)
    }

    func testFilteredTabShowsMatchesInsideCollapsedThreadsAndAllTabKeepsCollapse() async {
        let viewModel = await makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Parent", lastModified: base, activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Pinned child", lastModified: base, isPinned: true, activeAgentSessionID: id(102))
        ]
        for (offset, tab) in tabs.enumerated() {
            let parentID = offset == 1 ? id(101) : nil
            let activityAt = base.addingTimeInterval(TimeInterval(-offset * 60))
            let session = await AgentSessionActor.run {
                let session = AgentModeViewModel.TabSession(tabID: tab.id)
                session.hasLoadedPersistedState = true
                session.lastActivityAt = activityAt
                if let parentID { session.parentSessionID = parentID }
                return session
            }
            let binding = await viewModel.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session)
            XCTAssertNotNil(binding)
            await viewModel.test_installLiveSession(session)
        }
        viewModel.ui.sessionSidebar.refresh()
        viewModel.ui.sessionSidebar.setThreadCollapsed(true, for: .key(sessionID: id(101), tabID: id(1)))
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(1)], "All keeps the collapse")

        viewModel.ui.sessionSidebar.setSidebarTab(.pinned)
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(1), id(2)])
        viewModel.ui.sessionSidebar.setSidebarTab(.all)
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(1)])
    }

    func testActiveTabExcludesUnseenCompletionsButKeepsUnseenFailures() async {
        let viewModel = await makeViewModel()
        let tabs = [
            ComposeTabState(id: id(1), name: "Finished", lastModified: base, activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Failed", lastModified: base, activeAgentSessionID: id(102))
        ]
        await installSessions(for: tabs, on: viewModel)
        XCTAssertTrue(viewModel.ui.sessionSidebar.markRunStateAttention(tabID: id(1), state: .completed))
        XCTAssertTrue(viewModel.ui.sessionSidebar.markRunStateAttention(tabID: id(2), state: .failed))

        viewModel.ui.sessionSidebar.setSidebarTab(.active)
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(2)])
    }

    func testCollapseControlFoldsTheSelectedFilterTabOnly() async {
        let viewModel = await makeViewModel()
        let tabs = pinnedThreadTabs()
        await installSessions(for: tabs, on: viewModel, childParent: id(101))

        viewModel.ui.sessionSidebar.setSidebarTab(.pinned)
        XCTAssertEqual(collapseState(viewModel, tabs: tabs), .canCollapse)
        viewModel.collapseAllSidebarThreads(for: tabs, currentTabID: nil)
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(1)])
        XCTAssertEqual(collapseState(viewModel, tabs: tabs), .canExpand)

        viewModel.ui.sessionSidebar.setSidebarTab(.all)
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(1), id(2)], "All keeps its own fold")

        viewModel.ui.sessionSidebar.setSidebarTab(.pinned)
        viewModel.expandAllSidebarThreads(for: tabs, currentTabID: nil)
        XCTAssertEqual(projection(viewModel, tabs: tabs).filteredSessions.map(\.tabID), [id(1), id(2)])
    }

    func testExpandingOneTabLeavesFoldsInOtherTabsAlone() async {
        let viewModel = await makeViewModel()
        let tabs = pinnedThreadTabs()
        await installSessions(for: tabs, on: viewModel, childParent: id(101))
        let allKey = AgentSidebarThreadKey.key(sessionID: id(101), tabID: id(1))
        viewModel.ui.sessionSidebar.setThreadCollapsed(true, for: allKey)

        viewModel.ui.sessionSidebar.setSidebarTab(.pinned)
        viewModel.collapseAllSidebarThreads(for: tabs, currentTabID: nil)
        viewModel.expandAllSidebarThreads(for: tabs, currentTabID: nil)

        XCTAssertEqual(viewModel.ui.sessionSidebar.snapshot.collapsedThreadKeys, [allKey])
    }

    func testCollapseControlFoldsOverseerGroupsInTheOverseersTab() async {
        let viewModel = await makeViewModel()
        let tabs = pinnedThreadTabs()
        await installSessions(for: tabs, on: viewModel, childCreator: id(101))

        viewModel.ui.sessionSidebar.setSidebarTab(.overseers)
        XCTAssertEqual(collapseState(viewModel, tabs: tabs), .canCollapse)
        viewModel.collapseAllSidebarThreads(for: tabs, currentTabID: nil)
        XCTAssertEqual(projection(viewModel, tabs: tabs).overseerRenderedRows?.map(\.session.tabID), [id(1)])
        XCTAssertEqual(collapseState(viewModel, tabs: tabs), .canExpand)
        viewModel.expandAllSidebarThreads(for: tabs, currentTabID: nil)
        XCTAssertEqual(projection(viewModel, tabs: tabs).overseerRenderedRows?.map(\.session.tabID), [id(1), id(2)])
    }

    func testCollapseControlIsUnavailableWhenNothingCanFoldOrWhileSearching() async {
        let viewModel = await makeViewModel()
        let tabs = [ComposeTabState(id: id(1), name: "Solo", lastModified: base, activeAgentSessionID: id(101))]
        await installSessions(for: tabs, on: viewModel)
        for tab in AgentSidebarTab.allCases {
            viewModel.ui.sessionSidebar.setSidebarTab(tab)
            XCTAssertEqual(collapseState(viewModel, tabs: tabs), .unavailable, "\(tab) has nothing to fold")
        }

        var threaded = pinnedThreadTabs()
        // This second live model is a different fixture, not a replica of the first writer.
        for index in threaded.indices {
            threaded[index].activeAgentSessionID = UUID()
        }
        let threadedModel = await makeViewModel()
        await installSessions(for: threaded, on: threadedModel, childParent: threaded[0].activeAgentSessionID)
        XCTAssertEqual(collapseState(threadedModel, tabs: threaded, search: "Parent"), .unavailable)
    }

    func testArchivedSessionsAppearOnlyOnTheAllTabWithOrWithoutSearch() async {
        let viewModel = await makeViewModel()
        let tab = ComposeTabState(id: id(1), name: "Archived work", lastModified: base, isPinned: true, activeAgentSessionID: id(101))
        let stashed = StashedTab(id: id(50), tab: tab, stashedAt: base)
        let entry = AgentSessionIndexEntry(
            id: id(101), tabID: id(1), name: "Archived work",
            lastUserMessageAt: base, savedAt: base, lastRunStateRaw: nil,
            itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil,
            autoEditEnabled: false, parentSessionID: nil, hasUnknownConversationContent: false,
            isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: []
        )
        let workspace = WorkspaceModel(id: id(900), dateModified: base, name: "W", repoPaths: [], lastUsed: base, composeTabs: [])
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot([entry.id: entry], owner: owner, latestOwner: owner, activeWorkspace: workspace)

        func archivedRows() -> [UUID] {
            viewModel.sidebarListProjection(
                workspaceID: workspace.id, composeTabs: [], stashedTabs: [stashed], currentTabID: nil,
                sidebarSnapshot: viewModel.ui.sessionSidebar.snapshot, archivedSessionsExpanded: true,
                showComposeTabsWithoutAgentSessions: true
            ).pagedArchivedSessionTabsForRows.map(\.id)
        }
        for search in ["", "Archived"] {
            viewModel.setSessionSidebarSearchText(search)
            viewModel.ui.sessionSidebar.setSidebarTab(.all)
            XCTAssertEqual(archivedRows(), [id(50)], "All includes archives, search '\(search)'")
            for tab in [AgentSidebarTab.active, .pinned, .overseers] {
                viewModel.ui.sessionSidebar.setSidebarTab(tab)
                XCTAssertTrue(archivedRows().isEmpty, "\(tab) promises only its own sessions, search '\(search)'")
            }
        }
    }

    func testActiveTabFollowsLiveRunStateWithoutARowRebuild() async {
        let viewModel = await makeViewModel()
        let tab = ComposeTabState(id: id(1), name: "Worker", lastModified: base, activeAgentSessionID: id(101))
        let session = await AgentSessionActor.run {
            let session = AgentModeViewModel.TabSession(tabID: tab.id)
            session.hasLoadedPersistedState = true
            return session
        }
        let binding = await viewModel.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session)
        XCTAssertNotNil(binding)
        await viewModel.test_installLiveSession(session)
        viewModel.ui.sessionSidebar.refresh()
        viewModel.ui.sessionSidebar.setSidebarTab(.active)
        XCTAssertTrue(projection(viewModel, tabs: [tab]).filteredSessions.isEmpty)

        await AgentSessionActor.run { session.runState = .running }
        XCTAssertEqual(projection(viewModel, tabs: [tab]).filteredSessions.map(\.tabID), [id(1)])
        await AgentSessionActor.run { session.runState = .completed }
        XCTAssertTrue(projection(viewModel, tabs: [tab]).filteredSessions.isEmpty)
    }

    /// A parent with one pinned child, so the Pinned tab shows a two-row thread.
    private func pinnedThreadTabs() -> [ComposeTabState] {
        [
            ComposeTabState(id: id(1), name: "Parent", lastModified: base, isPinned: true, activeAgentSessionID: id(101)),
            ComposeTabState(id: id(2), name: "Child", lastModified: base, isPinned: true, activeAgentSessionID: id(102))
        ]
    }

    private func installSessions(
        for tabs: [ComposeTabState],
        on viewModel: AgentModeViewModel,
        childParent: UUID? = nil,
        childCreator: UUID? = nil
    ) async {
        for (offset, tab) in tabs.enumerated() {
            let activityAt = base.addingTimeInterval(TimeInterval(-offset * 60))
            let session = await AgentSessionActor.run {
                let session = AgentModeViewModel.TabSession(tabID: tab.id)
                session.hasLoadedPersistedState = true
                session.lastActivityAt = activityAt
                if offset > 0 {
                    session.parentSessionID = childParent
                    session.createdByOverseerSessionID = childCreator
                }
                return session
            }
            let binding = await viewModel.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session)
            XCTAssertNotNil(binding)
            await viewModel.test_installLiveSession(session)
        }
        viewModel.ui.sessionSidebar.refresh()
    }

    private func collapseState(
        _ viewModel: AgentModeViewModel,
        tabs: [ComposeTabState],
        search: String = ""
    ) -> AgentModeViewModel.SidebarCollapseAllState {
        viewModel.sidebarCollapseAllState(for: tabs, currentTabID: nil, searchText: search)
    }

    private func projection(
        _ viewModel: AgentModeViewModel,
        tabs: [ComposeTabState]
    ) -> AgentModeViewModel.SidebarListProjection {
        viewModel.sidebarListProjection(
            workspaceID: nil,
            composeTabs: tabs,
            stashedTabs: [],
            currentTabID: nil,
            sidebarSnapshot: viewModel.ui.sessionSidebar.snapshot,
            archivedSessionsExpanded: false,
            showComposeTabsWithoutAgentSessions: true
        )
    }

    private func makeViewModel() async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWindowID: -1408,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Sidebar tab tests must not start a Codex session")
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }
}

/// Overseers tab: one-level overseer groups, duplicates allowed, no nested overseers.
@MainActor
final class AgentSidebarOverseerSectionBuilderTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
    }

    /// Row `n`: tab `id(n)`, session `id(100 + n)`; larger `minutes` = older.
    private func row(_ number: Int, minutes: Int = 0, pinned: Bool = false, lane: Int? = nil) -> AgentModeViewModel.SidebarSession {
        AgentModeViewModel.SidebarSession(
            id: id(number), tabID: id(number), title: "S\(number)",
            lastUserMessageAt: base.addingTimeInterval(TimeInterval(-minutes * 60)),
            activityDate: base, isPinned: pinned, sessionID: id(100 + number), parentSessionID: nil,
            createdByOverseerSessionID: lane.map { id(100 + $0) }, depth: 0, isMCPControlled: false,
            searchFieldSource: AgentSessionSearchFieldSource(title: "S\(number)")
        )
    }

    private func links(_ pairs: [(Int, Int)]) -> Set<AgentSidebarOverseerRelation> {
        Set(pairs.map { AgentSidebarOverseerRelation(overseerSessionID: id(100 + $0.0), overseenSessionID: id(100 + $0.1)) })
    }

    private func layout(
        _ rows: [AgentModeViewModel.SidebarSession],
        _ relations: Set<AgentSidebarOverseerRelation>,
        search: Set<Int>? = nil,
        collapsed: Set<AgentSidebarThreadKey> = [],
        current: Int? = nil
    ) -> (rows: [String], unique: [Int], presentation: AgentSidebarOverseerPresentation) {
        let presentation = AgentSidebarOverseerSectionBuilder.build(
            rows: rows,
            relations: relations,
            matchesSearch: search.map { numbers in { row in numbers.contains { self.id($0) == row.tabID } } },
            collapsedKeys: collapsed,
            currentTabID: current.map(id),
            attentionTabIDs: []
        )
        let number: (UUID) -> Int = { tabID in (0 ... 99).first { self.id($0) == tabID } ?? -1 }
        let rendered = presentation.renderedRows.map { item in
            (item.showsHeader ? "[\(item.headerTitle)]" : "") + "\(number(item.session.tabID)):\(item.session.depth)"
        }
        return (rendered, presentation.orderedUniqueSessions.map { number($0.tabID) }, presentation)
    }

    func testOneToManyAndManyToOneRepeatSharedSessionsUnderEachOverseer() {
        // 1 oversees 3 and 4; 2 oversees 4. Newest first: 1, 2, 3, 4.
        let rows = [row(1, minutes: 0), row(2, minutes: 1), row(3, minutes: 2), row(4, minutes: 3)]
        let result = layout(rows, links([(1, 3), (1, 4), (2, 4)]))
        XCTAssertEqual(result.rows, ["[Overseers]1:0", "3:1", "4:1", "2:0", "4:1"])
        XCTAssertEqual(result.unique, [1, 3, 4, 2], "each session counts once for selection and navigation")
        let ids = result.presentation.renderedRows.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "every occurrence has its own identity")
    }

    func testOverseerOfAnOverseerDoesNotNestDeeper() {
        // 1 oversees 2; 2 oversees 3. 2 gets its own group and is a plain child under 1.
        let result = layout([row(1), row(2, minutes: 1), row(3, minutes: 2)], links([(1, 2), (2, 3)]))
        XCTAssertEqual(result.rows, ["[Overseers]1:0", "2:1", "2:0", "3:1"])
    }

    func testMutualLinksShowEachUnderTheOther() {
        let result = layout([row(1), row(2, minutes: 1)], links([(1, 2), (2, 1)]))
        XCTAssertEqual(result.rows, ["[Overseers]1:0", "2:1", "2:0", "1:1"])
    }

    func testLaneAndLiveLinkToTheSameCreatorListTheChildOnce() {
        let rows = [row(1), row(2, minutes: 1, lane: 1)]
        let relations = links([(1, 2)]).union(links([(1, 2)]))
        XCTAssertEqual(layout(rows, relations).rows, ["[Overseers]1:0", "2:1"])
    }

    func testOverseenWithoutVisibleOverseerTrailsInElsewhere() {
        // 9 is not a row (other workspace / archived). 5 has no relationship and is excluded.
        let rows = [row(1), row(2, minutes: 1), row(3, minutes: 2), row(5, minutes: 3)]
        let result = layout(rows, links([(1, 2), (9, 3), (9, 2)]))
        XCTAssertEqual(result.rows, ["[Overseers]1:0", "2:1", "[Overseen elsewhere]3:0"])
    }

    func testPinnedOverseersLeadAndChildrenAreNewestFirst() {
        let rows = [row(1), row(2, minutes: 5, pinned: true), row(3, minutes: 10), row(4, minutes: 1)]
        let result = layout(rows, links([(1, 3), (1, 4), (2, 3)]))
        XCTAssertEqual(result.rows, ["[Overseers]2:0", "3:1", "1:0", "4:1", "3:1"])
    }

    func testSearchShowsMatchingOverseerWithAllChildrenOrOnlyMatchingChildren() {
        let rows = [row(1), row(2, minutes: 1), row(3, minutes: 2), row(4, minutes: 3)]
        let relations = links([(1, 3), (1, 4), (2, 4)])
        XCTAssertEqual(layout(rows, relations, search: [1]).rows, ["[Overseers]1:0", "3:1", "4:1"])
        XCTAssertEqual(layout(rows, relations, search: [4]).rows, ["[Overseers]1:0", "4:1", "2:0", "4:1"])
    }

    func testFoldedGroupHidesChildrenUnlessItHoldsTheCurrentSession() {
        let rows = [row(1), row(2, minutes: 1), row(3, minutes: 2)]
        let folded: Set<AgentSidebarThreadKey> = [.overseerGroup(id(1))]
        let result = layout(rows, links([(1, 2), (1, 3)]), collapsed: folded)
        XCTAssertEqual(result.rows, ["[Overseers]1:0"])
        XCTAssertEqual(result.presentation.renderedRows.first?.session.hiddenThreadDescendantCount, 2)
        XCTAssertEqual(layout(rows, links([(1, 2), (1, 3)]), collapsed: folded, current: 3).rows.count, 3)
        XCTAssertEqual(layout(rows, links([(1, 2), (1, 3)]), search: [2], collapsed: folded).rows, ["[Overseers]1:0", "2:1"])
    }

    func testOverseersTabProjectionUsesOccurrencesAndAllTabIsUntouched() async {
        let viewModel = AgentModeViewModel(
            testWindowID: -1409,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("no provider") },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        let tabs = (1 ... 3).map { ComposeTabState(id: id($0), name: "Session \($0)", lastModified: base, activeAgentSessionID: id(100 + $0)) }
        for (offset, tab) in tabs.enumerated() {
            let creatorID = offset > 0 ? id(101) : nil
            let activityAt = base.addingTimeInterval(TimeInterval(-offset * 60))
            let session = await AgentSessionActor.run {
                let session = AgentModeViewModel.TabSession(tabID: tab.id)
                session.hasLoadedPersistedState = true
                session.lastActivityAt = activityAt
                if let creatorID { session.createdByOverseerSessionID = creatorID }
                return session
            }
            let binding = await viewModel.test_installPersistentSessionBinding(sessionID: tab.activeAgentSessionID, on: session)
            XCTAssertNotNil(binding)
            await viewModel.test_installLiveSession(session)
        }
        viewModel.ui.sessionSidebar.refresh()
        func project() -> AgentModeViewModel.SidebarListProjection {
            viewModel.sidebarListProjection(
                workspaceID: nil, composeTabs: tabs, stashedTabs: [], currentTabID: nil,
                sidebarSnapshot: viewModel.ui.sessionSidebar.snapshot, archivedSessionsExpanded: false,
                showComposeTabsWithoutAgentSessions: true
            )
        }
        let all = project()
        XCTAssertNil(all.overseerRenderedRows)
        XCTAssertTrue(all.filteredSessions.allSatisfy { $0.depth == 0 }, "All keeps the ordinary sidebar")

        viewModel.ui.sessionSidebar.setSidebarTab(.overseers)
        let overseers = project()
        XCTAssertEqual(overseers.overseerRenderedRows?.map(\.session.depth), [0, 1, 1])
        XCTAssertEqual(overseers.renderedSelectionOrder, [id(1), id(2), id(3)].map { .active(tabID: $0) })
        XCTAssertEqual(
            viewModel.adjacentSidebarSessionTabID(from: id(1), forward: true, in: tabs, currentTabID: nil),
            id(2)
        )
        viewModel.ui.sessionSidebar.toggleThreadCollapse(.overseerGroup(id(1)))
        XCTAssertEqual(project().overseerRenderedRows?.count, 1)
        viewModel.ui.sessionSidebar.setSidebarTab(.all)
        XCTAssertNil(project().overseerRenderedRows)
        XCTAssertFalse(viewModel.ui.sessionSidebar.snapshot.collapsedThreadKeys.contains(.session(id(101))))
    }
}

// MARK: - AgentUISnapshotDecouplingTests

@MainActor
final class AgentUISnapshotDecouplingTests: XCTestCase {
    func testSidebarSessionBuilderUsesValueSnapshotsWithoutLiveSessions() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let parentTabID = UUID(), parentSessionID = UUID(), childTabID = UUID(), childSessionID = UUID()
        let parentTab = ComposeTabState(id: parentTabID, name: "Parent Thread", lastModified: now.addingTimeInterval(-60), activeAgentSessionID: parentSessionID)
        let childTab = ComposeTabState(id: childTabID, name: "Child Worker", lastModified: now.addingTimeInterval(-30), activeAgentSessionID: childSessionID)
        let worktreeSummary = AgentSessionWorktreeBindingSummary(
            id: "wt-1", repositoryID: "repo-1", repoKey: "repo-1",
            logicalRootPath: "/tmp/repo", logicalRootName: "repo",
            worktreeID: "wt-1", worktreeRootPath: "/tmp/repo-wt",
            worktreeName: "feature", branch: "feat/ui-snapshots", visualLabel: "feature", boundAt: now
        )
        let snapshots: [UUID: AgentSidebarLiveSessionSnapshot] = [
            parentTabID: AgentSidebarLiveSessionSnapshot(
                tabID: parentTabID, activeAgentSessionID: parentSessionID, hasLoadedPersistedState: true,
                hasItems: true, runState: .running, lastActivityAt: now, lastUserMessageAt: now,
                worktreeBindingSummaries: [worktreeSummary]
            ),
            childTabID: AgentSidebarLiveSessionSnapshot(
                tabID: childTabID, activeAgentSessionID: childSessionID, hasLoadedPersistedState: true,
                parentSessionID: parentSessionID, hasTranscriptTurns: true, runState: .waitingForApproval,
                lastActivityAt: now.addingTimeInterval(10), lastUserMessageAt: now.addingTimeInterval(10)
            )
        ]

        let rows = AgentModeSidebarSessionBuilder(
            allTabs: [parentTab, childTab], rowTabs: [parentTab, childTab],
            sessionSnapshots: snapshots,
            authoritativeSessionIDByTabID: [parentTabID: parentSessionID, childTabID: childSessionID],
            sessionIndex: [:], sessionListSortDates: [:], restoreBaseline: nil, mcpControlledTabIDs: []
        ).build()

        XCTAssertEqual(rows.map(\.tabID), [parentTabID, childTabID])
        XCTAssertEqual(rows[0].depth, 0)
        XCTAssertEqual(rows[1].depth, 1)
        XCTAssertEqual(rows[1].parentSessionID, parentSessionID)
        XCTAssertTrue(rows[0].canStash)
        XCTAssertTrue(rows[1].canStash)
        XCTAssertEqual(rows[0].worktree?.branch, "feat/ui-snapshots")
        XCTAssertEqual(rows[0].searchFieldSource.runState, .running)
        XCTAssertEqual(rows[1].searchFieldSource.runState, .waitingForApproval)
    }

    func testStatusPillsCodexWindowPropsAndStoreDecoupledFromLiveSession() throws {
        final class IdentityBox {}
        let box = IdentityBox()
        let tabID = UUID(), sessionID = UUID()
        let binding = AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: sessionID, workspaceID: UUID())

        let snapshot = AgentStatusPillsSessionSnapshot(
            tabID: tabID, sessionIdentity: ObjectIdentifier(box),
            activeAgentSessionID: sessionID, persistentSessionBindingIdentity: binding,
            selectedAgent: .codexExec, runState: .running, hasLoadedPersistedState: true,
            codexContextWindowSelection: .tokens1M
        )
        let codexProps = try XCTUnwrap(AgentCodexWindowProps(snapshot: snapshot))
        XCTAssertEqual(codexProps.sessionIdentity, ObjectIdentifier(box))
        XCTAssertEqual(codexProps.binding, binding)
        XCTAssertEqual(codexProps.selection, .tokens1M)
        XCTAssertTrue(codexProps.isBusy)

        let blockedSnapshot = AgentStatusPillsSessionSnapshot(
            tabID: tabID, sessionIdentity: ObjectIdentifier(box),
            selectedAgent: .codexExec, hasLoadedPersistedState: true,
            operationAdmissionFailureMessage: "Session is loading."
        )
        XCTAssertNil(AgentCodexWindowProps(snapshot: blockedSnapshot))

        let store = AgentStatusPillsUIStore()
        var next = AgentStatusPillsSnapshot.empty
        next.codexWindow = codexProps
        store.update(next)
        XCTAssertEqual(store.snapshot.codexWindow, codexProps)
        XCTAssertEqual(store.revision, 1)
    }

    func testOracleBackgroundCancelTargetValueTokenDoesNotRetainSessionAndRejectsMismatchedTokens() {
        let workspaceID = UUID(), tabID = UUID(), sessionID = UUID()
        let owner = OracleBackgroundInvocationRegistry.Owner(
            workspaceID: workspaceID,
            binding: AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID)
        )
        let epoch = UUID(), tokenA = UUID(), tokenB = UUID()

        let first = OracleBackgroundCancelTarget(owner: owner, epoch: epoch, sessionToken: tokenA)
        let matching = OracleBackgroundCancelTarget(owner: owner, epoch: epoch, sessionToken: tokenA)
        let mismatched = OracleBackgroundCancelTarget(owner: owner, epoch: epoch, sessionToken: tokenB)

        XCTAssertNil(first.session)
        XCTAssertEqual(first, matching)
        XCTAssertNotEqual(first, mismatched)
    }

    func testComposerProjectionRunInteractionAndSidebarRunStateOperateOnValueSnapshots() {
        let vm = AgentModeViewModel(
            testWorkspacePath: nil,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Projection must not launch a provider") },
            headlessProviderFactory: { _, _ in UnsupportedHeadlessAgentProvider(reason: "projection only") }
        )
        vm.test_setSuppressesAgentSessionPersistence(true)

        let foregroundTabID = UUID(), backgroundTabID = UUID()
        vm.test_setCurrentTabIDOverride(foregroundTabID)

        let queued = AgentQueuedComposerMessageProps(
            id: UUID(), displayText: "Follow up", attachmentCount: 0, taggedFileCount: 0,
            workflowName: nil, isReserved: false, canPromoteNow: true, sendsWhenReady: false
        )
        let composerSnapshot = AgentComposerSessionSnapshot(
            tabID: backgroundTabID,
            selectedAgent: .codexExec,
            selectedModelRaw: AgentModelCatalog.defaultModelRaw(for: .codexExec),
            selectedReasoningEffortRaw: nil,
            runState: .running,
            isMCPControlledOrOriginated: false,
            imageAttachmentNotice: nil,
            pendingFileAttachments: [],
            pendingTaggedFileAttachments: [],
            permissionProfile: .userConfigured,
            parentSessionID: nil,
            autoEditEnabled: true,
            draftText: "Draft text from snapshot",
            hasSelectedWorkflow: true,
            acpModelParameterSelections: [],
            bindingTransitionInProgress: false,
            isCodexComputerUseArmed: true,
            isCodexComputerUseBusy: false,
            hasComposerStartCancellation: false,
            operationAdmissionFailureMessage: "Waiting for restore",
            isPreparingInitialWorktree: false,
            isChangingExecutionLocation: false,
            isOwnedByCurrentViewModel: true,
            claudeEffortLevel: nil,
            canQueueWhileRunning: true,
            queuedMessages: [queued]
        )

        let props = AgentComposerProjection.props(
            vm: vm, subject: .tab(backgroundTabID), tabID: backgroundTabID, sessionSnapshot: composerSnapshot
        )
        XCTAssertTrue(vm.sessions.isEmpty, "Snapshot-based composer projection must not allocate live sessions")
        XCTAssertEqual(props.selectedAgent, .codexExec)
        XCTAssertTrue(props.isAgentBusy)
        XCTAssertTrue(props.computerUse.isVisible)
        XCTAssertTrue(props.computerUse.isOn)
        XCTAssertEqual(props.submitDisabledReason, "Waiting for restore")
        XCTAssertEqual(props.draftText, "Draft text from snapshot")
        XCTAssertTrue(props.hasSelectedWorkflow)
        XCTAssertTrue(props.canQueueWhileRunning)
        XCTAssertEqual(props.queuedMessages, [queued])

        vm.observeSidebarRunStateTransition(tabID: backgroundTabID, runState: .running)
        XCTAssertNil(vm.ui.sessionSidebar.attentionRunState(for: backgroundTabID))
        vm.observeSidebarRunStateTransition(tabID: backgroundTabID, runState: .completed)
        XCTAssertEqual(vm.ui.sessionSidebar.attentionRunState(for: backgroundTabID), .completed)
        XCTAssertTrue(vm.sessions.isEmpty)

        let runID = UUID(), sessionID = UUID(), attemptID = UUID()
        let interactionSnapshot = vm.makeRunInteractionUISnapshot(
            sessionSnapshot: AgentRunInteractionSessionSnapshot(
                activeRunID: runID, activeAgentSessionID: sessionID,
                activeRunAttemptID: attemptID, latestUserSequenceIndex: 7
            )
        )
        XCTAssertEqual(interactionSnapshot.activeRunID, runID)
        XCTAssertEqual(interactionSnapshot.activeAgentSessionID, sessionID)
        XCTAssertEqual(interactionSnapshot.activeRunAttemptID, attemptID)
        XCTAssertEqual(interactionSnapshot.latestUserSequenceIndex, 7)
    }

    func testRemoteTranscriptRevisionTrackerSupportsIncarnationValueTokens() {
        let tracker = RemoteTranscriptRevisionTracker()
        let sessionID = UUID(), incarnation = UUID()
        let timestamp = Date(timeIntervalSinceReferenceDate: 1000)

        func makeTranscript(text: String) -> AgentTranscript {
            let request = AgentChatItem(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                timestamp: timestamp, kind: .user, text: "Hello", sequenceIndex: 0
            )
            let reply = AgentTranscriptActivity(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                timestamp: timestamp.addingTimeInterval(1), sequenceIndex: 1,
                role: .assistant, itemKind: .assistant, text: text,
                isSubstantiveAssistant: true, sealsAssistantBoundary: true
            )
            return AgentTranscript(
                turns: [AgentTranscriptTurn(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
                    request: AgentTranscriptRequestAnchor(from: request),
                    responseSpans: [AgentTranscriptProviderResponseSpan(startedAt: timestamp, activities: [reply])],
                    conclusionActivityID: reply.id, startedAt: timestamp, lastActivityAt: reply.timestamp
                )],
                nextSequenceIndex: 2
            )
        }

        XCTAssertEqual(
            tracker.observeLive(sessionID: sessionID, transcript: makeTranscript(text: "First"), mutationRevision: 1, ownerToken: .incarnation(incarnation)),
            1
        )
        XCTAssertEqual(
            tracker.observeLive(sessionID: sessionID, transcript: makeTranscript(text: "Cached"), mutationRevision: 1, ownerToken: .incarnation(incarnation)),
            1
        )
        XCTAssertEqual(
            tracker.observeLive(sessionID: sessionID, transcript: makeTranscript(text: "Second"), mutationRevision: 2, ownerToken: .incarnation(incarnation)),
            2
        )
    }

    func testUIStoreSnapshotProjectionsWithBlockedMainActor() throws {
        throw XCTSkip("Skipped until W4 switches session actors off @MainActor")
    }
}
