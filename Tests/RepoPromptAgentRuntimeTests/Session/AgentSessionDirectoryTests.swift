import Foundation
import os
import RepoPromptAgentProviderContracts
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

    #if DEBUG
        func testSingleChatUpdateVisitsOnlyThatChatAndKeepsIndexesAndChangesExact() async throws {
            typealias Entry = AgentSessionDirectory.Entry
            let directory = AgentSessionDirectory(drainScheduler: { _ in })
            let scopes = [UUID(), UUID(), UUID()]
            let workspaces = [UUID(), UUID()]
            func entry(_ base: Entry, workspaceID: UUID?, sessionID: UUID?, title: String) -> Entry {
                Entry(
                    scopeID: base.scopeID, tabID: base.tabID, sessionID: sessionID, workspaceID: workspaceID,
                    title: title, lastActivityAt: base.lastActivityAt
                )
            }
            let entries = (0 ..< 300).map { index in
                Entry(
                    scopeID: scopes[index % 3], tabID: UUID(), sessionID: UUID(), workspaceID: workspaces[index % 2],
                    title: "Chat \(index)", lastActivityAt: Date(timeIntervalSince1970: 0)
                )
            }
            directory.enqueueFullSnapshot(entries)
            XCTAssertTrue(directory.flushPendingBatch())
            var expected = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
            let before = directory.snapshot
            var changes = directory.observeChanges().makeAsyncIterator()

            func assertDrain(visits: Int, revision: UInt64, touching touched: [Entry], line: UInt = #line) async throws {
                directory.test_entriesVisited = 0
                XCTAssertTrue(directory.flushPendingBatch(), line: line)
                XCTAssertEqual(directory.test_entriesVisited, visits, line: line)
                let next = await changes.next()
                let change = try XCTUnwrap(next, line: line)
                XCTAssertEqual(change.revision, revision, line: line)
                XCTAssertEqual(change.changedSessionIDs, Set(touched.compactMap(\.sessionID)), line: line)
                XCTAssertEqual(change.changedWorkspaceIDs, Set(touched.compactMap(\.workspaceID)), line: line)
                XCTAssertEqual(change.changedScopeIDs, Set(touched.map(\.scopeID)), line: line)

                let snapshot = directory.snapshot
                let rebuilt = AgentSessionDirectory.Snapshot(revision: revision, entriesByKey: expected)
                XCTAssertEqual(snapshot, rebuilt, line: line)
                func keys(_ entries: [Entry]) -> [String] {
                    entries.map(\.tabID.uuidString).sorted()
                }
                for scopeID in scopes {
                    XCTAssertEqual(keys(snapshot.entries(inScope: scopeID)), keys(rebuilt.entries(inScope: scopeID)), line: line)
                }
                for workspaceID in workspaces {
                    XCTAssertEqual(
                        keys(snapshot.entries(inWorkspace: workspaceID)), keys(rebuilt.entries(inWorkspace: workspaceID)), line: line
                    )
                }
                for sessionID in Set((entries + touched).compactMap(\.sessionID)) {
                    XCTAssertEqual(
                        keys(snapshot.entries(forSessionID: sessionID)), keys(rebuilt.entries(forSessionID: sessionID)), line: line
                    )
                }
            }

            let renamed = entry(entries[0], workspaceID: entries[0].workspaceID, sessionID: entries[0].sessionID, title: "Renamed")
            expected[renamed.key] = renamed
            directory.enqueue(upserts: [renamed])
            try await assertDrain(visits: 1, revision: 2, touching: [entries[0], renamed])

            // Two chats now claim one session, and the moved chat leaves its old workspace.
            let moved = entry(entries[1], workspaceID: workspaces[0], sessionID: entries[2].sessionID, title: "Moved")
            expected[moved.key] = moved
            directory.enqueue(upserts: [moved])
            try await assertDrain(visits: 1, revision: 3, touching: [entries[1], moved])

            expected[moved.key] = nil
            directory.enqueue(removals: [moved.key])
            try await assertDrain(visits: 1, revision: 4, touching: [moved])

            let removedScope = expected.values.filter { $0.scopeID == scopes[2] }
            expected = expected.filter { $0.key.scopeID != scopes[2] }
            directory.enqueueScopeRemoval(scopeID: scopes[2])
            try await assertDrain(visits: 100, revision: 5, touching: removedScope)

            directory.enqueue(upserts: [renamed], removals: [moved.key])
            XCTAssertFalse(directory.flushPendingBatch(), "Unchanged and already removed chats publish nothing")
            XCTAssertEqual(directory.revision, 5)
            XCTAssertEqual(before, AgentSessionDirectory.Snapshot(
                revision: 1, entriesByKey: Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
            ), "A snapshot already handed out never changes")
        }
    #endif

    @AgentSessionActor
    func testRuntimeStorePublishesRowsBadgesTitlesConflictsAndForeignParentToDirectory() async throws {
        var deletionStatus: AgentSessionDeletionStatus = .live
        let store = AgentSessionRuntimeStore(
            deletionStatus: { _ in deletionStatus },
            reconcileContextWindow: { _ in }
        )
        let directory = store.directory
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

        let expectedWriter = try XCTUnwrap(store.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
        let scopeAID = scopeA.id
        let scopeBID = scopeB.id
        var lastRevision: UInt64 = 0
        lastRevision = try await MainActor.run { [previousRevision = lastRevision] in
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, previousRevision)
            let entry = try XCTUnwrap(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))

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
                directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID),
                expectedWriter
            )
            XCTAssertEqual(
                directory.foreignParent(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID, excluding: scopeBID),
                parentID
            )
            XCTAssertNil(
                directory.foreignParent(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID, excluding: scopeAID)
            )
            XCTAssertTrue(directory.hasRunningSession(inWorkspace: workspaceID))
            return directory.revision
        }

        // A competing claim in another scope must flip both sides to conflicting.
        let duplicate = scopeB.makeSession(tabID: UUID())
        let duplicateTabID = duplicate.tabID
        duplicate.installPersistentSessionBinding(.init(tabID: duplicateTabID, sessionID: sessionID, workspaceID: UUID()))
        scopeB.installSession(duplicate)
        lastRevision = await MainActor.run { [previousRevision = lastRevision] in
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, previousRevision)
            XCTAssertNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
            XCTAssertNil(directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
            XCTAssertEqual(directory.entry(scopeID: scopeAID, tabID: tabA)?.isConflicting, true)
            XCTAssertEqual(directory.entry(scopeID: scopeBID, tabID: duplicateTabID)?.isConflicting, true)
            return directory.revision
        }

        // Removing the competing scope restores uniqueness in one batch.
        scopeB.removeSession(tabID: duplicateTabID)
        lastRevision = await MainActor.run { [previousRevision = lastRevision] in
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, previousRevision)
            XCTAssertEqual(
                directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID),
                expectedWriter
            )
            return directory.revision
        }

        // Deletion status and retirement clear unique writer projection.
        deletionStatus = .deleting
        store.noteDeletionStatusChanged(forSessionID: sessionID)
        lastRevision = await MainActor.run { [previousRevision = lastRevision] in
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, previousRevision)
            XCTAssertNil(directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
            return directory.revision
        }

        deletionStatus = .live
        store.noteDeletionStatusChanged(forSessionID: sessionID)
        lastRevision = await MainActor.run { [previousRevision = lastRevision] in
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, previousRevision)
            XCTAssertNotNil(directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
            return directory.revision
        }

        scopeA.beginRetirement()
        _ = await MainActor.run { [previousRevision = lastRevision] in
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, previousRevision)
            XCTAssertEqual(directory.entry(scopeID: scopeAID, tabID: tabA)?.isRetiring, true)
            XCTAssertNil(directory.writerRunState(workspaceID: workspaceID, tabID: tabA, sessionID: sessionID))
            XCTAssertFalse(directory.hasRunningSession(inWorkspace: workspaceID))
            return directory.revision
        }
    }

    @AgentSessionActor
    func testStaleDirectorySnapshotNeverDecidesCommandAdmission() async throws {
        let directory = await MainActor.run {
            AgentSessionDirectory(drainScheduler: { _ in
                // Deliberately hold drains so the directory snapshot lags behind runtime state.
            })
        }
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
        await MainActor.run { XCTAssertTrue(directory.snapshot.entriesByKey.isEmpty) }
        let command = try scope.admit(session: session, expectedWorkspaceID: workspaceID)
        XCTAssertTrue(command.isCurrent)

        // Flush once so the directory now shows an active unique writer.
        await MainActor.run {
            XCTAssertTrue(directory.flushPendingBatch())
            XCTAssertNotNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        }

        // Introduce a conflict without draining the directory: directory still looks healthy,
        // while authoritative admission must reject immediately.
        let duplicate = competing.makeSession(tabID: UUID())
        duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: sessionID, workspaceID: workspaceID))
        competing.installSession(duplicate)
        await MainActor.run {
            XCTAssertNotNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        }
        XCTAssertFalse(command.isCurrent)
        XCTAssertThrowsError(try scope.admit(session: session, expectedWorkspaceID: workspaceID))

        // Remove conflict and flush conflict state before recovering without flushing:
        // authoritative admission succeeds even while directory still shows conflict.
        await MainActor.run {
            XCTAssertTrue(directory.flushPendingBatch())
            XCTAssertNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        }
        competing.removeSession(tabID: duplicate.tabID)
        await MainActor.run {
            XCTAssertNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        }
        XCTAssertTrue(command.isCurrent)

        // Mark deleting without draining: authoritative admission rejects even when directory is stale.
        await MainActor.run { XCTAssertTrue(directory.flushPendingBatch()) }
        deletionStatus = .deleting
        await MainActor.run {
            XCTAssertNotNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        }
        XCTAssertFalse(command.isCurrent)
    }

    @AgentSessionActor
    func testDeallocatedWeakScopeRemovesDirectoryEntriesAndClearsConflict() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let directory = store.directory
        let scopeA = store.makeScope()
        var scopeB: AgentSessionRuntimeStore.Scope? = store.makeScope()
        let scopeBID = try XCTUnwrap(scopeB?.id)
        let workspaceID = UUID()
        let sessionID = UUID()
        let sessionA = scopeA.makeSession(tabID: UUID())
        let sessionATabID = sessionA.tabID
        let sessionB = try XCTUnwrap(scopeB).makeSession(tabID: UUID())
        sessionA.installPersistentSessionBinding(.init(tabID: sessionATabID, sessionID: sessionID, workspaceID: workspaceID))
        sessionB.installPersistentSessionBinding(.init(tabID: sessionB.tabID, sessionID: sessionID, workspaceID: workspaceID))
        scopeA.installSession(sessionA)
        scopeB?.installSession(sessionB)
        await MainActor.run {
            _ = directory.flushPendingBatch()
            XCTAssertGreaterThan(directory.revision, 0)
            XCTAssertNil(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID))
        }

        scopeB = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await MainActor.run(body: {
            directory.entries(inScope: scopeBID).isEmpty == false
                || directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID) == nil
        }) {
            await MainActor.run { _ = directory.flushPendingBatch() }
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for deallocated scope cleanup in directory")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        await MainActor.run {
            XCTAssertTrue(directory.entries(inScope: scopeBID).isEmpty)
            XCTAssertEqual(directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID)?.tabID, sessionATabID)
        }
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
        let directory = AgentSessionDirectory()
        let workspaceID = UUID()
        let sessionID = UUID()
        let tabID = UUID()
        let mainBlocked = DispatchSemaphore(value: 0)
        let workerDone = DispatchSemaphore(value: 0)

        let worker = Task.detached { () -> (admitted: Bool, store: AgentSessionRuntimeStore, scope: AgentSessionRuntimeStore.Scope) in
            mainBlocked.wait()
            let outcome = await Self.performRuntimeStoreMutation(
                directory: directory,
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
        withExtendedLifetime((outcome.store, outcome.scope)) {
            XCTAssertTrue(outcome.admitted)
            directory.flushPendingBatch()
            let entry = directory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID)
            XCTAssertEqual(entry?.tabID, tabID)
            XCTAssertEqual(entry?.runState, .running)
            XCTAssertEqual(entry?.title, "Off-main session")
        }
    }

    @AgentSessionActor
    private static func performRuntimeStoreMutation(
        directory: AgentSessionDirectory,
        workspaceID: UUID,
        sessionID: UUID,
        tabID: UUID
    ) -> (admitted: Bool, store: AgentSessionRuntimeStore, scope: AgentSessionRuntimeStore.Scope) {
        let store = AgentSessionRuntimeStore(
            deletionStatus: { _ in .live },
            reconcileContextWindow: { _ in },
            directory: directory
        )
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
            return (false, store, scope)
        }
        return (command.isCurrent, store, scope)
    }
}
