import AppKit
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptWorkspaceCore
import SwiftUI
import XCTest

/// Regression coverage for the crash-relaunch session clobber:
/// `windowSessions.json` writes requested while the startup restore session is
/// still loading or applying must be deferred, not written, so a crash-surviving
/// snapshot (and the workspace whose agent/oracle settings it points at) is not
/// overwritten by the transient default/system-workspace startup state.
final class WindowSessionRestorePersistenceGateTests: XCTestCase {
    func testAbandonedEntriesNeverProveAbsenceAfterPendingWindowExecutionFinishes() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.finishRestoreSessionLoad(pendingEntryCount: 1)
        gate.abandonPendingRestoreEntries()
        XCTAssertEqual(gate.oversightTopologyState(hasPendingWindowExecution: true, abandonedEntryCount: 1), .pending)
        let settled = gate.oversightTopologyState(hasPendingWindowExecution: false, abandonedEntryCount: 1)
        XCTAssertEqual(settled, .incompleteLeftoversAbandoned(count: 1))
        XCTAssertFalse(settled.provesAbsence)
    }

    @MainActor
    func testUnknownOriginBlocksReplacementWithoutChangingSavedFailureOrFocus() async {
        let coordinator = WindowRestoreCoordinator(configuration: .init(launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }
        var entry = WindowSessionEntry(
            windowKind: .standard, workspaceID: UUID(), workspaceName: nil,
            isEphemeral: false, primaryRepoPath: nil, lastFocused: true, restoreFailureCount: 2
        )
        entry.sceneID = UUID()
        let settled = expectation(description: "protected row")
        coordinator.onPhaseChange = { if case .settled = $0 { settled.fulfill() } }
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.observeScene(.init(initial: nil, stateInitial: nil), windowID: 12) {}
        XCTAssertFalse(coordinator.windowRegistered(windowID: 12, intent: nil))
        coordinator.openWindow = { _ in XCTFail("Ambiguous launch must fence recovery") }
        coordinator.finishLoading(entries: [entry])
        coordinator.nativeRestorationFinished()
        await fulfillment(of: [settled], timeout: 3)
        XCTAssertEqual(coordinator.phase, .settled(.incomplete(unopened: 1)))
        XCTAssertEqual(coordinator.preservedEntries, [entry])
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["blocked"], 1)
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["failed"], 0)
        XCTAssertFalse(coordinator.persistenceGate.isRestoreInProgress)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 12, key: nil, decoded: false), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 13, key: nil, decoded: false), .ordinary)
    }

    func testIdleGateAllowsImmediatePersistAndHasNothingToFlush() {
        var gate = WindowSessionRestorePersistenceGate()

        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertTrue(gate.shouldPersistNow(reason: "registerWindow"))
        XCTAssertNil(gate.deferredPersistReason)
        XCTAssertNil(gate.takeFlushableDeferredReason())
    }

    func testPersistRequestsDuringSessionLoadAreDeferredUntilLoadFinishes() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()

        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertFalse(gate.shouldPersistNow(reason: "registerWindow"))
        XCTAssertFalse(gate.shouldPersistNow(reason: "focusChanged:true"))
        // Latest deferred reason wins; the flush recaptures current state anyway.
        XCTAssertEqual(gate.deferredPersistReason, "focusChanged:true")
        // Still loading: nothing may flush yet.
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoreSessionLoad(pendingEntryCount: 0)

        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "focusChanged:true")
        // The deferred request is consumed exactly once.
        XCTAssertNil(gate.takeFlushableDeferredReason())
    }

    func testPersistRequestsDeferredWhileAnyWindowRestoreIsInFlight() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()
        gate.finishRestoreSessionLoad(pendingEntryCount: 2)

        // Both entries are handed to their registered windows.
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(1)
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(2)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)

        // Load finished but two windows are still applying their restore entries.
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertFalse(gate.shouldPersistNow(reason: "workspaceSwitch"))
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoringWindow(1)
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoringWindow(2)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "workspaceSwitch")
    }

    func testLeftoverRestoreEntriesForUnregisteredWindowsKeepPersistsDeferred() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()

        // Two-window crash snapshot, but only window 1 has registered so far.
        gate.finishRestoreSessionLoad(pendingEntryCount: 2)
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(1)

        // Window 1 finishes restoring; its focus/workspace-switch persists must NOT
        // write a partial one-window snapshot while window 2's entry is unclaimed.
        gate.finishRestoringWindow(1)
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 1)
        XCTAssertFalse(gate.shouldPersistNow(reason: "workspaceSwitch"))
        XCTAssertNil(gate.takeFlushableDeferredReason())

        // Window 2 registers late and consumes the leftover entry.
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(2)
        XCTAssertTrue(gate.isRestoreInProgress)
        XCTAssertNil(gate.takeFlushableDeferredReason())

        gate.finishRestoringWindow(2)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "workspaceSwitch")
    }

    func testAbandoningLeftoverRestoreEntriesReleasesGateAndConsumeClampsAtZero() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoreSessionLoad()
        gate.finishRestoreSessionLoad(pendingEntryCount: 1)

        // The entry's window never re-registers; persists stay deferred meanwhile.
        XCTAssertFalse(gate.shouldPersistNow(reason: "focusChanged:true"))
        XCTAssertNil(gate.takeFlushableDeferredReason())

        // The grace valve abandons the leftover entry and reopens persistence.
        gate.abandonPendingRestoreEntries()
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "focusChanged:true")

        // A late hand-off after abandonment must not underflow the pending count.
        gate.consumePendingRestoreEntry()
        XCTAssertEqual(gate.pendingRestoreEntryCount, 0)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertTrue(gate.shouldPersistNow(reason: "workspaceSwitch"))
    }

    func testSnapshotKeepsUnclaimedEntriesWhenALiveWindowCloses() {
        func entry(name: String, instance: Int) -> WindowSessionEntry {
            WindowSessionEntry(
                windowKind: .standard,
                workspaceID: UUID(),
                workspaceName: name,
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: false,
                workspaceInstanceNumber: instance,
                mcpToolsEnabled: true
            )
        }

        let live = entry(name: "Live", instance: 1)
        let closing = entry(name: "Closing", instance: 2)
        let unclaimed = entry(name: "Unclaimed", instance: 3)
        let snapshot = WindowSessionSnapshotBuilder.build(
            version: 4,
            candidates: [
                WindowSessionCaptureCandidate(windowID: 1, entry: live),
                WindowSessionCaptureCandidate(windowID: 2, entry: closing)
            ],
            excludedWindowIDs: [2],
            unclaimedRestoreEntries: [unclaimed]
        )

        XCTAssertEqual(snapshot.windows.map(\.workspaceID), [live.workspaceID, unclaimed.workspaceID])
        XCTAssertEqual(snapshot.windows.last?.workspaceInstanceNumber, 3)
        XCTAssertEqual(snapshot.windows.last?.mcpToolsEnabled, true)
    }

    #if DEBUG
        @MainActor
        func testLiveSwitchCannotTakeAnUnclaimedRestoreNumber() {
            let sessionURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("windowSessions-\(UUID().uuidString).json")
            let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: sessionURL)
            let target = WorkspaceModel(name: "Saved", repoPaths: [])
            let outgoing = WorkspaceModel(name: "Outgoing", repoPaths: [])
            let returningID = WindowState.reserveWindowIDForTesting()
            let freshID = WindowState.reserveWindowIDForTesting()
            let restoredID = WindowState.reserveWindowIDForTesting()

            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: returningID, to: target), 1)
            manager.recordWorkspaceSwitch(forWindowID: returningID, to: outgoing)
            let unclaimed = WindowSessionEntry(
                windowKind: .standard,
                workspaceID: target.id,
                workspaceName: target.name,
                isSystemWorkspace: false,
                isEphemeral: false,
                primaryRepoPath: nil,
                lastFocused: false,
                workspaceInstanceNumber: 1
            )
            manager.preseedInstanceNumberStateForTesting(from: WindowSessionSnapshot(version: 4, windows: [unclaimed]))
            manager.setUnclaimedRestoreEntriesForTesting([unclaimed])

            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: returningID, to: target), 2)
            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: freshID, to: target), 3)
            manager.setUnclaimedRestoreEntriesForTesting([])
            XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: restoredID, to: target), 1)
        }
    #endif

    func testWindowClosedMidRestoreReleasesGateAndUnknownWindowFinishIsHarmless() {
        var gate = WindowSessionRestorePersistenceGate()
        gate.beginRestoringWindow(7)
        XCTAssertFalse(gate.shouldPersistNow(reason: "unregisterWindow:7"))

        // Unregistering a window mid-restore must not leave the gate held forever.
        gate.finishRestoringWindow(7)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "unregisterWindow:7")

        // Finishing a window that never began restoring stays inert.
        gate.finishRestoringWindow(42)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertNil(gate.takeFlushableDeferredReason())
        XCTAssertTrue(gate.shouldPersistNow(reason: "focusChanged:false"))
    }

    func testCrashRelaunchSequenceNeverAllowsPersistBeforeRestoreCompletes() {
        var gate = WindowSessionRestorePersistenceGate()

        // 1. App init kicks off the async session load before any window registers.
        gate.beginRestoreSessionLoad()

        // 2. First window registers while the load is still pending; its snapshot
        //    would capture the default/system workspace and clobber the crash snapshot.
        XCTAssertFalse(gate.shouldPersistNow(reason: "registerWindow"))

        // 3. Load completes: the entry is counted, then handed to the window.
        gate.finishRestoreSessionLoad(pendingEntryCount: 1)
        gate.consumePendingRestoreEntry()
        gate.beginRestoringWindow(1)
        XCTAssertTrue(gate.isRestoreInProgress)

        // 4. Startup noise (focus, initial workspace activation) keeps deferring.
        XCTAssertFalse(gate.shouldPersistNow(reason: "focusChanged:true"))

        // 5. Restore finishes; only now may a snapshot be written.
        gate.finishRestoringWindow(1)
        XCTAssertFalse(gate.isRestoreInProgress)
        XCTAssertEqual(gate.takeFlushableDeferredReason(), "focusChanged:true")
        XCTAssertTrue(gate.shouldPersistNow(reason: "workspaceSwitch"))
    }

    private struct OffMainTabSessionOutcome: Sendable, Equatable {
        let notices: [AgentSessionRestorationRecoveryNotice?]
        let runStateCallbacks: Int
        let sourceItemCallbacks: Int
        let presentationRefreshes: Int
        let presentationRunStateEvents: Int
    }

    /// Blocked-main readiness check for W3-D. Skipped until W4 switches session runtimes
    /// from `@MainActor` to `@AgentSessionActor` (opt in on the W4 trial build via
    /// `RPCE_RUN_OFF_MAIN_SESSION_TESTS=1`).
    func testTabSessionCallbacksPresentationAndRecoveryNoticeCompleteWithMainBlocked() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["RPCE_RUN_OFF_MAIN_SESSION_TESTS"] == "1",
            "Skipped until W4 switches session runtimes from @MainActor to @AgentSessionActor"
        )

        let releaseMain = DispatchSemaphore(value: 0)
        defer { releaseMain.signal() }

        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                entered.resume()
                _ = releaseMain.wait(timeout: .now() + 5)
            }
        }

        let outcome = await Task.detached {
            await Self.runOffMainTabSessionScenario()
        }.value

        XCTAssertEqual(
            outcome.notices,
            [
                .restoration(
                    message: "This session's saved conversation is unavailable. Its identity has been preserved.",
                    offersClose: true
                ),
                nil
            ]
        )
        XCTAssertEqual(outcome.runStateCallbacks, 1)
        XCTAssertEqual(outcome.sourceItemCallbacks, 1)
        XCTAssertEqual(outcome.presentationRefreshes, 1)
        XCTAssertEqual(outcome.presentationRunStateEvents, 1)
    }

    @AgentSessionActor
    private static func runOffMainTabSessionScenario() async -> OffMainTabSessionOutcome {
        let store = AgentSessionRuntimeStore(
            deletionStatus: { _ in .live },
            reconcileContextWindow: { _ in }
        )
        let scope = store.makeScope()
        let workspaceID = UUID()
        let sessionID = UUID()
        let session = scope.makeSession(tabID: UUID())
        session.installPersistentSessionBinding(
            .init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID)
        )
        scope.installSession(session)

        var notices: [AgentSessionRestorationRecoveryNotice?] = []
        var runStateCallbacks = 0
        var sourceItemCallbacks = 0
        var presentationRefreshes = 0
        var presentationRunStateEvents = 0

        let attachment = scope.presentation.attach(
            session,
            sink: .init(
                activityChanged: { _, _ in },
                refresh: { _, _, _ in presentationRefreshes += 1 },
                turnComplete: { _ in },
                turnFailed: { _, _ in },
                runState: { _ in presentationRunStateEvents += 1 }
            )
        )
        defer { scope.presentation.detach(attachment) }

        session.onRestorationRecoveryNoticeChanged = { updated in
            notices.append(updated.restorationRecoveryNotice)
        }
        session.onRunStateChanged = { _ in
            runStateCallbacks += 1
            scope.presentation.runStateChanged(session)
        }
        session.onSourceItemsChanged = { _, _ in
            sourceItemCallbacks += 1
            scope.presentation.requestUIRefresh(for: session, urgent: true)
        }

        session.recordRestorationTerminal(.missingPayload)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.runState = .running
        session.appendItem(.user("Off-main turn", sequenceIndex: session.nextSequenceIndex))

        return OffMainTabSessionOutcome(
            notices: notices,
            runStateCallbacks: runStateCallbacks,
            sourceItemCallbacks: sourceItemCallbacks,
            presentationRefreshes: presentationRefreshes,
            presentationRunStateEvents: presentationRunStateEvents
        )
    }
}

@MainActor
final class WindowRestoreCoordinatorTests: XCTestCase {
    private func makeEntry(
        id: UUID = UUID(),
        name: String,
        isSystem: Bool = false,
        isEphemeral: Bool = false,
        lastFocused: Bool = false,
        lastFocusedAt: Date? = nil,
        instanceNumber: Int? = 1,
        mcpToolsEnabled: Bool? = nil,
        frame: String? = nil,
        tabGroup: Int? = nil,
        restoreFailureCount: Int? = nil
    ) -> WindowSessionEntry {
        WindowSessionEntry(
            windowKind: .standard,
            workspaceID: id,
            workspaceName: name,
            isSystemWorkspace: isSystem,
            isEphemeral: isEphemeral,
            primaryRepoPath: nil,
            lastFocused: lastFocused,
            workspaceInstanceNumber: instanceNumber,
            mcpToolsEnabled: mcpToolsEnabled,
            frame: frame,
            tabGroup: tabGroup,
            lastFocusedAt: lastFocusedAt,
            restoreFailureCount: restoreFailureCount
        )
    }

    private func fastConfig(
        slotOpenTimeout: Duration = .milliseconds(300),
        launchWindowGrace: Duration = .milliseconds(150),
        settleDeadline: Duration = .seconds(3),
        maxConcurrentApplies: Int = 2
    ) -> WindowRestoreCoordinator.Configuration {
        WindowRestoreCoordinator.Configuration(
            slotOpenTimeout: slotOpenTimeout,
            launchWindowGrace: launchWindowGrace,
            settleDeadline: settleDeadline,
            maxConcurrentApplies: maxConcurrentApplies,
            pollInterval: .milliseconds(5)
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock().now.advanced(by: timeout)
        while !condition() {
            if ContinuousClock().now >= deadline {
                XCTFail("Timed out waiting for: \(description)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testProvenSurplusRetiresBeforeAnyColdOpenWithoutOrdinalMatching() async throws {
        for exact in [0, 10, 54] {
            let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
            defer { coordinator.cancelForTermination() }
            let rows = (0 ..< 54).map { index in
                var row = makeEntry(name: "Saved \(index)")
                row.sceneID = UUID()
                return row
            }
            let expectedRetired = exact == 0 ? 53 : 54 - exact
            var retired = Set<Int>()
            var opened: [UUID] = []
            coordinator.beginLoading(awaitNativeRestoration: true)
            for id in rows.indices.reversed() {
                let key = id < exact ? rows[53 - id].sceneID : (exact == 0 ? nil : UUID())
                let sample = WindowRestoreCoordinator.SceneSample(initial: nil, stateInitial: nil)
                sample.attached = true
                sample.attachment = key
                sample.decoded = true
                coordinator.observeScene(sample, windowID: id) { [weak coordinator] in
                    guard let coordinator else { return }
                    switch coordinator.sceneDecision(windowID: id, key: key, decoded: true) {
                    case .wait: break
                    case .launch:
                        coordinator.resolveScene(id)
                        XCTAssertTrue(coordinator.windowRegistered(windowID: id, intent: nil, verifiedLaunch: true))
                    case .exact:
                        coordinator.resolveScene(id)
                        XCTAssertTrue(coordinator.windowRegistered(windowID: id, intent: .nativeRestored, sceneID: key))
                        XCTAssertEqual(key.flatMap { coordinator.ownerWindowID(for: $0) }, id)
                    case .retire:
                        XCTAssertTrue(retired.insert(id).inserted)
                        coordinator.beginRetirement(id)
                        coordinator.windowUnregistered(windowID: id, retired: true)
                    default: XCTFail("Unexpected resolution")
                    }
                }
            }
            coordinator.openWindow = { [weak coordinator] key in
                XCTAssertEqual(retired.count, expectedRetired)
                opened.append(key)
                coordinator?.windowRegistered(windowID: 100 + opened.count, intent: .restore(slotID: key))
            }
            coordinator.finishLoading(entries: rows)
            coordinator.nativeRestorationFinished()
            try await waitUntil("all owners settled") { coordinator.phase == .settled(.complete) }
            let fields = coordinator.identityFields(checkpoint: 3)
            XCTAssertEqual(fields["exactMatches"], exact)
            XCTAssertEqual(fields["launchReuse"], exact == 0 ? 1 : 0)
            XCTAssertEqual(fields["retired"], expectedRetired)
            XCTAssertEqual(fields["coldRequested"], expectedRetired)
            XCTAssertEqual(Set(opened).count, expectedRetired)
            XCTAssertEqual(Set(rows.compactMap { $0.sceneID.flatMap { coordinator.ownerWindowID(for: $0) } }).count, 54)
            XCTAssertFalse(coordinator.internalHandoff)
        }
    }

    func testConflictingInitializationCannotRecordAnEarlyCloseEvenBeforeAttachment() {
        let coordinator = WindowRestoreCoordinator()
        defer { coordinator.cancelForTermination() }
        let key = UUID()
        var row = makeEntry(name: "Saved")
        row.sceneID = key
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.observeScene(.init(initial: UUID(), stateInitial: key), windowID: 1) {}
        XCTAssertFalse(coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: key))
        coordinator.windowUnregistered(windowID: 1)
        coordinator.finishLoading(entries: [row])
        XCTAssertEqual(coordinator.unclaimedEntries, [row])
    }

    func testNativeDuplicateRetiresBeforeOrAfterSettlementAndOnlyWinnerIsSaved() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }
        let id = UUID(), oldKey = UUID(), newKey = UUID()
        var old = makeEntry(id: id, name: "Old", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 1), tabGroup: 3)
        old.sceneID = oldKey
        var other = makeEntry(name: "Other", tabGroup: 3)
        other.sceneID = UUID()
        var latest = makeEntry(id: id, name: "Latest", lastFocusedAt: Date(timeIntervalSince1970: 2))
        latest.isMiniaturized = true
        latest.sceneID = newKey
        var applied: [WindowSessionCaptureCandidate] = []
        coordinator.applyEntry = { windowID, entry, _, completion in
            applied.append(.init(windowID: windowID, entry: entry))
            completion()
        }
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.finishLoading(entries: [old, other, latest])
        XCTAssertEqual(coordinator.slots.map(\.entry.workspaceName), ["Other", "Latest"])
        XCTAssertNil(coordinator.slots.first?.entry.tabGroup)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 3, key: oldKey, decoded: false), .retire)
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: other.sceneID))
        XCTAssertTrue(coordinator.windowRegistered(windowID: 2, intent: .nativeRestored, sceneID: newKey))
        coordinator.nativeRestorationFinished()
        try await waitUntil("native winners settled") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 4, key: oldKey, decoded: true), .retire)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 5, key: oldKey, decoded: true, issued: .empty), .ordinary)
        XCTAssertTrue(coordinator.shouldPersistNow(reason: "native"))
        let saved = WindowSessionSnapshotBuilder.build(candidates: applied, excludedWindowIDs: [], unclaimedRestoreEntries: coordinator.unclaimedEntries)
        XCTAssertEqual(saved.windows.map(\.sceneID), [other.sceneID, newKey])
    }

    func testLiveOwnerReplacesAnUnopenedDuplicateEvenWithOlderFocusTime() {
        let id = UUID()
        let saved = makeEntry(id: id, name: "Failed", lastFocusedAt: .distantFuture)
        let active = makeEntry(id: id, name: "Live")
        let candidates = [WindowSessionCaptureCandidate(windowID: 10, entry: active)]
        let snapshot = WindowSessionSnapshotBuilder.build(candidates: candidates, excludedWindowIDs: [], unclaimedRestoreEntries: [saved])
        XCTAssertEqual(snapshot.windows, [active])
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        defer { coordinator.cancelForTermination() }
        coordinator.beginLoading()
        coordinator.finishLoading(entries: [saved])
        XCTAssertEqual(coordinator.interruptedSnapshot(candidates: candidates, excluding: [], tabHosts: [:]).windows, [active])

        let chooser = WindowSessionCaptureCandidate(windowID: 20, entry: saved, preservesRestore: true)
        let both = [chooser] + candidates
        XCTAssertEqual(WindowSessionSnapshotBuilder.build(candidates: both, excludedWindowIDs: []).windows, [active])
        XCTAssertEqual(coordinator.interruptedSnapshot(candidates: both, excluding: [], tabHosts: [:]).windows, [active])
        XCTAssertEqual(WindowSessionSnapshotBuilder.build(candidates: both, excludedWindowIDs: [10]).windows, [saved])
    }

    func testDuplicateAndClosedKeysRequireProvenStartupRetirement() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }
        let key = UUID()
        var row = makeEntry(name: "Saved")
        row.sceneID = key
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.observeScene(.init(initial: key, stateInitial: key), windowID: 2) {}
        coordinator.applyEntry = { _, _, _, _ in }
        coordinator.finishLoading(entries: [row])
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: key))
        coordinator.isOpenerAvailable = { true }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: key, decoded: false), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 3, key: key, decoded: true), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: key, decoded: true), .retire)
        coordinator.isOpenerAvailable = { false }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: key, decoded: true), .blocked)
        coordinator.windowUnregistered(windowID: 1)
        XCTAssertEqual(coordinator.slots.first?.state, .closedByUser)
        coordinator.isOpenerAvailable = { true }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: key, decoded: false), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: UUID(), decoded: false, issued: .restore(slotID: key)), .retire)
        coordinator.nativeRestorationFinished()
        try await waitUntil("closed slot settled") { !coordinator.isRestoreInProgress }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: key, decoded: true), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: UUID(), decoded: false, issued: .restore(slotID: key)), .blocked)
    }

    func testLateReplayResolvesOnlyItsExactSlotAndRemovesTheFence() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }
        var entry = makeEntry(name: "Exact")
        let key = UUID()
        entry.sceneID = key
        coordinator.beginLoading(awaitNativeRestoration: true)
        let sample = WindowRestoreCoordinator.SceneSample(initial: nil, stateInitial: nil)
        sample.attached = true
        coordinator.observeScene(sample, windowID: 42) {}
        coordinator.finishLoading(entries: [entry])
        coordinator.nativeRestorationFinished()
        XCTAssertFalse(coordinator.windowRegistered(windowID: 10, intent: .empty, sceneID: key))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 11, intent: .expiredProgrammatic, sceneID: key))
        sample.external = key
        XCTAssertEqual(coordinator.sceneDecision(windowID: 42, key: key, decoded: false), .exact)
        coordinator.resolveScene(42)
        XCTAssertTrue(coordinator.windowRegistered(windowID: 42, intent: .nativeRestored, sceneID: key))
        try await waitUntil("late replay") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 43, key: key, decoded: true), .blocked)
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["lateExact"], 1)
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["coldRequested"], 0)
    }

    func testUnacknowledgedLoserPreventsCompleteEvenWithAllRowsOwned() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }
        var entry = makeEntry(name: "Winner")
        entry.sceneID = UUID()
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.observeScene(.init(initial: nil, stateInitial: nil), windowID: 4) {}
        coordinator.finishLoading(entries: [entry])
        coordinator.nativeRestorationFinished()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: entry.sceneID))
        coordinator.noteCloseRefusal(4)
        try await waitUntil("veto recorded") { coordinator.phase == .settled(.incomplete(unopened: 0)) }
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["closeRefused"], 1)
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["retired"], 0)
        XCTAssertFalse(coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0).provesAbsence)
    }

    func testNativeArrivalsClaimExactlyOnceAroundLoadAndNotification() async throws {
        let workspace = UUID()
        let entries = (0 ..< 54).map { i in
            var row = makeEntry(id: workspace, name: "Same", instanceNumber: i + 1, mcpToolsEnabled: i.isMultiple(of: 2))
            row.sceneID = UUID()
            row.isMiniaturized = i >= 5
            return row
        }
        for count in [0, 1, 5, 54] {
            let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
            var opened: [UUID] = []
            var applied: [Int: WindowSessionEntry] = [:]
            coordinator.openWindow = { [weak coordinator] id in
                opened.append(id)
                coordinator?.windowRegistered(windowID: 100 + opened.count, intent: .restore(slotID: id))
            }
            coordinator.applyEntry = { window, row, _, done in
                XCTAssertNil(applied.updateValue(row, forKey: window))
                done()
            }
            coordinator.beginLoading(awaitNativeRestoration: true)
            for i in (0 ..< count).reversed() where i.isMultiple(of: 2) {
                coordinator.windowRegistered(windowID: i, intent: .nativeRestored, sceneID: entries[i].sceneID)
            }
            coordinator.windowRegistered(windowID: 80, intent: .nativeRestored, sceneID: UUID())
            coordinator.windowRegistered(windowID: 81, intent: .mcp(requestID: UUID()))
            if count == 1 { coordinator.nativeRestorationFinished() }
            coordinator.finishLoading(entries: entries)
            coordinator.nativeRestorationFinished()
            for i in (0 ..< count).reversed() where !i.isMultiple(of: 2) {
                coordinator.windowRegistered(windowID: i, intent: .nativeRestored, sceneID: entries[i].sceneID)
            }
            try await waitUntil("complete native and missing scenes") { coordinator.phase == .settled(.complete) }
            XCTAssertEqual(opened, entries.dropFirst(count).compactMap(\.sceneID))
            XCTAssertEqual(applied.count, 54)
            for i in 0 ..< count {
                XCTAssertEqual(applied[i], entries[i])
            }
            XCTAssertFalse(coordinator.windowRegistered(windowID: 82, intent: .nativeRestored, sceneID: entries[0].sceneID))
        }
    }

    func testExactSceneBeatsNilLaunchEvenWhenNotificationComesFirst() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var row = makeEntry(name: "Native")
        row.sceneID = UUID()
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.windowRegistered(windowID: 1, intent: nil, verifiedLaunch: true)
        coordinator.nativeRestorationFinished()
        coordinator.finishLoading(entries: [row])
        XCTAssertTrue(coordinator.windowRegistered(windowID: 2, intent: .nativeRestored, sceneID: row.sceneID))
        try await waitUntil("exact claim settled") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(coordinator.slots.first?.state, .applied(windowID: 2))
    }

    func testSpareLaunchWindowTakesVisibleHostAfterPreferredSceneReturns() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        var rows = [
            makeEntry(name: "Min"),
            makeEntry(name: "Sibling", tabGroup: 1),
            makeEntry(name: "Selected", tabGroup: 1),
            makeEntry(name: "Returned", lastFocused: true)
        ]
        rows[0].isMiniaturized = true
        rows[2].isSelectedTab = true
        rows[3].sceneID = UUID()
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.windowRegistered(windowID: 1, intent: nil, verifiedLaunch: true)
        coordinator.windowRegistered(windowID: 2, intent: .nativeRestored, sceneID: rows[3].sceneID)
        coordinator.finishLoading(entries: rows)
        coordinator.nativeRestorationFinished()
        try await waitUntil("visible host assigned") { coordinator.slots[2].state == .applied(windowID: 1) }
        coordinator.cancelForTermination()
    }

    func testColdRequestSurvivesTimeoutWithoutTaggingDeferredNativeScene() async throws {
        let opener = AppWindowOpener.shared
        defer { opener.resetForTesting() }
        var keys: [UUID] = []
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            restoreConfiguration: fastConfig(slotOpenTimeout: .zero, launchWindowGrace: .zero)
        )
        let coordinator = manager.restoreCoordinator
        var host = makeEntry(name: "Host", tabGroup: 1)
        host.sceneID = UUID()
        host.isSelectedTab = true
        var legacy = makeEntry(name: "Legacy", tabGroup: 1)
        legacy.isMiniaturized = true
        var deferred = makeEntry(name: "Deferred")
        deferred.sceneID = UUID()
        let native = WindowState(openRequestID: host.sceneID, windowStatesManager: manager)
        var lateNative: WindowState?
        opener.install { key in
            keys.append(key)
            if keys.count == 1 {
                let scene = WindowState(openRequestID: deferred.sceneID, windowStatesManager: manager)
                lateNative = scene
                manager.registerWindowState(scene)
            }
        }
        coordinator.beginLoading()
        manager.registerWindowState(native)
        coordinator.finishLoading(entries: [host, deferred, legacy])
        try await waitUntil("both recovery requests issued") { keys.count == 2 && coordinator.failedSlotCount == 1 }
        XCTAssertNotEqual(keys.first, deferred.sceneID)
        XCTAssertEqual(lateNative?.openIntent, .nativeRestored)
        XCTAssertNil(lateNative?.pendingRestorePlacement)
        let redundant = try WindowState(openRequestID: XCTUnwrap(keys.first), windowStatesManager: manager)
        manager.registerWindowState(redundant)
        XCTAssertTrue(redundant.takeNavigationCloseIfReady(attached: true))
        XCTAssertNil(redundant.protectedRestoreEntryForTesting)
        let child = try WindowState(openRequestID: XCTUnwrap(keys.last), windowStatesManager: manager)
        manager.registerWindowState(child)
        XCTAssertEqual(child.pendingRestorePlacement?.tabHostWindowID, native.windowID)
        XCTAssertEqual(child.pendingRestorePlacement?.isMiniaturized, true)
        XCTAssertEqual(child.protectedRestoreEntryForTesting?.sceneID, keys.last)
        XCTAssertEqual(coordinator.failedSlotCount, 0)
        manager.setTerminatingForTesting(true)
        coordinator.cancelForTermination()
        for window in try [native, redundant, child, XCTUnwrap(lateNative)] {
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
    }

    func testColdWinnerRetiresOnlyItsUntouchedDelayedNativeScene() async throws {
        let opener = AppWindowOpener.shared
        defer { opener.resetForTesting() }
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            restoreConfiguration: fastConfig(launchWindowGrace: .zero)
        )
        let coordinator = manager.restoreCoordinator
        var saved = makeEntry(name: "Saved")
        saved.sceneID = UUID()
        var replacement: WindowState?
        opener.install { key in
            let window = WindowState(openRequestID: key, windowStatesManager: manager)
            replacement = window
            manager.registerWindowState(window)
        }
        coordinator.beginLoading()
        coordinator.finishLoading(entries: [saved])
        try await waitUntil("cold replacement registered") { replacement != nil }
        let winner = try XCTUnwrap(replacement)
        XCTAssertEqual(winner.protectedRestoreEntryForTesting?.workspaceID, saved.workspaceID)
        XCTAssertEqual(winner.sceneID, saved.sceneID)
        XCTAssertEqual(winner.protectedRestoreEntryForTesting?.sceneID, saved.sceneID)
        let native = WindowState(openRequestID: saved.sceneID, windowStatesManager: manager)
        let unrelated = WindowState(openRequestID: UUID(), windowStatesManager: manager)
        manager.registerWindowState(native)
        manager.registerWindowState(unrelated)
        XCTAssertNil(native.protectedRestoreEntryForTesting)
        XCTAssertTrue(native.takeNavigationCloseIfReady(attached: true))
        XCTAssertFalse(unrelated.takeNavigationCloseIfReady(attached: true))
        XCTAssertFalse(winner.takeNavigationCloseIfReady(attached: true))
        coordinator.cancelForTermination()
        manager.setTerminatingForTesting(true)
        for window in [winner, native, unrelated] {
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
    }

    func testDelayedTypedRecoveryKeepsGroupAndReclaimsFailedSlotOnlyOnce() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        var host = makeEntry(name: "Host", tabGroup: 0)
        host.sceneID = UUID()
        host.isSelectedTab = true
        var child = makeEntry(name: "Child", tabGroup: 0)
        let key = UUID()
        child.sceneID = key
        coordinator.beginLoading()
        coordinator.finishLoading(entries: [host, child])
        coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: host.sceneID)
        try await waitUntil("missing child preserved") { coordinator.phase == .settled(.incomplete(unopened: 1)) }
        host.tabGroup = nil
        let snapshot = coordinator.interruptedSnapshot(
            candidates: [.init(windowID: 1, entry: host)], excluding: [], tabHosts: [0: 1]
        )
        XCTAssertEqual(snapshot.windows.map(\.sceneID), [host.sceneID, key])
        XCTAssertNotNil(snapshot.windows[0].tabGroup)
        XCTAssertEqual(snapshot.windows[0].tabGroup, snapshot.windows[1].tabGroup)
        XCTAssertEqual(snapshot.windows[1].restoreFailureCount, 1)
        XCTAssertTrue(coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: key), sceneID: key))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 3, intent: .nativeRestored, sceneID: key))
        XCTAssertFalse(coordinator.persistenceGate.isRestoreInProgress)
    }

    func testClosedEarlySceneIsExcludedAndDelayedNativeClaimRepairsIncompleteTopology() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        var rows = (0 ..< 55).map { makeEntry(name: "Window \($0)") }
        for index in rows.indices {
            rows[index].sceneID = UUID()
        }
        coordinator.beginLoading(awaitNativeRestoration: true)
        for index in 0 ... 5 {
            coordinator.windowRegistered(windowID: index, intent: .nativeRestored, sceneID: rows[index].sceneID)
        }
        coordinator.windowUnregistered(windowID: 0)
        coordinator.finishLoading(entries: rows)
        func topology() -> AgentSessionOversightRestoreTopologyState {
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0)
        }
        XCTAssertEqual(topology(), .pending)
        coordinator.nativeRestorationFinished()
        try await waitUntil("49 absent scenes preserved") { coordinator.failedSlotCount == 49 }
        XCTAssertEqual(topology(), .incompleteLeftoversAbandoned(count: 49))
        XCTAssertEqual(coordinator.preservedEntries.map(\.sceneID), rows.dropFirst(6).map(\.sceneID))
        for index in 6 ... 54 {
            XCTAssertTrue(coordinator.windowRegistered(windowID: index, intent: .nativeRestored, sceneID: rows[index].sceneID))
        }
        XCTAssertEqual(topology(), .completeAllEntriesConsumed)
        XCTAssertTrue(coordinator.preservedEntries.isEmpty)
        XCTAssertEqual(coordinator.slots[0].state, .closedByUser)
    }

    func testColdRecoveryMigratesLegacyAndAmbiguousKeysWithVisibleHostsFirst() async throws {
        var rows = [
            makeEntry(name: "Min"),
            makeEntry(name: "Sibling", tabGroup: 1),
            makeEntry(name: "Visible", lastFocused: true),
            makeEntry(name: "Selected", tabGroup: 1)
        ]
        rows[0].isMiniaturized = true
        rows[3].isSelectedTab = true
        let legacy = try JSONEncoder().encode(WindowSessionSnapshot(version: 5, windows: rows))
        rows = try JSONDecoder().decode(WindowSessionSnapshot.self, from: legacy).windows
        let duplicate = UUID()
        rows[1].sceneID = duplicate
        rows[3].sceneID = duplicate
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        var recovered: [WindowSessionEntry] = []
        coordinator.openWindow = { [weak coordinator] id in
            coordinator?.windowRegistered(windowID: recovered.count, intent: .restore(slotID: id))
        }
        coordinator.applyEntry = { _, row, _, done in
            recovered.append(row)
            done()
        }
        coordinator.beginLoading()
        coordinator.finishLoading(entries: rows)
        XCTAssertFalse(coordinator.windowRegistered(windowID: 99, intent: .nativeRestored, sceneID: duplicate))
        try await waitUntil("recover legacy rows") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(recovered.map(\.workspaceName), ["Visible", "Selected", "Sibling", "Min"])
        let snapshot = WindowSessionSnapshotBuilder.build(candidates: [], excludedWindowIDs: [], unclaimedRestoreEntries: recovered)
        XCTAssertEqual(snapshot.version, 6)
        let roundTrip = try JSONDecoder().decode(WindowSessionSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(Set(roundTrip.windows.compactMap(\.sceneID)).count, 4)
        XCTAssertEqual(roundTrip.windows, recovered)
    }

    func testNativeRegistrationSkipsPlacementAndPreservesSceneDuringQuit() async {
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let id = UUID()
        var row = makeEntry(name: "Native", frame: "{{5,5},{1000,700}}")
        row.sceneID = id
        row.isMiniaturized = true
        let window = WindowState(openRequestID: id, windowStatesManager: manager)
        let coordinator = manager.restoreCoordinator
        coordinator.beginLoading(awaitNativeRestoration: true)
        manager.registerWindowState(window)
        coordinator.finishLoading(entries: [row])
        XCTAssertNil(window.pendingRestorePlacement)
        XCTAssertEqual(window.sessionCaptureCandidate().entry?.sceneID, id)
        XCTAssertEqual(window.protectedRestoreEntryForTesting, row)
        coordinator.cancelForTermination()
        manager.setTerminatingForTesting(true)
        manager.unregisterWindowState(window)
        await window.tearDown()
    }

    func testConcurrentNativeDispatchesStayBoundedAndTerminationReleasesWaiters() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var active = 0
        var peak = 0
        var completed = 0
        let tasks = (0 ..< 54).map { id in
            Task { @MainActor in
                guard await coordinator.acquireDispatch(windowID: id) else { return }
                active += 1
                peak = max(peak, active)
                await Task.yield()
                active -= 1
                completed += 1
                coordinator.releaseDispatch()
            }
        }
        for task in tasks {
            await task.value
        }
        XCTAssertEqual(completed, 54)
        XCTAssertLessThanOrEqual(peak, 2)
        _ = await coordinator.acquireDispatch(windowID: 1)
        _ = await coordinator.acquireDispatch(windowID: 2)
        let waiting = Task { @MainActor in await coordinator.acquireDispatch(windowID: 3, minimized: true) }
        try await waitUntil("minimized waiter queued") { coordinator.queuedDispatchCount == 1 }
        let visible = Task { @MainActor in await coordinator.acquireDispatch(windowID: 4) }
        try await waitUntil("visible waiter queued") { coordinator.queuedDispatchCount == 2 }
        coordinator.releaseDispatch()
        coordinator.cancelForTermination()
        let visibleAdmitted = await visible.value
        XCTAssertTrue(visibleAdmitted)
        let admitted = await waiting.value
        XCTAssertFalse(admitted)
        let afterQuit = await coordinator.acquireDispatch(windowID: 4)
        XCTAssertFalse(afterQuit)
    }

    // MARK: - Preferred entry & durable focus

    func testDurableLastFocusedAtWinsOverStaleBooleanAndRegistrationOrder() {
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let entries = [
            makeEntry(name: "A", lastFocused: true, lastFocusedAt: t1),
            makeEntry(name: "B", lastFocused: false, lastFocusedAt: t2),
            makeEntry(name: "C", lastFocused: false, lastFocusedAt: nil)
        ]
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: entries), 1)

        let legacyBoolEntries = [
            makeEntry(name: "A", lastFocused: false),
            makeEntry(name: "B", lastFocused: true),
            makeEntry(name: "C", lastFocused: false)
        ]
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: legacyBoolEntries), 1)

        let fallbackEntries = [
            makeEntry(name: "A", lastFocused: false),
            makeEntry(name: "B", lastFocused: false)
        ]
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: fallbackEntries), 0)
        XCTAssertNil(WindowRestoreCoordinator.preferredEntryIndex(in: []))
    }

    func testLegacySystemEntriesAreDecodedAndFilteredFromRestore() async throws {
        let legacySystemID = UUID()
        let persistentID = UUID()
        let legacyJSON = """
        {
          "version": 4,
          "windows": [
            {
              "windowKind": "standard",
              "workspaceID": "\(legacySystemID.uuidString)",
              "workspaceName": "Default",
              "isSystemWorkspace": true,
              "isEphemeral": false,
              "lastFocused": true
            },
            {
              "windowKind": "standard",
              "workspaceID": "\(persistentID.uuidString)",
              "workspaceName": "Real Workspace",
              "isSystemWorkspace": false,
              "isEphemeral": false,
              "lastFocused": false
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.windows.count, 2)
        XCTAssertTrue(decoded.windows[0].isSystemWorkspace)

        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var appliedWorkspaceIDs: [UUID] = []
        coordinator.applyEntry = { _, entry, _, completion in
            if let id = entry.workspaceID {
                appliedWorkspaceIDs.append(id)
            }
            completion()
        }
        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: decoded.windows, policy: .allSavedWindows)

        try await waitUntil("coordinator settles complete") {
            coordinator.phase == .settled(.complete)
        }
        XCTAssertEqual(appliedWorkspaceIDs, [persistentID], "Legacy system entries must be skipped while persistent entries restore")
    }

    // MARK: - Multi-window opening & foreground-first

    func testLaunchWindowClaimsLastActiveBeforeOpeningRemainingWindows() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var openedSlotIDs: [UUID] = []
        var appliedByWindow: [Int: UUID] = [:]
        var nextWindowID = 100

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlotIDs.append(slotID)
            let newID = nextWindowID
            nextWindowID += 1
            coordinator?.windowRegistered(windowID: newID, intent: .restore(slotID: slotID))
        }
        coordinator.applyEntry = { windowID, entry, _, completion in
            if let wsID = entry.workspaceID {
                appliedByWindow[windowID] = wsID
            }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        let wsC = UUID()
        let entries = [
            makeEntry(id: wsA, name: "A", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 100)),
            makeEntry(id: wsB, name: "B", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 200)),
            makeEntry(id: wsC, name: "C", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 300))
        ]

        coordinator.beginLoading()
        // Initial SwiftUI launch window registers while load is pending.
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: entries, policy: .allSavedWindows)

        try await waitUntil("coordinator settles complete") {
            coordinator.phase == .settled(.complete)
        }

        // Launch window 1 must claim C (last active) first; coordinator opens 2 windows for A and B.
        XCTAssertEqual(appliedByWindow[1], wsC)
        XCTAssertEqual(openedSlotIDs.count, 2)
        XCTAssertEqual(Set(appliedByWindow.values), [wsA, wsB, wsC])
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .completeAllEntriesConsumed
        )
    }

    func testLateNativeLaunchWindowClaimsPreferredSlotBeforeProgrammaticOpening() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .milliseconds(5)))
        var openerChecked = false
        var openerAvailable = false
        var openedSlots: [UUID] = []
        var restoredWorkspaces: [Int: UUID] = [:]
        coordinator.isOpenerAvailable = {
            openerChecked = true
            return openerAvailable
        }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlots.append(slotID)
            coordinator?.windowRegistered(windowID: 2, intent: .restore(slotID: slotID))
        }
        coordinator.applyEntry = { windowID, entry, _, completion in
            restoredWorkspaces[windowID] = entry.workspaceID
            completion()
        }

        let other = UUID()
        let preferred = UUID()
        coordinator.beginLoading()
        coordinator.finishLoading(entries: [
            makeEntry(id: other, name: "Other"),
            makeEntry(id: preferred, name: "Preferred", lastFocused: true)
        ])
        try await waitUntil("restore waits for the SwiftUI opener") { openerChecked }
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        openerAvailable = true

        try await waitUntil("both saved windows are restored") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(restoredWorkspaces, [1: preferred, 2: other])
        XCTAssertEqual(openedSlots.count, 1)
    }

    func testLastActiveWindowPolicyRestoresOnlyLastActiveAndOpensNoExtraWindows() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        var openedCount = 0
        var appliedWorkspaces: [UUID] = []

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { _ in openedCount += 1 }
        coordinator.applyEntry = { _, entry, _, completion in
            if let id = entry.workspaceID { appliedWorkspaces.append(id) }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        let wsC = UUID()
        let entries = [
            makeEntry(id: wsA, name: "A", lastFocusedAt: Date(timeIntervalSince1970: 10)),
            makeEntry(id: wsB, name: "B", lastFocusedAt: Date(timeIntervalSince1970: 50)),
            makeEntry(id: wsC, name: "C", lastFocusedAt: Date(timeIntervalSince1970: 20))
        ]

        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: entries, policy: .lastActiveWindow)

        try await waitUntil("last-active restore settles") {
            coordinator.phase == .settled(.complete)
        }

        XCTAssertEqual(openedCount, 0)
        XCTAssertEqual(appliedWorkspaces, [wsB])
        XCTAssertTrue(coordinator.preservedEntries.isEmpty)
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .incompleteLeftoversAbandoned(count: 2)
        )
    }

    func testWorkspaceChooserPolicyDisablesRestoreWithoutOpeningWindows() {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        coordinator.disable()
        XCTAssertEqual(coordinator.phase, .settled(.disabled))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 1, intent: nil))
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .dormantAutoRestoreDisabled
        )
    }

    // MARK: - Intent isolation & deep links

    func testEmptyAndMCPIntentsNeverStealRestoreSlotsBeforeOrAfterSettle() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(slotOpenTimeout: .milliseconds(80)))
        var appliedByWindow: [Int: UUID] = [:]

        coordinator.isOpenerAvailable = { true }
        // Opener never registers the second slot so it stays openable then fails.
        coordinator.openWindow = { _ in }
        coordinator.applyEntry = { windowID, entry, _, completion in
            if let id = entry.workspaceID { appliedByWindow[windowID] = id }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        coordinator.beginLoading()
        // Empty (Cmd+N) and MCP windows must not claim the launch slot while loading.
        XCTAssertFalse(coordinator.windowRegistered(windowID: 10, intent: .empty))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 11, intent: .mcp(requestID: UUID())))
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: [makeEntry(id: wsA, name: "A"), makeEntry(id: wsB, name: "B")])

        // Still opening: Cmd+N and MCP cannot steal slot B.
        XCTAssertFalse(coordinator.windowRegistered(windowID: 12, intent: .empty))
        XCTAssertFalse(coordinator.windowRegistered(windowID: 13, intent: .mcp(requestID: UUID())))

        try await waitUntil("coordinator settles incomplete") {
            coordinator.phase == .settled(.incomplete(unopened: 1))
        }

        // After settle: Cmd+N still cannot steal preserved slot B.
        XCTAssertFalse(coordinator.windowRegistered(windowID: 14, intent: .empty))
        XCTAssertEqual(appliedByWindow, [1: wsA])
        XCTAssertEqual(coordinator.preservedEntries.map(\.workspaceID), [wsB])
        XCTAssertEqual(coordinator.preservedEntries.first?.restoreFailureCount, 1)
        XCTAssertEqual(coordinator.preservedEntries.first?.lastFocused, false)
        XCTAssertNil(coordinator.preservedEntries.first?.tabGroup)
        XCTAssertEqual(
            coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: 0),
            .incompleteLeftoversAbandoned(count: 1)
        )
    }

    func testConcurrentNavigationRechecksTheFirstDestinationAndIgnoresCancelledRequests() async {
        let navigation = WorkspaceWindowNavigation()
        let first = UUID()
        let other = UUID()
        var openCount = 0
        var existing = false
        func focusOrOpen() async {
            guard await navigation.begin(first) else { return }
            defer { navigation.end(first) }
            if !existing {
                openCount += 1
                await Task.yield()
                existing = true
            }
        }
        let acquired = await navigation.begin(first)
        XCTAssertTrue(acquired)
        let second = Task { @MainActor in await focusOrOpen() }
        let third = Task { @MainActor in await focusOrOpen() }
        let cancelled = Task { @MainActor in await navigation.begin(first) }
        let independent = await navigation.begin(other)
        XCTAssertTrue(independent)
        navigation.end(other)
        cancelled.cancel()
        let granted = await cancelled.value
        XCTAssertFalse(granted)
        XCTAssertEqual(openCount, 0)
        navigation.end(first)
        await second.value
        await third.value
        XCTAssertEqual(openCount, 1)
    }

    func testSupersededNavigationWaitsForAttachmentAndNeverDiscardsRestoredOrExplicitWindows() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: file)
        let request = UUID()
        let provisional = WindowState(openIntentOverride: .some(.mcp(requestID: request)), windowStatesManager: manager)
        let manual = WindowState(openIntentOverride: .some(.empty), windowStatesManager: manager)
        for window in [provisional, manual] {
            manager.registerWindowState(window)
            await window.workspaceManager.awaitInitialized()
            window.discardUnusedNavigationWindow()
        }
        XCTAssertNil(manual.unusedNavigationRequest)
        XCTAssertEqual(provisional.unusedNavigationRequest, request)
        XCTAssertFalse(manual.takeNavigationCloseIfReady(attached: true))
        XCTAssertTrue(provisional.takeNavigationCloseIfReady(attached: true))
        XCTAssertFalse(provisional.takeNavigationCloseIfReady(attached: true))
        provisional.discardUnusedNavigationWindow()
        _ = provisional.restoreLifetime.accept(makeEntry(name: "Intentional restore"), completion: nil)
        XCTAssertFalse(provisional.takeNavigationCloseIfReady(attached: true))
        XCTAssertNil(provisional.unusedNavigationRequest)
        XCTAssertTrue(provisional.restoreLifetime.hasPendingEntry)
        for window in [provisional, manual] {
            window.beginClose()
            await window.tearDown()
            manager.unregisterWindowState(window)
        }
    }

    func testScopedWorkspaceDeepLinkCanClaimOnlyExactMatchingSlot() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(slotOpenTimeout: .milliseconds(80)))
        var appliedByWindow: [Int: UUID] = [:]

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { _ in }
        coordinator.applyEntry = { windowID, entry, _, completion in
            if let id = entry.workspaceID { appliedByWindow[windowID] = id }
            completion()
        }

        let wsA = UUID()
        let wsB = UUID()
        let wsUnrelated = UUID()
        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: [makeEntry(id: wsA, name: "A"), makeEntry(id: wsB, name: "B")])

        try await waitUntil("settles incomplete with B failed") {
            coordinator.phase == .settled(.incomplete(unopened: 1))
        }

        // Deep link for unrelated workspace does not claim B.
        XCTAssertFalse(coordinator.windowRegistered(
            windowID: 20,
            intent: .mcp(requestID: UUID()),
            matchingRestoreWorkspaceID: wsUnrelated
        ))
        // Deep link for B claims B's failed slot.
        XCTAssertTrue(coordinator.windowRegistered(
            windowID: 21,
            intent: .mcp(requestID: UUID()),
            matchingRestoreWorkspaceID: wsB
        ))
        XCTAssertEqual(appliedByWindow[21], wsB)
        XCTAssertTrue(coordinator.preservedEntries.isEmpty)
    }

    @MainActor
    private final class Deadlines {
        var pending: [CheckedContinuation<Void, Never>] = []
        var delivered = 0

        func sleep(for duration: Duration) async {
            guard !Task.isCancelled else { return }
            XCTAssertEqual(duration, .seconds(90))
            // Deliver even cancelled sleeps to exercise the wake-up race.
            await withCheckedContinuation { pending.append($0) }
            delivered += 1
        }

        func drain() {
            for wake in pending {
                wake.resume()
            }
            pending.removeAll()
        }
    }

    func testProgressPastOriginalDeadlineRestoresAll51Windows() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        let entries = (1 ... 51).map { makeEntry(name: "Project \($0)") }
        var applied: [UUID?] = []
        var pending: [@MainActor () -> Void] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: applied.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, entry, _, finish in
            applied.append(entry.workspaceID)
            pending.append(finish)
            XCTAssertLessThanOrEqual(pending.count, 2)
        }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        XCTAssertFalse(coordinator.shouldPersistNow(reason: "startup"))
        try await waitUntil("initial deadline") { !deadlines.pending.isEmpty }
        for count in 2 ... 51 {
            try await waitUntil("window \(count)") { applied.count >= count }
            if count == 29 {
                let original = try XCTUnwrap(deadlines.pending.first)
                deadlines.pending.removeFirst()
                original.resume()
                try await waitUntil("original deadline delivered") { deadlines.delivered == 1 }
                guard coordinator.phase == .opening else {
                    return XCTFail("Stopped after \(applied.count) windows with \(coordinator.preservedEntries.count) unopened")
                }
                XCTAssertNil(coordinator.takeFlushableDeferredReason())
            }
            try XCTUnwrap(pending.first)()
            pending.removeFirst()
        }
        try XCTUnwrap(pending.first)()
        XCTAssertEqual(coordinator.phase, .settled(.complete))
        XCTAssertEqual(applied, entries.map(\.workspaceID))
        XCTAssertTrue(coordinator.unclaimedEntries.isEmpty)
        XCTAssertEqual(coordinator.takeFlushableDeferredReason(), "startup")
        XCTAssertNil(coordinator.takeFlushableDeferredReason())
    }

    func testUndecodedLaunchRestoresSavedSession() async throws {
        _ = NSApplication.shared
        let opener = AppWindowOpener.shared
        opener.resetForTesting()
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer {
            opener.resetForTesting()
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UndecodedLaunchRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func pairMultiplicity(_ entries: [WindowSessionEntry]) -> [String: Int] {
            entries.reduce(into: [:]) { counts, entry in
                let ws = entry.workspaceID?.uuidString ?? "nil"
                let instance = entry.workspaceInstanceNumber.map(String.init) ?? "nil"
                counts["\(ws):\(instance)", default: 0] += 1
            }
        }

        func tearDownHostAndWindows(
            manager: WindowStatesManager,
            hosts: [MainWindowSceneHost],
            windows: [NSWindow],
            extraStates: [WindowState]
        ) async {
            for window in windows {
                window.delegate = nil
            }
            for host in hosts {
                host.attachWindow(nil)
            }
            var seen: Set<Int> = []
            let states = (hosts.compactMap(\.state) + extraStates + manager.allWindows).filter {
                seen.insert($0.windowID).inserted
            }
            for state in states {
                state.attachWindow(nil)
                manager.unregisterWindowState(state)
                await state.tearDown()
            }
        }

        // 1. v5 legacy row on first inspection; nativeRestorationFinished() delivered after entering .opening.
        do {
            opener.resetForTesting()
            let sessionURL = tempDir.appendingPathComponent("v5-first-inspection.json")
            let wsLegacy = UUID()
            let legacyEntry = makeEntry(
                id: wsLegacy,
                name: "Legacy",
                lastFocused: true,
                lastFocusedAt: Date(timeIntervalSince1970: 1500),
                instanceNumber: 2,
                mcpToolsEnabled: false
            )
            XCTAssertNil(legacyEntry.sceneID)
            try JSONEncoder().encode(WindowSessionSnapshot(version: 5, windows: [legacyEntry]))
                .write(to: sessionURL, options: .atomic)

            let acks = OSAllocatedUnfairLock(initialState: 0)
            var openedSlotIDs: [UUID] = []
            var childStates: [WindowState] = []
            weak var weakManager: WindowStatesManager?
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                launchMigration: .firstInspection(acknowledge: {
                    acks.withLock { $0 += 1 }
                    return true
                }),
                restoreConfiguration: fastConfig(slotOpenTimeout: .seconds(3), launchWindowGrace: .zero, settleDeadline: .seconds(5)),
                openMainWindow: { intent in
                    if case let .restore(slotID) = intent { openedSlotIDs.append(slotID) }
                    guard let owner = weakManager else { return }
                    let child = WindowState(openRequestID: UUID(), openIntentOverride: .some(intent), windowStatesManager: owner)
                    childStates.append(child)
                    owner.registerWindowState(child)
                },
                isOpenerAvailable: { true }
            )
            weakManager = manager

            let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: manager)
            host.automaticProviderModelDiscoveryEnabledForTesting = false
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
            var bindingKey: UUID?
            let binding = Binding<UUID?>(get: { bindingKey }, set: { bindingKey = $0 })

            let enteredOpening = expectation(description: "v5 entered opening")
            let settled = expectation(description: "v5 settled complete")
            let priorOnPhaseChange = manager.restoreCoordinator.onPhaseChange
            manager.restoreCoordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if phase == .opening {
                    XCTAssertEqual(acks.withLock { $0 }, 1)
                    XCTAssertTrue(manager.allWindows.isEmpty)
                    XCTAssertNil(host.state)
                    enteredOpening.fulfill()
                } else if case .settled = phase {
                    settled.fulfill()
                }
            }

            manager.loadNativeWindowRestoreSessionForTesting()
            host.observeSceneMove(window)
            host.attachWindow(window)
            host.receiveScene(binding, attached: true)

            await fulfillment(of: [enteredOpening], timeout: 3)
            XCTAssertEqual(acks.withLock { $0 }, 1)
            XCTAssertTrue(manager.allWindows.isEmpty)
            XCTAssertNil(host.state)
            XCTAssertTrue(openedSlotIDs.isEmpty)

            manager.nativeRestorationFinished()
            await fulfillment(of: [settled], timeout: 5)

            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .settled(.complete))
            XCTAssertEqual(manager.allWindows.count, 1)
            XCTAssertEqual(host.state?.windowID, host.windowID)
            XCTAssertNil(host.openIntent)
            let slotID = try XCTUnwrap(manager.restoreCoordinatorSlotsForTesting.first?.id)
            XCTAssertEqual(manager.restoreCoordinator.ownerWindowID(for: slotID), host.windowID)
            let syncedKey = try XCTUnwrap(bindingKey)
            XCTAssertEqual(syncedKey, host.sceneID)
            XCTAssertEqual(syncedKey, host.state?.sceneID)
            XCTAssertTrue(openedSlotIDs.isEmpty)
            let fields = manager.restoreCoordinator.identityFields(checkpoint: 3)
            XCTAssertEqual(fields["launchReuse"], 1)
            XCTAssertEqual(fields["decodeSeen"], 0)
            XCTAssertEqual(fields["pending"], 0)
            XCTAssertEqual(fields["failed"], 0)
            XCTAssertEqual(fields["blocked"], 0)

            manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await manager.persistFrozenWindowSession()
            await tearDownHostAndWindows(manager: manager, hosts: [host], windows: [window], extraStates: childStates)

            let reloaded = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
            XCTAssertEqual(reloaded.version, 5)
            XCTAssertEqual(pairMultiplicity(reloaded.windows), pairMultiplicity([legacyEntry]))
            XCTAssertEqual(reloaded.windows.first?.sceneID, syncedKey)
        }

        // 2. Three keyed v6 rows on ordinary launch; nativeRestorationFinished() delivered while loading.
        do {
            opener.resetForTesting()
            let sessionURL = tempDir.appendingPathComponent("v6-ordinary-launch.json")
            let wsShared = UUID()
            let wsOther = UUID()
            let key0 = UUID()
            let key1 = UUID()
            let key2 = UUID()
            var row0 = makeEntry(
                id: wsShared, name: "Shared", lastFocused: false,
                lastFocusedAt: Date(timeIntervalSince1970: 1000), instanceNumber: 1, mcpToolsEnabled: false
            )
            row0.sceneID = key0
            var row1 = makeEntry(
                id: wsShared, name: "Shared", lastFocused: true,
                lastFocusedAt: Date(timeIntervalSince1970: 2000), instanceNumber: 2, mcpToolsEnabled: false
            )
            row1.sceneID = key1
            var row2 = makeEntry(
                id: wsOther, name: "Other", lastFocused: false,
                lastFocusedAt: Date(timeIntervalSince1970: 1500), instanceNumber: 1, mcpToolsEnabled: false
            )
            row2.sceneID = key2
            let savedRows = [row0, row1, row2]
            try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: savedRows))
                .write(to: sessionURL, options: .atomic)

            let readEnteredLock = OSAllocatedUnfairLock<(entered: Bool, continuation: CheckedContinuation<Void, Never>?)>(
                initialState: (false, nil)
            )
            let releaseRead = DispatchSemaphore(value: 0)
            defer { releaseRead.signal() }

            var openedSlotIDs: [UUID] = []
            var childStates: [WindowState] = []
            weak var weakManager: WindowStatesManager?
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                windowSessionReadBytes: { url in
                    let pending: CheckedContinuation<Void, Never>? = readEnteredLock.withLock { state in
                        state.entered = true
                        let continuation = state.continuation
                        state.continuation = nil
                        return continuation
                    }
                    pending?.resume()
                    releaseRead.wait()
                    return try Data(contentsOf: url)
                },
                startupRestorePolicy: .allSavedWindows,
                launchMigration: .normal,
                restoreConfiguration: fastConfig(slotOpenTimeout: .seconds(3), launchWindowGrace: .zero, settleDeadline: .seconds(5)),
                openMainWindow: { intent in
                    if case let .restore(slotID) = intent { openedSlotIDs.append(slotID) }
                    guard let owner = weakManager else { return }
                    let child = WindowState(openRequestID: UUID(), openIntentOverride: .some(intent), windowStatesManager: owner)
                    childStates.append(child)
                    owner.registerWindowState(child)
                },
                isOpenerAvailable: { true }
            )
            weakManager = manager

            let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: manager)
            host.automaticProviderModelDiscoveryEnabledForTesting = false
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
            var bindingKey: UUID?
            let binding = Binding<UUID?>(get: { bindingKey }, set: { bindingKey = $0 })

            let settled = expectation(description: "v6 settled complete")
            let priorOnPhaseChange = manager.restoreCoordinator.onPhaseChange
            manager.restoreCoordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if case .settled = phase { settled.fulfill() }
            }

            manager.loadNativeWindowRestoreSessionForTesting()
            await withCheckedContinuation { continuation in
                let alreadyEntered = readEnteredLock.withLock { state -> Bool in
                    if state.entered { return true }
                    state.continuation = continuation
                    return false
                }
                if alreadyEntered { continuation.resume() }
            }
            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .loading)
            host.observeSceneMove(window)
            host.attachWindow(window)
            host.receiveScene(binding, attached: true)
            manager.nativeRestorationFinished()
            releaseRead.signal()

            await fulfillment(of: [settled], timeout: 5)

            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .settled(.complete))
            XCTAssertEqual(manager.allWindows.count, 3)
            XCTAssertEqual(manager.restoreCoordinator.ownerWindowID(for: key1), host.windowID)
            XCTAssertNil(host.openIntent)
            XCTAssertEqual(bindingKey, key1)
            XCTAssertEqual(host.sceneID, key1)
            XCTAssertEqual(host.state?.sceneID, key1)
            XCTAssertEqual(openedSlotIDs.count, 2)
            XCTAssertEqual(Set(openedSlotIDs), Set([key0, key2]))
            let fields = manager.restoreCoordinator.identityFields(checkpoint: 3)
            XCTAssertEqual(fields["launchReuse"], 1)
            XCTAssertEqual(fields["decodeSeen"], 0)
            XCTAssertEqual(fields["pending"], 0)
            XCTAssertEqual(fields["failed"], 0)
            XCTAssertEqual(fields["blocked"], 0)

            manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await manager.persistFrozenWindowSession()
            await tearDownHostAndWindows(manager: manager, hosts: [host], windows: [window], extraStates: childStates)

            let reloaded = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
            XCTAssertEqual(reloaded.version, 5)
            XCTAssertEqual(reloaded.windows.count, 3)
            XCTAssertEqual(pairMultiplicity(reloaded.windows), pairMultiplicity(savedRows))
            XCTAssertEqual(Set(reloaded.windows.compactMap(\.sceneID)), Set([key0, key1, key2]))
        }

        // 3. Mid-open quit retains unopened rows and tab selection.
        do {
            opener.resetForTesting()
            let sessionURL = tempDir.appendingPathComponent("mid-open-quit.json")
            let keyPreferred = UUID()
            let keyTabUnselected = UUID()
            let keyTabSelected = UUID()
            var preferred = makeEntry(
                id: UUID(), name: "Preferred", lastFocused: true,
                lastFocusedAt: Date(timeIntervalSince1970: 3000), instanceNumber: 1, mcpToolsEnabled: false
            )
            preferred.sceneID = keyPreferred
            var tabUnselected = makeEntry(
                id: UUID(), name: "TabA", lastFocused: false,
                lastFocusedAt: Date(timeIntervalSince1970: 1000), instanceNumber: 1, mcpToolsEnabled: false, tabGroup: 7
            )
            tabUnselected.sceneID = keyTabUnselected
            tabUnselected.isSelectedTab = false
            var tabSelected = makeEntry(
                id: UUID(), name: "TabB", lastFocused: false,
                lastFocusedAt: Date(timeIntervalSince1970: 2000), instanceNumber: 1, mcpToolsEnabled: false, tabGroup: 7
            )
            tabSelected.sceneID = keyTabSelected
            tabSelected.isSelectedTab = true
            let rows = [preferred, tabUnselected, tabSelected]
            try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: rows))
                .write(to: sessionURL, options: .atomic)

            let openedFirst = expectation(description: "first child open requested")
            var requestedOnce = false
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: fastConfig(slotOpenTimeout: .seconds(5), launchWindowGrace: .zero, settleDeadline: .seconds(5)),
                openMainWindow: { _ in
                    if !requestedOnce {
                        requestedOnce = true
                        openedFirst.fulfill()
                    }
                },
                isOpenerAvailable: { true }
            )
            let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: manager)
            host.automaticProviderModelDiscoveryEnabledForTesting = false
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
            var bindingKey: UUID?
            let binding = Binding<UUID?>(get: { bindingKey }, set: { bindingKey = $0 })

            manager.loadNativeWindowRestoreSessionForTesting()
            host.observeSceneMove(window)
            host.attachWindow(window)
            host.receiveScene(binding, attached: true)
            manager.nativeRestorationFinished()

            await fulfillment(of: [openedFirst], timeout: 5)
            XCTAssertEqual(manager.restoreCoordinatorPhaseForTesting, .opening)
            XCTAssertEqual(manager.restoreCoordinator.ownerWindowID(for: keyPreferred), host.windowID)

            manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await manager.persistFrozenWindowSession()
            await tearDownHostAndWindows(manager: manager, hosts: [host], windows: [window], extraStates: [])

            let reloaded = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
            XCTAssertEqual(reloaded.windows.count, 3)
            XCTAssertEqual(pairMultiplicity(reloaded.windows), pairMultiplicity(rows))
            XCTAssertEqual(Set(reloaded.windows.compactMap(\.sceneID)), Set([keyPreferred, keyTabUnselected, keyTabSelected]))
            let reloadedUnselected = try XCTUnwrap(reloaded.windows.first { $0.sceneID == keyTabUnselected })
            let reloadedSelected = try XCTUnwrap(reloaded.windows.first { $0.sceneID == keyTabSelected })
            XCTAssertNotNil(reloadedSelected.tabGroup)
            XCTAssertEqual(reloadedUnselected.tabGroup, reloadedSelected.tabGroup)
            XCTAssertEqual(reloadedUnselected.isSelectedTab, false)
            XCTAssertEqual(reloadedSelected.isSelectedTab, true)
        }

        // 4. Quit during loading and quit under write suppression keep disk bytes byte-identical.
        do {
            opener.resetForTesting()
            let loadingURL = tempDir.appendingPathComponent("during-loading.json")
            var entry = makeEntry(id: UUID(), name: "Protected", lastFocused: true, instanceNumber: 1, mcpToolsEnabled: false)
            entry.sceneID = UUID()
            let priorBytes = try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [entry]))
            try priorBytes.write(to: loadingURL, options: .atomic)

            let readEnteredLock = OSAllocatedUnfairLock<(entered: Bool, continuation: CheckedContinuation<Void, Never>?)>(
                initialState: (false, nil)
            )
            let releaseRead = DispatchSemaphore(value: 0)
            defer { releaseRead.signal() }

            let loadingManager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: loadingURL,
                windowSessionReadBytes: { url in
                    let pending: CheckedContinuation<Void, Never>? = readEnteredLock.withLock { state in
                        state.entered = true
                        let continuation = state.continuation
                        state.continuation = nil
                        return continuation
                    }
                    pending?.resume()
                    releaseRead.wait()
                    return try Data(contentsOf: url)
                },
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: fastConfig(launchWindowGrace: .zero)
            )
            loadingManager.loadNativeWindowRestoreSessionForTesting()
            await withCheckedContinuation { continuation in
                let alreadyEntered = readEnteredLock.withLock { state -> Bool in
                    if state.entered { return true }
                    state.continuation = continuation
                    return false
                }
                if alreadyEntered { continuation.resume() }
            }
            loadingManager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            releaseRead.signal()
            await loadingManager.persistFrozenWindowSession()
            XCTAssertEqual(try Data(contentsOf: loadingURL), priorBytes)

            let suppressedURL = tempDir.appendingPathComponent("write-suppressed.json")
            try priorBytes.write(to: suppressedURL, options: .atomic)
            let suppressedManager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: suppressedURL,
                startupRestorePolicy: .allSavedWindows,
                launchMigration: .firstInspection(acknowledge: { false }),
                restoreConfiguration: fastConfig(launchWindowGrace: .zero, settleDeadline: .seconds(5)),
                isOpenerAvailable: { true }
            )
            let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: suppressedManager)
            host.automaticProviderModelDiscoveryEnabledForTesting = false
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
            var bindingKey: UUID?
            let binding = Binding<UUID?>(get: { bindingKey }, set: { bindingKey = $0 })
            let settled = expectation(description: "write-suppressed restore settled")
            let priorOnPhaseChange = suppressedManager.restoreCoordinator.onPhaseChange
            suppressedManager.restoreCoordinator.onPhaseChange = { phase in
                priorOnPhaseChange?(phase)
                if case .settled = phase { settled.fulfill() }
            }
            suppressedManager.loadNativeWindowRestoreSessionForTesting()
            host.observeSceneMove(window)
            host.attachWindow(window)
            host.receiveScene(binding, attached: true)
            suppressedManager.nativeRestorationFinished()
            await fulfillment(of: [settled], timeout: 5)
            XCTAssertTrue(suppressedManager.isSessionWritesSuppressedForTesting)
            await suppressedManager.persistWindowSessionImmediately(reason: "suppressedAfterRestore")
            suppressedManager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await suppressedManager.persistFrozenWindowSession()
            await tearDownHostAndWindows(manager: suppressedManager, hosts: [host], windows: [window], extraStates: [])
            XCTAssertEqual(try Data(contentsOf: suppressedURL), priorBytes)
        }
    }

    func testUndecodedLaunchRestoresFiftyOneEligibleRows() async throws {
        let eligible: [WindowSessionEntry] = (0 ..< 51).map { index in
            let isGrouped = index >= 2 && index <= 4
            let isPreferred = index == 3
            var entry = makeEntry(
                id: UUID(),
                name: "Workspace \(index)",
                lastFocused: isPreferred,
                lastFocusedAt: Date(timeIntervalSince1970: Double(1000 + (isPreferred ? 500 : index))),
                instanceNumber: 1,
                frame: "{{\(index), 40}, {900, 650}}",
                tabGroup: isGrouped ? 7 : nil
            )
            entry.sceneID = UUID()
            entry.isMiniaturized = index.isMultiple(of: 5) && !isGrouped
            if isGrouped {
                entry.isSelectedTab = index == 4
            }
            return entry
        }
        let systemEntry = makeEntry(name: "Default", isSystem: true)
        let ephemeralEntry = makeEntry(name: "Scratch", isEphemeral: true)
        let allRows = [systemEntry] + eligible + [ephemeralEntry]

        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }

        let launchWindowID = 1
        var nextChildWindowID = 100
        var openedSlotIDs: [UUID] = []
        var appliedOrder: [(windowID: Int, entry: WindowSessionEntry)] = []
        var launchResolved = false

        coordinator.isOpenerAvailable = { true }
        coordinator.hasPendingMainWindowRequest = { false }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlotIDs.append(slotID)
            let childWindowID = nextChildWindowID
            nextChildWindowID += 1
            XCTAssertEqual(
                coordinator?.windowRegistered(windowID: childWindowID, intent: .restore(slotID: slotID), sceneID: slotID),
                true
            )
        }
        coordinator.applyEntry = { windowID, entry, _, completion in
            appliedOrder.append((windowID, entry))
            completion()
        }
        let settled = expectation(description: "51 eligible rows settled")
        coordinator.onPhaseChange = { if case .settled = $0 { settled.fulfill() } }

        coordinator.beginLoading(awaitNativeRestoration: true)
        let sample = WindowRestoreCoordinator.SceneSample(initial: nil, stateInitial: nil)
        sample.moved = true
        sample.attached = true
        coordinator.observeScene(sample, windowID: launchWindowID) { [weak coordinator] in
            guard let coordinator, !launchResolved else { return }
            switch coordinator.sceneDecision(windowID: launchWindowID, key: nil, decoded: false) {
            case .wait:
                break
            case .launch:
                launchResolved = true
                coordinator.resolveScene(launchWindowID)
                XCTAssertTrue(coordinator.windowRegistered(windowID: launchWindowID, intent: nil, verifiedLaunch: true))
            case let other:
                XCTFail("Unexpected decision for sole undecoded launch scene: \(other)")
            }
        }
        coordinator.finishLoading(entries: allRows, policy: .allSavedWindows)
        XCTAssertFalse(launchResolved)
        XCTAssertTrue(openedSlotIDs.isEmpty)

        coordinator.nativeRestorationFinished()
        await fulfillment(of: [settled], timeout: 5)

        XCTAssertEqual(coordinator.phase, .settled(.complete))
        XCTAssertTrue(launchResolved)
        XCTAssertEqual(coordinator.slots.count, 51)
        XCTAssertFalse(coordinator.slots.contains { $0.entry.isSystemWorkspace || $0.entry.isEphemeral })
        XCTAssertEqual(openedSlotIDs.count, 50)
        XCTAssertEqual(Set(openedSlotIDs).count, 50)
        XCTAssertEqual(appliedOrder.count, 51)
        XCTAssertEqual(Set(appliedOrder.map(\.windowID)).count, 51)
        XCTAssertEqual(Set(coordinator.slots.compactMap(\.state.owner)).count, 51)

        let expectedFirstKey = try XCTUnwrap(eligible[4].sceneID)
        XCTAssertEqual(appliedOrder.first?.windowID, launchWindowID)
        XCTAssertEqual(appliedOrder.first?.entry.sceneID, expectedFirstKey)
        XCTAssertEqual(appliedOrder.first?.entry.workspaceID, eligible[4].workspaceID)
        XCTAssertEqual(appliedOrder.first?.entry.isSelectedTab, true)
        XCTAssertFalse(openedSlotIDs.contains(expectedFirstKey))

        let appliedByKey = Dictionary(uniqueKeysWithValues: appliedOrder.compactMap { item in
            item.entry.sceneID.map { ($0, item.entry) }
        })
        for row in eligible {
            let key = try XCTUnwrap(row.sceneID)
            XCTAssertEqual(appliedByKey[key]?.workspaceID, row.workspaceID)
            XCTAssertEqual(appliedByKey[key]?.isMiniaturized, row.isMiniaturized)
            XCTAssertEqual(appliedByKey[key]?.tabGroup, row.tabGroup)
            XCTAssertEqual(appliedByKey[key]?.isSelectedTab, row.isSelectedTab)
        }

        let fields = coordinator.identityFields(checkpoint: 3)
        XCTAssertEqual(fields["launchReuse"], 1)
        XCTAssertEqual(fields["decodeSeen"], 0)
        XCTAssertEqual(fields["coldRequested"], 50)
        XCTAssertEqual(fields["coldAccepted"], 50)
        XCTAssertEqual(fields["pending"], 0)
        XCTAssertEqual(fields["failed"], 0)
        XCTAssertEqual(fields["blocked"], 0)
    }

    func testLateExactClaimCannotReopenStartupAdmissionOrRetirement() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(slotOpenTimeout: .zero, launchWindowGrace: .zero))
        defer { coordinator.cancelForTermination() }
        let key = UUID()
        var saved = makeEntry(name: "Late")
        saved.sceneID = key
        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { [weak coordinator] slot in
            XCTAssertEqual(slot, key)
            // A scene already under observation can outlive the initial settlement.
            coordinator?.observeScene(.init(initial: nil, stateInitial: nil), windowID: 1) {}
        }
        var finish: (@MainActor () -> Void)?
        coordinator.applyEntry = { _, _, _, done in finish = done }
        coordinator.beginLoading(awaitNativeRestoration: true)
        coordinator.finishLoading(entries: [saved])
        coordinator.nativeRestorationFinished()
        try await waitUntil("cold timeout") { coordinator.phase == .settled(.incomplete(unopened: 1)) }
        XCTAssertEqual(coordinator.sceneDecision(windowID: 2, key: key, decoded: true), .exact)
        XCTAssertTrue(coordinator.windowRegistered(windowID: 2, intent: .nativeRestored, sceneID: key))
        XCTAssertEqual(coordinator.phase, .opening)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 1, key: key, decoded: true), .blocked)
        coordinator.resolveScene(1)

        coordinator.observeScene(.init(initial: key, stateInitial: key), windowID: 3) {}
        coordinator.observeScene(.init(initial: nil, stateInitial: nil), windowID: 4) {}
        XCTAssertEqual(coordinator.sceneDecision(windowID: 3, key: key, decoded: true), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 4, key: UUID(), decoded: false, issued: .restore(slotID: key)), .blocked)
        XCTAssertEqual(coordinator.sceneDecision(windowID: 4, key: UUID(), decoded: true), .ordinary)
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["protected"], 0)
        try XCTUnwrap(finish)()
        XCTAssertEqual(coordinator.ownerWindowID(for: key), 2)
        XCTAssertEqual(coordinator.phase, .settled(.complete))
        XCTAssertEqual(coordinator.identityFields(checkpoint: 3)["retired"], 0)
    }

    func testLateExactClaimAfterSettlementHasItsOwnDeadline() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(
            slotOpenTimeout: .zero, launchWindowGrace: .zero, sleepForDeadline: deadlines.sleep
        ))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var saved = makeEntry(name: "Late")
        saved.sceneID = UUID()
        var lifetime = WindowRestoreLifetime()
        coordinator.openWindow = { _ in }
        coordinator.applyEntry = { _, entry, _, done in
            _ = lifetime.accept(entry, completion: done)
        }
        coordinator.onDispatchDeadline = {
            let completion = lifetime.abandonOverdue()
            completion?()
        }
        coordinator.beginLoading()
        coordinator.finishLoading(entries: [saved])
        try await waitUntil("cold timeout") { coordinator.phase == .settled(.incomplete(unopened: 1)) }
        deadlines.drain()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: .nativeRestored, sceneID: saved.sceneID))
        XCTAssertFalse(coordinator.shouldPersistNow(reason: "late"))
        try await waitUntil("late deadline armed") { !deadlines.pending.isEmpty }
        deadlines.drain()
        try await waitUntil("held readiness abandoned") { !coordinator.persistenceGate.isRestoreInProgress }
        XCTAssertEqual(coordinator.takeFlushableDeferredReason(), "late")
        XCTAssertEqual(lifetime.protectedEntry, saved)
        XCTAssertFalse(lifetime.hasUnfinishedExecution)
        XCTAssertEqual(coordinator.oversightTopologyState(
            hasPendingWindowExecution: lifetime.hasUnfinishedExecution, windowAbandonedCount: lifetime.abandonedRestoreCount
        ), .incompleteLeftoversAbandoned(count: 1))
    }

    func testDeadlineReleasesQueuedWindowsWithoutRefundingRunningPermits() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var lifetimes = Array(repeating: WindowRestoreLifetime(), count: 54)
        let rows = (0 ..< 54).map { index in
            var row = makeEntry(name: "Tab \(index)")
            row.sceneID = UUID()
            return row
        }
        coordinator.applyEntry = { id, entry, _, done in
            _ = lifetimes[id].accept(entry, completion: done)
        }
        coordinator.onDispatchDeadline = {
            for index in lifetimes.indices {
                let completion = lifetimes[index].abandonOverdue()
                completion?()
            }
        }
        coordinator.beginLoading()
        coordinator.finishLoading(entries: rows)
        for i in rows.indices {
            coordinator.windowRegistered(windowID: i, intent: .nativeRestored, sceneID: rows[i].sceneID)
        }
        var running: [WindowRestoreLifetime.Dispatch] = []
        for id in 0 ..< 2 {
            let admitted = await coordinator.acquireDispatch(windowID: id)
            XCTAssertTrue(admitted)
            try running.append(XCTUnwrap(lifetimes[id].takePendingForDispatch()))
        }
        let waiting = (2 ..< 54).map { id in
            Task { @MainActor in await coordinator.acquireDispatch(windowID: id) }
        }
        try await waitUntil("52 queued") { coordinator.queuedDispatchCount == 52 && !deadlines.pending.isEmpty }
        coordinator.windowUnregistered(windowID: 2)
        coordinator.cancelDispatch(windowID: 3)
        for id in [2, 3] {
            let retired = lifetimes[id].retirePending()
            retired?()
        }
        XCTAssertEqual(coordinator.queuedDispatchCount, 50)
        try await waitUntil("deadline refreshed") { deadlines.pending.count > 1 }
        deadlines.drain()
        try await waitUntil("queue drained") { coordinator.queuedDispatchCount == 0 }
        for task in waiting {
            let admitted = await task.value
            XCTAssertFalse(admitted)
        }
        XCTAssertFalse(lifetimes.contains(where: \.hasUnfinishedExecution))
        XCTAssertEqual(lifetimes[4].protectedEntry, rows[4])
        XCTAssertEqual(coordinator.oversightTopologyState(hasPendingWindowExecution: false, windowAbandonedCount: lifetimes.reduce(0) { $0 + $1.abandonedRestoreCount }), .incompleteLeftoversAbandoned(count: 52))
        let overLimit = await coordinator.acquireDispatch(windowID: 55)
        XCTAssertFalse(overLimit)
        coordinator.releaseDispatch()
        let available = await coordinator.acquireDispatch(windowID: 55)
        XCTAssertTrue(available)
        lifetimes[0].finishDispatch(acceptanceSequence: running[0].acceptanceSequence)
        XCTAssertEqual(lifetimes[0].abandonedRestoreCount, 0)
        coordinator.releaseDispatch()
        coordinator.releaseDispatch()
    }

    func testStalledRestorePreservesUnopenedEntriesDespiteDuplicateAndLateCompletions() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        let entries = (1 ... 51).map { makeEntry(name: "Project \($0)") }
        var completions: [@MainActor () -> Void] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: completions.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, _, _, finish in completions.append(finish) }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        try await waitUntil("initial pair") { completions.count == 2 && deadlines.pending.count == 1 }
        let first = try XCTUnwrap(completions.first)
        first()
        try await waitUntil("replacement and refreshed deadline") {
            completions.count == 3 && deadlines.pending.count == 2
        }
        XCTAssertFalse(coordinator.shouldPersistNow(reason: "stall"))
        first()
        coordinator.windowUnregistered(windowID: 999)
        deadlines.drain()
        try await waitUntil("both timers delivered") { deadlines.delivered == 2 }
        XCTAssertEqual(coordinator.phase, .settled(.incomplete(unopened: 48)))
        XCTAssertEqual(coordinator.takeFlushableDeferredReason(), "stall")
        for finish in completions {
            finish()
        }
        XCTAssertEqual(coordinator.unclaimedEntries.map(\.workspaceID), entries.dropFirst(3).map(\.workspaceID))
        XCTAssertEqual(coordinator.preservedEntries.map(\.restoreFailureCount), Array(repeating: 1, count: 48))
        XCTAssertNil(coordinator.takeFlushableDeferredReason())
        XCTAssertTrue(coordinator.shouldPersistNow(reason: "after"))
    }

    func testClosingAnApplyingWindowGivesItsReplacementAFreshDeadline() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var finishes: [@MainActor () -> Void] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: finishes.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, _, _, finish in finishes.append(finish) }
        let entries = (1 ... 4).map { makeEntry(name: "Window \($0)") }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        try await waitUntil("first pair") { finishes.count == 2 && deadlines.pending.count == 1 }
        coordinator.windowUnregistered(windowID: 1)
        try await waitUntil("replacement timer") { finishes.count == 3 && deadlines.pending.count == 2 }
        guard deadlines.pending.count == 2 else { return }
        deadlines.pending.removeFirst().resume()
        try await waitUntil("cancelled timer") { deadlines.delivered == 1 }
        XCTAssertEqual(coordinator.phase, .opening)
        try XCTUnwrap(finishes.first)()
        coordinator.windowUnregistered(windowID: 1)
        deadlines.drain()
        try await waitUntil("replacement timer") { deadlines.delivered == 2 }
        XCTAssertEqual(coordinator.phase, .settled(.incomplete(unopened: 1)))
        XCTAssertEqual(coordinator.unclaimedEntries.map(\.workspaceID), [entries[3].workspaceID])
    }

    func testTerminationFencesProgressOfLastWindow() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var finish: (@MainActor () -> Void)?
        var updates = 0
        coordinator.onRestoreProgress = { updates += 1 }
        coordinator.applyEntry = { _, _, _, completion in finish = completion }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [makeEntry(name: "A")])
        try await waitUntil("sole window deadline") { deadlines.pending.count == 1 }
        coordinator.cancelForTermination()
        let before = updates
        try XCTUnwrap(finish)()
        coordinator.windowUnregistered(windowID: 1)
        deadlines.drain()
        try await waitUntil("cancelled timer") { deadlines.delivered == 1 }
        XCTAssertEqual(updates, before)
        XCTAssertEqual(coordinator.phase, .opening)
        XCTAssertFalse(coordinator.windowRegistered(windowID: 2, intent: nil))
    }

    func testTerminationKeepsDeadlineCancelledAfterLateCompletion() async throws {
        let deadlines = Deadlines()
        let coordinator = WindowRestoreCoordinator(configuration: .init(sleepForDeadline: deadlines.sleep))
        defer {
            coordinator.cancelForTermination()
            deadlines.drain()
        }
        var finish: (@MainActor () -> Void)?
        coordinator.applyEntry = { _, _, _, completion in finish = completion }
        coordinator.isOpenerAvailable = { false }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        let unopened = makeEntry(name: "B")
        coordinator.finishLoading(entries: [makeEntry(name: "A"), unopened])
        try await waitUntil("deadline armed") { deadlines.pending.count == 1 }
        coordinator.cancelForTermination()
        try XCTUnwrap(finish)()
        deadlines.drain()
        try await waitUntil("cancelled deadline delivered") { deadlines.delivered == 1 }
        XCTAssertTrue(deadlines.pending.isEmpty)
        XCTAssertEqual(coordinator.phase, .opening)
        var migrated = unopened
        migrated.sceneID = coordinator.slots[1].id
        XCTAssertEqual(coordinator.unclaimedEntries, [migrated])
    }

    func testConcurrentApplyLimitHoldsUntilCapacityFrees() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(
            slotOpenTimeout: .seconds(2),
            launchWindowGrace: .milliseconds(20),
            settleDeadline: .seconds(4),
            maxConcurrentApplies: 2
        ))
        var pendingCompletions: [Int: @MainActor () -> Void] = [:]
        var openedSlots: [UUID] = []
        var nextWindowID = 10

        coordinator.isOpenerAvailable = { true }
        coordinator.openWindow = { [weak coordinator] slotID in
            openedSlots.append(slotID)
            let id = nextWindowID
            nextWindowID += 1
            coordinator?.windowRegistered(windowID: id, intent: .restore(slotID: slotID))
        }
        coordinator.applyEntry = { windowID, _, _, completion in
            pendingCompletions[windowID] = completion
        }

        let entries = [
            makeEntry(name: "A"),
            makeEntry(name: "B"),
            makeEntry(name: "C")
        ]
        coordinator.beginLoading()
        XCTAssertTrue(coordinator.windowRegistered(windowID: 1, intent: nil))
        coordinator.finishLoading(entries: entries, policy: .allSavedWindows)

        try await waitUntil("two applies in flight") {
            pendingCompletions.count == 2
        }
        // Sleep briefly to prove slot 3 does NOT open while 2 applies are still active.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(openedSlots.count, 1, "Only slot B should have opened while A and B are applying")

        // Finish window 1 -> capacity frees -> slot C opens.
        pendingCompletions.removeValue(forKey: 1)?()
        try await waitUntil("slot C opens and applies") {
            openedSlots.count == 2 && pendingCompletions.count == 2
        }
        for completion in pendingCompletions.values {
            completion()
        }
        pendingCompletions.removeAll()
        try await waitUntil("all three settle") {
            coordinator.phase == .settled(.complete)
        }
    }

    // MARK: - Placement & Tab Group Ordering

    func testBackgroundPresentationIsExclusiveToRestoreRequests() {
        var placement = WindowRestorePlacementPlanner.Placement()
        XCTAssertEqual(placement.presentation(for: nil), .unchanged)
        XCTAssertEqual(placement.presentation(for: .restore(slotID: UUID())), .background)
        placement.isMiniaturized = true
        XCTAssertEqual(placement.presentation(for: .restore(slotID: UUID())), .miniaturized)
        XCTAssertEqual(placement.presentation(for: nil), .miniaturized)
        XCTAssertEqual(placement.presentation(for: .mcp(requestID: UUID())), .unchanged)
        XCTAssertEqual(placement.presentation(for: .empty), .unchanged)
    }

    func testMiniaturizationRoundTripsAndVisibleLaunchWindowWins() throws {
        var minimized = makeEntry(name: "Dock", lastFocused: true, lastFocusedAt: Date())
        minimized.isMiniaturized = true
        let legacy = makeEntry(name: "Legacy")
        let data = try JSONEncoder().encode([minimized, legacy])
        let entries = try JSONDecoder().decode([WindowSessionEntry].self, from: data)
        XCTAssertEqual(entries[0].isMiniaturized, true)
        XCTAssertNil(entries[1].isMiniaturized)
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: entries), 1)
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: [minimized]), 0)
        XCTAssertEqual(WindowRestoreCoordinator.preferredEntryIndex(in: entries, preferVisible: false), 0)
        var planner = WindowRestorePlacementPlanner()
        XCTAssertTrue(planner.placement(for: entries[0], windowID: 1, isWindowOpen: { _ in false }).isMiniaturized)
    }

    func testInterruptedQuitPreservesUnopenedAndApplyingSlotsButHonorsCloseAndNewWindows() {
        let coordinator = WindowRestoreCoordinator()
        coordinator.applyEntry = { _, _, _, _ in }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        let applying = makeEntry(name: "Applying", tabGroup: 0)
        let pending = makeEntry(name: "Pending", tabGroup: 0)
        let added = makeEntry(name: "New", tabGroup: 0)
        coordinator.finishLoading(entries: [applying, pending])
        coordinator.cancelForTermination()
        let candidates = [
            WindowSessionCaptureCandidate(windowID: 1, entry: nil),
            WindowSessionCaptureCandidate(windowID: 2, entry: added)
        ]
        let before = coordinator.interruptedSnapshot(candidates: candidates, excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(before.windows.prefix(2).map(\.workspaceID), [applying.workspaceID, pending.workspaceID])
        XCTAssertEqual(before.windows.first?.tabGroup, before.windows.dropFirst().first?.tabGroup)
        var host = applying
        host.isMiniaturized = true
        host.frame = NSStringFromRect(NSRect(x: 11, y: 22, width: 1050, height: 660))
        let moved = coordinator.interruptedSnapshot(candidates: [.init(windowID: 1, entry: host)], excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(moved.windows.last?.frame, host.frame)
        XCTAssertEqual(moved.windows.last?.isMiniaturized, true)
        let after = coordinator.interruptedSnapshot(candidates: candidates, excluding: [1], tabHosts: [:])
        XCTAssertEqual(after.windows.map(\.workspaceID), [pending.workspaceID, added.workspaceID])
        XCTAssertNotEqual(after.windows.first?.tabGroup, after.windows.last?.tabGroup)
    }

    func testRestoreUsesLastActiveTabOfEachBackgroundGroupWithoutChangingSavedIndices() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig())
        let foreground = makeEntry(name: "Foreground", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 80))
        let left = makeEntry(name: "Left", lastFocusedAt: Date(timeIntervalSince1970: 10), tabGroup: 4)
        let right = makeEntry(name: "Right", lastFocusedAt: Date(timeIntervalSince1970: 20), tabGroup: 4)
        var minimizedLeft = makeEntry(name: "Other left", tabGroup: 9)
        var minimizedRight = makeEntry(name: "Other right", lastFocusedAt: Date(timeIntervalSince1970: 30), tabGroup: 9)
        minimizedLeft.isMiniaturized = true
        minimizedRight.isMiniaturized = true
        var indices: [Int] = []
        coordinator.openWindow = { [weak coordinator] slot in
            coordinator?.windowRegistered(windowID: indices.count + 1, intent: .restore(slotID: slot))
        }
        coordinator.applyEntry = { _, _, index, complete in
            indices.append(index)
            complete()
        }
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [foreground, left, right, minimizedLeft, minimizedRight])
        try await waitUntil("both background tab groups settle") { coordinator.phase == .settled(.complete) }
        XCTAssertEqual(indices, [0, 2, 1, 4, 3])
        XCTAssertEqual(coordinator.slots.map(\.snapshotIndex), [0, 1, 2, 3, 4])
    }

    func testInterruptedQuitDoesNotRegroupOrMoveADetachedTab() throws {
        let coordinator = WindowRestoreCoordinator()
        let first = makeEntry(name: "Host", tabGroup: 7)
        let second = makeEntry(name: "Detached", tabGroup: 7)
        let third = makeEntry(name: "Pending", tabGroup: 7)
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [first, second, third])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[1].id))
        coordinator.cancelForTermination()

        var host = first
        host.tabGroup = nil
        host.frame = NSStringFromRect(NSRect(x: 8, y: 16, width: 1200, height: 720))
        host.isMiniaturized = false
        var detached = second
        detached.tabGroup = nil
        detached.frame = NSStringFromRect(NSRect(x: 400, y: 220, width: 1100, height: 800))
        detached.isMiniaturized = true
        let snapshot = coordinator.interruptedSnapshot(candidates: [
            .init(windowID: 1, entry: host), .init(windowID: 2, entry: detached)
        ], excluding: [], tabHosts: [7: 1])
        let restoredHost = try XCTUnwrap(snapshot.windows.first { $0.workspaceID == host.workspaceID })
        let pending = try XCTUnwrap(snapshot.windows.first { $0.workspaceID == third.workspaceID })
        XCTAssertEqual(snapshot.windows.count, 3)
        XCTAssertNotNil(restoredHost.tabGroup)
        XCTAssertEqual(pending.tabGroup, restoredHost.tabGroup)
        XCTAssertEqual(restoredHost.frame, host.frame)
        XCTAssertEqual(pending.frame, host.frame)
        XCTAssertEqual(pending.isMiniaturized, false)
        XCTAssertEqual(snapshot.windows.first { $0.workspaceID == detached.workspaceID }, detached)
    }

    func testExplicitlySelectedTabLeadsItsGroupEvenWhenAnotherMemberHasANewerTimestamp() throws {
        var left = makeEntry(name: "Left", lastFocused: true, lastFocusedAt: Date(), tabGroup: 4)
        left.isSelectedTab = false
        var right = makeEntry(name: "Right", tabGroup: 4)
        right.isSelectedTab = true
        let data = try JSONEncoder().encode([left, right])
        let entries = try JSONDecoder().decode([WindowSessionEntry].self, from: data)
        XCTAssertEqual(entries, [left, right])
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: entries)
        defer { coordinator.cancelForTermination() }
        XCTAssertEqual(coordinator.preferredSlotID, coordinator.slots[1].id)
        XCTAssertEqual(coordinator.slots[1].state, .applied(windowID: 1))
    }

    func testInterruptedQuitKeepsTheSelectedHostBeforeTheSecondTabArrives() {
        let left = makeEntry(name: "Left", lastFocusedAt: Date(timeIntervalSince1970: 30), tabGroup: 4)
        var right = makeEntry(name: "Right", tabGroup: 4)
        right.isSelectedTab = true
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [left, right])
        coordinator.cancelForTermination()
        right.tabGroup = nil
        right.isSelectedTab = nil
        let saved = coordinator.interruptedSnapshot(
            candidates: [.init(windowID: 1, entry: right)], excluding: [], tabHosts: [4: 1]
        )
        XCTAssertEqual(saved.windows.map(\.workspaceName), ["Left", "Right"])
        let next = WindowRestoreCoordinator()
        next.beginLoading()
        next.windowRegistered(windowID: 2, intent: nil)
        next.finishLoading(entries: saved.windows)
        defer { next.cancelForTermination() }
        XCTAssertEqual(next.slots.first { $0.state == .applied(windowID: 2) }?.entry.workspaceID, right.workspaceID)
    }

    func testClosingATabHostKeepsPendingWindowsWithASurvivingSibling() throws {
        let first = makeEntry(name: "Host", tabGroup: 4)
        let detached = makeEntry(name: "Detached", tabGroup: 4)
        let sibling = makeEntry(name: "Sibling", tabGroup: 4)
        let pending = makeEntry(name: "Pending", tabGroup: 4)
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [first, detached, sibling, pending])
        var planner = WindowRestorePlacementPlanner()
        for index in 0 ... 2 {
            let slot = coordinator.slots[index]
            if index > 0 { coordinator.windowRegistered(windowID: index + 1, intent: .restore(slotID: slot.id)) }
            _ = planner.placement(for: slot.entry, windowID: index + 1, tabOrderIndex: index, isWindowOpen: { _ in true })
        }
        XCTAssertEqual(planner.close(windowID: 1, survivingTabs: [99, 3]), 3)
        let next = planner.placement(for: pending, windowID: 4, tabOrderIndex: 3, isWindowOpen: { $0 != 1 })
        XCTAssertEqual(next.tabHostWindowID, 3)
        coordinator.cancelForTermination()
        var liveSibling = sibling
        liveSibling.tabGroup = nil
        liveSibling.frame = NSStringFromRect(NSRect(x: 120, y: 60, width: 1200, height: 720))
        var liveDetached = detached
        liveDetached.tabGroup = nil
        let saved = coordinator.interruptedSnapshot(
            candidates: [.init(windowID: 2, entry: liveDetached), .init(windowID: 3, entry: liveSibling)],
            excluding: [1],
            tabHosts: planner.tabHostByGroup
        )
        XCTAssertEqual(saved.windows.map(\.workspaceName), ["Sibling", "Pending", "Detached"])
        let group = try XCTUnwrap(saved.windows.first?.tabGroup)
        let restored = try XCTUnwrap(saved.windows.first { $0.workspaceID == pending.workspaceID })
        XCTAssertEqual(restored.tabGroup, group)
        XCTAssertEqual(restored.frame, liveSibling.frame)
        XCTAssertEqual(saved.windows.last, liveDetached)
        XCTAssertNil(planner.close(windowID: 3, survivingTabs: []))
        XCTAssertNil(planner.tabHostByGroup[4])
    }

    func testPartialNativeGroupKeepsPendingSelectionRegardlessOfPlannerHost() {
        for order in [[1, 2, 3], [3, 1, 2]] {
            let coordinator = WindowRestoreCoordinator()
            var planner = WindowRestorePlacementPlanner()
            var rows = ["A", "B", "C"].map { makeEntry(name: $0, tabGroup: 7) }
            for index in rows.indices {
                rows[index].sceneID = UUID()
                rows[index].isSelectedTab = index == 2
            }
            coordinator.beginLoading(awaitNativeRestoration: true)
            coordinator.finishLoading(entries: rows)
            for id in order {
                let entry = rows[id - 1]
                XCTAssertTrue(coordinator.windowRegistered(windowID: id, intent: .nativeRestored, sceneID: entry.sceneID))
                _ = planner.placement(for: entry, windowID: id, tabOrderIndex: id - 1, isWindowOpen: { _ in true })
            }
            coordinator.cancelForTermination()
            XCTAssertEqual(planner.tabHostByGroup[7], order.first)
            rows[0].tabGroup = 0
            rows[0].isSelectedTab = true
            rows[1].tabGroup = 0
            rows[2].tabGroup = nil
            rows[2].isSelectedTab = nil
            let snapshot = coordinator.interruptedSnapshot(candidates: [
                .init(windowID: 1, entry: rows[0]), .init(windowID: 2, entry: rows[1]),
                .init(windowID: 3, entry: rows[2], awaitingTabPlacement: true)
            ], excluding: [], tabHosts: planner.tabHostByGroup, settledLeftovers: [])
            XCTAssertEqual(snapshot.windows.map(\.sceneID), rows.map(\.sceneID))
            XCTAssertEqual(snapshot.windows.map(\.tabGroup), [0, 0, 0])
            XCTAssertEqual(snapshot.windows.map(\.isSelectedTab), [false, false, true])
        }
    }

    func testUnattachedNativeTabsKeepMembershipDuringAndAfterWorkspaceRestore() throws {
        let coordinator = WindowRestoreCoordinator()
        var first = makeEntry(name: "First", tabGroup: 0)
        var second = makeEntry(name: "Second", tabGroup: 0)
        second.isSelectedTab = true
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [first, second])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[0].id))
        coordinator.cancelForTermination()
        first.tabGroup = nil
        second.tabGroup = nil
        second.isSelectedTab = nil
        let unrelated = makeEntry(name: "Unrelated", tabGroup: 0)
        let leftovers = makeEntry(name: "Retry")
        for settled in [false, true] {
            let snapshot = coordinator.interruptedSnapshot(
                candidates: [
                    .init(windowID: 1, entry: second, awaitingTabPlacement: true),
                    .init(windowID: 2, entry: first, awaitingTabPlacement: true),
                    .init(windowID: 3, entry: unrelated)
                ],
                excluding: [],
                tabHosts: [0: 1],
                settledLeftovers: settled ? [leftovers] : nil
            )
            let windows = snapshot.windows
            XCTAssertEqual(windows.map(\.workspaceName), settled ? ["First", "Second", "Unrelated", "Retry"] : ["First", "Second", "Unrelated"])
            let group = try XCTUnwrap(windows.first?.tabGroup)
            XCTAssertEqual(windows[1].tabGroup, group)
            XCTAssertEqual(windows[1].isSelectedTab, true)
            XCTAssertNotEqual(windows[2].tabGroup, group)
        }
    }

    func testOnlyThePreferredFallbackCanTakeFocusAndOnlyWhileUnclaimed() {
        let request = MainWindowOpenIntent.restore(slotID: UUID())
        var placement = WindowRestorePlacementPlanner.Placement()
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: true), .background)
        placement.isLaunchFallback = true
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: false), .background)
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: true), .initial)
        XCTAssertEqual(placement.presentation(for: .empty, canPresentInitialWindow: true), .unchanged)
        placement.isMiniaturized = true
        XCTAssertEqual(placement.presentation(for: request, canPresentInitialWindow: true), .miniaturized)
    }

    func testMissingSiblingKeepsReorderedLiveTabs() async throws {
        let coordinator = WindowRestoreCoordinator(configuration: fastConfig(launchWindowGrace: .zero))
        let a = makeEntry(name: "A", tabGroup: 0)
        let b = makeEntry(name: "B", tabGroup: 0)
        let c = makeEntry(name: "C", tabGroup: 0)
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        coordinator.finishLoading(entries: [a, b, c])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[1].id))
        try await waitUntil("missing C") { coordinator.failedSlotCount == 1 }
        let snapshot = coordinator.interruptedSnapshot(candidates: [
            .init(windowID: 2, entry: b), .init(windowID: 1, entry: a)
        ], excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(snapshot.windows.map(\.workspaceName), ["B", "A", "C"])
        XCTAssertEqual(snapshot.windows.map(\.tabGroup), [0, 0, 0])
    }

    func testInterruptedQuitKeepsLiveOrderOfCompletedGroup() {
        let coordinator = WindowRestoreCoordinator()
        coordinator.beginLoading()
        coordinator.windowRegistered(windowID: 1, intent: nil)
        let first = makeEntry(name: "First", tabGroup: 0)
        let second = makeEntry(name: "Second", tabGroup: 0)
        let pending = makeEntry(name: "Pending")
        coordinator.finishLoading(entries: [first, second, pending])
        coordinator.windowRegistered(windowID: 2, intent: .restore(slotID: coordinator.slots[1].id))
        coordinator.cancelForTermination()
        let snapshot = coordinator.interruptedSnapshot(candidates: [
            .init(windowID: 2, entry: second), .init(windowID: 1, entry: first)
        ], excluding: [], tabHosts: [0: 1])
        XCTAssertEqual(snapshot.windows.filter { $0.tabGroup != nil }, [second, first])
    }

    func testPlacementPlannerKeepsExactFramesAndExplicitTabMembership() {
        var planner = WindowRestorePlacementPlanner()
        let frame = NSStringFromRect(NSRect(x: 100, y: 200, width: 1000, height: 700))

        let tab1 = makeEntry(name: "Tab1", frame: frame, tabGroup: 0)
        let tab2 = makeEntry(name: "Tab2", frame: frame, tabGroup: 0)
        let sep1 = makeEntry(name: "Sep1", frame: frame, tabGroup: nil)
        let sep2 = makeEntry(name: "Sep2", frame: frame, tabGroup: nil)

        let pTab1 = planner.placement(for: tab1, windowID: 1, tabOrderIndex: 0, isWindowOpen: { _ in true })
        XCTAssertEqual(pTab1.frame, NSRect(x: 100, y: 200, width: 1000, height: 700))
        XCTAssertNil(pTab1.tabHostWindowID)
        XCTAssertEqual(pTab1.tabOrderIndex, 0)

        let pTab2 = planner.placement(for: tab2, windowID: 2, tabOrderIndex: 1, isWindowOpen: { $0 == 1 })
        XCTAssertEqual(pTab2.tabHostWindowID, 1)
        XCTAssertEqual(pTab2.tabOrderIndex, 1)
        XCTAssertEqual(pTab2.frame, pTab1.frame)

        let pSep1 = planner.placement(for: sep1, windowID: 3, isWindowOpen: { _ in true })
        XCTAssertNil(pSep1.tabHostWindowID)
        XCTAssertEqual(pSep1.frame, pTab1.frame)

        let pSep2 = planner.placement(for: sep2, windowID: 4, isWindowOpen: { _ in true })
        XCTAssertEqual(pSep2.frame, pTab1.frame)
    }

    func testOrderedByTabGroupGroupsTabsInOnScreenTabOrder() {
        struct Item: Equatable {
            let name: String
            let group: Int?
            let tabIndex: Int?
        }
        let items = [
            Item(name: "TabB", group: 1, tabIndex: 1),
            Item(name: "Standalone", group: nil, tabIndex: nil),
            Item(name: "TabA", group: 1, tabIndex: 0),
            Item(name: "TabC", group: 1, tabIndex: 2)
        ]
        let ordered = WindowSessionSnapshotBuilder.orderedByTabGroup(
            items,
            group: \.group,
            tabIndex: \.tabIndex
        )
        XCTAssertEqual(ordered.map(\.name), ["TabA", "TabB", "TabC", "Standalone"])
    }

    // MARK: - End-to-End Manager + Disk Safety + Policy

    private final class MiniaturizedWindow: NSWindow {
        override var isMiniaturized: Bool {
            true
        }
    }

    private func makeMiniaturizedWindow() -> NSWindow {
        MiniaturizedWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
    }

    func testEagerNativeTabsSurviveImmediateQuitUnlessDetachedAfterGrouping() async throws {
        for detach in [false, true] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let owner = WindowStatesManager.makeForTesting(windowSessionFileURL: url)
            let entries = ["Left", "Right"].map { name -> WindowSessionEntry in
                var row = makeEntry(name: name, mcpToolsEnabled: false, tabGroup: 77)
                row.sceneID = UUID()
                row.isMiniaturized = true
                row.isSelectedTab = name == "Right"
                return row
            }
            owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
            owner.restoreCoordinator.finishLoading(entries: entries)
            _ = NSApplication.shared
            let windows = entries.map { entry in
                let host = MainWindowSceneHost(
                    sceneSample: .init(initial: entry.sceneID, stateInitial: entry.sceneID), windowStatesManager: owner
                )
                let window = makeMiniaturizedWindow()
                host.attachWindow(window)
                host.receiveScene(.constant(entry.sceneID), attached: true)
                return window
            }
            defer { windows.forEach { $0.delegate = nil } }
            XCTAssertEqual(owner.allWindows.count, 2)
            XCTAssertTrue(windows.allSatisfy { ($0.tabbedWindows?.count ?? 0) < 2 })
            if detach {
                windows[0].addTabbedWindow(windows[1], ordered: .above)
                let group = try XCTUnwrap(windows[0].tabGroup)
                XCTAssertEqual(group.windows.count, 2)
                group.removeWindow(windows[1])
                XCTAssertTrue(windows.allSatisfy { ($0.tabGroup?.windows.count ?? 0) < 2 })
            }
            owner.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await owner.persistFrozenWindowSession()
            for state in owner.allWindows {
                state.attachWindow(nil)
                owner.unregisterWindowState(state)
                await state.tearDown()
            }
            let rows = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: url)).windows
            XCTAssertEqual(rows.map(\.sceneID), entries.map(\.sceneID))
            if detach {
                XCTAssertTrue(rows.allSatisfy { $0.tabGroup == nil && $0.isSelectedTab == nil })
            } else {
                XCTAssertEqual(rows.map(\.isSelectedTab), [false, true])
                let group = try XCTUnwrap(rows.first?.tabGroup)
                XCTAssertTrue(rows.allSatisfy { $0.tabGroup == group && $0.isMiniaturized == true })
            }
        }
    }

    func testTerminationDuringLoadPreservesPriorFileAndSealsQueuedWrites() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let prior = WindowSessionSnapshot(version: 5, windows: [makeEntry(name: "Prior")])
        let bytes = try JSONEncoder().encode(prior)
        try bytes.write(to: url)
        let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: url)
        manager.restoreCoordinator.beginLoading()
        manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await manager.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        let writer = WindowSessionDiskWriter(fileURL: url)
        let stale = WindowSessionSnapshot(version: 6, windows: [])
        await writer.scheduleWrite(stale)
        writer.seal()
        await writer.writeImmediately(stale)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let final = WindowSessionSnapshot(version: 6, windows: [makeEntry(name: "Frozen")])
        await writer.finish(final)
        await writer.scheduleWrite(stale)
        await writer.writeImmediately(stale)
        await writer.finish(stale)
        let loaded = await writer.load()
        XCTAssertEqual(loaded?.windows, final.windows)
    }

    func testManagerOpensMissingWindowsFromPersistedSnapshotThroughRealRegistration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRestoreIntegration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let wsA = UUID()
        let wsB = UUID()
        let wsC = UUID()
        let saved = WindowSessionSnapshot(version: 5, windows: [
            makeEntry(id: wsC, name: "Old Gamma", lastFocusedAt: Date(timeIntervalSince1970: 50)),
            makeEntry(id: wsA, name: "Alpha", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 100)),
            makeEntry(id: wsB, name: "Beta", lastFocused: false, lastFocusedAt: Date(timeIntervalSince1970: 200)),
            makeEntry(id: wsC, name: "Gamma", lastFocused: true, lastFocusedAt: Date(timeIntervalSince1970: 300))
        ])
        try JSONEncoder().encode(saved).write(to: sessionURL, options: .atomic)

        var openedIntents: [MainWindowOpenIntent] = []
        var createdWindows: [WindowState] = []
        weak var weakManager: WindowStatesManager?

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: .allSavedWindows,
            restoreConfiguration: fastConfig(slotOpenTimeout: .seconds(2), launchWindowGrace: .milliseconds(50), settleDeadline: .seconds(5)),
            openMainWindow: { intent in
                openedIntents.append(intent)
                Task { @MainActor in
                    guard let manager = weakManager else { return }
                    let child = WindowState(openIntentOverride: .some(intent), windowStatesManager: manager)
                    createdWindows.append(child)
                    manager.registerWindowState(child)
                }
            },
            isOpenerAvailable: { true }
        )
        weakManager = manager

        // Register ONLY the single SwiftUI launch window (intent == nil).
        let launchWindow = WindowState(openIntentOverride: .some(nil), windowStatesManager: manager)
        createdWindows.append(launchWindow)
        manager.registerWindowState(launchWindow)

        manager.loadWindowRestoreSessionIfNeeded()

        try await waitUntil("manager restores all three windows and settles") {
            manager.restoreCoordinatorPhaseForTesting == .settled(.complete)
        }

        XCTAssertEqual(openedIntents.count, 2, "Coordinator must request the 2 missing windows")
        XCTAssertTrue(openedIntents.allSatisfy {
            if case .restore = $0 { true } else { false }
        })
        XCTAssertEqual(manager.allWindows.count, 3)
        XCTAssertEqual(launchWindow.protectedRestoreEntryForTesting?.workspaceID, wsC, "Launch window claims last-active workspace C first")

        // A user Cmd+N (.empty) window after restore must not receive any restore entry.
        let manualWindow = WindowState(openIntentOverride: .some(.empty), windowStatesManager: manager)
        createdWindows.append(manualWindow)
        manager.registerWindowState(manualWindow)
        XCTAssertNil(manualWindow.protectedRestoreEntryForTesting)

        let migrated = manager.captureCurrentSessionForTesting()
        XCTAssertEqual(migrated.version, 6)
        XCTAssertEqual(Set(migrated.windows.compactMap(\.sceneID)), Set(createdWindows.prefix(3).map(\.sceneID)))
        // Flush the snapshot and prevent asynchronous close writes racing directory removal.
        await manager.persistWindowSessionImmediately(reason: "testMigration")
        manager.setTerminatingForTesting(true)
        let disk = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
        XCTAssertEqual(disk.windows.count, 3)
        XCTAssertEqual(disk.windows.filter { $0.workspaceID == wsC }.map(\.workspaceName), ["Gamma"])
        for window in createdWindows {
            window.beginClose()
            await window.tearDown()
            manager.unregisterWindowState(window)
        }
    }

    func testUnreadableSessionFileIsMovedAsideAndPreserved() async throws {
        for policy in WindowStartupRestorePolicy.allCases {
            try await assertUnreadableSnapshotBackedUp(policy: policy)
        }
    }

    private func assertUnreadableSnapshotBackedUp(policy: WindowStartupRestorePolicy) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRestoreCorrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let corruptPayload = Data("{ not valid json !!!".utf8)
        try corruptPayload.write(to: sessionURL, options: .atomic)

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: policy,
            restoreConfiguration: fastConfig()
        )
        manager.loadWindowRestoreSessionIfNeeded()

        let expectedPhase: WindowRestoreCoordinator.Phase = policy.restoresSavedWindows
            ? .settled(.nothingToRestore)
            : .settled(.disabled)
        try await waitUntil("window session safety check settles for \(policy)") {
            manager.restoreCoordinatorPhaseForTesting == expectedPhase
        }

        let files = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
        let backups = files.filter { $0.lastPathComponent.hasPrefix("windowSessions.corrupt-") }
        XCTAssertEqual(backups.count, 1, "Unreadable session file must be moved aside into a backup")
        if let backup = backups.first {
            XCTAssertEqual(try Data(contentsOf: backup), corruptPayload)
        }
        XCTAssertFalse(manager.isSessionWritesSuppressedForTesting)
    }

    func testNewerVersionSessionFileIsNeverOverwritten() async throws {
        for policy in WindowStartupRestorePolicy.allCases {
            try await assertNewerSnapshotPreserved(policy: policy)
        }
    }

    private func assertNewerSnapshotPreserved(policy: WindowStartupRestorePolicy) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowRestoreNewer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let futurePayload = Data(#"{"version": 99, "windows": [{"futureField": true}]}"#.utf8)
        try futurePayload.write(to: sessionURL, options: .atomic)

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: policy,
            restoreConfiguration: fastConfig()
        )
        manager.loadWindowRestoreSessionIfNeeded()
        await manager.persistWindowSessionImmediately(reason: "testAttemptOverwriteDuringLoad")

        let expectedPhase: WindowRestoreCoordinator.Phase = policy.restoresSavedWindows
            ? .settled(.nothingToRestore)
            : .settled(.disabled)
        try await waitUntil("window session safety check settles for \(policy)") {
            manager.restoreCoordinatorPhaseForTesting == expectedPhase
        }

        XCTAssertTrue(manager.isSessionWritesSuppressedForTesting)
        await manager.persistWindowSessionImmediately(reason: "testAttemptOverwrite")
        manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await manager.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: sessionURL), futurePayload, "Newer-version snapshot must remain byte-identical")
    }

    func testStartupRestorePolicySyncsWithLegacyAutoRestoreBool() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("windowSessions-policy-\(UUID().uuidString).json")
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempURL,
            startupRestorePolicy: .workspaceChooser
        )
        XCTAssertEqual(manager.startupRestorePolicy, .workspaceChooser)
        XCTAssertFalse(manager.autoRestoreWorkspacesEnabled)

        manager.startupRestorePolicy = .lastActiveWindow
        XCTAssertTrue(manager.autoRestoreWorkspacesEnabled)

        manager.autoRestoreWorkspacesEnabled = false
        XCTAssertEqual(manager.startupRestorePolicy, .workspaceChooser)

        manager.autoRestoreWorkspacesEnabled = true
        XCTAssertEqual(manager.startupRestorePolicy, .allSavedWindows)
    }

    func testAuthorityBackedWorkspaceManagerSkipsSynchronousLegacyCorpusScanOnInit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuthorityNoLegacyCorpus-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tempDir.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previousStorage = UserDefaults.standard.object(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
        UserDefaults.standard.set(storageDir.path, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
        defer {
            if let previousStorage {
                UserDefaults.standard.set(previousStorage, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            }
        }

        let ws = WorkspaceModel(name: "LegacyGhost", repoPaths: [])
        let wsDir = storageDir.appendingPathComponent(
            DomainWorkspaceStoragePath.directoryName(name: ws.name, id: ws.id),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(ws).write(to: wsDir.appendingPathComponent("workspace.json"))
        let indexEntry = WorkspaceIndexEntry(
            id: ws.id,
            name: ws.name,
            customStoragePath: nil,
            isSystemWorkspace: false,
            isHiddenInMenus: false
        )
        try JSONEncoder().encode([indexEntry]).write(to: storageDir.appendingPathComponent("workspacesIndex.json"))

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "no-legacy-corpus-\(UUID().uuidString)",
            storageDirectory: tempDir.appendingPathComponent("runtime"),
            workspaceStorageDirectory: storageDir,
            eventDirectory: tempDir.appendingPathComponent("events"),
            temporaryDirectory: tempDir.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        // Hold authority bootstrap so the bridge cannot project asynchronously before we assert.
        let gate = AsyncStream<Void>.makeStream()
        await runtime.workspaceStore.testSetBeforeBootstrapPersistence {
            for await _ in gate.stream {
                break
            }
        }
        defer {
            gate.continuation.finish()
        }

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("windowSessions.json"),
            startupRestorePolicy: .workspaceChooser
        )
        let window = WindowState(
            openIntentOverride: .some(nil),
            windowStatesManager: manager,
            domainRuntime: runtime
        )

        XCTAssertTrue(
            window.workspaceManager.workspaces.isEmpty,
            "Authority-backed WorkspaceManagerViewModel.init must not synchronously load legacy workspaceIndex.json rows on MainActor"
        )

        gate.continuation.finish()
        window.beginClose()
        await window.tearDown()
        _ = await runtime.shutdown()
    }

    func testAcceptedIncompleteCatalogDoesNotReleaseRestoreCompletionWhileAwaitingInit() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("IncompleteAcceptedCatalogRestore-\(UUID().uuidString)", isDirectory: true)
        let storageDir = tempDir.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previousStorage = UserDefaults.standard.object(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
        UserDefaults.standard.set(storageDir.path, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
        defer {
            if let previousStorage {
                UserDefaults.standard.set(previousStorage, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            }
        }

        var system = WorkspaceModel(name: "Default", repoPaths: [])
        system.isSystemWorkspace = true
        let available = WorkspaceModel(name: "Available", repoPaths: [])
        let missingID = UUID()
        let missing = WorkspaceModel(id: missingID, name: "Missing", repoPaths: [])

        for ws in [system, available] {
            let dir = storageDir.appendingPathComponent(
                DomainWorkspaceStoragePath.directoryName(name: ws.name, id: ws.id),
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(ws).write(to: dir.appendingPathComponent("workspace.json"))
        }
        let indexEntries = [system, available, missing].map {
            WorkspaceIndexEntry(
                id: $0.id,
                name: $0.name,
                customStoragePath: nil,
                isSystemWorkspace: $0.isSystemWorkspace,
                isHiddenInMenus: $0.isHiddenInMenus
            )
        }
        try JSONEncoder().encode(indexEntries).write(to: storageDir.appendingPathComponent("workspacesIndex.json"))

        let runtime = MCPDomainRuntime(configuration: .init(
            mode: .app,
            profileIdentifier: "incomplete-accepted-\(UUID().uuidString)",
            storageDirectory: tempDir.appendingPathComponent("runtime"),
            workspaceStorageDirectory: storageDir,
            eventDirectory: tempDir.appendingPathComponent("events"),
            temporaryDirectory: tempDir.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        ))
        try await runtime.start()

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("windowSessions.json"),
            startupRestorePolicy: .workspaceChooser
        )
        let window = WindowState(
            openIntentOverride: .some(nil),
            windowStatesManager: manager,
            domainRuntime: runtime
        )
        XCTAssertTrue(window.workspaceManager.isInitialized)
        XCTAssertNil(window.workspaceManager.activeWorkspaceID)

        var completedCount = 0
        window.applyWindowRestoreEntry(makeEntry(id: available.id, name: available.name)) {
            completedCount += 1
        }

        // Wait until the accepted incomplete catalog arrives and restore dispatches directly to `available`.
        try await waitUntil("restore completes with accepted incomplete catalog") {
            completedCount == 1
        }
        XCTAssertTrue(window.workspaceManager.hasAcceptedDomainCatalogForRestoration)
        XCTAssertNotNil(window.workspaceManager.workspaceChooserPresentation.failure)
        XCTAssertEqual(window.workspaceManager.activeWorkspaceID, available.id)

        window.beginClose()
        await window.tearDown()
        _ = await runtime.shutdown()
    }

    func testMakeWorkProductionNormalizationAndOnboardingContract() throws {
        func clear(_ domain: String) {
            let existing = CFPreferencesCopyMultiple(nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
            for key in existing.keys {
                CFPreferencesSetValue(key as CFString, nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            _ = CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }

        func runTransfer(sourceValues: [String: Any]) throws -> (domain: String, defaults: UserDefaults, exact: [String: Any]) {
            let id = UUID().uuidString
            let source = "com.repoprompt.ce.tests.norm.src.\(id)"
            let dest = "com.repoprompt.ce.tests.norm.dst.\(id)"
            addTeardownBlock { @MainActor in
                clear(source)
                clear(dest)
            }
            for (key, value) in sourceValues {
                CFPreferencesSetValue(key as CFString, value as CFPropertyList, source as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            XCTAssertTrue(CFPreferencesSynchronize(source as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))

            let result = MakeWorkDefaultsMigration.prepare(
                bundleIdentifier: MakeWorkDefaultsMigration.destinationDomainName,
                isAdmittedBuild: true,
                isMakeWorkSigned: { true },
                sourceDomainName: source,
                destinationDomainName: dest,
                eligibleKeys: RepoPromptApplication.makeWorkImportKeys,
                normalize: RepoPromptApplication.normalizeMakeWorkImportValues,
                isLocalRestorePairCoherent: RepoPromptApplication.hasCoherentMakeWorkLocalRestorePair
            )
            guard case let .inspectionDue(ack) = result else {
                XCTFail("Expected .inspectionDue from production normalization transfer")
                throw CocoaError(.featureUnsupported)
            }
            XCTAssertTrue(ack())
            let exact = CFPreferencesCopyMultiple(nil, dest as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
            let defaults = try XCTUnwrap(UserDefaults(suiteName: dest))
            return (dest, defaults, exact)
        }

        // 1. All policies, conflicts (enum wins), offline path, explicit onboarding false, and every exclusion family.
        let excludedKeys: [String: Any] = [
            "SUFeedURL": "https://rpce.example/appcast.xml",
            "SUHasLaunchedBefore": NSNumber(value: true),
            "SUSkippedVersion": "9.9.9",
            "SUSkippedMinorVersion": "9.9.1",
            "SparkleCustomKey": "ignore",
            "RepoPromptUpdateChannel": "tip",
            "RepoPromptPassiveAppcastChecksEnabled": NSNumber(value: false),
            "lastSeenChangelogVersion": "1.62.0",
            "NSWindow Frame Main": "0 0 1200 800 0 0 1920 1080",
            BundleIdentityDefaultsMigration.completionMarker: NSNumber(value: true),
            "CodexCLIConnected": NSNumber(value: true)
        ]

        let offlinePath = "/Volumes/OfflineDrive/RepoPrompt Workspaces"
        let lastActive = try runTransfer(sourceValues: excludedKeys.merging([
            "GlobalCustomStorageURL": offlinePath,
            AgentOnboardingGate.hasSeenOnboardingKey: NSNumber(value: false),
            SettingKeys.agentModeShowComposeTabsWithoutAgentSessions: NSNumber(value: true),
            WindowStatesManager.startupRestorePolicyDefaultsKey: WindowStartupRestorePolicy.lastActiveWindow.rawValue,
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: false) // disagrees; enum wins
        ]) { _, rhs in rhs })
        XCTAssertEqual(
            WindowStatesManager.resolveStartupRestorePolicy(
                policyRawValue: lastActive.defaults.string(forKey: WindowStatesManager.startupRestorePolicyDefaultsKey),
                legacyAutoRestoreEnabled: MakeWorkDefaultsMigration.exactBool(lastActive.exact[WindowStatesManager.autoRestoreDefaultsKey])
            ),
            .lastActiveWindow
        )
        XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(lastActive.exact[WindowStatesManager.autoRestoreDefaultsKey]), true)
        XCTAssertEqual(WorkspaceStoragePreference.customStoragePath(key: "GlobalCustomStorageURL", defaults: lastActive.defaults, environment: [:]), offlinePath)
        XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(lastActive.exact[AgentOnboardingGate.hasSeenOnboardingKey]), false)
        XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(lastActive.exact[SettingKeys.agentModeShowComposeTabsWithoutAgentSessions]), true)
        for key in excludedKeys.keys {
            XCTAssertNil(lastActive.exact[key], "Excluded key \(key) must not transfer")
        }

        // 2. Explicit workspaceChooser + conflicting true stays chooser and populates both keys (surviving onboarding).
        let explicitOptOut = try runTransfer(sourceValues: [
            WindowStatesManager.startupRestorePolicyDefaultsKey: WindowStartupRestorePolicy.workspaceChooser.rawValue,
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: true)
        ])
        XCTAssertEqual(explicitOptOut.exact[WindowStatesManager.startupRestorePolicyDefaultsKey] as? String, WindowStartupRestorePolicy.workspaceChooser.rawValue)
        XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(explicitOptOut.exact[WindowStatesManager.autoRestoreDefaultsKey]), false)
        XCTAssertNotNil(explicitOptOut.defaults.object(forKey: WindowStatesManager.startupRestorePolicyDefaultsKey))
        XCTAssertNotNil(explicitOptOut.defaults.object(forKey: WindowStatesManager.autoRestoreDefaultsKey))

        // 3. Missing/invalid enum falls back to valid CFBoolean legacy value (true -> allSavedWindows, false -> workspaceChooser).
        let legacyTrue = try runTransfer(sourceValues: [
            WindowStatesManager.startupRestorePolicyDefaultsKey: "invalidPolicy",
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: true)
        ])
        XCTAssertEqual(legacyTrue.exact[WindowStatesManager.startupRestorePolicyDefaultsKey] as? String, WindowStartupRestorePolicy.allSavedWindows.rawValue)
        XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(legacyTrue.exact[WindowStatesManager.autoRestoreDefaultsKey]), true)

        let legacyFalse = try runTransfer(sourceValues: [
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: false)
        ])
        XCTAssertEqual(legacyFalse.exact[WindowStatesManager.startupRestorePolicyDefaultsKey] as? String, WindowStartupRestorePolicy.workspaceChooser.rawValue)
        XCTAssertEqual(MakeWorkDefaultsMigration.exactBool(legacyFalse.exact[WindowStatesManager.autoRestoreDefaultsKey]), false)

        // 4. Malformed types, integer lookalikes, and malformed paths are all omitted, leaving policy keys unset.
        let malformedPaths = ["", "relative/path", "./Workspaces", "~/Workspaces", "file:///Users/alice/Workspaces", "//host/share", "/Users/alice\0/bad"]
        for badPath in malformedPaths {
            let normalized = RepoPromptApplication.normalizeMakeWorkImportValues([
                "GlobalCustomStorageURL": badPath,
                AgentOnboardingGate.hasSeenOnboardingKey: NSNumber(value: 1),
                SettingKeys.agentModeShowComposeTabsWithoutAgentSessions: "true",
                WindowStatesManager.startupRestorePolicyDefaultsKey: NSNumber(value: 42),
                WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: 1)
            ])
            XCTAssertTrue(normalized.isEmpty, "Malformed path/types must be omitted for \(badPath.debugDescription)")
        }

        let unsetResult = try runTransfer(sourceValues: [
            AgentOnboardingGate.hasSeenOnboardingKey: NSNumber(value: 1),
            WindowStatesManager.autoRestoreDefaultsKey: "true"
        ])
        XCTAssertNil(unsetResult.exact[WindowStatesManager.startupRestorePolicyDefaultsKey])
        XCTAssertNil(unsetResult.exact[WindowStatesManager.autoRestoreDefaultsKey])
        XCTAssertEqual(unsetResult.exact[MakeWorkDefaultsMigration.markerKey] as? String, "done")
    }

    func testFirstInspectionProtectedChooserPreservesSnapshotAndAcknowledgesBeforeFinishLoading() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FirstInspectionProtectedChooser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        var savedEntry = makeEntry(name: "Saved", lastFocused: true)
        savedEntry.sceneID = UUID()
        let originalBytes = try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [savedEntry]))
        try originalBytes.write(to: sessionURL, options: .atomic)

        // 1. First inspection with chooser + non-empty snapshot: protect writes, acknowledge BEFORE finishLoading, 0 slots.
        final class WeakManagerBox: @unchecked Sendable {
            weak var manager: WindowStatesManager?
        }
        struct AckObservation: Sendable {
            var events: [String] = []
            var sawLoadingPhaseInAck = false
            var sawSuppressedInAck = false
        }
        let observation = OSAllocatedUnfairLock(initialState: AckObservation())
        let managerBox = WeakManagerBox()

        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: .workspaceChooser,
            launchMigration: .firstInspection(acknowledge: {
                MainActor.assumeIsolated {
                    let isLoading = managerBox.manager?.restoreCoordinatorPhaseForTesting == .loading
                    let isSuppressed = managerBox.manager?.isSessionWritesSuppressedForTesting == true
                    observation.withLock { state in
                        state.events.append("acknowledge")
                        state.sawLoadingPhaseInAck = isLoading
                        state.sawSuppressedInAck = isSuppressed
                    }
                }
                return true
            }),
            restoreConfiguration: fastConfig()
        )
        managerBox.manager = manager
        let originalPhaseChange = manager.restoreCoordinator.onPhaseChange
        manager.restoreCoordinator.onPhaseChange = { phase in
            if case .settled = phase {
                observation.withLock { $0.events.append("settled") }
            }
            originalPhaseChange?(phase)
        }

        manager.loadWindowRestoreSessionIfNeeded()
        manager.persistWindowSession(reason: "duringLoad")
        try await waitUntil("first inspection chooser settles") {
            manager.restoreCoordinatorPhaseForTesting == .settled(.disabled)
        }
        let recorded = observation.withLock { $0 }
        XCTAssertTrue(recorded.sawLoadingPhaseInAck)
        XCTAssertTrue(recorded.sawSuppressedInAck)
        XCTAssertEqual(recorded.events, ["acknowledge", "settled"])
        XCTAssertTrue(manager.restoreCoordinatorSlotsForTesting.isEmpty)
        XCTAssertTrue(manager.isSessionWritesSuppressedForTesting)

        manager.persistWindowSession(reason: "afterSettle")
        await manager.persistWindowSessionImmediately(reason: "immediate")
        manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await manager.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: sessionURL), originalBytes)

        // 2. Termination before inspection completes preserves bytes and leaves ready unconsumed.
        let terminatedAckCalls = OSAllocatedUnfairLock(initialState: 0)
        let readEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseRead = DispatchSemaphore(value: 0)
        let terminatingManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            windowSessionReadBytes: { url in
                readEntered.withLock { $0 = true }
                releaseRead.wait()
                return try Data(contentsOf: url)
            },
            startupRestorePolicy: .workspaceChooser,
            launchMigration: .firstInspection(acknowledge: {
                terminatedAckCalls.withLock { $0 += 1 }
                return true
            }),
            restoreConfiguration: fastConfig()
        )
        terminatingManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("read entered") { readEntered.withLock { $0 } }
        terminatingManager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        releaseRead.signal()
        await terminatingManager.persistFrozenWindowSession()
        XCTAssertEqual(terminatedAckCalls.withLock { $0 }, 0)
        XCTAssertEqual(try Data(contentsOf: sessionURL), originalBytes)

        // 3. Second (unprotected .normal) chooser run resumes normal writes.
        let secondRun = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: .workspaceChooser,
            launchMigration: .normal,
            restoreConfiguration: fastConfig()
        )
        secondRun.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("second unprotected chooser settles") {
            secondRun.restoreCoordinatorPhaseForTesting == .settled(.disabled)
        }
        XCTAssertFalse(secondRun.isSessionWritesSuppressedForTesting)
        await secondRun.persistWindowSessionImmediately(reason: "normalChooserWrite")
        let overwritten = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
        XCTAssertEqual(overwritten.version, 5)
        XCTAssertTrue(overwritten.windows.isEmpty)

        // 4. First inspection with empty or missing file acknowledges and allows normal writes.
        for (label, createEmpty) in [("empty", true), ("missing", false)] {
            let url = tempDir.appendingPathComponent("windowSessions-\(label).json")
            if createEmpty {
                try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [])).write(to: url)
            }
            let ackCount = OSAllocatedUnfairLock(initialState: 0)
            let control = WindowStatesManager.makeForTesting(
                windowSessionFileURL: url,
                startupRestorePolicy: .workspaceChooser,
                launchMigration: .firstInspection(acknowledge: {
                    ackCount.withLock { $0 += 1 }
                    return true
                }),
                restoreConfiguration: fastConfig()
            )
            control.loadWindowRestoreSessionIfNeeded()
            try await waitUntil("first inspection \(label) settles") {
                control.restoreCoordinatorPhaseForTesting == .settled(.disabled)
            }
            XCTAssertEqual(ackCount.withLock { $0 }, 1)
            XCTAssertFalse(control.isSessionWritesSuppressedForTesting)
        }
    }

    func testProtectedChooserHoldsSavedWindowsKeepsOversightDormantAndRecoversOnExplicitSelection() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FailureProtectedChooser-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        let saved = [makeEntry(name: "Protected", lastFocused: true), makeEntry(name: "Other")]
        let originalBytes = try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: saved))
        try originalBytes.write(to: sessionURL, options: .atomic)

        let readCalls = OSAllocatedUnfairLock(initialState: 0)
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            windowSessionReadBytes: { url in
                readCalls.withLock { $0 += 1 }
                return try Data(contentsOf: url)
            },
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .protectedChooser,
            restoreConfiguration: fastConfig(),
            openMainWindow: { _ in XCTFail("A protected launch must not open saved windows") }
        )
        XCTAssertEqual(manager.startupRestorePolicy, .workspaceChooser)
        XCTAssertFalse(manager.autoRestoreWorkspacesEnabled)
        XCTAssertFalse(manager.usesNativeWindowRestoration)

        // Nothing holds the saved windows yet, so a save this early must not replace them.
        await manager.persistWindowSessionImmediately(reason: "beforeLoad")
        XCTAssertEqual(try Data(contentsOf: sessionURL), originalBytes)

        manager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("protected chooser settles") {
            manager.restoreCoordinatorPhaseForTesting == .settled(.disabled)
        }
        XCTAssertEqual(readCalls.withLock { $0 }, 1)
        XCTAssertTrue(manager.restoreCoordinatorSlotsForTesting.isEmpty)
        XCTAssertEqual(manager.agentSessionOversightRestoreTopologyState, .dormantAutoRestoreDisabled)
        XCTAssertFalse(manager.isSessionWritesSuppressedForTesting)

        let kept = try await quit(manager, savedAt: sessionURL)
        XCTAssertEqual(kept, saved)
        XCTAssertNotEqual(try Data(contentsOf: sessionURL), originalBytes, "Quit must write the session")

        // Torn pair remains disabled on relaunch under declined; explicit coherent selection takes effect.
        XCTAssertFalse(RepoPromptApplication.hasCoherentMakeWorkLocalRestorePair([
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: true)
        ]))
        XCTAssertFalse(RepoPromptApplication.hasCoherentMakeWorkLocalRestorePair([
            WindowStatesManager.startupRestorePolicyDefaultsKey: WindowStartupRestorePolicy.workspaceChooser.rawValue,
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: true)
        ]))
        XCTAssertTrue(RepoPromptApplication.hasCoherentMakeWorkLocalRestorePair([
            WindowStatesManager.startupRestorePolicyDefaultsKey: WindowStartupRestorePolicy.lastActiveWindow.rawValue,
            WindowStatesManager.autoRestoreDefaultsKey: NSNumber(value: true)
        ]))

        // Recovery loop: Retry -> Continue Without Import (run-only notice) -> Quit.
        var retryFlags: [Bool] = []
        let retryDisposition = RepoPromptApplication.runMakeWorkMigrationLoop(
            prepare: { isRetry in
                retryFlags.append(isRetry)
                return isRetry ? .inspectionDue(acknowledge: { true }) : .failed(.init(stage: .stagePending, reason: .syncFailed, keys: [MakeWorkDefaultsMigration.markerKey]), decline: { false })
            },
            promptRecovery: { _ in .retry },
            notifyRunOnlyDecline: { XCTFail("Retry path should not show run-only decline") },
            terminate: { XCTFail("Retry path should not terminate") }
        )
        XCTAssertEqual(retryFlags, [false, true])
        guard case .firstInspection = retryDisposition else { XCTFail("Expected .firstInspection after retry")
            return
        }

        var runOnlyNotified = false
        let continueDisposition = RepoPromptApplication.runMakeWorkMigrationLoop(
            prepare: { _ in .failed(.init(stage: .publishValues, reason: .syncFailed, keys: ["startupRestorePolicy_v1"]), decline: { false }) },
            promptRecovery: { _ in .continueWithoutImport },
            notifyRunOnlyDecline: { runOnlyNotified = true },
            terminate: { XCTFail("Continue path should not terminate") }
        )
        XCTAssertTrue(runOnlyNotified)
        guard case .protectedChooser = continueDisposition else { XCTFail("Expected .protectedChooser on continue")
            return
        }

        var terminated = false
        let quitDisposition = RepoPromptApplication.runMakeWorkMigrationLoop(
            prepare: { _ in .failed(.init(stage: .readDestination, reason: .readFailed, keys: [MakeWorkDefaultsMigration.markerKey]), decline: { true }) },
            promptRecovery: { _ in .quit },
            notifyRunOnlyDecline: { XCTFail("Quit path should not notify decline") },
            terminate: { terminated = true }
        )
        XCTAssertTrue(terminated)
        XCTAssertNil(quitDisposition)
    }

    // MARK: - The launch after an import

    /// Shows the chooser over the saved windows at `url`, as the first launch after an import does.
    private func protectedLaunch(savedAt url: URL) async throws -> WindowStatesManager {
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: url,
            launchMigration: .protectedChooser,
            restoreConfiguration: fastConfig(),
            openMainWindow: { _ in XCTFail("A protected launch must not open saved windows") }
        )
        manager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("protected launch settles") {
            manager.restoreCoordinatorPhaseForTesting == .settled(.disabled)
        }
        return manager
    }

    private func openWindow(on workspace: WorkspaceModel, in manager: WindowStatesManager) async -> WindowState {
        let window = WindowState(openIntentOverride: .some(.empty), windowStatesManager: manager)
        manager.registerWindowState(window)
        await show(workspace, in: window)
        return window
    }

    /// Publishes a workspace through the listener the manager installs at registration.
    private func show(_ workspace: WorkspaceModel, in window: WindowState) async {
        await window.joinDomainWorkspaceBridgeForTesting()
        let workspaces = window.workspaceManager
        workspaces.workspaces = [workspace]
        workspaces.setActiveWorkspaceID(workspace.id)
        for switched in workspaces.workspaceDidSwitchListeners where switched.label == "windowStateManager" {
            switched.listener(workspace)
        }
    }

    /// Joins windows into one native tab group.
    private func groupAsTabs(_ windows: [WindowState]) {
        _ = NSApplication.shared
        let tabs = windows.map { window in
            let tab = makeMiniaturizedWindow()
            window.attachWindow(tab)
            return tab
        }
        for tab in tabs.dropFirst() {
            tabs[0].addTabbedWindow(tab, ordered: .above)
        }
    }

    /// The workspaces of each saved tab group, whatever the groups are numbered.
    private func tabGroups(in rows: [WindowSessionEntry]) -> Set<Set<UUID?>> {
        let groups = Dictionary(grouping: rows.filter { $0.tabGroup != nil }, by: \.tabGroup)
        return Set(groups.values.map { Set($0.map(\.workspaceID)) })
    }

    private func close(_ window: WindowState, in manager: WindowStatesManager) async {
        manager.markWindowAsExplicitlyClosing(windowID: window.windowID)
        window.attachWindow(nil)
        manager.unregisterWindowState(window)
        await window.tearDown()
    }

    /// Quits and returns the windows the next launch will find.
    private func quit(_ manager: WindowStatesManager, savedAt url: URL) async throws -> [WindowSessionEntry] {
        manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await manager.persistFrozenWindowSession()
        for window in manager.allWindows {
            window.attachWindow(nil)
            manager.unregisterWindowState(window)
            await window.tearDown()
        }
        return try savedWindows(at: url)
    }

    private func savedWindows(at url: URL) throws -> [WindowSessionEntry] {
        try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: url)).windows
    }

    private func save(_ windows: [WindowSessionEntry]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ProtectedLaunch-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: windows)).write(to: url)
        return url
    }

    func testProtectedLaunchSavesWindowChangesAndKeepsUnopenedWindows() async throws {
        let opened = WorkspaceModel(name: "Opened", repoPaths: [])
        let closed = WorkspaceModel(name: "Closed", repoPaths: [])
        let unopened = makeEntry(name: "Unopened", frame: "{{5,5},{1000,700}}")
        let url = try save([
            makeEntry(id: opened.id, name: opened.name), makeEntry(id: closed.id, name: closed.name), unopened
        ])
        let manager = try await protectedLaunch(savedAt: url)

        let kept = await openWindow(on: opened, in: manager)
        _ = NSApplication.shared
        kept.attachWindow(makeMiniaturizedWindow())
        kept.onFocusChanged?(true)
        let discarded = await openWindow(on: closed, in: manager)
        await close(discarded, in: manager)

        let rows = try await quit(manager, savedAt: url)
        XCTAssertEqual(rows.count, 2)
        let live = try XCTUnwrap(rows.first)
        XCTAssertEqual(live.workspaceID, opened.id)
        XCTAssertEqual(live.sceneID, kept.sceneID)
        XCTAssertEqual(live.workspaceInstanceNumber, 1)
        XCTAssertEqual(live.isMiniaturized, true)
        XCTAssertNotNil(live.lastFocusedAt)
        XCTAssertEqual(rows.last, unopened)

        // The next ordinary launch restores exactly those windows.
        let relaunch = WindowStatesManager.makeForTesting(
            windowSessionFileURL: url, restoreConfiguration: fastConfig(), openMainWindow: { _ in }
        )
        relaunch.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("relaunch reads the saved windows") { !relaunch.isLoadingWindowRestoreSnapshot }
        XCTAssertEqual(relaunch.restoreCoordinatorSlotsForTesting.map(\.entry.workspaceID), [opened.id, unopened.workspaceID])
        relaunch.restoreCoordinator.cancelForTermination()
    }

    func testProtectedLaunchKeepsOnlyLatestDuplicateUntilItOpens() async throws {
        let shared = WorkspaceModel(name: "Shared", repoPaths: [])
        let url = try save([2, 1].map {
            makeEntry(id: shared.id, name: shared.name, lastFocused: $0 == 1, instanceNumber: $0)
        })
        let manager = try await protectedLaunch(savedAt: url)
        XCTAssertEqual(manager.restoreCoordinator.heldEntries.map(\.workspaceInstanceNumber), [1])
        let first = await openWindow(on: shared, in: manager)
        XCTAssertTrue(manager.restoreCoordinator.heldEntries.isEmpty)
        let rows = try await quit(manager, savedAt: url)
        XCTAssertEqual(rows.map(\.sceneID), [first.sceneID])
    }

    func testProtectedLaunchKeepsManyUnopenedWindowsInTheirOwnTabGroups() async throws {
        let workspaces = (0 ..< 55).map { WorkspaceModel(name: "Window \($0)", repoPaths: []) }
        let url = try save(workspaces.enumerated().map { index, workspace in
            // The last four windows form two saved groups, numbered as every capture numbers them.
            makeEntry(id: workspace.id, name: workspace.name, tabGroup: index < 51 ? nil : (index - 51) / 2)
        })
        let manager = try await protectedLaunch(savedAt: url)

        var windows: [WindowState] = []
        for workspace in workspaces.prefix(10) {
            await windows.append(openWindow(on: workspace, in: manager))
        }
        for window in windows.prefix(3) {
            await close(window, in: manager)
        }
        groupAsTabs(Array(windows[3 ... 4]))

        let rows = try await quit(manager, savedAt: url)
        XCTAssertEqual(rows.count, 52)
        XCTAssertEqual(Set(rows.map(\.workspaceID)), Set(workspaces.dropFirst(3).map { Optional($0.id) }))
        XCTAssertEqual(tabGroups(in: rows), Set([3, 51, 53].map { Set([workspaces[$0].id, workspaces[$0 + 1].id]) as Set<UUID?> }))
    }

    func testProtectedLaunchReplacesSavedWindowsShownDuringTheLoadBeforeSavingAgain() async throws {
        let left = WorkspaceModel(name: "Left", repoPaths: [])
        let opened = WorkspaceModel(name: "Opened", repoPaths: [])
        let unopened = makeEntry(name: "Unopened")
        let url = try save([makeEntry(id: left.id, name: left.name), makeEntry(id: opened.id, name: opened.name), unopened])
        let originalBytes = try Data(contentsOf: url)
        let manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: url, launchMigration: .protectedChooser, restoreConfiguration: fastConfig()
        )
        let window = await openWindow(on: left, in: manager)
        await show(opened, in: window)
        manager.loadWindowRestoreSessionIfNeeded()
        XCTAssertTrue(manager.isLoadingWindowRestoreSnapshot)
        manager.persistWindowSession(reason: "duringLoad")

        // Only the deferred save writes here. It must already see the released entries.
        try await waitUntil("deferred save is written") { (try? Data(contentsOf: url)) != originalBytes }
        let rows = try savedWindows(at: url)
        XCTAssertEqual(rows.map(\.workspaceID), [opened.id, unopened.workspaceID])
        XCTAssertEqual(rows.first?.sceneID, window.sceneID)
        let final = try await quit(manager, savedAt: url)
        XCTAssertEqual(final.map(\.workspaceID), [opened.id, unopened.workspaceID])
    }

    func testConsecutiveProtectedLaunchesKeepOpenedAndUnopenedWindowsInSeparateTabGroups() async throws {
        let launches = [["A", "B"], ["C", "D"]].map { $0.map { WorkspaceModel(name: $0, repoPaths: []) } }
        let unopened = ["Left", "Right"].map { makeEntry(name: $0, tabGroup: 0) }
        let url = try save(launches[0].map { makeEntry(id: $0.id, name: $0.name) } + unopened)

        for workspaces in launches {
            let manager = try await protectedLaunch(savedAt: url)
            var windows: [WindowState] = []
            for workspace in workspaces {
                await windows.append(openWindow(on: workspace, in: manager))
            }
            groupAsTabs(windows)
            _ = try await quit(manager, savedAt: url)
        }

        // The second launch reads one group numbered by a live capture and one numbered while held.
        let rows = try savedWindows(at: url)
        XCTAssertEqual(rows.count, 6)
        let expected = launches.map { Set($0.map { Optional($0.id) }) } + [Set(unopened.map(\.workspaceID))]
        XCTAssertEqual(tabGroups(in: rows), Set(expected))
    }

    func testProtectedLaunchNeverChangesAFileItCannotReadOrHasNotRead() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProtectedUnreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("windowSessions.json")
        let valid = try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [makeEntry(name: "Saved")]))

        for payload in [Data("{ corrupt".utf8), Data(#"{"version": 7, "windows": [], "future": true}"#.utf8)] {
            try payload.write(to: url)
            let manager = try await protectedLaunch(savedAt: url)
            XCTAssertTrue(manager.isSessionWritesSuppressedForTesting)
            _ = await openWindow(on: WorkspaceModel(name: "New", repoPaths: []), in: manager)
            await manager.persistWindowSessionImmediately(reason: "afterUnreadable")
            manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await manager.persistFrozenWindowSession()
            for window in manager.allWindows {
                manager.unregisterWindowState(window)
                await window.tearDown()
            }
            XCTAssertEqual(try Data(contentsOf: url), payload)
        }

        for startsLoading in [false, true] {
            try valid.write(to: url)
            let manager = WindowStatesManager.makeForTesting(windowSessionFileURL: url, launchMigration: .protectedChooser)
            if startsLoading { manager.loadWindowRestoreSessionIfNeeded() }
            XCTAssertEqual(manager.isLoadingWindowRestoreSnapshot, startsLoading)
            manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
            await manager.persistFrozenWindowSession()
            XCTAssertEqual(try Data(contentsOf: url), valid)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [url.lastPathComponent])
    }

    func testFirstInspectionPreservesUnreadableAndReadFailureBytesAndAckFailureProtectsWrites() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FirstInspectionReadFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Read failure at writer boundary: no move, no write, no done; quit & retry succeeds.
        let sessionURL = tempDir.appendingPathComponent("windowSessions.json")
        var entry = makeEntry(name: "Retryable", lastFocused: true)
        entry.sceneID = UUID()
        let validBytes = try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: [entry]))
        try validBytes.write(to: sessionURL, options: .atomic)

        let failedReadAcks = OSAllocatedUnfairLock(initialState: 0)
        let failedReadManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            windowSessionReadBytes: { _ in throw POSIXError(.EIO) },
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: {
                failedReadAcks.withLock { $0 += 1 }
                return true
            }),
            restoreConfiguration: fastConfig()
        )
        failedReadManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("read failure settles") {
            failedReadManager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        XCTAssertEqual(failedReadAcks.withLock { $0 }, 0)
        XCTAssertTrue(failedReadManager.isSessionWritesSuppressedForTesting)
        failedReadManager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await failedReadManager.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: sessionURL), validBytes)
        let backupsAfterReadFailure = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".corrupt-") }
        XCTAssertTrue(backupsAfterReadFailure.isEmpty)

        let retryAcks = OSAllocatedUnfairLock(initialState: 0)
        let retryManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: sessionURL,
            startupRestorePolicy: .workspaceChooser,
            launchMigration: .firstInspection(acknowledge: {
                retryAcks.withLock { $0 += 1 }
                return true
            }),
            restoreConfiguration: fastConfig()
        )
        retryManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("retry succeeds") {
            retryManager.restoreCoordinatorPhaseForTesting == .settled(.disabled)
        }
        XCTAssertEqual(retryAcks.withLock { $0 }, 1)
        XCTAssertEqual(try Data(contentsOf: sessionURL), validBytes)

        // 2. Two-consecutive-launches corrupt-JSON test:
        // Launch 1 (first inspection) preserves exact bytes untouched, suppresses writes, AND acknowledges ready -> done.
        // Launch 2 (ordinary launch after done) quarantines non-destructively and resumes normal window saving.
        let corruptURL = tempDir.appendingPathComponent("corruptSessions.json")
        let corruptBytes = Data("{ undecodable".utf8)
        try corruptBytes.write(to: corruptURL, options: .atomic)

        let corruptFirstAcks = OSAllocatedUnfairLock(initialState: 0)
        let corruptFirst = WindowStatesManager.makeForTesting(
            windowSessionFileURL: corruptURL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: {
                corruptFirstAcks.withLock { $0 += 1 }
                return true
            }),
            restoreConfiguration: fastConfig()
        )
        corruptFirst.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("first inspection corrupt settles") {
            corruptFirst.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        XCTAssertEqual(corruptFirstAcks.withLock { $0 }, 1, "Corrupt JSON on Launch 1 must acknowledge ready -> done")
        XCTAssertTrue(corruptFirst.isSessionWritesSuppressedForTesting)
        await corruptFirst.persistWindowSessionImmediately(reason: "blockedOnLaunch1")
        corruptFirst.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await corruptFirst.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: corruptURL), corruptBytes)
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains("corruptSessions.corrupt-") }
                .isEmpty
        )

        let ordinaryCorrupt = WindowStatesManager.makeForTesting(
            windowSessionFileURL: corruptURL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .normal,
            restoreConfiguration: fastConfig()
        )
        ordinaryCorrupt.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("ordinary corrupt quarantines") {
            ordinaryCorrupt.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        let backupsAfterOrdinary = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("corruptSessions.corrupt-") }
        XCTAssertEqual(backupsAfterOrdinary.count, 1)
        if let backup = backupsAfterOrdinary.first {
            XCTAssertEqual(try Data(contentsOf: backup), corruptBytes)
        }
        XCTAssertFalse(ordinaryCorrupt.isSessionWritesSuppressedForTesting)
        await ordinaryCorrupt.persistWindowSessionImmediately(reason: "resumedSavingOnLaunch2")
        let resumedSnapshot = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: corruptURL))
        XCTAssertEqual(resumedSnapshot.version, 5)

        // 3. Acknowledgment failure keeps writes suppressed even for an enabled restore policy.
        let ackFailURL = tempDir.appendingPathComponent("ackFailSessions.json")
        try validBytes.write(to: ackFailURL, options: .atomic)
        let ackFailManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: ackFailURL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: { false }),
            restoreConfiguration: fastConfig(),
            isOpenerAvailable: { false }
        )
        ackFailManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("ack fail settles") {
            if case .settled = ackFailManager.restoreCoordinatorPhaseForTesting { true } else { false }
        }
        XCTAssertTrue(ackFailManager.isSessionWritesSuppressedForTesting)
        await ackFailManager.persistWindowSessionImmediately(reason: "blockedAfterAckFail")
        ackFailManager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await ackFailManager.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: ackFailURL), validBytes)
    }

    func testMakeWorkRestoreScaleOneAndFiftyOneEntriesPreserveIdentityTabsFocusAndMinimizedState() {
        for eligibleCount in [1, 51] {
            let eligible: [WindowSessionEntry] = (0 ..< eligibleCount).map { index in
                let isGrouped = eligibleCount > 1 && index >= 2 && index <= 4
                let isPreferred = index == (eligibleCount == 1 ? 0 : 3)
                var entry = makeEntry(
                    id: UUID(),
                    name: "Workspace \(index)",
                    lastFocused: isPreferred,
                    lastFocusedAt: Date(timeIntervalSince1970: Double(1000 + (isPreferred ? 500 : index))),
                    instanceNumber: 1,
                    frame: "{{\(index), 40}, {900, 650}}",
                    tabGroup: isGrouped ? 7 : nil
                )
                entry.sceneID = UUID()
                entry.isMiniaturized = eligibleCount > 1 && index.isMultiple(of: 5) && !isGrouped
                if isGrouped {
                    entry.isSelectedTab = index == 4
                }
                return entry
            }
            let systemEntry = makeEntry(name: "Default", isSystem: true)
            let ephemeralEntry = makeEntry(name: "Scratch", isEphemeral: true)
            let allRows = [systemEntry] + eligible + [ephemeralEntry]

            // allSavedWindows: exact 1 or 51 slots, system/ephemeral excluded, exact identities/tabs/focus/minimized.
            let allCoordinator = WindowRestoreCoordinator(configuration: fastConfig())
            defer { allCoordinator.cancelForTermination() }
            allCoordinator.beginLoading()
            allCoordinator.finishLoading(entries: allRows, policy: .allSavedWindows)
            XCTAssertEqual(allCoordinator.slots.count, eligibleCount)
            XCTAssertEqual(allCoordinator.slots.map(\.id), eligible.compactMap(\.sceneID))
            XCTAssertEqual(allCoordinator.slots.map(\.entry.workspaceID), eligible.map(\.workspaceID))
            XCTAssertEqual(allCoordinator.slots.map(\.entry.isMiniaturized), eligible.map(\.isMiniaturized))
            XCTAssertEqual(allCoordinator.slots.map(\.entry.isSelectedTab), eligible.map(\.isSelectedTab))
            XCTAssertFalse(allCoordinator.slots.contains { $0.entry.isSystemWorkspace || $0.entry.isEphemeral })
            let expectedPreferredID = eligibleCount == 1 ? eligible[0].sceneID : eligible[4].sceneID // selected tab of preferred group
            XCTAssertEqual(allCoordinator.preferredSlotID, expectedPreferredID)

            // lastActiveWindow: 1 slot matching preferred focus.
            let lastCoordinator = WindowRestoreCoordinator(configuration: fastConfig())
            defer { lastCoordinator.cancelForTermination() }
            lastCoordinator.beginLoading()
            lastCoordinator.finishLoading(entries: allRows, policy: .lastActiveWindow)
            XCTAssertEqual(lastCoordinator.slots.count, 1)
            let expectedLastFocus = eligibleCount == 1 ? eligible[0] : eligible[3]
            XCTAssertEqual(lastCoordinator.slots.first?.entry.workspaceID, expectedLastFocus.workspaceID)

            // workspaceChooser: 0 slots.
            let chooserCoordinator = WindowRestoreCoordinator(configuration: fastConfig())
            defer { chooserCoordinator.cancelForTermination() }
            chooserCoordinator.beginLoading()
            chooserCoordinator.finishLoading(entries: allRows, policy: .workspaceChooser)
            XCTAssertTrue(chooserCoordinator.slots.isEmpty)
        }
    }

    func testDiskWriterWritesRPCECompatibleV5PreservesSceneIDRegeneratesAfterRPCESaveAndRejectsV7() async throws {
        // Independent upstream RPCE v5 decoder (strict version <= 5 gate, exact 15 RPCE fields, no sceneID).
        struct RPCEv5Entry: Codable, Equatable {
            var windowKind: WindowKind
            var workspaceID: UUID?
            var workspaceName: String?
            var isSystemWorkspace: Bool
            var isEphemeral: Bool
            var primaryRepoPath: String?
            var lastFocused: Bool
            var workspaceInstanceNumber: Int?
            var mcpToolsEnabled: Bool?
            var frame: String?
            var isMiniaturized: Bool?
            var tabGroup: Int?
            var isSelectedTab: Bool?
            var lastFocusedAt: Date?
            var restoreFailureCount: Int?
        }
        struct RPCEv5Snapshot: Codable, Equatable {
            var version: Int
            var windows: [RPCEv5Entry]
        }
        func decodeAsRPCEv5(_ data: Data) throws -> RPCEv5Snapshot {
            let decoded = try JSONDecoder().decode(RPCEv5Snapshot.self, from: data)
            XCTAssertLessThanOrEqual(decoded.version, 5, "RPCE refuses version > 5")
            XCTAssertEqual(decoded.version, 5)
            return decoded
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RPCEv5Compat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var entryA = makeEntry(
            id: UUID(), name: "Alpha", lastFocused: true,
            lastFocusedAt: Date(timeIntervalSince1970: 1700),
            instanceNumber: 2, mcpToolsEnabled: true, frame: "{{10, 20}, {900, 600}}", tabGroup: 3, restoreFailureCount: 1
        )
        entryA.sceneID = UUID()
        entryA.primaryRepoPath = "/Users/dev/alpha"
        entryA.isMiniaturized = false
        entryA.isSelectedTab = true

        var entryB = makeEntry(
            id: UUID(), name: "Beta", lastFocused: false,
            lastFocusedAt: Date(timeIntervalSince1970: 1600),
            instanceNumber: 1, mcpToolsEnabled: false, frame: "{{50, 60}, {800, 500}}", tabGroup: 3
        )
        entryB.sceneID = UUID()
        entryB.primaryRepoPath = "/Users/dev/beta"
        entryB.isMiniaturized = true
        entryB.isSelectedTab = false

        let v6Capture = WindowSessionSnapshot(version: WindowSessionSnapshotBuilder.currentVersion, windows: [entryA, entryB])

        // 1. Immediate write -> v5 on disk, RPCE decodable, full Agent equality including sceneIDs.
        let immediateURL = tempDir.appendingPathComponent("immediate.json")
        let immediateWriter = WindowSessionDiskWriter(fileURL: immediateURL)
        await immediateWriter.writeImmediately(v6Capture)
        let immediateData = try Data(contentsOf: immediateURL)
        let rpceImmediate = try decodeAsRPCEv5(immediateData)
        XCTAssertEqual(rpceImmediate.windows.map(\.workspaceID), [entryA.workspaceID, entryB.workspaceID])
        let agentImmediate = await immediateWriter.loadResult()
        XCTAssertEqual(agentImmediate, .loaded(WindowSessionSnapshot(version: 5, windows: [entryA, entryB])))

        // 2. Scheduled write -> v5 on disk, RPCE decodable, full Agent equality including sceneIDs.
        let scheduledURL = tempDir.appendingPathComponent("scheduled.json")
        let scheduledWriter = WindowSessionDiskWriter(fileURL: scheduledURL)
        await scheduledWriter.scheduleWrite(v6Capture)
        try await waitUntil("scheduled v5 write lands") {
            FileManager.default.fileExists(atPath: scheduledURL.path)
        }
        let scheduledData = try Data(contentsOf: scheduledURL)
        _ = try decodeAsRPCEv5(scheduledData)
        let agentScheduled = await scheduledWriter.loadResult()
        XCTAssertEqual(agentScheduled, .loaded(WindowSessionSnapshot(version: 5, windows: [entryA, entryB])))

        // 3. Frozen finish write -> v5 on disk, RPCE decodable, full Agent equality including sceneIDs.
        let frozenURL = tempDir.appendingPathComponent("frozen.json")
        let frozenWriter = WindowSessionDiskWriter(fileURL: frozenURL)
        await frozenWriter.finish(v6Capture)
        let frozenData = try Data(contentsOf: frozenURL)
        _ = try decodeAsRPCEv5(frozenData)
        let agentFrozen = await frozenWriter.loadResult()
        XCTAssertEqual(agentFrozen, .loaded(WindowSessionSnapshot(version: 5, windows: [entryA, entryB])))

        // 4. RPCE re-saves without sceneID -> Agent loads and regenerates unique sceneIDs.
        let rpceSavedURL = tempDir.appendingPathComponent("rpce-resaved.json")
        try JSONEncoder().encode(rpceImmediate).write(to: rpceSavedURL, options: .atomic)
        let rpceSavedWriter = WindowSessionDiskWriter(fileURL: rpceSavedURL)
        guard case let .loaded(reloadedFromRPCE) = await rpceSavedWriter.loadResult() else {
            XCTFail("Agent must load RPCE-saved v5 snapshot")
            return
        }
        XCTAssertTrue(reloadedFromRPCE.windows.allSatisfy { $0.sceneID == nil })
        let regenCoordinator = WindowRestoreCoordinator(configuration: fastConfig())
        defer { regenCoordinator.cancelForTermination() }
        regenCoordinator.beginLoading()
        regenCoordinator.finishLoading(entries: reloadedFromRPCE.windows, policy: .allSavedWindows)
        XCTAssertEqual(regenCoordinator.slots.count, 2)
        XCTAssertEqual(Set(regenCoordinator.slots.compactMap(\.entry.sceneID)).count, 2)
        XCTAssertEqual(regenCoordinator.slots.map(\.entry.workspaceID), [entryA.workspaceID, entryB.workspaceID])

        // 5. v7 rejected without overwriting or relabeling.
        let v7URL = tempDir.appendingPathComponent("future-v7.json")
        let v7Payload = Data(#"{"version": 7, "windows": [{"futureKey": true}]}"#.utf8)
        try v7Payload.write(to: v7URL, options: .atomic)
        let v7Manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: v7URL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: {
                XCTFail("v7 must not acknowledge ready -> done")
                return true
            }),
            restoreConfiguration: fastConfig()
        )
        v7Manager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("v7 settles without write") {
            v7Manager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        XCTAssertTrue(v7Manager.isSessionWritesSuppressedForTesting)
        await v7Manager.persistWindowSessionImmediately(reason: "v7Blocked")
        v7Manager.signalTermination(oracleInvocations: await OracleBackgroundInvocationRegistry())
        await v7Manager.persistFrozenWindowSession()
        XCTAssertEqual(try Data(contentsOf: v7URL), v7Payload)

        let noRelabelURL = tempDir.appendingPathComponent("no-relabel-v7.json")
        let noRelabelWriter = WindowSessionDiskWriter(fileURL: noRelabelURL)
        await noRelabelWriter.writeImmediately(WindowSessionSnapshot(version: 7, windows: []))
        let noRelabelProbe = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: noRelabelURL))
        XCTAssertEqual(noRelabelProbe.version, 7)
    }

    func testFailedAndSkippedSnapshotInspectionNeverMarksSavedOversightMissing() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OversightInspectionUnknown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func verifyOversightPreservation(
            label: String,
            topology: AgentSessionOversightRestoreTopologyState,
            expectMissing: Bool
        ) async throws {
            let storeDir = tempDir.appendingPathComponent("store-\(label)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
            let pair = AgentSessionOversightIntent(
                observerSessionID: UUID(),
                targetSessionID: UUID(),
                level: .manage
            )
            let document = AgentSessionOversightIntentDocument(links: [pair])
            try JSONEncoder().encode(document).write(
                to: storeDir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                options: .atomic
            )
            let mode: AgentSessionOversightPersistenceMode = topology == .dormantAutoRestoreDisabled ? .dormant : .enabled
            let store = AgentSessionOversightIntentStore(
                fileURL: storeDir.appendingPathComponent(AgentSessionOversightIntentStore.filename),
                backupsDirectoryURL: storeDir.appendingPathComponent("Backups", isDirectory: true),
                mode: mode
            )
            let authority = DomainAgentSessionLinkAuthority(
                identity: DomainRuntimeIdentity(
                    runtimeID: UUID(),
                    lifecycleGeneration: 1,
                    processID: 1,
                    mode: .app,
                    createdAt: Date(timeIntervalSince1970: 0)
                ),
                now: { Date(timeIntervalSince1970: 1000) }
            )
            let state: AgentSessionOversightLaunchCoordinator.EntryState? = await Task { @AgentSessionActor in
                let host = TestAgentSessionLinkEndpointHost(topology: topology)
                host.discovery = [
                    AgentSessionLinkDiscoveryState(
                        epoch: AgentSessionLinkDiscoveryEpoch(windowID: 1, workspaceID: UUID(), generation: 1),
                        isComplete: true
                    )
                ]
                let bridge = AgentSessionLinkRuntimeBridge(
                    authority: authority,
                    host: host,
                    toolAdvertisementInvalidator: { _ in }
                )
                await bridge.bootstrapIntentStore(store)
                await bridge.test_settleLaunchReconciliation()
                return bridge.test_launchEntryState(for: pair)
            }.value
            if expectMissing {
                XCTAssertTrue(topology.provesAbsence, "\(label) should prove absence")
                XCTAssertEqual(state, .terminal(.missing), "\(label) should classify absent pair as missing")
            } else {
                XCTAssertFalse(topology.provesAbsence, "\(label) must not prove absence")
                XCTAssertNotEqual(state, .terminal(.missing), "\(label) must never mark saved oversight terminally missing")
                let remaining = await store.allIntents()
                XCTAssertEqual(remaining, [pair], "\(label) must preserve saved oversight intent")
            }
        }

        // 1. Transient I/O read failure.
        let readFailURL = tempDir.appendingPathComponent("readFail.json")
        try Data("{}".utf8).write(to: readFailURL)
        let readFailManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: readFailURL,
            windowSessionReadBytes: { _ in throw POSIXError(.EIO) },
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: { true }),
            restoreConfiguration: fastConfig()
        )
        readFailManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("readFail settles") {
            readFailManager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        try await verifyOversightPreservation(
            label: "transientReadFailure",
            topology: readFailManager.agentSessionOversightRestoreTopologyState,
            expectMissing: false
        )

        // 2. First-inspection corrupt JSON.
        let corruptFirstURL = tempDir.appendingPathComponent("corruptFirst.json")
        try Data("{ corrupt".utf8).write(to: corruptFirstURL)
        let corruptFirstManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: corruptFirstURL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: { true }),
            restoreConfiguration: fastConfig()
        )
        corruptFirstManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("corruptFirst settles") {
            corruptFirstManager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        try await verifyOversightPreservation(
            label: "firstInspectionCorrupt",
            topology: corruptFirstManager.agentSessionOversightRestoreTopologyState,
            expectMissing: false
        )

        // 3. Ordinary quarantined corrupt JSON.
        let corruptOrdinaryURL = tempDir.appendingPathComponent("corruptOrdinary.json")
        try Data("{ corrupt".utf8).write(to: corruptOrdinaryURL)
        let corruptOrdinaryManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: corruptOrdinaryURL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .normal,
            restoreConfiguration: fastConfig()
        )
        corruptOrdinaryManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("corruptOrdinary settles") {
            corruptOrdinaryManager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        try await verifyOversightPreservation(
            label: "ordinaryQuarantinedCorrupt",
            topology: corruptOrdinaryManager.agentSessionOversightRestoreTopologyState,
            expectMissing: false
        )

        // 4. Unsupported future version (v7).
        let v7URL = tempDir.appendingPathComponent("v7.json")
        try Data(#"{"version": 7, "windows": []}"#.utf8).write(to: v7URL)
        let v7Manager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: v7URL,
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .firstInspection(acknowledge: { true }),
            restoreConfiguration: fastConfig()
        )
        v7Manager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("v7 settles") {
            v7Manager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        try await verifyOversightPreservation(
            label: "unsupportedV7",
            topology: v7Manager.agentSessionOversightRestoreTopologyState,
            expectMissing: false
        )

        // 5. Protected chooser, which reads the saved windows without opening them.
        let chooserManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("unused.json"),
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .protectedChooser,
            restoreConfiguration: fastConfig()
        )
        chooserManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("protected chooser settles") {
            chooserManager.restoreCoordinatorPhaseForTesting == .settled(.disabled)
        }
        try await verifyOversightPreservation(
            label: "failureProtectedChooser",
            topology: chooserManager.agentSessionOversightRestoreTopologyState,
            expectMissing: false
        )

        // 6. Control: genuinely missing snapshot under allSavedWindows still proves absence.
        let missingManager = WindowStatesManager.makeForTesting(
            windowSessionFileURL: tempDir.appendingPathComponent("does-not-exist.json"),
            startupRestorePolicy: .allSavedWindows,
            launchMigration: .normal,
            restoreConfiguration: fastConfig()
        )
        missingManager.loadWindowRestoreSessionIfNeeded()
        try await waitUntil("missing settles") {
            missingManager.restoreCoordinatorPhaseForTesting == .settled(.nothingToRestore)
        }
        try await verifyOversightPreservation(
            label: "confirmedMissingControl",
            topology: missingManager.agentSessionOversightRestoreTopologyState,
            expectMissing: true
        )
    }
}

#if DEBUG
    @MainActor
    final class WindowRestoreInstanceAssignmentTests: XCTestCase {
        func testLastActiveRestoreKeepsItsOwnNumberWhenAnEarlierSlotWasOmitted() async throws {
            try await assertRestoredInstanceNumbers(policy: .lastActiveWindow, saved: [1, 2], expected: [2])
        }

        func testForegroundFirstRestoreReservesOnlyTheWinningNumber() async throws {
            try await assertRestoredInstanceNumbers(
                policy: .allSavedWindows,
                saved: [1, 2],
                expected: [2],
                expectedUnrelated: 3
            )
        }

        func testDiscardedInstanceCannotBeReissuedToANewWindow() async throws {
            try await assertRestoredInstanceNumbers(policy: .allSavedWindows, saved: [2, 1], expected: [1], expectedUnrelated: 3)
        }

        func testDuplicateSavedNumbersAreAssignedOnlyOnce() async throws {
            try await assertRestoredInstanceNumbers(policy: .allSavedWindows, saved: [1, 1], expected: [1])
        }

        private func assertRestoredInstanceNumbers(
            policy: WindowStartupRestorePolicy,
            saved: [Int],
            expected: [Int],
            expectedUnrelated: Int? = nil
        ) async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WindowRestoreInstances-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sessionURL = directory.appendingPathComponent("windowSessions.json")
            let workspace = WorkspaceModel(name: "Saved Workspace", repoPaths: [])
            let entries = saved.enumerated().map { index, number in
                WindowSessionEntry(
                    windowKind: .standard,
                    workspaceID: workspace.id,
                    workspaceName: workspace.name,
                    isSystemWorkspace: false,
                    isEphemeral: false,
                    primaryRepoPath: nil,
                    lastFocused: index == saved.count - 1,
                    workspaceInstanceNumber: number
                )
            }
            let snapshot = WindowSessionSnapshot(version: WindowSessionSnapshotBuilder.currentVersion, windows: entries)
            try JSONEncoder().encode(snapshot).write(to: sessionURL, options: .atomic)

            weak var owner: WindowStatesManager?
            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: policy,
                openMainWindow: { intent in
                    guard let owner else { return }
                    let window = WindowState(openIntentOverride: .some(intent), windowStatesManager: owner)
                    owner.registerWindowState(window)
                }
            )
            owner = manager
            addTeardownBlock { @MainActor in
                manager.setTerminatingForTesting(true)
                for window in manager.allWindows {
                    window.beginClose()
                    await window.tearDown()
                    manager.unregisterWindowState(window)
                }
                try FileManager.default.removeItem(at: directory)
            }

            let launch = WindowState(openIntentOverride: .some(nil), windowStatesManager: manager)
            manager.registerWindowState(launch)
            manager.loadWindowRestoreSessionIfNeeded()
            try await AsyncTestWait.waitUntil("assign saved window slots") {
                manager.allWindows.count == expected.count
                    && manager.allWindows.allSatisfy { $0.protectedRestoreEntryForTesting?.workspaceID == workspace.id }
            }

            XCTAssertEqual(manager.allWindows.first?.windowID, launch.windowID)
            // This synthetic workspace is absent from the catalog. Drive allocation explicitly
            // after real window registration so activation ordering is independent of hydration.
            if let expectedUnrelated {
                let unrelated = WindowState.reserveWindowIDForTesting()
                XCTAssertEqual(manager.recordWorkspaceSwitch(forWindowID: unrelated, to: workspace), expectedUnrelated)
            }
            let actual = manager.allWindows.compactMap { manager.recordWorkspaceSwitch(forWindowID: $0.windowID, to: workspace) }
            XCTAssertEqual(actual, expected)
        }

        func testClosingWindowDuringActiveRestoreFlushesDiskWhilePreservingUnopenedSlots() async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WindowCloseFlushDuringRestore-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sessionURL = directory.appendingPathComponent("windowSessions.json")

            let closingWorkspaceID = UUID()
            let unopenedWorkspaceID = UUID()
            let initialEntries = [
                WindowSessionEntry(
                    windowKind: .standard,
                    workspaceID: closingWorkspaceID,
                    workspaceName: "Closing",
                    isSystemWorkspace: false,
                    isEphemeral: false,
                    primaryRepoPath: nil,
                    lastFocused: true,
                    workspaceInstanceNumber: 1
                ),
                WindowSessionEntry(
                    windowKind: .standard,
                    workspaceID: unopenedWorkspaceID,
                    workspaceName: "StillUnopened",
                    isSystemWorkspace: false,
                    isEphemeral: false,
                    primaryRepoPath: nil,
                    lastFocused: false,
                    workspaceInstanceNumber: 1
                )
            ]
            try JSONEncoder().encode(WindowSessionSnapshot(version: 6, windows: initialEntries)).write(to: sessionURL)

            let manager = WindowStatesManager.makeForTesting(
                windowSessionFileURL: sessionURL,
                startupRestorePolicy: .allSavedWindows,
                restoreConfiguration: .init(
                    slotOpenTimeout: .seconds(30),
                    launchWindowGrace: .zero,
                    settleDeadline: .seconds(60)
                ),
                openMainWindow: { _ in
                    // Keep the second slot opening/unclaimed so startup restore stays in `.opening`.
                }
            )
            addTeardownBlock { @MainActor in
                manager.setTerminatingForTesting(true)
                for window in manager.allWindows {
                    window.beginClose()
                    await window.tearDown()
                    manager.unregisterWindowState(window)
                }
                try? FileManager.default.removeItem(at: directory)
            }

            let launch = WindowState(openIntentOverride: .some(nil), windowStatesManager: manager)
            manager.registerWindowState(launch)
            manager.loadWindowRestoreSessionIfNeeded()

            try await AsyncTestWait.waitUntil("first slot claimed while second remains pending") {
                manager.restoreCoordinatorPhaseForTesting == .opening
                    && launch.protectedRestoreEntryForTesting?.workspaceID == closingWorkspaceID
                    && manager.restoreCoordinator.persistenceGate.isRestoreInProgress
            }

            // Close the first window while restore is still active for the second slot.
            manager.markWindowAsExplicitlyClosing(windowID: launch.windowID)
            manager.unregisterWindowState(launch)
            await launch.tearDown()

            try await AsyncTestWait.waitUntil("windowSessions.json flushed on close during active restore") {
                guard let data = try? Data(contentsOf: sessionURL),
                      let decoded = try? JSONDecoder().decode(WindowSessionSnapshot.self, from: data)
                else { return false }
                return decoded.windows.map(\.workspaceID) == [unopenedWorkspaceID]
            }

            let persisted = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
            XCTAssertEqual(persisted.windows.map(\.workspaceID), [unopenedWorkspaceID])
        }

        func testDiskWriterOrderingSequenceIgnoresStaleOutOfOrderImmediateWrites() async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WindowSessionOrdering-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let sessionURL = directory.appendingPathComponent("windowSessions.json")

            let writer = WindowSessionDiskWriter(fileURL: sessionURL)
            let newer = WindowSessionSnapshot(version: 6, windows: [])
            let older = WindowSessionSnapshot(version: 6, windows: [
                WindowSessionEntry(
                    windowKind: .standard,
                    workspaceID: UUID(),
                    workspaceName: "StaleClosedWindow",
                    isSystemWorkspace: false,
                    isEphemeral: false,
                    primaryRepoPath: nil,
                    lastFocused: true
                )
            ])

            await writer.writeImmediately(newer, orderingSequence: 2)
            await writer.writeImmediately(older, orderingSequence: 1)

            let persisted = try JSONDecoder().decode(WindowSessionSnapshot.self, from: Data(contentsOf: sessionURL))
            XCTAssertTrue(persisted.windows.isEmpty)
        }
    }
#endif
