import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

@MainActor
final class AgentSessionDirectoryTests: XCTestCase {
    func testBatchCoalescingDeliversLatestSnapshotInOneDrainAndSkipsNoOpUpdates() async throws {
        let scheduledDrains = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
        let directory = AgentSessionDirectory(drainScheduler: { drain in
            scheduledDrains.withLock { $0.append(drain) }
        })

        let changes = directory.observeChanges()
        let scopeID = UUID()
        let workspaceID = UUID()
        let keptTabID = UUID()
        let removedTabID = UUID()
        let keptSessionID = UUID()
        let removedSessionID = UUID()

        directory.enqueue(upserts: [
            AgentSessionDirectory.Entry(
                scopeID: scopeID,
                tabID: removedTabID,
                sessionID: removedSessionID,
                workspaceID: workspaceID,
                isUniqueLiveWriter: true,
                title: "Temporary",
                runState: .running
            )
        ])

        for index in 0 ..< 50 {
            directory.enqueue(upserts: [
                AgentSessionDirectory.Entry(
                    scopeID: scopeID,
                    tabID: keptTabID,
                    sessionID: keptSessionID,
                    workspaceID: workspaceID,
                    isUniqueLiveWriter: true,
                    title: "Draft \(index)",
                    runState: index == 49 ? .waitingForApproval : .running,
                    hasPendingInteraction: index == 49
                )
            ])
        }
        directory.enqueue(removals: [AgentSessionDirectory.EntryKey(scopeID: scopeID, tabID: removedTabID)])

        XCTAssertEqual(scheduledDrains.withLock { $0.count }, 1, "Rapid mutations must coalesce into one scheduled drain")
        XCTAssertTrue(directory.snapshot.entriesByKey.isEmpty, "Directory stays at prior snapshot until its batch drains")
        XCTAssertEqual(directory.revision, 0)

        XCTAssertTrue(directory.flushPendingBatch())
        XCTAssertEqual(directory.revision, 1)
        XCTAssertNil(directory.entry(scopeID: scopeID, tabID: removedTabID))

        let entry = try XCTUnwrap(directory.uniqueEntry(forSessionID: keptSessionID, workspaceID: workspaceID))
        XCTAssertEqual(entry.title, "Draft 49")
        XCTAssertEqual(entry.runState, .waitingForApproval)
        XCTAssertTrue(entry.hasPendingInteraction)

        var iterator = changes.makeAsyncIterator()
        let nextChange = await iterator.next()
        let change = try XCTUnwrap(nextChange)
        XCTAssertEqual(change.revision, 1)
        XCTAssertEqual(change.changedSessionIDs, [keptSessionID])
        XCTAssertEqual(change.changedWorkspaceIDs, [workspaceID])
        XCTAssertEqual(change.changedScopeIDs, [scopeID])

        // Re-enqueueing an identical entry must not bump revision or wake observers.
        directory.enqueue(upserts: [entry])
        XCTAssertFalse(directory.flushPendingBatch())
        XCTAssertEqual(directory.revision, 1)
    }

    func testRuntimeStorePublishesRowsBadgesTitlesConflictsAndForeignParentToDirectory() throws {
        var deletionStatus: AgentSessionDeletionStatus = .live
        let store = AgentSessionRuntimeStore(
            deletionStatus: { _ in deletionStatus },
            reconcileContextWindow: { _ in }
        )
        let scopeA = store.makeScope()
        let scopeB = store.makeScope()
        let workspaceID = UUID()
        let sessionID = UUID()
        let parentID = UUID()
        let overseerID = UUID()
        let tabA = UUID()
        let sessionA = scopeA.makeSession(tabID: tabA)
        let bindingA = AgentPersistentSessionBindingIdentity(
            tabID: tabA,
            sessionID: sessionID,
            workspaceID: workspaceID
        )

        scopeA.appHooks.retainedCarrierSessionID = { sessionID }
        sessionA.installPersistentSessionBinding(bindingA)
        sessionA.hasLoadedPersistedState = true
        sessionA.parentSessionID = parentID
        sessionA.createdByOverseerSessionID = overseerID
        sessionA.waitingPrompt = "Approve command"
        sessionA.worktreeBindings = [
            AgentSessionWorktreeBinding(
                id: "wt-1",
                repositoryID: "repo-1",
                repoKey: "repo-1",
                logicalRootPath: "/tmp/repo",
                logicalRootName: "repo",
                worktreeID: "wt-1",
                worktreeRootPath: "/tmp/repo-wt",
                branch: "feat/dir",
                visualLabel: "Feature",
                source: "test"
            )
        ]
        scopeA.setDirectoryTitle("  Refactor directory  ", forTabID: tabA)
        scopeA.installSession(sessionA)
        sessionA.runState = .running

        XCTAssertTrue(store.directory.flushPendingBatch())
        let expectedWriter = try XCTUnwrap(store.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
        let entry = try XCTUnwrap(store.directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))

        XCTAssertEqual(entry.title, "Refactor directory")
        XCTAssertEqual(entry.runState, .running)
        XCTAssertTrue(entry.hasPendingInteraction)
        XCTAssertTrue(entry.hasLoadedPersistedState)
        XCTAssertEqual(entry.parentSessionID, parentID)
        XCTAssertEqual(entry.createdByOverseerSessionID, overseerID)
        XCTAssertEqual(entry.worktreeBindingSummaries.count, 1)
        XCTAssertEqual(entry.worktreeBindingSummaries.first?.branch, "feat/dir")
        XCTAssertEqual(entry.writerRunState, expectedWriter)
        XCTAssertEqual(
            store.directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID),
            expectedWriter
        )
        XCTAssertEqual(
            store.directory.foreignParent(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID, excluding: scopeB.id),
            parentID
        )
        XCTAssertNil(
            store.directory.foreignParent(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID, excluding: scopeA.id)
        )
        XCTAssertTrue(store.directory.hasRunningSession(inWorkspace: workspaceID))

        // A competing claim in another scope must flip both sides to conflicting.
        let duplicate = scopeB.makeSession(tabID: UUID())
        duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: sessionID, workspaceID: UUID()))
        scopeB.installSession(duplicate)
        XCTAssertTrue(store.directory.flushPendingBatch())

        XCTAssertNil(store.directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        XCTAssertNil(store.directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
        XCTAssertEqual(store.directory.entry(scopeID: scopeA.id, tabID: tabA)?.isConflicting, true)
        XCTAssertEqual(store.directory.entry(scopeID: scopeB.id, tabID: duplicate.tabID)?.isConflicting, true)

        // Removing the competing scope restores uniqueness in one batch.
        scopeB.removeSession(tabID: duplicate.tabID)
        XCTAssertTrue(store.directory.flushPendingBatch())
        XCTAssertEqual(
            store.directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID),
            expectedWriter
        )

        // Deletion status and retirement clear unique writer projection.
        deletionStatus = .deleting
        store.noteDeletionStatusChanged(forSessionID: sessionID)
        XCTAssertTrue(store.directory.flushPendingBatch())
        XCTAssertNil(store.directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))

        deletionStatus = .live
        store.noteDeletionStatusChanged(forSessionID: sessionID)
        XCTAssertTrue(store.directory.flushPendingBatch())
        XCTAssertNotNil(store.directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))

        scopeA.beginRetirement()
        XCTAssertTrue(store.directory.flushPendingBatch())
        XCTAssertEqual(store.directory.entry(scopeID: scopeA.id, tabID: tabA)?.isRetiring, true)
        XCTAssertNil(store.directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
        XCTAssertFalse(store.directory.hasRunningSession(inWorkspace: workspaceID))
    }

    func testStaleDirectorySnapshotNeverDecidesCommandAdmission() throws {
        let directory = AgentSessionDirectory(drainScheduler: { _ in
            // Deliberately hold drains so the directory snapshot lags behind runtime state.
        })
        var deletionStatus: AgentSessionDeletionStatus = .live
        let store = AgentSessionRuntimeStore(
            deletionStatus: { _ in deletionStatus },
            reconcileContextWindow: { _ in },
            directory: directory
        )
        let scope = store.makeScope()
        let competing = store.makeScope()
        let workspaceID = UUID()
        let sessionID = UUID()
        let session = scope.makeSession(tabID: UUID())
        let binding = AgentPersistentSessionBindingIdentity(
            tabID: session.tabID,
            sessionID: sessionID,
            workspaceID: workspaceID
        )
        session.installPersistentSessionBinding(binding)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        scope.installSession(session)

        // Directory is still completely empty, yet authoritative command admission succeeds.
        XCTAssertTrue(directory.snapshot.entriesByKey.isEmpty)
        let command = try scope.admit(session: session, expectedWorkspaceID: workspaceID)
        XCTAssertTrue(command.isCurrent)

        // Flush once so the directory now shows an active unique writer.
        XCTAssertTrue(directory.flushPendingBatch())
        XCTAssertNotNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))

        // Introduce a conflict without draining the directory: directory still looks healthy,
        // while authoritative admission must reject immediately.
        let duplicate = competing.makeSession(tabID: UUID())
        duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: sessionID, workspaceID: workspaceID))
        competing.installSession(duplicate)
        XCTAssertNotNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        XCTAssertFalse(command.isCurrent)
        XCTAssertThrowsError(try scope.admit(session: session, expectedWorkspaceID: workspaceID))

        // Remove conflict and flush conflict state before recovering without flushing:
        // authoritative admission succeeds even while directory still shows conflict.
        XCTAssertTrue(directory.flushPendingBatch())
        XCTAssertNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        competing.removeSession(tabID: duplicate.tabID)
        XCTAssertNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        XCTAssertTrue(command.isCurrent)

        // Mark deleting without draining: authoritative admission rejects even when directory is stale.
        XCTAssertTrue(directory.flushPendingBatch())
        deletionStatus = .deleting
        XCTAssertNotNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        XCTAssertFalse(command.isCurrent)
    }

    func testDeallocatedWeakScopeRemovesDirectoryEntriesAndClearsConflict() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scopeA = store.makeScope()
        var scopeB: AgentSessionRuntimeStore.Scope? = store.makeScope()
        let scopeBID = try XCTUnwrap(scopeB?.id)
        let workspaceID = UUID()
        let sessionID = UUID()
        let sessionA = scopeA.makeSession(tabID: UUID())
        let sessionB = try XCTUnwrap(scopeB).makeSession(tabID: UUID())
        sessionA.installPersistentSessionBinding(.init(tabID: sessionA.tabID, sessionID: sessionID, workspaceID: workspaceID))
        sessionB.installPersistentSessionBinding(.init(tabID: sessionB.tabID, sessionID: sessionID, workspaceID: workspaceID))
        scopeA.installSession(sessionA)
        scopeB?.installSession(sessionB)
        XCTAssertTrue(store.directory.flushPendingBatch())
        XCTAssertNil(store.directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))

        scopeB = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.directory.entries(inScope: scopeBID).isEmpty == false
            || store.directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID) == nil
        {
            store.directory.flushPendingBatch()
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for deallocated scope cleanup in directory")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertTrue(store.directory.entries(inScope: scopeBID).isEmpty)
        XCTAssertEqual(store.directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID)?.tabID, sessionA.tabID)
    }

    func testDirectoryEnqueueAndSessionSettingsSnapshotDoNotBlockWhenMainThreadIsBlocked() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "AgentSessionDirectoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = GlobalSettingsStore(
            defaults: defaults,
            fileStore: GlobalSettingsFileStore(fileURL: root.appendingPathComponent("globalSettings.json"))
        )
        let workspaceID = UUID()
        settingsStore.setShowBuiltInWorkflowCleanupGuidance(false)
        settingsStore.setCodexHookApprovalStrictModeOverride(true, for: workspaceID)
        settingsStore.setAutomaticWakesPaused(true)
        settingsStore.setAutomaticLinkTurnLimit(7)

        let directory = AgentSessionDirectory()
        let scopeID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        let mainBlocked = DispatchSemaphore(value: 0)
        let workerDone = DispatchSemaphore(value: 0)
        let observedOffMain = OSAllocatedUnfairLock(initialState: (Bool, Bool, Bool, Int, Bool)?.none)

        DispatchQueue.global(qos: .userInitiated).async {
            mainBlocked.wait()
            let isOffMain = !Thread.isMainThread
            let snapshot = settingsStore.sessionSettings()
            directory.enqueue(upserts: [
                AgentSessionDirectory.Entry(
                    scopeID: scopeID,
                    tabID: tabID,
                    sessionID: sessionID,
                    workspaceID: workspaceID,
                    isUniqueLiveWriter: true,
                    title: "Published off-main",
                    runState: .running
                )
            ])
            observedOffMain.withLock {
                $0 = (
                    isOffMain,
                    snapshot.showBuiltInWorkflowCleanupGuidance,
                    snapshot.codexHookApprovalStrictModeEnabled(workspaceID: workspaceID),
                    snapshot.automaticLinkTurnLimit,
                    snapshot.automaticWakesPaused
                )
            }
            workerDone.signal()
        }

        mainBlocked.signal()
        let result = workerDone.wait(timeout: .now() + 5)
        XCTAssertEqual(result, .success, "Any-thread settings read and directory enqueue must finish while main is blocked")

        let observed = try XCTUnwrap(observedOffMain.withLock { $0 })
        XCTAssertTrue(observed.0)
        XCTAssertFalse(observed.1)
        XCTAssertTrue(observed.2)
        XCTAssertEqual(observed.3, 7)
        XCTAssertTrue(observed.4)

        XCTAssertTrue(directory.flushPendingBatch())
        let entry = try XCTUnwrap(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        XCTAssertEqual(entry.title, "Published off-main")
        XCTAssertEqual(entry.runState, .running)
    }

    /// Blocked-main runtime store test (Part 2 common step 5).
    /// Skipped until W4 flips session types from `@MainActor` to `@AgentSessionActor`.
    func testRuntimeStoreMutationAndCommandAdmissionCompleteWhileMainThreadIsBlocked() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["RP_TEST_AGENT_SESSION_OFF_MAIN"] == "1",
            "Blocked-main runtime store test runs once W4 moves session actors off @MainActor"
        )
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let workspaceID = UUID()
        let sessionID = UUID()
        let tabID = UUID()
        let mainBlocked = DispatchSemaphore(value: 0)
        let workerDone = DispatchSemaphore(value: 0)

        let worker = Task.detached { () -> (admitted: Bool, scope: AgentSessionRuntimeStore.Scope) in
            mainBlocked.wait()
            let outcome = await Self.performRuntimeStoreMutation(
                store: store,
                workspaceID: workspaceID,
                sessionID: sessionID,
                tabID: tabID
            )
            workerDone.signal()
            return outcome
        }

        mainBlocked.signal()
        let waitResult = workerDone.wait(timeout: .now() + 5)
        XCTAssertEqual(waitResult, .success, "Runtime store admission and directory enqueue must finish with main blocked")

        let outcome = await worker.value
        withExtendedLifetime(outcome.scope) {
            XCTAssertTrue(outcome.admitted)
            store.directory.flushPendingBatch()
            let entry = store.directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID)
            XCTAssertEqual(entry?.tabID, tabID)
            XCTAssertEqual(entry?.runState, .running)
            XCTAssertEqual(entry?.title, "Off-main session")
        }
    }

    private static func performRuntimeStoreMutation(
        store: AgentSessionRuntimeStore,
        workspaceID: UUID,
        sessionID: UUID,
        tabID: UUID
    ) async -> (admitted: Bool, scope: AgentSessionRuntimeStore.Scope) {
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: tabID)
        let binding = AgentPersistentSessionBindingIdentity(
            tabID: tabID,
            sessionID: sessionID,
            workspaceID: workspaceID
        )
        session.installPersistentSessionBinding(binding)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        scope.setDirectoryTitle("Off-main session", forTabID: tabID)
        scope.installSession(session)
        session.runState = .running
        guard case let .unique(writer) = store.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              case let .success(command) = writer.admitCommand(.restored)
        else {
            return (false, scope)
        }
        return (command.isCurrent, scope)
    }
}
