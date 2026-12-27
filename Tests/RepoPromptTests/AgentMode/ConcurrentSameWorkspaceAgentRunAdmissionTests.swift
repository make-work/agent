import Combine
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptMCPServer
import RepoPromptRemoteProtocol
import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import SwiftUI
import XCTest

#if DEBUG
    @MainActor
    final class ConcurrentSameWorkspaceAgentRunAdmissionTests: XCTestCase {
        private var cleanupOperation: (@MainActor () async -> Void)?
        private let loadTimings = LoadTimings()

        override func setUp() async throws {
            try await super.setUp()
            await AdmissionTestSuiteGate.shared.acquire()
        }

        override func tearDown() async throws {
            if let cleanupOperation {
                await cleanupOperation()
                self.cleanupOperation = nil
            }
            await AdmissionTestSuiteGate.shared.release()
            try await super.tearDown()
        }

        private func trackCleanup(_ operation: @escaping @MainActor () async -> Void) {
            precondition(cleanupOperation == nil)
            cleanupOperation = operation
        }

        func testSixOverlappingAgentRunStartsPersistUniqueIdentitiesAndDispatchProvidersExactlyOnce() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let initialTabIDs = Set(initialTabs.map(\.id))
            let initialActiveTabID = initialWorkspace.activeComposeTabID
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let saveGate = AdmissionSaveGate()
            let providerRecorder = AdmissionProviderRecorder(expectedCount: 6)
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                savedWorkspaceID,
                _,
                _ in
                guard savedWorkspaceID == workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await saveGate.enterFirstAndWait()
            }
            defer {
                fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            }

            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder,
                validateBeforeProviderDispatch: { pair in
                    let canonicalSnapshot = await fixture.runtime.workspaceStore
                        .canonicalWorkspaceSnapshot(workspaceID)
                    let canonical = try XCTUnwrap(canonicalSnapshot)
                    let canonicalWorkspace = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: canonical.document.documentBytes
                    )
                    guard canonicalWorkspace.composeTabs.containsIdentity(pair) else {
                        throw AdmissionTestError.fixtureSetup(
                            "provider reached dispatch before canonical identity \(pair)"
                        )
                    }
                    let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: fixture.workspaceFileURL,
                        scheduleNormalizationWriteback: false
                    )
                    guard savedWorkspace.composeTabs.containsIdentity(pair) else {
                        throw AdmissionTestError.fixtureSetup(
                            "provider reached dispatch before disk identity \(pair)"
                        )
                    }
                }
            )
            let tasks = (0 ..< 6).map { index in
                Task { @MainActor in
                    try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("overlapping durable admission \(index)"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
            }

            do {
                try await waitUntil("first durable admission save to reach the gate") {
                    await saveGate.hasEntered()
                }
                do {
                    try await waitUntil("five same-workspace starts to queue") {
                        coordinator.snapshot().activeAdmissionCount == coordinatorBaseline.activeAdmissionCount + 1
                            && coordinator.waiterCount(for: workspaceID) == 5
                    }
                } catch {
                    throw AdmissionTestError.fixtureSetup(
                        "coordinator did not reach six-way overlap: baseline=\(coordinatorBaseline) current=\(coordinator.snapshot()) workspaceWaiters=\(coordinator.waiterCount(for: workspaceID))"
                    )
                }
                let heldWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertEqual(
                    Set(heldWorkspace.composeTabs.map(\.id)).subtracting(initialTabIDs).count,
                    1,
                    "Queued siblings must not append provisional tabs before acquiring the workspace admission."
                )
                let providerCountWhileSaveBlocked = await providerRecorder.count()
                XCTAssertEqual(
                    providerCountWhileSaveBlocked,
                    0,
                    "No provider may start before the first durable save gate opens."
                )

                await saveGate.open()
                try await waitUntil("all six providers to overlap") {
                    await providerRecorder.count() == 6
                }

                let observations = await providerRecorder.observations()
                let acceptedPairs = observations.map { AdmissionIdentityPair(tabID: $0.tabID, sessionID: $0.sessionID) }
                XCTAssertEqual(observations.count, 6)
                XCTAssertEqual(Set(acceptedPairs).count, 6)
                XCTAssertEqual(Set(observations.compactMap(\.lifecycleIdentity)).count, 6)
                XCTAssertTrue(observations.allSatisfy { $0.lifecycleIdentity?.workspaceID == workspaceID })

                let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
                XCTAssertEqual(projectedWorkspace.activeComposeTabID, initialActiveTabID)
                assertExactAdmissionState(
                    in: projectedWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                assertExactAdmissionState(
                    in: fixture.window.promptManager.currentComposeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                for observation in observations {
                    let live = try XCTUnwrap(
                        try fixture.window.agentModeViewModel.authoritativeLiveSession(for: observation.sessionID)
                    )
                    XCTAssertEqual(live.tabID, observation.tabID)
                    let liveSessionID = await AgentSessionActor.run { live.activeAgentSessionID }
                    XCTAssertEqual(liveSessionID, observation.sessionID)
                }

                let canonicalSnapshot = await fixture.runtime.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let canonical = try XCTUnwrap(canonicalSnapshot)
                XCTAssertEqual(canonical.health, .writable)
                let canonicalWorkspace = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: canonical.document.documentBytes
                )
                assertExactAdmissionState(
                    in: canonicalWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )
                let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                    at: fixture.workspaceFileURL,
                    scheduleNormalizationWriteback: false
                )
                assertExactAdmissionState(
                    in: savedWorkspace.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: acceptedPairs
                )

                await providerRecorder.releaseAll()
                var values: [Value] = []
                for task in tasks {
                    try await values.append(task.value)
                }
                let responsePairs = try values.map { value -> AdmissionIdentityPair in
                    let object = try XCTUnwrap(value.objectValue)
                    let session = try XCTUnwrap(object["session"]?.objectValue)
                    return try AdmissionIdentityPair(
                        tabID: XCTUnwrap(session["context_id"]?.stringValue.flatMap(UUID.init(uuidString:))),
                        sessionID: XCTUnwrap(object["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)))
                    )
                }
                XCTAssertEqual(Set(responsePairs), Set(acceptedPairs))
                let providerAttemptCounts = await providerRecorder.attemptCounts()
                XCTAssertEqual(providerAttemptCounts, Dictionary(
                    uniqueKeysWithValues: acceptedPairs.map { ($0, 1) }
                ))

                await fixture.closeWindowAndRuntime()
                try await fixture.withFreshRuntime(generation: 2) { restarted in
                    let restartedCatalog = await restarted.workspaceStore.snapshot()
                    let restartedSnapshot = await restarted.workspaceStore
                        .canonicalWorkspaceSnapshot(workspaceID)
                    let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                    XCTAssertEqual(restartedCatalog.health, .writable)
                    XCTAssertEqual(restartedWorkspace.health, .writable)
                    let restartedModel = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: restartedWorkspace.document.documentBytes
                    )
                    assertExactAdmissionState(
                        in: restartedModel.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: acceptedPairs
                    )
                }
                XCTAssertEqual(coordinator.snapshot(), coordinatorBaseline)
            } catch {
                await saveGate.open()
                await providerRecorder.releaseAll()
                tasks.forEach { $0.cancel() }
                var taskErrors: [String] = []
                for task in tasks {
                    do {
                        _ = try await task.value
                    } catch {
                        taskErrors.append(String(describing: error))
                    }
                }
                throw AdmissionTestError.fixtureSetup(
                    "\(error); taskErrors=\(taskErrors)"
                )
            }
        }

        func testSecondWindowRefreshesCanonicalAdmissionBeforePersistingItsOwnTarget() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let peer = try await fixture.makePeerWindow()
            let stalePeerWorkspace = try XCTUnwrap(
                peer.workspaceManager.workspace(withID: fixture.workspaceID)
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let coordinatorBaseline = coordinator.snapshot()
            let saveGate = AdmissionSaveGate()
            fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == fixture.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await saveGate.enterFirstAndWait()
            }
            defer {
                fixture.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
            }
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let firstService = makeAgentRunStartService(
                window: fixture.window,
                recorder: firstRecorder
            )
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let secondService = makeAgentRunStartService(window: peer, recorder: secondRecorder)
            var peerRefreshObserved = false
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                peerRefreshObserved = true
                XCTAssertEqual(
                    coordinator.snapshot().activeAdmissionCount,
                    coordinatorBaseline.activeAdmissionCount + 1,
                    "The peer refresh must run while its admission lease is active."
                )
                XCTAssertEqual(
                    coordinator.waiterCount(for: workspaceID),
                    0,
                    "The peer must leave the queue before reading canonical state."
                )
                return await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            }
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("first window canonical admission"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            var secondTask: Task<Value, Error>?
            do {
                try await waitUntil("first window admission to hold the workspace lease") {
                    await saveGate.hasEntered()
                }
                XCTAssertFalse(peerRefreshObserved)
                peer.promptManager.loadComposeTabsFromWorkspace(stalePeerWorkspace)

                let queuedTask = Task { @MainActor in
                    try await secondService.execute(args: [
                        "op": .string("start"),
                        "message": .string("second window canonical admission"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
                secondTask = queuedTask
                try await waitUntil("peer admission to queue behind the first window") {
                    coordinator.waiterCount(for: fixture.workspaceID) == 1
                }
                XCTAssertFalse(peerRefreshObserved)
                let peerProviderCountWhileQueued = await secondRecorder.count()
                XCTAssertEqual(peerProviderCountWhileQueued, 0)

                await saveGate.open()
                _ = try await firstTask.value
                _ = try await queuedTask.value
            } catch {
                await saveGate.open()
                firstTask.cancel()
                secondTask?.cancel()
                _ = try? await firstTask.value
                if let secondTask {
                    _ = try? await secondTask.value
                }
                throw error
            }

            XCTAssertTrue(peerRefreshObserved)
            let firstObservations = await firstRecorder.observations()
            let firstObservation = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(
                tabID: firstObservation.tabID,
                sessionID: firstObservation.sessionID
            )
            let secondObservations = await secondRecorder.observations()
            let secondObservation = try XCTUnwrap(secondObservations.first)
            let secondPair = AdmissionIdentityPair(
                tabID: secondObservation.tabID,
                sessionID: secondObservation.sessionID
            )

            let firstAttemptCounts = await firstRecorder.attemptCounts()
            let secondAttemptCounts = await secondRecorder.attemptCounts()
            XCTAssertEqual(firstAttemptCounts[firstPair], 1)
            XCTAssertEqual(secondAttemptCounts[secondPair], 1)
            let canonicalSnapshotValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalSnapshotValue)
            let canonical = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            XCTAssertTrue(canonical.composeTabs.containsIdentity(firstPair))
            XCTAssertTrue(canonical.composeTabs.containsIdentity(secondPair))
            XCTAssertEqual(Set([firstPair, secondPair]).count, 2)
        }

        func testUnchangedGitModePublicationDoesNotExhaustAdmissionSavePreparation() async throws {
            try await assertGitModePublicationDuringAdmissionSave(changesMode: false)
        }

        func testChangedGitModePublicationStillInvalidatesAdmissionSavePreparation() async throws {
            try await assertGitModePublicationDuringAdmissionSave(changesMode: true)
        }

        func testAgentAdmissionRetryPersistsPendingUIEditBeforeItsDeferredPublication() async throws {
            try await assertAdmissionRetryCapturesPendingUIEdit(publishDeferredSnapshot: false)
        }

        func testAgentAdmissionRetryDoesNotRejectDeferredPublicationOfTheSameUIEdit() async throws {
            try await assertAdmissionRetryCapturesPendingUIEdit(publishDeferredSnapshot: true)
        }

        private func assertAdmissionRetryCapturesPendingUIEdit(publishDeferredSnapshot: Bool) async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let foregroundID = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
            let nextView: FilesTab = prompt.storedActiveSubView == .selected ? .context : .selected
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0)
                let storedBefore = manager.workspace(withID: workspaceID)
                if preparations == 1 {
                    // The real UI action marks the workspace dirty synchronously; its model
                    // snapshot is published separately. No stored bytes have changed yet.
                    let versionBefore = manager.debugStateVersionForWorkspace(workspaceID)
                    prompt.setActiveFilesTab(nextView, source: .user)
                    XCTAssertGreaterThan(manager.debugStateVersionForWorkspace(workspaceID), versionBefore)
                    XCTAssertEqual(manager.workspace(withID: workspaceID), storedBefore)
                } else if publishDeferredSnapshot {
                    // A correct recapture already included this edit. Its deferred publication
                    // must be a no-op, rather than spending the retry on the same change twice.
                    manager.publishActiveComposeTabSnapshot(commitToMemory: true)
                    XCTAssertEqual(manager.workspace(withID: workspaceID), storedBefore)
                }
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(
                window: fixture.window,
                recorder: recorder,
                validateBeforeProviderDispatch: { _ in
                    XCTAssertFalse(
                        manager.debugHasUnsavedWorkingPublication(fixture.workspaceID),
                        "The successful retry must acknowledge the recaptured publication generation"
                    )
                }
            ).execute(args: [
                "op": .string("start"), "message": .string("capture the pending foreground edit"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 1)
            XCTAssertEqual(preparations, 2, "One actual UI edit requires only the existing one retry")
            let canonicalValue = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(canonicalValue)
            let canonicalWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            for workspace in [canonicalWorkspace, savedWorkspace] {
                XCTAssertEqual(workspace.composeTabs.first { $0.id == foregroundID }?.activeSubView, nextView)
            }
            XCTAssertNil(canonical.revisions.dirtyRevision)
            XCTAssertFalse(manager.debugHasUnsavedWorkingPublication(fixture.workspaceID))
        }

        func testSecondPendingUIEditStillExhaustsTheExistingSaveRetryBudget() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0)
                let nextView: FilesTab = prompt.storedActiveSubView == .selected ? .context : .selected
                prompt.setActiveFilesTab(nextView, source: .user)
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            manager.markWorkspaceDirty()
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceID,
                source: WorkspaceSaveSource("agentSessionLifecycleUIRecaptureTest")
            )
            XCTAssertEqual(
                outcome,
                .rejected(reason: "workspace_save_failed", category: .localSavePreparationRetryExhausted)
            )
            XCTAssertEqual(preparations, 2)
        }

        func testDirectModelSaveRetryDoesNotImportAnUnpublishedUIEdit() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let proposal = try XCTUnwrap(manager.activeWorkspace)
            let foregroundID = try XCTUnwrap(proposal.activeComposeTabID)
            let proposedTab = try XCTUnwrap(proposal.composeTabs.first { $0.id == foregroundID })
            let proposedView = proposedTab.activeSubView
            let nextView: FilesTab = proposedView == .selected ? .context : .selected
            // Keep deferred foreground snapshots from publishing this UI-only edit during the direct save.
            manager.setSnapshotsSuspended(true, forTabID: foregroundID)
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0)
                if preparations == 1 {
                    prompt.setActiveFilesTab(nextView, source: .user)
                    // Join the action's dirty-badge callback before the one retry begins.
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                }
                let storedTab = manager.workspace(withID: workspaceID)?.composeTabs.first { $0.id == foregroundID }
                XCTAssertNotNil(storedTab)
                XCTAssertEqual(storedTab?.activeSubView, proposedView)
                XCTAssertEqual(prompt.storedActiveSubView, nextView)
            }
            defer {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                manager.setSnapshotsSuspended(false, forTabID: foregroundID)
            }
            _ = try await manager.saveWorkspaceToFileAsync(proposal, source: .directUnknown)
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            let savedTab = try XCTUnwrap(saved.composeTabs.first { $0.id == foregroundID })
            XCTAssertEqual(preparations, 2)
            XCTAssertEqual(savedTab.activeSubView, proposedView)
            XCTAssertEqual(prompt.storedActiveSubView, nextView)
        }

        func testSaveRetryCannotAcknowledgePendingUIWhileItsSnapshotIsSuspended() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            try await settleForegroundForSaveCapture(fixture)
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let foregroundID = try XCTUnwrap(manager.activeWorkspace?.activeComposeTabID)
            let nextView: FilesTab = prompt.storedActiveSubView == .selected ? .context : .selected
            let canonicalBefore = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, _ in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                manager.setSnapshotsSuspended(true, forTabID: foregroundID)
                prompt.setActiveFilesTab(nextView, source: .user)
            }
            defer {
                manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                manager.setSnapshotsSuspended(false, forTabID: foregroundID)
            }
            manager.markWorkspaceDirty()
            let outcome = await manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspaceID,
                source: WorkspaceSaveSource("agentSessionLifecycleSuspendedUIRecaptureTest")
            )
            XCTAssertEqual(outcome, .rejected(reason: "workspace_save_failed", category: .workspaceChanged))
            XCTAssertEqual(preparations, 1, "A suspended capture must not prepare stale bytes as its retry")
            let canonicalAfter = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertEqual(canonicalAfter?.document.contentDigest, canonicalBefore?.document.contentDigest)
            XCTAssertEqual(canonicalAfter?.revisions, canonicalBefore?.revisions)
            XCTAssertNotEqual(
                manager.debugLastSavedVersionForWorkspace(fixture.workspaceID),
                manager.debugStateVersionForWorkspace(fixture.workspaceID)
            )
            XCTAssertEqual(prompt.storedActiveSubView, nextView, "The refused capture must not reload over pending UI")
        }

        private func settleForegroundForSaveCapture(_ fixture: DurableAgentAdmissionFixture) async throws {
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            try prompt.loadComposeTabsFromWorkspace(XCTUnwrap(manager.activeWorkspace))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            manager.publishActiveComposeTabSnapshot(commitToMemory: true)
            try prompt.loadComposeTabsFromWorkspace(XCTUnwrap(manager.activeWorkspace))
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        private func assertGitModePublicationDuringAdmissionSave(
            changesMode: Bool,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            let gitViewModel = fixture.window.promptManager.gitViewModel
            let initialMode = gitViewModel.gitDiffInclusionMode
            trackCleanup {
                gitViewModel.gitDiffInclusionMode = initialMode
                await fixture.cleanup()
            }
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            // The post-switch Git-data root starts expanded. Join that load and its
            // foreground badge update before measuring invalidations caused by Git mode.
            // Otherwise fixture normalization can consume the retry before this hook runs.
            await manager.waitUntilPostSwitchGitDataLoadComplete()
            let workspace = try XCTUnwrap(manager.activeWorkspace, file: file, line: line)
            prompt.loadComposeTabsFromWorkspace(workspace)
            // The reload synchronously schedules (or coalesces into) the badge callback.
            // This FIFO barrier joins it whether the normalized foreground is dirty or clean.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            let initialTabs = workspace.composeTabs
            var preparations = 0
            manager.setWorkspaceSavePreparationDidFinishHandlerForTesting { @MainActor workspaceID, _, remainingRetries in
                guard workspaceID == fixture.workspaceID else { return }
                preparations += 1
                XCTAssertEqual(remainingRetries, preparations == 1 ? 1 : 0, file: file, line: line)
                // Settings sync can republish the same mode while document preparation
                // is suspended. The control changes it once, then republishes that value
                // on the retry; only the real transition may invalidate the capture.
                let currentMode = gitViewModel.gitDiffInclusionMode
                let publishedMode: GitDiffInclusionMode = changesMode && preparations == 1
                    ? (currentMode == .all ? .none : .all)
                    : currentMode
                gitViewModel.gitDiffInclusionMode = publishedMode
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
            defer { manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                "op": .string("start"), "message": .string("Git mode publication during admission"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let observations = await recorder.observations()
            XCTAssertEqual(observations.count, 1, file: file, line: line)
            XCTAssertEqual(
                preparations,
                changesMode ? 2 : 1,
                "Only a changed Git mode may consume the one allowed save retry",
                file: file,
                line: line
            )
            let observation = try XCTUnwrap(observations.first, file: file, line: line)
            let pair = AdmissionIdentityPair(tabID: observation.tabID, sessionID: observation.sessionID)
            let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(snapshot, file: file, line: line)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: [pair],
                file: file,
                line: line
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: [pair],
                file: file,
                line: line
            )
        }

        func testCanonicalAdmissionRefreshReResolvesWorkspaceAfterReorder() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let staleWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity before peer reorder"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let first = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(tabID: first.tabID, sessionID: first.sessionID)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            peer.workspaceManager.workspaces[peerIndex] = staleWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(staleWorkspace)

            let gate = AdmissionHandoffGate()
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: peer, recorder: secondRecorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("peer admission after reorder"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            let target = peer.workspaceManager.workspaces.remove(at: peerIndex)
            peer.workspaceManager.workspaces.append(target)
            let unrelatedBefore = Array(peer.workspaceManager.workspaces.dropLast())
            await gate.open()
            _ = try await task.value

            XCTAssertEqual(Array(peer.workspaceManager.workspaces.dropLast()), unrelatedBefore)
            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertTrue(refreshed.composeTabs.containsIdentity(firstPair))
            let secondProviderCount = await secondRecorder.count()
            XCTAssertEqual(secondProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshMergesIntoReplacementWorkspaceAfterAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let staleWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity before local replacement"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let first = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(tabID: first.tabID, sessionID: first.sessionID)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            peer.workspaceManager.workspaces[peerIndex] = staleWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(staleWorkspace)

            let gate = AdmissionHandoffGate()
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let secondRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: peer, recorder: secondRecorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("peer admission after replacement"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            let replacementTab = ComposeTabState(name: "Replacement-local tab")
            var replacement = staleWorkspace
            replacement.name = "Replacement-local workspace"
            replacement.composeTabs = [replacementTab]
            replacement.activeComposeTabID = replacementTab.id
            peer.workspaceManager.workspaces[peerIndex] = replacement
            await gate.open()
            _ = try await task.value

            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(refreshed.name, replacement.name)
            XCTAssertTrue(refreshed.composeTabs.contains { $0.id == replacementTab.id })
            XCTAssertTrue(refreshed.composeTabs.containsIdentity(firstPair))
            let secondProviderCount = await secondRecorder.count()
            XCTAssertEqual(secondProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshRejectsWorkspaceRemovedDuringAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let canonicalBeforeValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalBefore = try XCTUnwrap(canonicalBeforeValue)
            let canonicalModelBefore = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalBefore.document.documentBytes
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let provisionalCountBefore = coordinator.snapshot().provisionalSessionCount
            let gate = AdmissionHandoffGate()
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            let task = Task { @MainActor in
                try await self.makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("removed while reading authority"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await gate.waitUntilEntered()
            manager.workspaces.removeAll { $0.id == fixture.workspaceID }
            await gate.open()
            do {
                _ = try await task.value
                XCTFail("A removed target must reject before provisional publication.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("disappeared"), String(describing: error))
            }

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot().provisionalSessionCount, provisionalCountBefore)
            let canonicalAfterValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalAfter = try XCTUnwrap(canonicalAfterValue)
            XCTAssertEqual(
                try JSONDecoder().decode(WorkspaceModel.self, from: canonicalAfter.document.documentBytes),
                canonicalModelBefore
            )
        }

        func testCanonicalAdmissionRefreshHonorsCancellationDuringAuthorityRead() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let manager = fixture.window.workspaceManager
            let workspaceBefore = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let provisionalCountBefore = coordinator.snapshot().provisionalSessionCount
            let gate = AdmissionHandoffGate()
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { workspaceID in
                let snapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
                await gate.enterAndWait()
                return snapshot
            }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            var admissionFinished = false
            let task = Task { @MainActor in
                defer { admissionFinished = true }
                return try await self.makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                    "op": .string("start"),
                    "message": .string("cancelled while reading authority"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            do {
                try await waitUntil("canonical read hook or early admission exit") {
                    if admissionFinished { return true }
                    return await gate.hasEntered()
                }
            } catch {
                task.cancel()
                await gate.open()
                throw error
            }
            guard await gate.hasEntered() else {
                _ = try await task.value
                XCTFail("Admission returned before the canonical read hook.")
                return
            }
            task.cancel()
            await gate.open()
            do {
                _ = try await task.value
                XCTFail("Cancellation during canonical refresh must prevent admission.")
            } catch is CancellationError {}

            let providerCount = await recorder.count()
            XCTAssertEqual(providerCount, 0)
            // The cancelled call returns before its worker has released the session.
            try await waitUntil("release of the cancelled start's session") {
                coordinator.snapshot().provisionalSessionCount == provisionalCountBefore
            }
            XCTAssertEqual(coordinator.snapshot().provisionalSessionCount, provisionalCountBefore)
            let workspaceAfter = try XCTUnwrap(manager.workspace(withID: fixture.workspaceID))
            XCTAssertEqual(workspaceAfter.composeTabs.map(\.id), workspaceBefore.composeTabs.map(\.id))
            XCTAssertEqual(
                workspaceAfter.composeTabs.map(\.activeAgentSessionID),
                workspaceBefore.composeTabs.map(\.activeAgentSessionID)
            )
            XCTAssertEqual(workspaceAfter.stashedTabs, workspaceBefore.stashedTabs)
        }

        func testCanonicalAdmissionRefreshReconcilesStashedIdentityBeforeCreatingUniqueTab() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let stalePeerWorkspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: firstRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("canonical identity moved to stash"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let firstObservations = await firstRecorder.observations()
            let firstObservation = try XCTUnwrap(firstObservations.first)
            let firstPair = AdmissionIdentityPair(
                tabID: firstObservation.tabID,
                sessionID: firstObservation.sessionID
            )
            let canonicalValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            var canonical = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            let movedIndex = try XCTUnwrap(canonical.composeTabs.firstIndex { $0.id == firstPair.tabID })
            let moved = canonical.composeTabs.remove(at: movedIndex)
            canonical.stashedTabs.append(StashedTab(tab: moved))
            if canonical.activeComposeTabID == moved.id {
                canonical.activeComposeTabID = canonical.composeTabs.first?.id
            }
            // The refreshed identity must come from a committed authority revision. Replacing
            // only snapshot bytes leaves a fictitious digest that the next durable save rejects.
            let stashSave = try await DomainWorkspaceAuthorityClient(
                store: fixture.runtime.workspaceStore,
                windowID: fixture.window.windowID
            ).saveFailClosed(
                canonical,
                fileURL: fixture.workspaceFileURL,
                expectedWorkspaceRevision: canonicalSnapshot.revisions.workingRevision,
                expectedContentDigest: canonicalSnapshot.document.contentDigest
            )
            XCTAssertEqual(stashSave.saved?.disposition, .applied)
            let stashedValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let stashedSnapshot = try XCTUnwrap(stashedValue)
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            peer.workspaceManager.workspaces[peerIndex] = stalePeerWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(stalePeerWorkspace)
            peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in
                stashedSnapshot
            }
            defer { peer.workspaceManager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }

            let peerRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: peer, recorder: peerRecorder).execute(args: [
                "op": .string("start"),
                "message": .string("new tab after stashed identity refresh"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])

            let refreshed = try XCTUnwrap(peer.workspaceManager.workspace(withID: fixture.workspaceID))
            XCTAssertTrue(refreshed.stashedTabs.map(\.tab).containsIdentity(firstPair))
            XCTAssertFalse(refreshed.composeTabs.containsIdentity(firstPair))
            let allTabIDs = refreshed.composeTabs.map(\.id) + refreshed.stashedTabs.map(\.tab.id)
            XCTAssertEqual(Set(allTabIDs).count, allTabIDs.count)
            let peerProviderCount = await peerRecorder.count()
            XCTAssertEqual(peerProviderCount, 1)
        }

        func testCanonicalAdmissionRefreshRejectsDuplicateTabIDWithoutMutationOrDispatch() async throws {
            let container = try makeTemporaryDirectory(named: "MalformedCanonicalIdentity")
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "malformed-canonical-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: -882)
            let fixture = makeManagerFixture(
                coordinator: WorkspaceAgentAdmissionCoordinator(),
                domainWorkspaceAuthorityClient: authority
            )
            let manager = fixture.manager
            trackCleanup {
                manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil)
                manager.prepareForWindowClose()
                _ = await runtime.shutdown()
                storageOverride.restore()
            }
            try await runtime.start()

            // Exercise canonical admission with a manager-only fixture. A full WindowState
            // starts an independent Oracle task that can replace activeChatSessionID across
            // this test's awaits, making whole-workspace equality depend on its schedule.
            var tab = ComposeTabState(name: "Admission")
            tab.activeChatSessionID = UUID()
            let workspace = WorkspaceModel(
                name: "Malformed canonical admission",
                repoPaths: [],
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            let creation = try await authority.create(workspace, fileURL: manager.workspaceFileURL(for: workspace))
            guard creation.disposition == .applied else {
                throw AdmissionTestError.fixtureSetup("canonical admission workspace did not commit")
            }
            manager.workspaces = [workspace]
            let workspaceBefore = try XCTUnwrap(manager.workspace(withID: workspace.id))
            let canonicalValue = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
            let canonicalSnapshot = try XCTUnwrap(canonicalValue)
            var malformed = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonicalSnapshot.document.documentBytes
            )
            let duplicate = try XCTUnwrap(malformed.composeTabs.first)
            malformed.stashedTabs.append(StashedTab(tab: duplicate))
            let malformedSnapshot = try WorkspaceManagerViewModel.replacingWorkspaceProjectionForTesting(
                malformed,
                in: canonicalSnapshot
            )
            manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting { _ in malformedSnapshot }
            defer { manager.setAgentAdmissionCanonicalSnapshotHandlerForTesting(nil) }
            var operationRan = false

            do {
                try await manager.withAgentSessionAdmission(
                    workspaceID: workspace.id,
                    admissionID: UUID(),
                    refreshCanonicalState: true,
                    kind: .freshTab
                ) {
                    operationRan = true
                }
                XCTFail("Malformed canonical tab identity must reject admission.")
            } catch let error as AgentAdmissionCanonicalRefreshError {
                XCTAssertEqual(error, .duplicateTabID(duplicate.id))
            }

            XCTAssertFalse(operationRan)
            XCTAssertEqual(manager.workspace(withID: workspace.id), workspaceBefore)
        }

        func testRetainedRecoveryKeepsPeerProvisionalFenceUntilRecoveryTerminates() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let peer = try await fixture.makePeerWindow()
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let workspaceID = fixture.workspaceID
            let sessionID = UUID()
            let initiatingOwnerID = UUID()
            let recoveryID = UUID()
            let gate = AdmissionHandoffGate()
            XCTAssertTrue(coordinator.reserveProvisionalSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: initiatingOwnerID
            ))
            fixture.window.workspaceManager.retainProvisionalAgentAdmissionRecovery(
                recoveryID: recoveryID,
                workspaceID: workspaceID,
                sessionID: sessionID,
                reservationOwnerID: recoveryID
            ) {
                await gate.enterAndWait()
                return .complete(.localOnly)
            }
            await gate.waitUntilEntered()

            coordinator.releaseProvisionalSession(
                workspaceID: workspaceID,
                sessionID: sessionID,
                ownerID: initiatingOwnerID
            )
            XCTAssertTrue(peer.workspaceManager.hasActiveProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID
            ))
            XCTAssertEqual(coordinator.snapshot().retainedRecoveryCount, baseline.retainedRecoveryCount + 1)

            await gate.open()
            try await waitUntil("retained recovery to release the process-shared reservation") {
                let snapshot = coordinator.snapshot()
                return snapshot.retainedRecoveryCount == baseline.retainedRecoveryCount
                    && snapshot.provisionalSessionCount == baseline.provisionalSessionCount
            }
            XCTAssertFalse(peer.workspaceManager.hasActiveProvisionalAgentSession(
                workspaceID: workspaceID,
                sessionID: sessionID
            ))
        }

        private func presentSharedAgentTab(in fixture: DurableAgentAdmissionFixture) async throws
            -> (writer: WindowState, tab: UUID, session: UUID, workspace: WorkspaceModel)
        {
            let replica = fixture.window
            let liveWindow = try await fixture.makePeerWindow()
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: liveWindow, recorder: recorder).execute(args: [
                "op": .string("start"),
                "message": .string("Make a saved chat with a live writer"),
                "detach": .bool(true),
                "timeout": .int(0)
            ])
            let observations = await recorder.observations()
            let observation = try XCTUnwrap(observations.first)
            let replicaWorkspace = try await openReplica(of: observation.tabID, in: replica, fixture: fixture)
            return (liveWindow, observation.tabID, observation.sessionID, replicaWorkspace)
        }

        /// Shows a tab that another window is writing, without giving `replica` its own session.
        private func openReplica(
            of tabID: UUID,
            in replica: WindowState,
            fixture: DurableAgentAdmissionFixture
        ) async throws -> WorkspaceModel {
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            var replicaWorkspace = try JSONDecoder().decode(WorkspaceModel.self, from: canonical.document.documentBytes)
            replicaWorkspace.activeComposeTabID = tabID
            let replicaIndex = try XCTUnwrap(replica.workspaceManager.workspaces.firstIndex { $0.id == fixture.workspaceID })
            replica.workspaceManager.workspaces[replicaIndex] = replicaWorkspace

            let replicaAgentMode = replica.agentModeViewModel
            await replicaAgentMode.handleWorkspaceSwitch(replicaWorkspace)
            XCTAssertNil(replicaAgentMode.refusedWorkspaceActivationOwner)
            XCTAssertFalse(replicaAgentMode.isAwaitingWorkspaceAdoption)
            XCTAssertNil(replicaAgentMode.sessions[tabID])
            return replicaWorkspace
        }

        func testSharedSessionRoutesToExactOwnerDespiteEarlierReplicaOrStaleHint() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            let original = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            for hint in [nil, fixture.window.windowID, shared.writer.windowID] {
                let result = await AppDeepLinkRouter.shared.route(agentSession: .init(
                    windowID: hint, workspaceID: fixture.workspaceID, tabID: shared.tab, sessionID: shared.session
                ))
                XCTAssertEqual(result, .routed)
                XCTAssertEqual(shared.writer.promptManager.activeComposeTabID, shared.tab)
                XCTAssertNil(fixture.window.agentModeViewModel.sessions[shared.tab])
                XCTAssertTrue(shared.writer.agentModeViewModel.sessions[shared.tab] === original)
            }
        }

        func testTablessLinkPrefersCurrentWriterOverAnAgreeingReplicaWindowHint() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            let original = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            let foreground = try XCTUnwrap(shared.workspace.composeTabs.first { $0.id != shared.tab })
            await shared.writer.promptManager.switchComposeTab(foreground.id)
            XCTAssertEqual(shared.writer.promptManager.activeComposeTabID, foreground.id)
            let registry = WindowStatesManager.shared
            let router = AppDeepLinkRouter(windowStatesManager: registry, workspaceStore: fixture.runtime.workspaceStore)
            let url = try XCTUnwrap(URL(string: "\(AppDeepLinkURLScheme.canonical)://agent/session?workspace_id=\(fixture.workspaceID)&session_id=\(shared.session)&window_id=\(fixture.window.windowID)"))
            await router.route(url: url)
            XCTAssertEqual(shared.writer.promptManager.activeComposeTabID, shared.tab)
            XCTAssertNil(fixture.window.agentModeViewModel.sessions[shared.tab])
            XCTAssertTrue(shared.writer.agentModeViewModel.sessions[shared.tab] === original)
        }

        func testCensusPresentsUniqueWriterWithAgreeingWorkspaceReplicas() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let windows = WindowStatesManager.shared.allWindows
            try await Task { @AgentSessionActor in
                let census = AgentSessionCarrierResolver.capture(
                    windows: windows, sessionIDs: [shared.session], includeRuntimeOwners: true
                )
                XCTAssertTrue(census.replicatedSessionIDs.contains(shared.session))
                XCTAssertFalse(census.ambiguousSessionIDs.contains(shared.session))
                let owner = try XCTUnwrap(census.presenter(sessionID: shared.session, workspaceID: fixture.workspaceID, tabID: shared.tab))
                XCTAssertTrue(owner.location.window === shared.writer)
                XCTAssertNil(census.presenter(sessionID: shared.session, workspaceID: UUID()))
                await MainActor.run { fixture.window.beginClose() }
                XCTAssertTrue(SessionAdminWindows.isCurrent(owner))
                await MainActor.run { shared.writer.beginClose() }
                XCTAssertFalse(SessionAdminWindows.isCurrent(owner))
            }.value
        }

        func testOpeningWorkspaceWithInactivePeerChatKeepsOtherTabWritable() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let recorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            _ = try await makeAgentRunStartService(window: fixture.window, recorder: recorder).execute(args: [
                "op": .string("start"), "message": .string("Create one durable chat"),
                "detach": .bool(true), "timeout": .int(0)
            ])
            let observations = await recorder.observations()
            let chat = try XCTUnwrap(observations.first)
            let peer = try await fixture.makePeerWindow()
            let active = try XCTUnwrap(peer.workspaceManager.activeWorkspace)
            let selected = try XCTUnwrap(active.activeComposeTabID)
            XCTAssertNotEqual(selected, chat.tabID)
            XCTAssertTrue(active.composeTabs.contains { $0.activeAgentSessionID == chat.sessionID })
            let vm = peer.agentModeViewModel
            XCTAssertNil(vm.refusedWorkspaceActivationOwner)
            XCTAssertNil(vm.composerSubmitDisabledReason(tabID: selected, session: vm.sessions[selected]))
            XCTAssertNil(vm.sessions[selected])
            vm.setAgentModeActive(true)
            let target = await vm.makeComposerSubmitTargetAsync(tabID: selected, session: vm.sessions[selected])
            XCTAssertEqual(target?.route, .createAgentSessionFromSourceTab)
            let peerSession = await vm.session(for: chat.tabID, createIfNeeded: true)
            XCTAssertNil(peerSession)
            XCTAssertNil(vm.sessions[chat.tabID])
            let result = await AppDeepLinkRouter.shared.route(agentSession: .init(
                workspaceID: active.id, tabID: chat.tabID, sessionID: chat.sessionID
            ))
            XCTAssertEqual(result, .routed)
            XCTAssertEqual(peer.promptManager.activeComposeTabID, selected)
        }

        func testPeerSubmissionCannotConsumeAnIdenticalOwnerDraftOrBypassPendingClaim() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let vm = shared.writer.agentModeViewModel
            let replica = fixture.window.agentModeViewModel
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            replica.setAgentModeActive(true)
            let projection = try XCTUnwrap(replica.ui.sharedSession.current)
            let session = try XCTUnwrap(vm.sessions[shared.tab])
            let text = "unsent in both windows"
            vm.storeDraftText(for: shared.tab, text)
            try await waitUntil("writer draft stored") {
                await AgentSessionActor.run { session.draftText == text }
            }
            projection.draft.text = text
            let target = try XCTUnwrap(vm.makeComposerSubmitTarget(tabID: shared.tab, session: session))
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0,
                rawDraftSnapshot: text, draftOrigin: .peerWindow
            )
            guard case let .claimed(claim) = await vm.claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
            else { return XCTFail("The exact writer should admit a peer editor") }
            var claimReleased = false
            func releaseClaimIfNeeded() async {
                guard !claimReleased else { return }
                claimReleased = true
                _ = await vm.releaseComposerSubmitClaim(claim)
            }
            await vm.clearComposerDraftIfUnchanged(for: claim)
            let before = await AgentSessionActor.run {
                XCTAssertFalse(vm.test_runtimeScope.submissions.clearSubmittedDraft(claim))
                XCTAssertEqual(session.draftText, text)
                return session.items.count
            }
            guard case .blocked = await projection.send(text) else {
                await releaseClaimIfNeeded()
                return XCTFail("A second claim must fail")
            }
            await AgentSessionActor.run {
                XCTAssertEqual(session.items.count, before)
                XCTAssertEqual(session.draftText, text)
            }
            XCTAssertEqual(projection.draft.text, text)
            replica.ui.sharedSession.detach()
            XCTAssertFalse(projection.isCurrent())
            guard case .blocked = await projection.send(text) else {
                await releaseClaimIfNeeded()
                return XCTFail("A stale window must not send")
            }
            await releaseClaimIfNeeded()
        }

        func testMessageRefusedAfterItsWindowClosedIsSavedWithTheWriter() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let reader = fixture.window
            let session = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            let workspace = try XCTUnwrap(shared.writer.workspaceManager.activeWorkspace)
            // The writer refuses a provider that is not connected, and tests have no saved connection.
            shared.writer.apiSettingsViewModel.isCodexConnected = true
            let (run, hold) = await AgentSessionActor.run {
                session.selectedAgent = .codexExec
                session.installRunID(UUID())
                let run = session.beginRunAttempt(source: "closed-reader-refusal")
                session.runState = .running
                // The accepted message waits here until its window has closed.
                let hold = session.codexDispatchSerialGate.issueTicket()
                return (run, hold)
            }
            var holdFinished = false
            func finishHoldIfNeeded() async {
                guard !holdFinished else { return }
                holdFinished = true
                await AgentSessionActor.run {
                    session.codexDispatchSerialGate.finish(hold)
                }
            }

            do {
                reader.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
                reader.agentModeViewModel.setAgentModeActive(true)
                let projection = try XCTUnwrap(reader.agentModeViewModel.ui.sharedSession.current)
                let text = "typed in a window that closes"
                projection.draft.text = text
                let sent = await projection.send(text)
                XCTAssertEqual(sent, .submitted)
                XCTAssertEqual(projection.draft.text, "")
                let containsUserText = await AgentSessionActor.run {
                    session.items.contains { $0.kind == .user && $0.text == text }
                }
                XCTAssertTrue(containsUserText)

                reader.beginClose()
                await reader.tearDown()
                WindowStatesManager.shared.unregisterWindowState(reader)
                await AgentSessionActor.run {
                    session.stopState.invalidateScheduledStarts()
                    session.codexDispatchSerialGate.finish(hold)
                }
                holdFinished = true
                try await waitUntil("the refused message to leave the transcript") {
                    await AgentSessionActor.run {
                        !session.items.contains { $0.kind == .user && $0.text == text }
                    }
                }
                await AgentSessionActor.run {
                    XCTAssertEqual(session.draftText, text)
                    session.runState = .idle
                    _ = session.endRunAttempt(ifCurrent: run, source: "closed-reader-refusal")
                }

                // Read the file back: a restart must find the message too.
                try await waitUntil("the refused message to be saved") {
                    let saved = try? await AgentSessionDataService.shared.loadAgentSession(id: shared.session, for: workspace)
                    return saved?.pendingComposerQueueRecovery?.map(\.text) == [text]
                }
            } catch {
                await finishHoldIfNeeded()
                throw error
            }
        }

        func testSharedSendCompletionDoesNotClearAnAlreadyReturnedMessage() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            let reader = fixture.window.agentModeViewModel
            reader.setAgentModeActive(true)
            let store = reader.ui.sharedSession
            let projection = try XCTUnwrap(store.current)
            let draft = projection.draft
            store.resolveActions = { _, _ in
                AgentWindowSessionActions(submit: { text, input in
                    guard let receipt = input as? AgentWindowSessionPeerInput else { return .blocked(message: "Missing peer input") }
                    await receipt.accepted()
                    do {
                        try await AsyncTestWait.waitUntil("the accepted draft cleared") { draft.text.isEmpty }
                        if text == "Returned" {
                            let restored = await receipt.restore()
                            XCTAssertTrue(restored)
                            try await AsyncTestWait.waitUntil("the returned draft appeared") { draft.text == text }
                        }
                    } catch {
                        XCTFail("\(error)")
                    }
                    return .submitted
                }, stop: { _ in false })
            }
            var changes: [String] = []
            let observation = draft.$text.dropFirst().sink { changes.append($0) }
            defer { observation.cancel() }
            for text in ["Normal", "Returned"] {
                draft.text = text
                let result = await projection.send(text)
                XCTAssertEqual(result, .submitted)
            }
            XCTAssertEqual(changes, ["Normal", "", "Returned", "", "Returned"])
            XCTAssertEqual(draft.text, "Returned")
        }

        func testAcceptedTextIsNotSavedWithAWindowThatClosesDuringTheSend() async throws {
            try await verifyTextInFlightWhileItsWindowCloses(isAccepted: true)
        }

        func testRefusedTextComesBackOnceWhenItsWindowClosesDuringTheSend() async throws {
            try await verifyTextInFlightWhileItsWindowCloses(isAccepted: false)
        }

        private func verifyTextInFlightWhileItsWindowCloses(isAccepted: Bool) async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let session = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            let reader = fixture.window.agentModeViewModel
            reader.setAgentModeActive(true)
            let store = reader.ui.sharedSession
            let unsentText = AgentUnsentTextStore()
            store.unsentTextStore = unsentText
            let projection = try XCTUnwrap(store.current)
            let draft = projection.draft
            store.resolveActions = { _, _ in
                AgentWindowSessionActions(submit: { _, input in
                    guard let receipt = input as? AgentWindowSessionPeerInput else { return .blocked(message: "Missing peer input") }
                    XCTAssertEqual(draft.text, "", "The text belongs to the send from the key press on")
                    draft.text = "typed next"
                    store.closeForWindow()
                    guard isAccepted else { return .blocked(message: "Refused") }
                    await receipt.accepted()
                    return .submitted
                }, stop: { _ in false })
            }
            draft.text = "in flight"
            let result = await projection.send("in flight")

            XCTAssertEqual(result, isAccepted ? .submitted : .blocked(message: "Refused"))
            let next = AgentWindowSessionStore()
            next.unsentTextStore = unsentText
            XCTAssertEqual(
                next.draft(workspaceID: shared.workspace.id, tabID: shared.tab, sessionID: shared.session).text, "typed next"
            )
            let writerDraft = await AgentSessionActor.run { session.draftText }
            XCTAssertEqual(writerDraft, isAccepted ? "" : "in flight")
        }

        func testStopReturnsQueuedCodexMessagesAboveThePaneDraft() async throws {
            try await verifyStopReturnsQueuedCodexMessages(closesPane: false, paneDraft: "pane draft")
        }

        func testStopReturnsIdenticalQueuedMessagesToAnEmptyPane() async throws {
            try await verifyStopReturnsQueuedCodexMessages(closesPane: false, paneDraft: "")
        }

        func testStopKeepsQueuedCodexMessagesWithTheWriterAfterThePaneCloses() async throws {
            try await verifyStopReturnsQueuedCodexMessages(closesPane: true, paneDraft: "")
        }

        func testQuitKeepsQueuedCodexMessagesWithTheWriterWhileThePaneIsOpen() async throws {
            try await verifyStopReturnsQueuedCodexMessages(closesPane: false, paneDraft: "", isQuitting: true)
        }

        private func verifyStopReturnsQueuedCodexMessages(
            closesPane: Bool, paneDraft: String, isQuitting: Bool = false
        ) async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let reader = fixture.window
            let owner = shared.writer.agentModeViewModel
            let session = try XCTUnwrap(owner.sessions[shared.tab])
            await AgentSessionActor.run {
                session.selectedAgent = .codexExec
            }
            owner.storeDraftText(for: shared.tab, "writer draft")
            try await waitUntil("writer draft stored") {
                await AgentSessionActor.run { session.draftText == "writer draft" }
            }
            reader.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            reader.agentModeViewModel.setAgentModeActive(true)
            let store = reader.agentModeViewModel.ui.sharedSession
            let projection = try XCTUnwrap(store.current)

            // Accept each message from the real pane, then queue it as an active Codex run would.
            var inputs: [any AgentPeerComposerInput] = []
            store.resolveActions = { _, _ in
                AgentWindowSessionActions(submit: { _, input in
                    if let input { inputs.append(input) }
                    return .submitted
                }, stop: { _ in false })
            }
            for text in ["B", "C", "C"] {
                projection.draft.text = text
                let sent = await projection.send(text)
                XCTAssertEqual(sent, .submitted)
                XCTAssertEqual(projection.draft.text, "")
            }
            XCTAssertEqual(inputs.count, 3)
            let capturedInputs = inputs
            await AgentSessionActor.run {
                session.codexFallbackQueue = capturedInputs.map { input in
                    var entry = AgentTabSession.CodexFallbackQueueEntry(
                        id: UUID(), providerText: input.text, attachments: [], taggedFileAttachments: [],
                        model: nil, reasoningEffort: nil, serviceTier: nil,
                        attachmentReservationID: nil, optimisticUserItemID: nil, draftText: input.text,
                        origin: .manual, fallbackReason: .activeWithoutAuthoritativeIdentity,
                        originThreadID: "thread", originControllerInstanceID: ObjectIdentifier(session),
                        originControllerGeneration: session.codexControllerGeneration, originRunID: UUID(),
                        originRunAttemptID: UUID(), blockingTurn: nil, state: .queued,
                        monitoringDispatchContext: nil, stopFence: nil
                    )
                    entry.peerOrigin = .init(input: input)
                    return entry
                }
            }
            projection.draft.text = paneDraft
            var deliveries = 0
            let observation = projection.draft.$text.dropFirst().sink { _ in deliveries += 1 }
            defer { observation.cancel() }
            if closesPane {
                reader.beginClose()
                await reader.tearDown()
                WindowStatesManager.shared.unregisterWindowState(reader)
            }

            if isQuitting { WindowStatesManager.shared.setTerminatingForTesting(true) }
            defer { if isQuitting { WindowStatesManager.shared.setTerminatingForTesting(false) } }
            await AgentSessionActor.run {
                owner.test_runtimeHost.codexCoordinator.abandonCodexFallbackQueue(session: session, reason: "Stopped")
            }

            if closesPane || isQuitting {
                await AgentSessionActor.run {
                    XCTAssertEqual(session.draftText, "B\nC\nC\nwriter draft")
                    XCTAssertEqual(session.composerState.recoveredQueue.map(\.text), ["B\nC\nC\nwriter draft"])
                }
            } else {
                try await waitUntil("queued inputs returned to the pane") { @MainActor in deliveries >= capturedInputs.count }
                XCTAssertEqual(deliveries, capturedInputs.count)
                XCTAssertEqual(projection.draft.text, paneDraft.isEmpty ? "B\nC\nC" : "B\nC\nC\npane draft")
                let writerDraft = await AgentSessionActor.run { session.draftText }
                XCTAssertEqual(writerDraft, "writer draft")
            }
        }

        func testPeerOpeningDuringHydrationFollowsTheWritersTranscriptAndRunState() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let owner = shared.writer.agentModeViewModel
            let original = try XCTUnwrap(owner.sessions[shared.tab])
            let priorRunState = await AgentSessionActor.run {
                original.hasLoadedPersistedState = false
                return original.runState
            }
            addTeardownBlock {
                await AgentSessionActor.run {
                    original.hasLoadedPersistedState = true
                    original.runState = priorRunState
                }
            }
            let reader = fixture.window.agentModeViewModel
            fixture.window.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            reader.setAgentModeActive(true)
            reader.onTabChanged(shared.tab)
            let projection = try XCTUnwrap(reader.ui.sharedSession.current)
            XCTAssertNil(projection.transcript.snapshot)
            XCTAssertTrue(projection.transcript.isLoading)
            guard case .blocked = await projection.send("too early") else { return XCTFail("Still loading") }
            await AgentSessionActor.run {
                original.hasLoadedPersistedState = true
                owner.test_runtimeScope.presentation.hydrationProjected(original, event: .sortDate(nil))
            }
            try await waitUntil("peer hydration") { projection.transcript.snapshot != nil }
            XCTAssertFalse(projection.transcript.isLoading)
            await AgentSessionActor.run {
                original.runState = .running
                owner.test_runtimeScope.presentation.runStateChanged(original)
            }
            try await waitUntil("peer run state") { projection.transcript.snapshot?.runState == .running }
            await AgentSessionActor.run {
                original.runState = .completed
                owner.test_runtimeScope.presentation.runStateChanged(original)
            }
            try await waitUntil("peer completion") { projection.transcript.snapshot?.runState == .completed }
            XCTAssertNil(reader.sessions[shared.tab])
            let hasPresenter = await AgentSessionActor.run {
                owner.test_runtimeScope.presentation.hasPresenter(for: original)
            }
            XCTAssertTrue(hasPresenter)
        }

        func testSharedTabObservesOneWriterAndRecoversSendAfterPresenterCloses() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let shared = try await presentSharedAgentTab(in: fixture)
            let replica = fixture.window
            let vm = replica.agentModeViewModel
            let original = try XCTUnwrap(shared.writer.agentModeViewModel.sessions[shared.tab])
            replica.promptManager.loadComposeTabsFromWorkspace(shared.workspace, syncPromptText: true)
            vm.setAgentModeActive(true)
            let projection = try XCTUnwrap(vm.ui.sharedSession.current)
            XCTAssertEqual(projection.tabID, shared.tab)
            projection.draft.text = "Continue this draft after handoff"
            await projection.transcript.awaitInitialRefreshIfNeeded()
            let originalRunState = await AgentSessionActor.run { original.runState }
            XCTAssertEqual(projection.transcript.snapshot?.runState, originalRunState)
            XCTAssertTrue(projection.isCurrent())
            XCTAssertNil(vm.sessions[shared.tab])
            let manager = WindowStatesManager.shared
            func assertSingleEndpoint() async throws {
                await AgentSessionActor.run {
                    guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                        sessionID: shared.session, expectedWorkspaceID: fixture.workspaceID
                    ) else { return XCTFail("Expected one live writer") }
                    XCTAssertTrue(writer.session === original)
                }
                XCTAssertEqual(manager.agentSessionLinkCandidates(
                    forSessionIDs: [shared.session], includeLocation: false
                )[shared.session]?.count, 1)
                XCTAssertEqual(manager.agentSessionLinkCandidates(includeLocation: false).count(where: { $0.sessionID == shared.session }), 1)
            }
            try await assertSingleEndpoint()
            let refused = await projection.resumeHere()
            XCTAssertFalse(refused)
            shared.writer.beginClose()
            await shared.writer.tearDown()
            manager.unregisterWindowState(shared.writer)
            try await waitUntil("peer can offer Continue Here") { projection.transcript.isDetached }
            let resumed = await projection.resumeHere()
            XCTAssertTrue(resumed)
            XCTAssertTrue(vm.sessions[shared.tab] === original)
            XCTAssertNil(vm.ui.sharedSession.current)
            XCTAssertFalse(projection.isCurrent())
            XCTAssertNil(vm.composerSubmitDisabledReason(tabID: shared.tab, session: original))
            let draftAfterResume = await AgentSessionActor.run { vm.test_drafts.text(for: shared.tab) }
            XCTAssertEqual(draftAfterResume, "Continue this draft after handoff")
            XCTAssertEqual(vm.makeComposerSubmitTarget(tabID: shared.tab, session: original)?.route, .existingAgentSession)
            try await assertSingleEndpoint()
        }

        func testThirtySessionsStayActiveWhileAPeerWindowObservesOneAndThenDrain() async throws {
            let sessionCount = 30
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let writer = try await fixture.makePeerWindow()
            let coordinatorBaseline = WorkspaceAgentAdmissionCoordinator.shared.snapshot()
            let recorder = AdmissionProviderRecorder(expectedCount: sessionCount)
            let service = makeAgentRunStartService(window: writer, recorder: recorder)
            var returnedCount = 0
            let tasks = (0 ..< sessionCount).map { index in
                Task { @MainActor in
                    defer { returnedCount += 1 }
                    return try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("concurrent session \(index)"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                }
            }

            do {
                // The limit only stops a hung test; a start that fails returns early and ends the wait.
                try await waitUntil("thirty held providers", timeout: .seconds(120)) {
                    let heldCount = await recorder.count()
                    return heldCount == sessionCount || returnedCount > 0
                }
                let observations = await recorder.observations()
                XCTAssertEqual(returnedCount, 0, "Every start must still be waiting on its provider")
                XCTAssertEqual(Set(observations.map(\.sessionID)).count, sessionCount)
                XCTAssertEqual(Set(observations.map(\.tabID)).count, sessionCount)
                XCTAssertEqual(Set(observations.compactMap(\.lifecycleIdentity)).count, sessionCount)
                for observation in observations {
                    let live = try writer.agentModeViewModel.authoritativeLiveSession(for: observation.sessionID)
                    XCTAssertEqual(live?.tabID, observation.tabID)
                }

                let observed = try XCTUnwrap(observations.first)
                let original = try XCTUnwrap(writer.agentModeViewModel.sessions[observed.tabID])
                let observer = fixture.window
                let workspace = try await openReplica(of: observed.tabID, in: observer, fixture: fixture)
                observer.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
                observer.agentModeViewModel.setAgentModeActive(true)
                let projection = try XCTUnwrap(observer.agentModeViewModel.ui.sharedSession.current)
                XCTAssertEqual(projection.tabID, observed.tabID)
                XCTAssertTrue(projection.isCurrent())
                XCTAssertNil(observer.agentModeViewModel.sessions[observed.tabID])
                try await AgentSessionActor.run {
                    guard case let .unique(owner) = AgentSessionRuntimeStore.shared.resolveWriter(
                        sessionID: observed.sessionID, expectedWorkspaceID: fixture.workspaceID
                    ) else { throw AdmissionTestError.fixtureSetup("Expected one live writer") }
                    XCTAssertTrue(owner.session === original)
                }
                XCTAssertEqual(returnedCount, 0, "Observing a session must not end any run")

                await recorder.releaseAll()
                var returnedSessionIDs: Set<UUID> = []
                for task in tasks {
                    let value = try await task.value
                    let object = try XCTUnwrap(value.objectValue)
                    try returnedSessionIDs.insert(XCTUnwrap(object["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))))
                }
                XCTAssertEqual(returnedSessionIDs, Set(observations.map(\.sessionID)))
                let attemptCounts = await recorder.attemptCounts()
                XCTAssertEqual(attemptCounts.count, sessionCount)
                XCTAssertTrue(attemptCounts.values.allSatisfy { $0 == 1 })
                XCTAssertEqual(WorkspaceAgentAdmissionCoordinator.shared.snapshot(), coordinatorBaseline)

                await fixture.closeWindowAndRuntime()
                await AgentSessionActor.run {
                    for observation in observations {
                        if case .unique = AgentSessionRuntimeStore.shared.resolveWriter(
                            sessionID: observation.sessionID, expectedWorkspaceID: fixture.workspaceID
                        ) { XCTFail("Session \(observation.sessionID) outlived its windows") }
                    }
                }
            } catch {
                await recorder.releaseAll()
                tasks.forEach { $0.cancel() }
                for task in tasks {
                    _ = await task.result
                }
                throw error
            }
        }

        func testStressHarnessWritesOnlyToItsOwnTabsAndNeedsANamedWorkspaceForSeveral() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let window = fixture.window
            let vm = window.agentModeViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let userTabID = try XCTUnwrap(workspace.activeComposeTabID)
            await vm.testPrepareStressSession(tabID: userTabID)
            await vm.w25_testAppendMockTranscriptMessage(tabID: userTabID, role: .user, text: "written by the user")
            let userSession = try XCTUnwrap(vm.sessions[userTabID])
            let userItems = await AgentSessionActor.run { userSession.items.map(\.id) }
            XCTAssertFalse(userItems.isEmpty)
            func makeHarness(workspaceName: String?) -> AgentChatStressHarness {
                var environment = [
                    "RP_AGENT_STRESS_SESSION_COUNT": "3",
                    "RP_AGENT_STRESS_WARMUP_TURNS": "1",
                    "RP_AGENT_STRESS_AUTO_START": "0"
                ]
                environment["RP_AGENT_STRESS_WORKSPACE_NAME"] = workspaceName
                return AgentChatStressHarness(
                    configuration: .init(environment: environment),
                    agentModeViewModel: vm,
                    promptManager: window.promptManager,
                    workspaceManager: window.workspaceManager,
                    windowID: window.windowID
                )
            }

            for name in [nil, "some other workspace"] {
                let refused = makeHarness(workspaceName: name)
                refused.start(currentTabID: userTabID)
                guard case .failed = refused.status else { return XCTFail("Expected a refusal, got \(refused.status)") }
                XCTAssertTrue(refused.targetTabIDs.isEmpty)
            }

            let harness = makeHarness(workspaceName: workspace.name)
            harness.start(currentTabID: userTabID)
            // One warmup batch each, so a second batch proves every tab has its own running loop.
            try await waitUntil("three independent streams", timeout: .seconds(60)) {
                harness.scenarioCursors.count == 3 && harness.scenarioCursors.values.allSatisfy { $0 >= 2 }
            }
            harness.pause()
            XCTAssertEqual(Set(harness.targetTabIDs).count, 3)
            XCTAssertFalse(harness.targetTabIDs.contains(userTabID))
            for tabID in harness.targetTabIDs {
                let targetSession = try XCTUnwrap(vm.sessions[tabID])
                let targetItemsEmpty = await AgentSessionActor.run { targetSession.items.isEmpty }
                XCTAssertFalse(targetItemsEmpty)
            }

            harness.reset(currentTabID: userTabID)
            try await waitUntil("harness tabs to be wiped") {
                let targetSessions = harness.targetTabIDs.map { vm.sessions[$0] }
                return await AgentSessionActor.run {
                    targetSessions.allSatisfy { $0?.items.isEmpty == true }
                }
            }
            let currentUserSession = vm.sessions[userTabID]
            let finalUserItems = await AgentSessionActor.run { currentUserSession?.items.map(\.id) }
            XCTAssertEqual(finalUserItems, userItems)
        }

        private enum MainThreadLoadMode: String, CaseIterable {
            case normal
            /// The same windows and streamed work, with nothing in the windows to update or draw. The windows
            /// stay attached, because without one the app does every refresh at once instead of holding it back.
            case withoutDrawing
            /// The same windows on screen, with nothing streaming.
            case withoutEvents
        }

        private struct LoadWindow {
            let state: WindowState
            let tabID: UUID
            let tools: AgentChatStressHarness
            let answers: AgentChatStressHarness
        }

        /// What one run of the load collects besides the main-thread numbers.
        private final class LoadTimings: @unchecked Sendable {
            private let lock = NSLock()
            private var _isReplaying = true
            private var _saveStartedAt: [UUID: UInt64] = [:]
            private var _saveMS: [Double] = []
            private var _typingMS: [Double] = []
            private var _switchMS: [Double] = []

            var isReplaying: Bool {
                get { lock.withLock { _isReplaying } }
                set { lock.withLock { _isReplaying = newValue } }
            }

            var saveMS: [Double] {
                lock.withLock { _saveMS }
            }

            var typingMS: [Double] {
                lock.withLock { _typingMS }
            }

            var switchMS: [Double] {
                lock.withLock { _switchMS }
            }

            func reset() {
                lock.withLock {
                    _isReplaying = true
                    _saveStartedAt.removeAll()
                    _saveMS.removeAll()
                    _typingMS.removeAll()
                    _switchMS.removeAll()
                }
            }

            func recordSaveStart(sessionID: UUID, at timestamp: UInt64 = LoadTimings.now()) {
                lock.withLock { _saveStartedAt[sessionID] = timestamp }
            }

            func recordSaveFinish(sessionID: UUID) {
                lock.withLock {
                    if let start = _saveStartedAt.removeValue(forKey: sessionID) {
                        _saveMS.append(LoadTimings.milliseconds(since: start))
                    }
                }
            }

            func recordTypingMS(_ value: Double) {
                lock.withLock { _typingMS.append(value) }
            }

            func recordSwitchMS(_ value: Double) {
                lock.withLock { _switchMS.append(value) }
            }

            static func now() -> UInt64 {
                clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            }

            static func milliseconds(since start: UInt64, until end: UInt64 = LoadTimings.now()) -> Double {
                Double(end - start) / 1_000_000
            }
        }

        /// Opt-in measurement, not a pass/fail gate. It shows three windows on screen for several minutes.
        /// `RPCE_RUN_SCALE_TESTS=1 ./conductor test --scratch main-thread-load --swiftc-flag=-O --swiftc-flag=-DMINIBRAIN_AGENT --timeout 7200 --filter ConcurrentSameWorkspaceAgentRunAdmissionTests/testMeasuresMainThreadLoadWithAndWithoutDrawing`
        ///
        /// 50 windows, 38 streaming, 4,000 saved chats and 10 Git worktrees. Prints a `MAIN_THREAD_RUN`
        /// line per run, then medians and ranges, then the path of a `sample` report of one more normal run,
        /// which separates transcript refresh, saving and drawing. Chat links and provider event decoding
        /// are not included.
        func testMeasuresMainThreadLoadWithAndWithoutDrawing() async throws {
            let windows = try await openMainThreadLoad()
            let modes = MainThreadLoadMode.allCases
            var runs: [MainThreadLoadMode: [[String: Double]]] = [:]
            _ = try await measureMainThreadLoad(.normal, windows: windows) // Discarded: pays first-use costs.
            for round in 0 ..< 5 {
                // Rotated, so drift in machine load or memory does not always reach the same mode.
                for offset in modes.indices {
                    let mode = modes[(round + offset) % modes.count]
                    let run = try await measureMainThreadLoad(mode, windows: windows)
                    runs[mode, default: []].append(run)
                    let values = run.sorted { $0.key < $1.key }.map { String(format: "%@=%.1f", $0.key, $0.value) }
                    print("MAIN_THREAD_RUN mode=\(mode.rawValue) round=\(round + 1) \(values.joined(separator: " "))")
                    fflush(stdout)
                }
            }
            for mode in modes {
                let measured = try XCTUnwrap(runs[mode])
                for metric in try XCTUnwrap(measured.first).keys.sorted() {
                    let values = measured.compactMap { $0[metric] }.sorted()
                    let range = String(format: "median=%.1f min=%.1f max=%.1f", values[values.count / 2], values[0], values[values.count - 1])
                    print("MAIN_THREAD_SUMMARY mode=\(mode.rawValue) \(metric) \(range)")
                }
            }
            // Not counted above, because sampling slows the process.
            let report = Self.buildFolder.appendingPathComponent("main-thread-load-sample.txt")
            _ = try await measureMainThreadLoad(.normal, windows: windows, sampleReport: report)
            print("MAIN_THREAD_SAMPLE \(report.path)")
        }

        /// Opt-in release check. Replays the same load and prints a `RELEASE_LIMIT` line per limit. A missed limit
        /// fails the test. If other processes keep the Mac busy, nothing is judged and the test is skipped.
        /// `RPCE_RUN_SCALE_TESTS=1 ./conductor test --scratch main-thread-load --swiftc-flag=-O --swiftc-flag=-DMINIBRAIN_AGENT --timeout 7200 --full-log --filter ConcurrentSameWorkspaceAgentRunAdmissionTests/testReportsReleaseLimitsUnderLoad`
        func testReportsReleaseLimitsUnderLoad() async throws {
            let windows = try await openMainThreadLoad()
            _ = try await measureMainThreadLoad(.normal, windows: windows) // Discarded: pays first-use costs.
            var rounds: [[String: Double]] = []
            var saveMS: [Double] = []
            var typingMS: [Double] = []
            var switchMS: [Double] = []
            for attempt in 1 ... 10 where rounds.count < 5 {
                let run = try await measureMainThreadLoad(.normal, windows: windows)
                let runSaveMS = loadTimings.saveMS
                // Typing and switching get their own run, because a switch may take longer than a stall may.
                let usedRun = try await measureMainThreadLoad(.normal, windows: windows, usesFirstWindow: true)
                let isQuiet = Self.wasMacQuiet(during: run) && Self.wasMacQuiet(during: usedRun)
                print("RELEASE_ROUND \(attempt) counted=\(isQuiet) other_cores=\(run["other_cores"] ?? 0),\(usedRun["other_cores"] ?? 0) longest_ms=\(run["longest_ms"] ?? 0)")
                fflush(stdout)
                guard isQuiet else { continue }
                rounds.append(run)
                saveMS += runSaveMS
                typingMS += loadTimings.typingMS
                switchMS += loadTimings.switchMS
            }
            guard rounds.count == 5 else {
                print("RELEASE_LIMIT NOT JUDGED all limits: the Mac was busy, only \(rounds.count) of 5 rounds count")
                throw XCTSkip("The Mac was too busy to judge the release limits")
            }

            func report(_ passed: Bool?, _ limit: String, _ measured: String) {
                let result = passed.map { $0 ? "PASS" : "FAIL" } ?? "NOT JUDGED"
                print("RELEASE_LIMIT \(result) \(limit): \(measured)")
                if passed == false { XCTFail("\(limit): \(measured)") }
            }
            func percentile(_ values: [Double], _ p: Double) -> Double {
                AgentM10DResponsivenessDiagnosticsTests.percentile(values, p)
            }
            func text(_ value: Double) -> String {
                String(format: "%.1f", value)
            }
            XCTAssertGreaterThanOrEqual(typingMS.count, 100)
            XCTAssertGreaterThanOrEqual(switchMS.count, 20)
            let refreshMS = 1000 / Double(NSScreen.screens.first?.maximumFramesPerSecond ?? 60)
            let typing95 = percentile(typingMS, 0.95)
            let typing99 = percentile(typingMS, 0.99)
            let switch95 = percentile(switchMS, 0.95)
            let stalls = rounds.reduce(0) { $0 + ($1["stalls_50ms"] ?? 0) }
            let longest = rounds.compactMap { $0["longest_ms"] }.max() ?? 0
            let turnsPerSecond = percentile(rounds.compactMap { $0["replay_ms"].map { 380_000 / $0 } }, 0.5)
            let cpu = percentile(rounds.compactMap { $0["process_cpu_ms"] }, 0.5)
            report(typing95 <= refreshMS, "typing drawn within one display refresh, p95", "\(text(typing95)) of \(text(refreshMS)) ms, \(typingMS.count) keys")
            report(typing99 <= 2 * refreshMS, "typing drawn within two display refreshes, p99", "\(text(typing99)) of \(text(2 * refreshMS)) ms")
            report(switch95 <= 100, "chat switch within 100 ms, p95", "\(text(switch95)) ms, \(switchMS.count) switches")
            report(stalls == 0, "no stall of 50 ms or more", "\(Int(stalls)) stalls, longest \(text(longest)) ms")
            report(nil, "save time within 10% of baseline", "median \(text(percentile(saveMS, 0.5))) ms, p95 \(text(percentile(saveMS, 0.95))) ms, no baseline yet")
            report(nil, "throughput within 10% of baseline", "\(text(turnsPerSecond)) chat turns a second with starts spread over 5 seconds, no baseline yet")
            report(nil, "total CPU 25% below build 71", "\(text(cpu)) ms a run, needs the installed app")
            report(nil, "memory growth under 200 MB from minute 30 to 90", "needs the installed app")
            report(nil, "memory under 4 GB after an hour", "\(Int(rounds[4]["footprint_mb"] ?? 0)) MB now, needs the installed app")
        }

        private static var buildFolder: URL {
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build")
        }

        /// Another process can delay the main thread as much as slow code can. The window server draws for this
        /// test too, so a quarter of the processors is allowed.
        private static func wasMacQuiet(during run: [String: Double]) -> Bool {
            let isCool = (run["thermal_state"] ?? 0) < Double(ProcessInfo.ThermalState.serious.rawValue)
            return isCool && run["low_power"] == 0
                && (run["other_cores"] ?? .infinity) <= Double(ProcessInfo.processInfo.activeProcessorCount) / 4
        }

        /// Processor time used by the whole Mac since it started, in ticks. Wraps around.
        private static func machineBusyTicks() throws -> UInt32 {
            var info = host_cpu_load_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { throw AdmissionTestError.fixtureSetup("the Mac's processor use is unavailable") }
            return info.cpu_ticks.0 &+ info.cpu_ticks.1 &+ info.cpu_ticks.3 // User, system and nice; 2 is idle.
        }

        private func openMainThreadLoad() async throws -> [LoadWindow] {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["RPCE_RUN_SCALE_TESTS"] == "1", "Opt-in measurement")
            let app = NSApplication.shared
            let previousPolicy = app.activationPolicy()
            app.setActivationPolicy(.accessory) // Shows windows without taking focus.
            // In the build folder, because Git worktrees do not belong in a temporary folder.
            let git = try ReviewGitRepositoryFixture(name: "MainThreadLoad", parentDirectory: Self.buildFolder)
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
                git.cleanup()
                app.setActivationPolicy(previousPolicy)
            }
            let setupLimit = limitMainThreadLoadStep(seconds: 600)
            let windows = try await openLoadWindows(fixture: fixture, git: git)
            setupLimit.cancel()
            print("MAIN_THREAD_READY pid=\(getpid())")
            print("MAIN_THREAD_LOAD chat starts are spread over 5 seconds; do not compare with runs where all chats started together")
            return windows
        }

        /// Runs off the main thread, so it also ends a step that has blocked the main thread.
        private func limitMainThreadLoadStep(seconds: Int) -> DispatchWorkItem {
            let limit = DispatchWorkItem { @Sendable in fatalError("A main-thread measurement step exceeded \(seconds) seconds") }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds), execute: limit)
            return limit
        }

        /// Opens the windows of `FullSizeProfile`, with "Saved chat 40" open too, long and idle, to switch to. The workspaces that have a window of their own show a Git worktree.
        private func openLoadWindows(
            fixture: DurableAgentAdmissionFixture,
            git: ReviewGitRepositoryFixture
        ) async throws -> [LoadWindow] {
            let repository = try git.makeRepository(named: "repository", files: ["README.md": "fixture\n"])
            let longItems = AgentTranscriptProjectionTimingDiagnostics.makeDeterministicFixture(turnCount: 100)
            let placements = try await FullSizeProfile.write(
                to: DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: fixture.window.windowID),
                chats: .shared,
                root: { index in
                    guard index > 0 else { return repository.path }
                    let worktree = git.sandbox.appendingPathComponent("worktree-\(index)")
                    try git.runGit(["worktree", "add", "--detach", worktree.path, "HEAD"], at: repository)
                    return worktree.path
                },
                fileURL: { fixture.window.workspaceManager.workspaceFileURL(for: $0) },
                idleTranscript: AgentTranscriptIO.buildTranscript(
                    from: longItems.items, terminalState: .completed, nextSequenceIndex: longItems.nextSequenceIndex, compact: true
                )
            )

            var windows: [LoadWindow] = []
            for (workspaceID, tabID) in placements.map({ ($0.workspace.id, $0.tabID) }) {
                // Discovery stays off, so no provider is started.
                let state = try await fixture.makePeerWindow(showing: workspaceID, discoversProviderModels: false)
                await state.promptManager.switchComposeTab(tabID)
                XCTAssertEqual(state.promptManager.activeComposeTabID, tabID)
                let agentModeVM = state.agentModeViewModel
                let timings = loadTimings
                await AgentSessionActor.run {
                    let persistence = agentModeVM.test_persistence
                    XCTAssertNotNil(persistence.composition?.canonicalStorage, "Saves must read the workspace as the app does")
                    // A save is timed from its first admission check until its file is written. The app's own delay
                    // is no starting point, because a chat that never pauses saves without it. Later checks of the
                    // same save, and attempts during it, find it in flight.
                    let admission = persistence.composition?.saveAdmission
                    persistence.composition?.saveAdmission = { [weak persistence] session in
                        if let id = session.activeAgentSessionID, persistence?.queue.inFlightSessionIDs.contains(id) == false {
                            timings.recordSaveStart(sessionID: id)
                        }
                        return admission?(session)
                    }
                    let save = persistence.saver
                    persistence.saver = { session, workspace, itemCount in
                        let url = try await save(session, workspace, itemCount)
                        timings.recordSaveFinish(sessionID: session.id)
                        return url
                    }
                }
                func makeHarness(_ scenario: AgentChatStressLaunchConfiguration.Scenario) -> AgentChatStressHarness {
                    AgentChatStressHarness(
                        configuration: .init(environment: [
                            "RP_AGENT_STRESS_SCENARIO": scenario.rawValue,
                            "RP_AGENT_STRESS_REFRESH_POLICY": "deferred" // The app's own refresh coalescing.
                        ]),
                        agentModeViewModel: state.agentModeViewModel,
                        promptManager: state.promptManager,
                        workspaceManager: state.workspaceManager,
                        windowID: state.windowID
                    )
                }
                windows.append(LoadWindow(
                    state: state, tabID: tabID, tools: makeHarness(.mixedToolLoop), answers: makeHarness(.assistantMarkdownChurn)
                ))
            }
            return windows
        }

        /// Hosts the app's window content and toolbar. Three windows stay on screen; the rest are hidden after their first layout.
        private func showLoadWindows(
            _ windows: [LoadWindow],
            drawsContent: Bool
        ) -> [(window: NSWindow, host: MainWindowSceneHost)] {
            windows.enumerated().map { index, load in
                let host = MainWindowSceneHost(state: load.state)
                let size = NSSize(width: 1460, height: 830)
                let window = NSWindow(
                    contentRect: NSRect(origin: NSPoint(x: 60 + index * 60, y: 60 + index * 60), size: size),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.isRestorable = false
                window.tabbingMode = .disallowed
                host.attachWindow(window)
                if drawsContent {
                    window.contentView = NSHostingView(rootView: WindowActivationBenchmarkTests.Root(host: host, state: load.state))
                }
                window.setContentSize(size)
                let staysOnScreen = index < 3
                window.alphaValue = staysOnScreen ? 1 : 0
                window.level = .floating // Keeps other apps from covering it, which would pause its drawing.
                window.orderFrontRegardless()
                window.contentView?.layoutSubtreeIfNeeded()
                if !staysOnScreen { window.orderOut(nil) }
                return (window, host)
            }
        }

        /// The first `savingChats` chats each pause once, at staggered turns, for longer than the app's one-second save delay.
        /// Every chat also saves after five seconds without a pause, and once more when it ends. The chats start one after
        /// another over five seconds, as chats in use do, so that these saves do not all fall together.
        /// Change `savingChats` if saving takes a clearly different share of the main thread than in recordings of the app.
        private func replayLoad(_ windows: some Sequence<LoadWindow>, isWarmup: Bool, savingChats: Int = 19) async {
            await withTaskGroup(of: Void.self) { group in
                for (index, load) in windows.enumerated() {
                    group.addTask { @MainActor in
                        if !isWarmup { try? await Task.sleep(for: .milliseconds(index * 5000 / 38)) }
                        for turn in 0 ..< 10 {
                            await load.tools.appendNextBatch(on: load.tabID, isWarmup: isWarmup)
                            await load.answers.appendNextBatch(on: load.tabID, isWarmup: isWarmup)
                            if !isWarmup, index < savingChats, turn == index % 10 {
                                let agentModeVM = load.state.agentModeViewModel
                                await AgentSessionActor.run {
                                    agentModeVM.test_persistence.scheduleSave(for: load.tabID)
                                }
                                try? await Task.sleep(for: .milliseconds(1500))
                            }
                        }
                    }
                }
            }
        }

        /// Types in the first window, and switches it between its streaming chat and a long idle one, until the load ends.
        private func useFirstWindow(_ load: LoadWindow, window: NSWindow) async throws {
            let state = load.state
            let idleTabID = try XCTUnwrap(state.workspaceManager.activeWorkspace?.composeTabs.first { $0.name == "Saved chat 40" }?.id)
            var showsIdleChat = false
            var step = 0
            while loadTimings.isReplaying || showsIdleChat {
                step += 1
                let composer = try XCTUnwrap(AgentM10DResponsivenessDiagnosticsTests.findComposerTextView(in: window.contentView))
                // Read off the main thread, so that waiting for the main thread counts.
                let arrivedAt = try await Task.detached {
                    try await Task.sleep(for: .milliseconds(60))
                    return LoadTimings.now()
                }.value
                if step.isMultiple(of: 20) || !loadTimings.isReplaying {
                    showsIdleChat.toggle()
                    let target = showsIdleChat ? idleTabID : load.tabID
                    let change = Task { await state.promptManager.switchComposeTab(target, focusIntent: .preservesLiveText) }
                    let drawnAt = await nextScreenPass {
                        let shown = state.agentModeViewModel.activeTranscriptPresentation
                        return shown.tabID == target && !shown.visibleRows.isEmpty
                    }
                    await change.value
                    XCTAssertEqual(state.agentModeViewModel.activeTranscriptPresentation.tabID, target, "The chat did not switch")
                    loadTimings.recordSwitchMS(LoadTimings.milliseconds(since: arrivedAt, until: drawnAt))
                } else {
                    // Starts the message again at 200 characters, so that every round types in the same length.
                    let length = composer.string.utf16.count
                    let kept = length < 200 ? length : 0
                    composer.insertText("a", replacementRange: NSRange(location: kept, length: length - kept))
                    XCTAssertEqual(composer.string.utf16.count, kept + 1, "The composer refused a key")
                    XCTAssertTrue(composer.window === window, "The composer left the window")
                    let drawnAt = await nextScreenPass { !composer.needsDisplay }
                    loadTimings.recordTypingMS(LoadTimings.milliseconds(since: arrivedAt, until: drawnAt))
                }
            }
        }

        /// The end of the first main run-loop pass that leaves `isReady` true. Core Animation has then sent the
        /// pass's drawing to the window server; the wait for the display itself is not included. Gives up after a minute.
        private func nextScreenPass(_ isReady: @escaping @MainActor () -> Bool) async -> UInt64 {
            let startedAt = LoadTimings.now()
            while true {
                let passEndedAt: UInt64 = await withCheckedContinuation { continuation in
                    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, .max) { observer, _ in
                        CFRunLoopObserverInvalidate(observer)
                        continuation.resume(returning: LoadTimings.now())
                    }
                    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                }
                if isReady() || LoadTimings.milliseconds(since: startedAt, until: passEndedAt) > 60000 {
                    return passEndedAt
                }
            }
        }

        /// Every streaming chat starts with 100 earlier turns and 400 tool results, then gets the same ten turns,
        /// each with one tool batch and one streamed answer.
        private func measureMainThreadLoad(
            _ mode: MainThreadLoadMode,
            windows: [LoadWindow],
            sampleReport: URL? = nil,
            usesFirstWindow: Bool = false
        ) async throws -> [String: Double] {
            let limit = limitMainThreadLoadStep(seconds: 300)
            defer { limit.cancel() }
            let drawsContent = mode != .withoutDrawing
            let shown = showLoadWindows(windows, drawsContent: drawsContent)
            defer {
                for (window, host) in shown {
                    host.attachWindow(nil)
                    window.contentView = nil
                    window.toolbar = nil
                    window.orderOut(nil)
                }
            }
            let streaming = windows.prefix(38)
            for load in windows {
                // Without content no view turns chat mode on, and removed content turns it off.
                load.state.agentModeViewModel.setAgentModeActive(true)
            }
            for load in streaming {
                load.tools.scenarioCursors = [:]
                load.answers.scenarioCursors = [:]
                let viewModel = load.state.agentModeViewModel
                await viewModel.testResetStressTranscript(tabID: load.tabID)
                let session = try XCTUnwrap(viewModel.sessions[load.tabID], "The window does not own its chat")
                let history = AgentTranscriptProjectionTimingDiagnostics.makeFixture(turnCount: 100)
                await AgentSessionActor.run {
                    session.setItemsSilently(history.items, reason: .stressHarnessReset)
                    session.nextSequenceIndex = history.nextSequenceIndex
                }
                await viewModel.testPrepareStressSession(tabID: load.tabID)
            }
            await replayLoad(streaming, isWarmup: true)
            try await Task.sleep(for: .seconds(2)) // Leaves setup work out of the recording.
            for (index, entry) in shown.enumerated() {
                XCTAssertEqual(entry.window.occlusionState.contains(.visible), index < 3, "Window \(index) visibility")
                let updates = windows[index].state.agentModeViewModel.ui.screenUpdates
                XCTAssertTrue(updates.hasWindow, "Window \(index) is not attached")
                XCTAssertEqual(updates.isWindowHidden, index >= 3, "Window \(index) holds back its updates")
                guard drawsContent else { continue }
                // Without these checks an onboarding screen or a covered window could pass for real drawing.
                XCTAssertNotNil(AgentM10DResponsivenessDiagnosticsTests.findComposerTextView(in: entry.window.contentView), "Window \(index) shows no composer")
                XCTAssertFalse(entry.window.toolbar?.items.isEmpty ?? true, "Window \(index) has no toolbar items")
            }

            let sampler = Process()
            if let sampleReport {
                sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                sampler.arguments = [String(getpid()), "13", "10", "-file", sampleReport.path]
                try sampler.run()
            }
            loadTimings.reset()
            let recorder = MainRunLoopBusyRecorder()
            let mainStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let processStart = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let machineStart = try Self.machineBusyTicks()
            let startedAt = LoadTimings.now()
            recorder.start()
            let user = usesFirstWindow ? Task { try await useFirstWindow(windows[0], window: shown[0].window) } : nil
            if mode == .withoutEvents {
                try await Task.sleep(for: .seconds(15)) // About as long as a replay.
            } else {
                await replayLoad(streaming, isWarmup: false)
            }
            let replayMS = LoadTimings.milliseconds(since: startedAt)
            loadTimings.isReplaying = false
            try await user?.value
            try await Task.sleep(for: .seconds(2)) // Includes refreshes and saves the last turn left pending.
            recorder.stop()
            let mainEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let processEnd = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let machineSeconds = try Double(Self.machineBusyTicks() &- machineStart) / Double(sysconf(_SC_CLK_TCK))
            let processMS = Double(processEnd - processStart) / 1_000_000
            if mode != .withoutEvents {
                // A busy Mac needs longer, which is not a failure.
                try await waitUntil("each saving chat to save", timeout: .seconds(60)) { self.loadTimings.saveMS.count >= 19 }
            }

            let expectedTurns = mode == .withoutEvents ? 10 : 20
            XCTAssertTrue(streaming.allSatisfy { $0.answers.scenarioCursors[$0.tabID] == expectedTurns })
            if sampleReport != nil {
                try await waitUntil("the sample report", timeout: .seconds(120)) { !sampler.isRunning }
                XCTAssertEqual(sampler.terminationStatus, 0)
            }
            let recorded = recorder.snapshot()
            var run: [String: Double] = [
                "main_cpu_ms": Double(mainEnd - mainStart) / 1_000_000,
                "process_cpu_ms": processMS,
                "replay_ms": replayMS,
                "other_cores": max(0, machineSeconds * 1000 - processMS) / LoadTimings.milliseconds(since: startedAt),
                "footprint_mb": Double(AgentM10DResponsivenessDiagnosticsTests.currentProcessFootprintBytes()) / 1_048_576,
                "saves": Double(loadTimings.saveMS.count),
                "thermal_state": Double(ProcessInfo.processInfo.thermalState.rawValue),
                "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0
            ]
            for key in ["observed_ms", "busy_ms", "longest_ms", "stalls_16_7ms", "stalls_50ms", "stalls_100ms"] {
                run[key] = try XCTUnwrap(recorded[key] as? NSNumber).doubleValue
            }
            return run
        }

        func testTwoWindowsReadRootsForSharedAgentTabAndRejectStaleWorkspace() async throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            let first = base.appendingPathComponent("first")
            let second = base.appendingPathComponent("second")
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            let fixture = try await DurableAgentAdmissionFixture.make(repoPaths: [first.path])
            trackCleanup {
                await fixture.cleanup()
                try? FileManager.default.removeItem(at: base)
            }
            let replica = fixture.window
            let shared = try await presentSharedAgentTab(in: fixture)

            func roots(in window: WindowState, workspaceID: UUID, tabID: UUID) async throws -> ToolResultDTOs.FileTreeDTO {
                let server = window.mcpServer
                let name = MCPWindowToolName.getFileTree
                let tool = try XCTUnwrap(server.makeToolCatalog(route: server.routeResources).materializeTools().first { $0.name == name })
                let metadata = MCPRequestMetadata(
                    connectionID: UUID(),
                    clientName: nil,
                    windowID: window.windowID,
                    tabContextHint: .init(tabID: tabID, workspaceID: workspaceID, windowID: window.windowID)
                )
                let result = try await MCPInvocationContextBridge.withInvocation(.trustedLocal(toolName: name, metadata: metadata)) {
                    try await tool(["type": .string("roots")])
                }
                return try XCTUnwrap(result.decode(ToolResultDTOs.FileTreeDTO.self))
            }

            for window in [shared.writer, replica] {
                let reply = try await roots(in: window, workspaceID: fixture.workspaceID, tabID: shared.tab)
                XCTAssertEqual(reply.tree, first.path)
                XCTAssertEqual(reply.rootsCount, 1)
                XCTAssertNil(reply.errorCode)
            }
            let replicaBatchBindings = replica.agentModeViewModel.worktreeBindingStates(forAgentSessionIDs: [shared.session])
            XCTAssertEqual(replicaBatchBindings[shared.session], .hydrated([]))
            let replicaResolvedBindings = await replica.agentModeViewModel.resolveWorktreeBindingStateEnsuringOwnership(
                sessionID: shared.session,
                tabID: shared.tab
            )
            XCTAssertEqual(replicaResolvedBindings, .hydrated([]))
            let wrongTab = await replica.agentModeViewModel.resolveWorktreeBindingStateEnsuringOwnership(
                sessionID: shared.session, tabID: UUID()
            )
            XCTAssertEqual(wrongTab, .unavailable)
            XCTAssertEqual(replica.agentModeViewModel.mcpWorktreeBindingState(sessionID: shared.session, tabID: nil), .unavailable)
            XCTAssertNil(replica.agentModeViewModel.sessions[shared.tab])

            let tab = ComposeTabState(name: "Other context")
            let other = WorkspaceModel(name: "Other workspace", repoPaths: [second.path], composeTabs: [tab], activeComposeTabID: tab.id)
            let manager = replica.workspaceManager
            let created = try await DomainWorkspaceAuthorityClient(store: fixture.runtime.workspaceStore, windowID: replica.windowID)
                .create(other, fileURL: manager.workspaceFileURL(for: other))
            XCTAssertEqual(created.disposition, .applied)
            try await awaitDurableAdmissionCatalog(window: replica, runtime: fixture.runtime, workspaceID: other.id)
            let switched = await manager.switchWorkspace(to: other, saveState: false)
            XCTAssertTrue(switched.didSwitch)

            let staleBindings = replica.agentModeViewModel.worktreeBindingStates(forAgentSessionIDs: [shared.session])
            XCTAssertEqual(staleBindings[shared.session], .unavailable)
            let stale = try await roots(in: replica, workspaceID: fixture.workspaceID, tabID: shared.tab)
            XCTAssertNotNil(stale.errorCode, stale.tree)
            XCTAssertEqual(stale.rootsCount, 0)
            let moved = try await roots(in: replica, workspaceID: other.id, tabID: tab.id)
            XCTAssertEqual(moved.tree, second.path)
            let original = try await roots(in: shared.writer, workspaceID: fixture.workspaceID, tabID: shared.tab)
            XCTAssertEqual(original.tree, first.path)
        }

        func testRemoteFollowUpUsesLiveOwnerWithEarlierWorkspaceReplica() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup { await fixture.cleanup() }
            let replica = fixture.window
            let shared = try await presentSharedAgentTab(in: fixture)
            let replicaAgentMode = replica.agentModeViewModel
            let liveAgentMode = shared.writer.agentModeViewModel
            let session = try XCTUnwrap(liveAgentMode.sessions[shared.tab])
            let readableSession = try await replicaAgentMode.mcpResolveSessionID(
                reference: shared.session.uuidString,
                workspace: shared.workspace
            )
            XCTAssertEqual(readableSession, shared.session)

            var resolvedOnLiveOwner = false
            liveAgentMode.test_setAfterExplicitTabSessionReady { resolvedOnLiveOwner = true }
            defer { liveAgentMode.test_setAfterExplicitTabSessionReady(nil) }
            let itemCount = await AgentSessionActor.run { session.items.count }
            let authorizationFailure = "Pairing revoked before dispatch"
            let service = WindowRemoteAgentControlService(windowStatesManager: WindowStatesManager.shared)
            do {
                _ = try await service.execute(.init(
                    operation: .followUp,
                    workspaceID: fixture.workspaceID.uuidString,
                    sessionID: shared.session,
                    message: "Continue the existing chat"
                ), authorizeDispatch: {
                    if resolvedOnLiveOwner {
                        throw RemoteAgentControlServiceError.commandRejected(authorizationFailure)
                    }
                })
                XCTFail("The command must revalidate pairing after it resolves the live owner.")
            } catch let RemoteAgentControlServiceError.commandRejected(message) {
                XCTAssertEqual(message, authorizationFailure)
            }

            XCTAssertTrue(resolvedOnLiveOwner)
            let finalItemCount = await AgentSessionActor.run { session.items.count }
            XCTAssertEqual(finalItemCount, itemCount)
            XCTAssertNil(replicaAgentMode.sessions[shared.tab])
        }

        func testSecondWindowCannotStartPublishedProvisionalSessionBeforeAcceptance() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let peer = try await fixture.makePeerWindow()
            let providerGate = AdmissionHandoffGate()
            let firstRecorder = AdmissionProviderRecorder(expectedCount: 1, blockProviders: false)
            var provisionalPair: AdmissionIdentityPair?
            let firstService = makeAgentRunStartService(
                window: fixture.window,
                recorder: firstRecorder,
                validateBeforeProviderDispatch: { pair in
                    provisionalPair = pair
                    await providerGate.enterAndWait()
                }
            )
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("publish provisional cross-window target"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            await providerGate.waitUntilEntered()
            let pair = try XCTUnwrap(provisionalPair)

            let publishedSnapshotValue = await fixture.runtime.workspaceStore
                .canonicalWorkspaceSnapshot(fixture.workspaceID)
            let publishedSnapshot = try XCTUnwrap(publishedSnapshotValue)
            let publishedWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: publishedSnapshot.document.documentBytes
            )
            XCTAssertTrue(publishedWorkspace.composeTabs.containsIdentity(pair))
            let peerIndex = try XCTUnwrap(peer.workspaceManager.workspaces.firstIndex {
                $0.id == fixture.workspaceID
            })
            peer.workspaceManager.workspaces[peerIndex] = publishedWorkspace
            peer.promptManager.loadComposeTabsFromWorkspace(publishedWorkspace)
            let peerSessionBeforeResolution = peer.agentModeViewModel.sessions[pair.tabID]

            let peerStoppableBefore = try await peer.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID)
            XCTAssertNil(
                peerStoppableBefore,
                "A peer must not stop a durably published session while its shared reservation is active."
            )

            do {
                _ = try await peer.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: pair.tabID,
                    sessionID: pair.sessionID,
                    createIfNeeded: true,
                    sessionName: nil,
                    expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("A second window must not resolve another window's provisional target.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("still provisional in another window"),
                    "Unexpected provisional-fence error: \(error)"
                )
            }
            let providerCountBeforeAcceptance = await firstRecorder.count()
            XCTAssertEqual(providerCountBeforeAcceptance, 0)

            await providerGate.open()
            _ = try await firstTask.value
            let firstAttemptCounts = await firstRecorder.attemptCounts()
            XCTAssertEqual(firstAttemptCounts[pair], 1)

            // Publication settles the reservation, not the canonical writer's lifetime.
            // A replica must not hydrate another payload owner or return a target for local mutation.
            do {
                _ = try await peer.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                    tabID: pair.tabID, sessionID: pair.sessionID, createIfNeeded: true,
                    sessionName: nil, expectedWorkspaceID: fixture.workspaceID
                )
                XCTFail("A peer must not hydrate a second writer after acceptance.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("owned by another window's runtime"), "\(error)")
            }
            let peerSessionAfter = peer.agentModeViewModel.sessions[pair.tabID]
            XCTAssertTrue(peerSessionAfter === peerSessionBeforeResolution)
            let peerSessionAfterID = await AgentSessionActor.run { peerSessionAfter?.activeAgentSessionID }
            XCTAssertNil(peerSessionAfterID)
            let peerStoppableAfter = try await peer.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID)
            XCTAssertNil(peerStoppableAfter)
            let accepted = try await fixture.window.agentModeViewModel.mcpResolveOrCreateSessionTarget(
                tabID: pair.tabID,
                sessionID: pair.sessionID,
                createIfNeeded: true,
                sessionName: nil,
                expectedWorkspaceID: fixture.workspaceID
            )
            XCTAssertEqual(accepted.tabID, pair.tabID)
            XCTAssertEqual(accepted.sessionID, pair.sessionID)
            XCTAssertNil(accepted.recoveryClaim)
            let maybeStoppable = try await fixture.window.agentModeViewModel.mcpSettledLiveSessionForStop(sessionID: pair.sessionID)
            let stoppable = try XCTUnwrap(maybeStoppable)
            XCTAssertEqual(stoppable.tabID, pair.tabID)
            await AgentSessionActor.run {
                guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                    sessionID: pair.sessionID, expectedWorkspaceID: fixture.workspaceID
                ) else { return XCTFail("The published target must retain one canonical writer.") }
                XCTAssertTrue(writer.session === stoppable)
            }
            let finalAttemptCounts = await firstRecorder.attemptCounts()
            XCTAssertEqual(finalAttemptCounts[pair], 1)
        }

        func testAgentAdmissionsForDistinctDurableWorkspacesOverlap() async throws {
            let fixture = try await DistinctDurableAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let first = fixture.first
            let second = fixture.second
            let initialTabsByWorkspace = try Dictionary(uniqueKeysWithValues: [first, second].map { context in
                try (
                    context.workspaceID,
                    XCTUnwrap(context.window.workspaceManager.activeWorkspace).composeTabs
                )
            })
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let firstGate = AdmissionSaveGate()
            let secondGate = AdmissionSaveGate()
            let providerRecorder = AdmissionProviderRecorder(expectedCount: 2)
            first.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == first.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await firstGate.enterFirstAndWait()
            }
            second.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                guard workspaceID == second.workspaceID,
                      coordinator.activeCount(for: workspaceID) > 0
                else { return }
                await secondGate.enterFirstAndWait()
            }
            defer {
                first.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                second.window.workspaceManager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
            }
            let firstService = makeAgentRunStartService(
                window: first.window,
                recorder: providerRecorder
            )
            let secondService = makeAgentRunStartService(
                window: second.window,
                recorder: providerRecorder
            )
            let firstTask = Task { @MainActor in
                try await firstService.execute(args: [
                    "op": .string("start"),
                    "message": .string("distinct workspace A"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            let secondTask = Task { @MainActor in
                try await secondService.execute(args: [
                    "op": .string("start"),
                    "message": .string("distinct workspace B"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }

            do {
                try await waitUntil("workspace A admission save to block") {
                    await firstGate.hasEntered()
                }
                try await waitUntil("workspace B admission save to overlap workspace A") {
                    await secondGate.hasEntered()
                }
                XCTAssertEqual(
                    coordinator.snapshot(),
                    .init(
                        activeAdmissionCount: baseline.activeAdmissionCount + 2,
                        waiterCount: baseline.waiterCount,
                        trackedWorkspaceCount: baseline.trackedWorkspaceCount + 2,
                        provisionalSessionCount: baseline.provisionalSessionCount + 2,
                        retainedRecoveryCount: baseline.retainedRecoveryCount
                    )
                )

                await firstGate.open()
                await secondGate.open()
                try await waitUntil("both distinct-workspace providers to overlap") {
                    await providerRecorder.count() == 2
                }
                let observations = await providerRecorder.observations()
                XCTAssertEqual(
                    Set(observations.compactMap { $0.lifecycleIdentity?.workspaceID }),
                    Set([first.workspaceID, second.workspaceID])
                )
                let observationsByWorkspace = Dictionary(
                    uniqueKeysWithValues: observations.compactMap { observation in
                        observation.lifecycleIdentity.map { ($0.workspaceID, observation) }
                    }
                )
                for context in [first, second] {
                    let observation = try XCTUnwrap(observationsByWorkspace[context.workspaceID])
                    let pair = AdmissionIdentityPair(
                        tabID: observation.tabID,
                        sessionID: observation.sessionID
                    )
                    let initialTabs = try XCTUnwrap(initialTabsByWorkspace[context.workspaceID])
                    let projected = try XCTUnwrap(context.window.workspaceManager.activeWorkspace)
                    assertExactAdmissionState(
                        in: projected.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    assertExactAdmissionState(
                        in: context.window.promptManager.currentComposeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    let canonicalSnapshot = await context.runtime.workspaceStore
                        .canonicalWorkspaceSnapshot(context.workspaceID)
                    let canonical = try XCTUnwrap(canonicalSnapshot)
                    let canonicalWorkspace = try JSONDecoder().decode(
                        WorkspaceModel.self,
                        from: canonical.document.documentBytes
                    )
                    assertExactAdmissionState(
                        in: canonicalWorkspace.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                    let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                        at: context.workspaceFileURL,
                        scheduleNormalizationWriteback: false
                    )
                    assertExactAdmissionState(
                        in: saved.composeTabs,
                        initialTabs: initialTabs,
                        acceptedPairs: [pair]
                    )
                }

                await providerRecorder.releaseAll()
                let firstValue = try await firstTask.value
                let secondValue = try await secondTask.value
                let responseIDs = Set([firstValue, secondValue].compactMap {
                    $0.objectValue?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:))
                })
                XCTAssertEqual(responseIDs, Set(observations.map(\.sessionID)))
                XCTAssertEqual(coordinator.snapshot(), baseline)

                await fixture.closeWindowsAndRuntime()
                for context in [first, second] {
                    try await fixture.withFreshRuntime(for: context, generation: 2) { restarted in
                        let observation = try XCTUnwrap(observationsByWorkspace[context.workspaceID])
                        let pair = AdmissionIdentityPair(
                            tabID: observation.tabID,
                            sessionID: observation.sessionID
                        )
                        let initialTabs = try XCTUnwrap(initialTabsByWorkspace[context.workspaceID])
                        let restartedSnapshot = await restarted.workspaceStore
                            .canonicalWorkspaceSnapshot(context.workspaceID)
                        let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                        let restartedModel = try JSONDecoder().decode(
                            WorkspaceModel.self,
                            from: restartedWorkspace.document.documentBytes
                        )
                        assertExactAdmissionState(
                            in: restartedModel.composeTabs,
                            initialTabs: initialTabs,
                            acceptedPairs: [pair]
                        )
                    }
                }
            } catch {
                await firstGate.open()
                await secondGate.open()
                await providerRecorder.releaseAll()
                firstTask.cancel()
                secondTask.cancel()
                var taskErrors: [String] = []
                for task in [firstTask, secondTask] {
                    do {
                        _ = try await task.value
                    } catch {
                        taskErrors.append(String(describing: error))
                    }
                }
                throw AdmissionTestError.fixtureSetup(
                    "\(error); taskErrors=\(taskErrors)"
                )
            }
        }

        func testTypedAdmissionRejectionLeavesNoIdentityAcrossRestartAndDispatchesNoProvider() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let initialTabIDs = Set(initialTabs.map(\.id))
            let foregroundDraft = "Keep this foreground draft while the provisional child is rejected"
            let provisionalIdentity = ProvisionalAdmissionIdentityRecorder()
            let beforeSaveToken = fixture.window.workspaceManager.addBeforeSaveListener { workspace in
                guard workspace.id == workspaceID,
                      let tab = workspace.composeTabs.first(where: {
                          !initialTabIDs.contains($0.id) && $0.activeAgentSessionID != nil
                      }), let sessionID = tab.activeAgentSessionID
                else { return }
                if provisionalIdentity.value() == nil {
                    fixture.window.promptManager.promptText = foregroundDraft
                }
                provisionalIdentity.record(.init(tabID: tab.id, sessionID: sessionID))
            }
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let lifecycleEvents = AdmissionLifecycleEventRecorder()
            await AgentSessionActor.run {
                AgentSessionLifecycleAuthority.setEventObserverForTesting { lifecycleEvents.record($0) }
            }
            addTeardownBlock {
                await AgentSessionActor.run {
                    AgentSessionLifecycleAuthority.setEventObserverForTesting(nil)
                }
            }
            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(
                .rejected(
                    reason: "authority_revision_conflict",
                    category: .authorityRevisionConflict
                )
            )
            defer {
                fixture.window.workspaceManager.removeBeforeSaveListener(beforeSaveToken)
                fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
            }
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )

            do {
                _ = try await service.execute(args: [
                    "op": .string("start"),
                    "message": .string("reject this durable admission"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
                XCTFail("A typed authority conflict must reject before provider dispatch.")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("workspace binding was not durably accepted"),
                    error.localizedDescription
                )
            }

            let rejectionEvent = try XCTUnwrap(lifecycleEvents.snapshot().last { event in
                event.caller == .agentRunStart
                    && event.decision == .rejected
                    && event.reason == AgentSessionLifecycleAuthority.RejectionReason
                    .workspacePersistenceRejected.rawValue
            })
            XCTAssertEqual(
                rejectionEvent.workspaceSaveResult,
                WorkspacePersistenceFailureCategory.authorityRevisionConflict.rawValue
            )
            XCTAssertEqual(
                WorkspacePersistenceFailureCategory.classify(reason: rejectionEvent.workspaceSaveResult),
                .authorityRevisionConflict
            )

            let rejectedPair = try XCTUnwrap(provisionalIdentity.value())
            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(projectedWorkspace.composeTabs.containsIdentity(rejectedPair))
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(fixture.window.promptManager.currentComposeTabs.containsIdentity(rejectedPair))
            XCTAssertNil(
                try fixture.window.agentModeViewModel.authoritativeLiveSession(
                    for: rejectedPair.sessionID
                )
            )

            XCTAssertEqual(projectedWorkspace.composeTabs.first?.promptText, foregroundDraft)
            await fixture.window.workspaceManager.debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspaceID)
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            XCTAssertEqual(canonical.health, .writable)
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(canonicalWorkspace.composeTabs.containsIdentity(rejectedPair))
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            XCTAssertFalse(savedWorkspace.composeTabs.containsIdentity(rejectedPair))

            // A rejected attempt may only detach its own rolled-back runtime. Exercise the
            // same early boundary with a retained tab, rotated binding, and replacement owner.
            enum SurvivingOwner: CaseIterable { case stashed, rebound, replacement }
            let manager = fixture.window.workspaceManager
            let prompt = fixture.window.promptManager
            let viewModel = fixture.window.agentModeViewModel
            for survivingOwner in SurvivingOwner.allCases {
                var survivor: AgentTabSession?
                var survivorSessionID: UUID?
                var attempt: AgentProvisionalAdmissionIdentity?
                prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting { identity, receipt in
                    XCTAssertEqual(receipt.outcome.normalizedFailureCategory, .authorityRevisionConflict)
                    guard let runtime = await viewModel.session(for: identity.tabID, createIfNeeded: false),
                          let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }),
                          let tabIndex = manager.workspaces[workspaceIndex].composeTabs.firstIndex(where: {
                              $0.id == identity.tabID
                          })
                    else { return XCTFail("Rejected creation must expose its captured runtime before rollback") }
                    let isCreating = await AgentSessionActor.run { runtime.qualifiedRestorationReadiness.isCreating }
                    XCTAssertTrue(isCreating)
                    attempt = identity
                    let tab = manager.workspaces[workspaceIndex].composeTabs.remove(at: tabIndex)
                    switch survivingOwner {
                    case .stashed:
                        manager.workspaces[workspaceIndex].stashedTabs.append(StashedTab(tab: tab))
                        survivor = runtime
                        survivorSessionID = identity.sessionID
                    case .rebound:
                        let successorID = UUID()
                        _ = await viewModel.test_installPersistentSessionBinding(sessionID: successorID, on: runtime)
                        survivor = runtime
                        survivorSessionID = successorID
                    case .replacement:
                        viewModel.test_removeSession(tabID: identity.tabID)
                        await viewModel.runtimeHost.w25_removeSession(tabID: identity.tabID)
                        let replacement = await viewModel.session(for: identity.tabID)
                        _ = await viewModel.test_installPersistentSessionBinding(sessionID: identity.sessionID, on: replacement)
                        survivor = replacement
                        survivorSessionID = identity.sessionID
                    }
                    prompt.loadComposeTabsFromWorkspace(manager.workspaces[workspaceIndex])
                }
                defer {
                    prompt.setAgentAdmissionPersistenceReceiptHandlerForTesting(nil)
                    if let attempt {
                        viewModel.test_removeSession(tabID: attempt.tabID)
                        if let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceID }) {
                            manager.workspaces[workspaceIndex].stashedTabs.removeAll { $0.tab.id == attempt.tabID }
                            prompt.loadComposeTabsFromWorkspace(manager.workspaces[workspaceIndex])
                        }
                    }
                }
                do {
                    _ = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("reject while preserving \(survivingOwner)"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    XCTFail("Typed rejection must still refuse provider dispatch for \(survivingOwner)")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains("workspace binding was not durably accepted"))
                }
                let retained = try XCTUnwrap(survivor)
                let expectedSurvivorSessionID = survivorSessionID
                let liveRetained = await viewModel.session(for: retained.tabID, createIfNeeded: false)
                XCTAssertTrue(liveRetained === retained)
                await AgentSessionActor.run {
                    XCTAssertEqual(retained.activeAgentSessionID, expectedSurvivorSessionID)
                    XCTAssertNotNil(retained.operationAdmissionFailureMessage)
                }
                let attemptedProviderCount = await providerRecorder.count()
                XCTAssertEqual(attemptedProviderCount, 0)
                if survivingOwner == .stashed {
                    XCTAssertTrue(manager.workspace(withID: workspaceID)?.stashedTabs.contains {
                        $0.tab.id == retained.tabID && $0.tab.activeAgentSessionID == survivorSessionID
                    } == true)
                } else {
                    XCTAssertFalse(manager.workspace(withID: workspaceID)?.composeTabs.contains {
                        $0.id == retained.tabID
                    } == true)
                }
            }

            fixture.window.workspaceManager.removeBeforeSaveListener(beforeSaveToken)
            fixture.window.workspaceManager.setWorkspacePersistenceOutcomeOverrideForTesting(nil)
            await fixture.closeWindowAndRuntime()
            try await fixture.withFreshRuntime(generation: 2) { restarted in
                let restartedSnapshot = await restarted.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                XCTAssertEqual(restartedWorkspace.health, .writable)
                let restartedModel = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: restartedWorkspace.document.documentBytes
                )
                assertExactAdmissionState(
                    in: restartedModel.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: []
                )
                XCTAssertFalse(restartedModel.composeTabs.containsIdentity(rejectedPair))
            }
        }

        func testQueuedAgentRunCancellationMutatesNoDurableStateAndDispatchesNoProvider() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            defer { holder.release() }
            let startTask = Task { @MainActor in
                try await service.execute(args: [
                    "op": .string("start"),
                    "message": .string("cancel while queued"),
                    "detach": .bool(true),
                    "timeout": .int(0)
                ])
            }
            let queuedSessionID: UUID
            do {
                queuedSessionID = try await waitForQueuedStartReservation(in: fixture)
            } catch {
                let queuePhaseError = error
                startTask.cancel()
                holder.release()
                do {
                    _ = try await startTask.value
                } catch {}
                throw queuePhaseError
            }
            startTask.cancel()
            do {
                _ = try await startTask.value
                XCTFail("A queued cancelled start must throw CancellationError.")
            } catch is CancellationError {}
            holder.release()
            try await waitForCancelledStartReservationRelease(workspaceID: workspaceID, sessionID: queuedSessionID)

            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot(), baseline)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            let canonicalSnapshot = await fixture.runtime.workspaceStore.canonicalWorkspaceSnapshot(workspaceID)
            let canonical = try XCTUnwrap(canonicalSnapshot)
            let canonicalWorkspace = try JSONDecoder().decode(
                WorkspaceModel.self,
                from: canonical.document.documentBytes
            )
            assertExactAdmissionState(
                in: canonicalWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            let savedWorkspace = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            assertExactAdmissionState(
                in: savedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )

            await fixture.closeWindowAndRuntime()
            try await fixture.withFreshRuntime(generation: 2) { restarted in
                let restartedSnapshot = await restarted.workspaceStore
                    .canonicalWorkspaceSnapshot(workspaceID)
                let restartedWorkspace = try XCTUnwrap(restartedSnapshot)
                let restartedModel = try JSONDecoder().decode(
                    WorkspaceModel.self,
                    from: restartedWorkspace.document.documentBytes
                )
                assertExactAdmissionState(
                    in: restartedModel.composeTabs,
                    initialTabs: initialTabs,
                    acceptedPairs: []
                )
            }
        }

        func testUnexpectedQueuePhaseFailureCancelsAndJoinsAgentRunStartBeforeRethrowingOriginalError() async throws {
            let fixture = try await DurableAgentAdmissionFixture.make()
            trackCleanup {
                await fixture.cleanup()
            }
            let workspaceID = fixture.workspaceID
            let initialWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            let initialTabs = initialWorkspace.composeTabs
            let providerRecorder = AdmissionProviderRecorder(
                expectedCount: 1,
                blockProviders: false
            )
            let service = makeAgentRunStartService(
                window: fixture.window,
                recorder: providerRecorder
            )
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            let baseline = coordinator.snapshot()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            defer { holder.release() }
            let terminationProbe = AdmissionStartTaskTerminationProbe()
            let startTask = Task { @MainActor in
                do {
                    let value = try await service.execute(args: [
                        "op": .string("start"),
                        "message": .string("unexpected queue-phase failure"),
                        "detach": .bool(true),
                        "timeout": .int(0)
                    ])
                    await terminationProbe.recordTermination()
                    return value
                } catch {
                    await terminationProbe.recordTermination()
                    throw error
                }
            }
            let sentinelID = UUID()
            var queuedSessionID: UUID?

            do {
                do {
                    queuedSessionID = try await waitForQueuedStartReservation(in: fixture)
                    throw AdmissionTestError.queuePhaseSentinel(sentinelID)
                } catch {
                    let queuePhaseError = error
                    startTask.cancel()
                    holder.release()
                    do {
                        _ = try await startTask.value
                    } catch {}
                    throw queuePhaseError
                }
            } catch let AdmissionTestError.queuePhaseSentinel(observedID) {
                XCTAssertEqual(observedID, sentinelID)
            }

            let cancelledSessionID = try XCTUnwrap(queuedSessionID)
            try await waitForCancelledStartReservationRelease(workspaceID: workspaceID, sessionID: cancelledSessionID)

            let terminationCount = await terminationProbe.terminationCount()
            XCTAssertEqual(terminationCount, 1)
            let providerCount = await providerRecorder.count()
            XCTAssertEqual(providerCount, 0)
            XCTAssertEqual(coordinator.snapshot(), baseline)
            let projectedWorkspace = try XCTUnwrap(fixture.window.workspaceManager.activeWorkspace)
            assertExactAdmissionState(
                in: projectedWorkspace.composeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
            assertExactAdmissionState(
                in: fixture.window.promptManager.currentComposeTabs,
                initialTabs: initialTabs,
                acceptedPairs: []
            )
        }

        private func waitForQueuedStartReservation(in fixture: DurableAgentAdmissionFixture) async throws -> UUID {
            let workspaceID = fixture.workspaceID
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            try await waitUntil("agent_run.start to queue behind the workspace holder") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            let reservations = fixture.window.agentModeViewModel.mcpSessionTargetDiscardAuthorityBySessionID
                .filter { $0.value.workspaceID == workspaceID }
            XCTAssertEqual(reservations.count, 1)
            let sessionID = try XCTUnwrap(reservations.keys.first)
            XCTAssertTrue(coordinator.hasActiveProvisionalSession(workspaceID: workspaceID, sessionID: sessionID))
            return sessionID
        }

        private func waitForCancelledStartReservationRelease(workspaceID: UUID, sessionID: UUID) async throws {
            // The cancelled request returns before its startup worker unwinds admission.
            let coordinator = WorkspaceAgentAdmissionCoordinator.shared
            try await waitUntil("the cancelled start releases its provisional session reservation") {
                !coordinator.hasActiveProvisionalSession(workspaceID: workspaceID, sessionID: sessionID)
            }
        }

        func testSameWorkspaceAdmissionsAcquireInFIFOOrderAndTeardownEmpty() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holderID = UUID()
            let queuedIDs = (0 ..< 5).map { _ in UUID() }
            let recorder = AdmissionOrderRecorder()

            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: holderID
            )
            var queuedTasks: [Task<UUID, Error>] = []
            for (index, admissionID) in queuedIDs.enumerated() {
                queuedTasks.append(Task {
                    let lease = try await coordinator.acquire(
                        workspaceID: workspaceID,
                        admissionID: admissionID
                    )
                    await recorder.append(admissionID)
                    lease.release()
                    return admissionID
                })
                try await waitUntil("waiter \(index + 1) to enqueue") {
                    coordinator.waiterCount(for: workspaceID) == index + 1
                }
            }

            XCTAssertEqual(coordinator.activeCount(for: workspaceID), 1)
            XCTAssertTrue(holder.release())
            XCTAssertFalse(holder.release(), "Lease release must be idempotent.")
            for (task, expectedID) in zip(queuedTasks, queuedIDs) {
                let admittedID = try await task.value
                XCTAssertEqual(admittedID, expectedID)
            }

            let recordedOrder = await recorder.values()
            XCTAssertEqual(recordedOrder, queuedIDs)
            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testQueuedCancellationNeverAcquiresAndLeavesNoCoordinatorState() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let cancelledID = UUID()
            let cancelledTask = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: cancelledID
                )
            }
            try await waitUntil("cancelled waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }

            cancelledTask.cancel()
            do {
                _ = try await cancelledTask.value
                XCTFail("A cancelled queued admission must not acquire a lease.")
            } catch is CancellationError {}

            XCTAssertEqual(coordinator.waiterCount(for: workspaceID), 0)
            holder.release()
            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testCancellingFirstQueuedWaiterPreservesNextWaiterHandoff() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let waiterA = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: UUID()
                )
            }
            try await waitUntil("first waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            let waiterB = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: UUID()
                )
            }
            try await waitUntil("both waiters to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 2
            }

            waiterA.cancel()
            do {
                _ = try await waiterA.value
                XCTFail("The cancelled first waiter must not acquire a lease.")
            } catch is CancellationError {}

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 1,
                    waiterCount: 1,
                    trackedWorkspaceCount: 1,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
            holder.release()
            let waiterBLease = try await waiterB.value
            waiterBLease.release()
            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testCancellationAfterHandoffReleasesBeforeReturning() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceID = UUID()
            let holder = try await coordinator.acquire(
                workspaceID: workspaceID,
                admissionID: UUID()
            )
            let handoffGate = AdmissionHandoffGate()
            let handedOffID = UUID()
            coordinator.setDidResumeAfterHandoffHandlerForTesting { _, admissionID in
                guard admissionID == handedOffID else { return }
                await handoffGate.enterAndWait()
            }
            defer {
                coordinator.setDidResumeAfterHandoffHandlerForTesting(nil)
                Task { await handoffGate.open() }
            }

            let handedOffTask = Task {
                try await coordinator.acquire(
                    workspaceID: workspaceID,
                    admissionID: handedOffID
                )
            }
            try await waitUntil("handoff waiter to enqueue") {
                coordinator.waiterCount(for: workspaceID) == 1
            }
            holder.release()
            await handoffGate.waitUntilEntered()
            handedOffTask.cancel()
            await handoffGate.open()

            do {
                _ = try await handedOffTask.value
                XCTFail("Cancellation after handoff must reject the acquisition.")
            } catch is CancellationError {}

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 0,
                    waiterCount: 0,
                    trackedWorkspaceCount: 0,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
        }

        func testDistinctWorkspaceAdmissionsOverlap() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let workspaceA = UUID()
            let workspaceB = UUID()

            let leaseA = try await coordinator.acquire(
                workspaceID: workspaceA,
                admissionID: UUID()
            )
            let leaseB = try await coordinator.acquire(
                workspaceID: workspaceB,
                admissionID: UUID()
            )

            XCTAssertEqual(
                coordinator.snapshot(),
                WorkspaceAgentAdmissionCoordinator.Snapshot(
                    activeAdmissionCount: 2,
                    waiterCount: 0,
                    trackedWorkspaceCount: 2,
                    provisionalSessionCount: 0,
                    retainedRecoveryCount: 0
                )
            )
            leaseA.release()
            leaseB.release()
            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
        }

        func testManagerAdmissionHelperReleasesLeaseWhenOperationThrows() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let fixture = makeManagerFixture(coordinator: coordinator)
            defer { fixture.manager.prepareForWindowClose() }
            var now = Duration.zero
            var reports: [WorkspaceAgentAdmissionTiming.Report] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: {
                XCTAssertEqual(coordinator.snapshot().activeAdmissionCount, 0, "Emit only after lease release")
                reports.append($0)
            })

            do {
                _ = try await fixture.manager.withAgentSessionAdmission(
                    workspaceID: UUID(),
                    admissionID: UUID(),
                    kind: .freshTab,
                    timing: timing
                ) {
                    timing.begin(.save)
                    defer { timing.end() }
                    now += .seconds(44)
                    throw AdmissionTestError.expected
                }
                XCTFail("The controlled operation must throw.")
            } catch AdmissionTestError.expected {}

            XCTAssertEqual(coordinator.snapshot().trackedWorkspaceCount, 0)
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(reports.first?.slowestPhase, .save)
            XCTAssertEqual(reports.first?.totalMilliseconds, 44000)
            XCTAssertEqual(reports.first?.holdMilliseconds, 44000)
            XCTAssertEqual(reports.first?.outcome, .threw)
        }

        func testAdmissionTimingReportsKindOutcomeAndReleasedLeaseOnEveryExit() async throws {
            let coordinator = WorkspaceAgentAdmissionCoordinator()
            let fixture = makeManagerFixture(coordinator: coordinator)
            defer { fixture.manager.prepareForWindowClose() }
            let cases: [(WorkspaceAgentAdmissionTiming.Kind, WorkspaceAgentAdmissionTiming.Outcome)] = [
                (.freshTab, .committed), (.existingTab, .rejected), (.recovery, .cancelled), (.discard, .threw)
            ]
            for (kind, outcome) in cases {
                var now = Duration.zero
                var reports: [WorkspaceAgentAdmissionTiming.Report] = []
                let workspaceID = UUID()
                let admissionID = UUID()
                let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: {
                    XCTAssertEqual(coordinator.snapshot().activeAdmissionCount, 0)
                    reports.append($0)
                })
                do {
                    _ = try await fixture.manager.withAgentSessionAdmission(
                        workspaceID: workspaceID, admissionID: admissionID, kind: kind,
                        classifyOutcome: { (accepted: Bool) in accepted ? .committed : .rejected }, timing: timing
                    ) {
                        now += .seconds(6)
                        if outcome == .cancelled { throw CancellationError() }
                        if outcome == .threw { throw AdmissionTestError.expected }
                        return outcome == .committed
                    }
                    XCTAssertTrue(outcome == .committed || outcome == .rejected)
                } catch is CancellationError {
                    XCTAssertEqual(outcome, .cancelled)
                } catch AdmissionTestError.expected {
                    XCTAssertEqual(outcome, .threw)
                }
                let report = try XCTUnwrap(reports.first)
                XCTAssertEqual(reports.count, 1)
                XCTAssertEqual(report.outcome, outcome)
                XCTAssertEqual(report.context.kind, kind)
                XCTAssertEqual(report.context.workspaceKey, WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))
                XCTAssertEqual(report.context.correlationKey, WorkspaceAgentAdmissionCoordinator.redactedID(admissionID))
                XCTAssertTrue(report.logMessage.contains("kind=\(kind.rawValue) outcome=\(outcome.rawValue)"))
            }
        }

        func testAgentAdmissionSaveRetriesOnceThenPersistsNewestState() async throws {
            let root = try makeTemporaryDirectory(named: "RetrySuccess")
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = makePersistentWorkspaceFixture(root: root)
            defer {
                fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                fixture.manager.prepareForWindowClose()
            }
            fixture.manager.resetWorkspaceSaveDiagnosticsForTesting()
            fixture.manager.markWorkspaceDirty()
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                remainingRetryCount in
                guard remainingRetryCount == 1 else { return }
                await MainActor.run {
                    guard let index = fixture.manager.workspaces.firstIndex(where: {
                        $0.id == workspaceID
                    }) else { return }
                    fixture.manager.workspaces[index].currentPromptText = "newest state"
                    fixture.manager.markWorkspaceDirty()
                }
            }

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspace.id,
                source: WorkspaceSaveSource("agentSessionLifecycleAdmissionTest")
            )

            guard case .persisted = outcome else {
                return XCTFail("The one allowed recapture must persist: \(outcome)")
            }
            XCTAssertEqual(
                fixture.manager.workspaceSaveDiagnosticsForTesting(
                    workspaceID: fixture.workspace.id
                ).attemptCount,
                2
            )
            let saved = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: fixture.manager.workspaceFileURL(for: fixture.workspace),
                scheduleNormalizationWriteback: false
            )
            XCTAssertEqual(saved.currentPromptText, "newest state")
        }

        func testAgentAdmissionSaveReportsLocalRetryExhaustionAfterTwoAttempts() async throws {
            let root = try makeTemporaryDirectory(named: "RetryExhaustion")
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = makePersistentWorkspaceFixture(root: root)
            defer {
                fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting(nil)
                fixture.manager.prepareForWindowClose()
            }
            fixture.manager.resetWorkspaceSaveDiagnosticsForTesting()
            fixture.manager.markWorkspaceDirty()
            fixture.manager.setWorkspaceSavePreparationDidFinishHandlerForTesting {
                workspaceID,
                _,
                _ in
                await MainActor.run {
                    guard let index = fixture.manager.workspaces.firstIndex(where: {
                        $0.id == workspaceID
                    }) else { return }
                    var workspace = fixture.manager.workspaces[index]
                    workspace.currentPromptText = (workspace.currentPromptText ?? "") + "x"
                    fixture.manager.workspaces[index] = workspace
                    fixture.manager.markWorkspaceDirty()
                }
            }

            let outcome = await fixture.manager.pollAndSaveStateWithOutcomeAsync(
                workspaceID: fixture.workspace.id,
                source: WorkspaceSaveSource("agentSessionLifecycleAdmissionTest")
            )

            XCTAssertEqual(
                outcome,
                .rejected(
                    reason: "workspace_save_failed",
                    category: .localSavePreparationRetryExhausted
                )
            )
            XCTAssertEqual(
                outcome.normalizedFailureCategory,
                .localSavePreparationRetryExhausted
            )
            XCTAssertEqual(
                fixture.manager.workspaceSaveDiagnosticsForTesting(
                    workspaceID: fixture.workspace.id
                ).attemptCount,
                2
            )
            XCTAssertNil(
                fixture.manager.debugLastSavedVersionForWorkspace(fixture.workspace.id)
            )
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.manager.workspaceFileURL(for: fixture.workspace).path
            ))
        }

        func testNormalizedFailureLeavesRemainDistinct() {
            let reasonCases: [(String, WorkspacePersistenceFailureCategory)] = [
                ("local_save_retry_exhausted", .localSavePreparationRetryExhausted),
                ("authority_revision_conflict", .authorityRevisionConflict),
                ("authority_external_conflict", .authorityExternalConflict),
                ("workspace_not_writable", .authorityReadOnly),
                ("lock_timed_out", .lockTimedOut),
                ("cancelled", .cancelled),
                ("persistence_failure", .persistenceFailure),
                ("workspace_changed", .workspaceChanged),
                ("durability_uncertain", .durabilityUncertain)
            ]
            XCTAssertEqual(Set(reasonCases.map(\.1)).count, reasonCases.count)
            for (reason, expected) in reasonCases {
                XCTAssertEqual(
                    WorkspacePersistenceOutcome.rejected(reason: reason)
                        .normalizedFailureCategory,
                    expected
                )
            }

            let domainCases: [(DomainCommandErrorCode, WorkspacePersistenceFailureCategory)] = [
                (.stateConflict, .authorityRevisionConflict),
                (.workspaceExternalConflict, .authorityExternalConflict),
                (.runtimeReadOnlyDegraded, .authorityReadOnly),
                (.workspaceReadOnlyDegraded, .authorityReadOnly),
                (.lockTimedOut, .lockTimedOut),
                (.cancelled, .cancelled),
                (.workspaceUnavailable, .workspaceChanged),
                (.persistenceFailure, .persistenceFailure)
            ]
            for (domainCode, expected) in domainCases {
                XCTAssertEqual(
                    WorkspacePersistenceFailureCategory.classify(
                        domainErrorCode: domainCode
                    ),
                    expected
                )
            }
        }

        private func makeAgentRunStartService(
            window: WindowState,
            recorder: AdmissionProviderRecorder,
            validateBeforeProviderDispatch: ((AdmissionIdentityPair) async throws -> Void)? = nil
        ) -> AgentRunMCPToolService {
            var service = AgentRunMCPToolService(
                toolName: MCPWindowToolName.agentRun,
                captureRequestMetadata: {
                    MCPServerViewModel.RequestMetadata(
                        connectionID: nil,
                        clientName: "same-workspace-admission-test",
                        windowID: window.windowID
                    )
                },
                requireTargetWindow: { window },
                resolveRequestedTabID: { _ in nil },
                resolveSpawnParentSourceTabID: { _ in nil },
                resolveSpawnParentSessionID: { _, _ in nil },
                withHeartbeat: { _, _, _, _, operation in try await operation() },
                startRun: { target, _, _, agentModeVM, agentRaw, modelRaw, _, _, _, _, _ in
                    let sessionID = try XCTUnwrap(target.sessionID)
                    let pair = AdmissionIdentityPair(tabID: target.tabID, sessionID: sessionID)
                    try await validateBeforeProviderDispatch?(pair)
                    // Keep the production configured-first-save boundary even though provider
                    // execution is recorded here. A peer may restore this accepted session.
                    try await agentModeVM.mcpConfigureSession(
                        tabID: target.tabID,
                        agentRaw: agentRaw,
                        modelRaw: modelRaw,
                        reasoningEffortRaw: nil,
                        creationHandle: target.creationHandle
                    )
                    let committed = await agentModeVM.commitConfiguredSessionCreation(target: target)
                    _ = try XCTUnwrap(committed ? target.sessionID : nil, "Configured session must save before provider dispatch")
                    let sessionBeforeDispatch = await agentModeVM.session(for: target.tabID)
                    let admissionFailure = await AgentSessionActor.run { sessionBeforeDispatch.operationAdmissionFailureMessage }
                    XCTAssertNil(admissionFailure)
                    try await recorder.recordAndWait(
                        .init(
                            tabID: target.tabID,
                            sessionID: sessionID,
                            lifecycleIdentity: target.lifecycleIdentity
                        )
                    )
                    let session = await agentModeVM.session(for: target.tabID)
                    let parentSessionID = await AgentSessionActor.run { session.parentSessionID }
                    return AgentExternalMCPRunStarter.StartOutcome(
                        snapshot: AgentRunMCPSnapshot(
                            sessionID: sessionID,
                            tabID: target.tabID,
                            sessionName: "Concurrent admission",
                            agentRaw: agentRaw,
                            agentDisplayName: agentRaw.flatMap { AgentProviderKind(rawValue: $0)?.displayName },
                            modelRaw: modelRaw,
                            reasoningEffortRaw: nil,
                            status: .running,
                            statusText: "Provider admitted",
                            latestAssistantPreview: nil,
                            interaction: nil,
                            transcriptItemCount: 0,
                            updatedAt: Date(),
                            parentSessionID: parentSessionID,
                            failureReason: nil,
                            worktreeBindings: [],
                            activeWorktreeMerges: []
                        ),
                        delivery: .startedRun
                    )
                }
            )
            service.resolveOracleReviewLaunchSource = { _, targetWindow in
                let workspace = try XCTUnwrap(targetWindow.workspaceManager.activeWorkspace)
                let sourceTabID = try XCTUnwrap(workspace.activeComposeTabID)
                let selectionRevision = targetWindow.workspaceManager.selectionRevisionForMCP(
                    workspaceID: workspace.id,
                    tabID: sourceTabID
                )
                let snapshot = AgentRunOracleReviewLaunchSnapshot(
                    route: .explicitWindowActiveCompose,
                    windowID: targetWindow.windowID,
                    workspaceID: workspace.id,
                    tabID: sourceTabID,
                    selectionRevision: selectionRevision,
                    promptText: "",
                    selection: StoredSelection(),
                    sourceAgentSessionID: nil,
                    routedRunID: nil
                )
                return ResolvedAgentRunOracleReviewLaunchSource(
                    snapshot: snapshot,
                    source: .unavailable(.init(
                        delegationID: UUID(),
                        sourceTabID: sourceTabID,
                        workspaceID: workspace.id,
                        sourceAgentSessionID: nil,
                        sourceAgentRunID: nil,
                        reason: .sourceCaptureFailed("Synthetic durable admission fixture")
                    ))
                )
            }
            return service
        }

        private func assertExactAdmissionState(
            in tabs: [ComposeTabState],
            initialTabs: [ComposeTabState],
            acceptedPairs: [AdmissionIdentityPair],
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            let expectedTabIDs = Set(initialTabs.map(\.id))
                .union(acceptedPairs.map(\.tabID))
            XCTAssertEqual(tabs.count, expectedTabIDs.count, file: file, line: line)
            XCTAssertEqual(Set(tabs.map(\.id)), expectedTabIDs, file: file, line: line)

            let initialPairs = initialTabs.compactMap { tab in
                tab.activeAgentSessionID.map {
                    AdmissionIdentityPair(tabID: tab.id, sessionID: $0)
                }
            }
            let expectedPairs = Set(initialPairs + acceptedPairs)
            let actualPairs = tabs.compactMap { tab in
                tab.activeAgentSessionID.map {
                    AdmissionIdentityPair(tabID: tab.id, sessionID: $0)
                }
            }
            XCTAssertEqual(actualPairs.count, expectedPairs.count, file: file, line: line)
            XCTAssertEqual(Set(actualPairs), expectedPairs, file: file, line: line)
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(10),
            condition: () async -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while await !condition() {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut(description)
                }
                await Task.yield()
            }
        }

        private func makePersistentWorkspaceFixture(
            root: URL
        ) -> (manager: WorkspaceManagerViewModel, workspace: WorkspaceModel) {
            let fixture = makeManagerFixture(
                coordinator: WorkspaceAgentAdmissionCoordinator()
            )
            let tab = ComposeTabState(name: "Admission")
            let workspace = WorkspaceModel(
                name: "Admission",
                repoPaths: [],
                customStoragePath: AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: root),
                composeTabs: [tab],
                activeComposeTabID: tab.id
            )
            fixture.manager.workspaces = [workspace]
            fixture.manager.activeWorkspace = workspace
            fixture.prompt.loadComposeTabsFromWorkspace(workspace)
            return (fixture.manager, workspace)
        }

        private func makeManagerFixture(
            coordinator: WorkspaceAgentAdmissionCoordinator,
            domainWorkspaceAuthorityClient: DomainWorkspaceAuthorityClient? = nil
        ) -> (
            manager: WorkspaceManagerViewModel,
            prompt: PromptViewModel
        ) {
            let fileManager = WorkspaceFilesViewModel()
            let keyManager = KeyManager(
                secureService: SecureKeysService(
                    secureStorage: TestSecureStorageBackend()
                )
            )
            let apiSettings = APISettingsViewModel(
                aiQueriesService: AIQueriesService(keyManager: keyManager),
                keyManager: keyManager,
                loadStoredDataOnInit: false
            )
            let prompt = PromptViewModel(
                fileManager: fileManager,
                apiSettingsViewModel: apiSettings,
                windowID: -882,
                settingsManager: WindowSettingsManager(windowID: -882)
            )
            let manager = WorkspaceManagerViewModel(
                fileManager: fileManager,
                promptViewModel: prompt,
                domainWorkspaceAuthorityClient: domainWorkspaceAuthorityClient,
                workspaceAgentAdmissionCoordinator: coordinator,
                performInitialWorkspaceActivation: false
            )
            return (manager, prompt)
        }

        private func makeTemporaryDirectory(named name: String) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-\(name)-\(UUID().uuidString)"
            )
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true
            )
            return url
        }

        private func waitUntil(
            _ description: String,
            timeout: Duration = .seconds(5),
            condition: () -> Bool
        ) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while !condition() {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut(description)
                }
                await Task.yield()
            }
        }
    }

    @MainActor
    private struct DurableAdmissionWindow {
        let window: WindowState
        let runtime: MCPDomainRuntime
        let authorityRoot: URL
        let workspaceID: UUID
        let workspaceFileURL: URL
    }

    /// Creation and bridge projection are independent now that canonical decoding suspends.
    /// Admission tests begin only after the real bridge accepted this durable document; a
    /// synthetic local append cannot establish the full-document write baseline saves require.
    @MainActor
    private func awaitDurableAdmissionCatalog(
        window: WindowState, runtime: MCPDomainRuntime, workspaceID: UUID
    ) async throws {
        let catalog = await runtime.workspaceStore.snapshot()
        guard let record = catalog.workspaces.first(where: { $0.document.workspaceID == workspaceID }),
              let bridge = window.domainWorkspacePresentationBridgeForTesting
        else { throw AdmissionTestError.fixtureSetup("durable admission catalog unavailable") }
        let checkpoint = await DomainWorkspaceProjectionObserver(bridge: bridge).waitForProjection(
            afterGeneration: 0, through: catalog.publicationSequence
        )
        guard checkpoint != nil,
              window.workspaceManager.qualifiedDomainWorkspaceDescendant(record) != nil
        else { throw AdmissionTestError.fixtureSetup("durable admission catalog has no accepted full-document baseline") }
    }

    @MainActor
    private func completeDurableAdmissionWindowSetup(_ window: WindowState) async throws {
        // Switching starts an owned Git-data root load after foreground restoration.
        // Admission begins only once that setup and its badge publication have finished.
        await window.workspaceManager.waitUntilPostSwitchGitDataLoadComplete()
        let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
        let vm = window.agentModeViewModel
        let adopted = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        guard adopted else {
            let currentWorkspaceID = await AgentSessionActor.run {
                vm.test_runtimeHost.workspaceActivation?.key.owner.workspaceID
            }
            throw AdmissionTestError.fixtureSetup("durable workspace did not adopt its Agent host: current=\(String(describing: currentWorkspaceID)) expected=\(workspace.id) awaiting=\(vm.isAwaitingWorkspaceAdoption) inFlight=\(vm.workspaceSwitchInFlight) sessions=\(vm.sessions.count)")
        }
        window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: true)
        // The reload schedules or coalesces the dirty-badge callback synchronously.
        // FIFO ordering joins that specific callback before the fixture is returned.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    private final class DistinctDurableAdmissionFixture {
        let first: DurableAdmissionWindow
        let second: DurableAdmissionWindow
        private let storageOverride: AdmissionWorkspaceStorageOverride
        private var isClosed = false
        private var isCleanedUp = false

        private init(
            first: DurableAdmissionWindow,
            second: DurableAdmissionWindow,
            storageOverride: AdmissionWorkspaceStorageOverride
        ) {
            self.first = first
            self.second = second
            self.storageOverride = storageOverride
        }

        static func make() async throws -> DistinctDurableAdmissionFixture {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-Distinct-\(UUID().uuidString)",
                isDirectory: true
            )
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            } catch {
                try? FileManager.default.removeItem(at: container)
                throw error
            }
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let firstAuthorityRoot = authorityRoot.appendingPathComponent("authority-A", isDirectory: true)
            let secondAuthorityRoot = authorityRoot.appendingPathComponent("authority-B", isDirectory: true)
            let firstRuntime = makeRuntime(authorityRoot: firstAuthorityRoot, label: "A")
            let secondRuntime = makeRuntime(authorityRoot: secondAuthorityRoot, label: "B")
            do {
                try await firstRuntime.start()
                try await secondRuntime.start()
            } catch {
                _ = await secondRuntime.shutdown()
                _ = await firstRuntime.shutdown()
                storageOverride.restore()
                throw error
            }
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let firstWindow = WindowState(domainRuntime: firstRuntime)
            let secondWindow = WindowState(domainRuntime: secondRuntime)
            for (label, window) in [("A", firstWindow), ("B", secondWindow)] {
                window.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                    print("WORKSPACE_SAVE_CONFLICT distinct-\(label) \(fields.sorted { $0.key < $1.key })")
                }
            }
            WindowStatesManager.shared.registerWindowState(firstWindow)
            WindowStatesManager.shared.registerWindowState(secondWindow)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)

            do {
                await firstWindow.workspaceManager.awaitInitialized()
                await secondWindow.workspaceManager.awaitInitialized()
                let first = try await makeDurableWindow(
                    firstWindow,
                    runtime: firstRuntime,
                    authorityRoot: firstAuthorityRoot,
                    label: "A"
                )
                let second = try await makeDurableWindow(
                    secondWindow,
                    runtime: secondRuntime,
                    authorityRoot: secondAuthorityRoot,
                    label: "B"
                )
                return DistinctDurableAdmissionFixture(
                    first: first,
                    second: second,
                    storageOverride: storageOverride
                )
            } catch {
                await close(firstWindow)
                await close(secondWindow)
                _ = await secondRuntime.shutdown()
                _ = await firstRuntime.shutdown()
                storageOverride.restore()
                throw error
            }
        }

        func withFreshRuntime<T>(
            for context: DurableAdmissionWindow,
            generation: UInt64,
            operation: (MCPDomainRuntime) async throws -> T
        ) async throws -> T {
            let restarted = MCPDomainRuntime(
                configuration: .init(
                    mode: .app,
                    profileIdentifier: "distinct-workspace-admission",
                    storageDirectory: context.authorityRoot,
                    eventDirectory: context.authorityRoot.appendingPathComponent("events-restart", isDirectory: true),
                    temporaryDirectory: context.authorityRoot.appendingPathComponent("tmp-restart", isDirectory: true),
                    externalReloadInterval: nil
                ),
                runtimeID: UUID(),
                lifecycleGeneration: generation
            )
            do {
                try await restarted.start()
                let result = try await operation(restarted)
                _ = await restarted.shutdown()
                return result
            } catch {
                _ = await restarted.shutdown()
                throw error
            }
        }

        func closeWindowsAndRuntime() async {
            guard !isClosed else { return }
            isClosed = true
            await Self.close(second.window)
            await Self.close(first.window)
            _ = await second.runtime.shutdown()
            _ = await first.runtime.shutdown()
        }

        func cleanup() async {
            guard !isCleanedUp else { return }
            isCleanedUp = true
            await closeWindowsAndRuntime()
            storageOverride.restore()
        }

        private static func makeRuntime(authorityRoot: URL, label: String) -> MCPDomainRuntime {
            MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "distinct-workspace-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events-\(label)", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp-\(label)", isDirectory: true),
                externalReloadInterval: nil
            ))
        }

        private static func makeDurableWindow(
            _ window: WindowState,
            runtime: MCPDomainRuntime,
            authorityRoot: URL,
            label: String
        ) async throws -> DurableAdmissionWindow {
            let originalTab = ComposeTabState(name: "Distinct durable foreground \(label)")
            let workspace = WorkspaceModel(
                name: "Distinct durable admission \(label) \(UUID().uuidString.prefix(8))",
                repoPaths: [],
                composeTabs: [originalTab],
                activeComposeTabID: originalTab.id
            )
            let workspaceFileURL = window.workspaceManager.workspaceFileURL(for: workspace)
            let creation = try await DomainWorkspaceAuthorityClient(
                store: runtime.workspaceStore,
                windowID: window.windowID
            ).create(workspace, fileURL: workspaceFileURL)
            guard creation.disposition == .applied else {
                throw AdmissionTestError.fixtureSetup("explicit workspace creation did not commit")
            }
            await WorkspaceDiskWriterComposition.processWriter.flush(url: workspaceFileURL)
            try await awaitDurableAdmissionCatalog(window: window, runtime: runtime, workspaceID: workspace.id)
            let storedWorkspace = try XCTUnwrap(
                window.workspaceManager.workspaces.first { $0.id == workspace.id }
            )
            let switchResult = await window.workspaceManager.switchWorkspace(
                to: storedWorkspace,
                saveState: false,
                reason: "distinctWorkspaceAdmissionAcceptance"
            )
            guard switchResult.didSwitch else {
                throw AdmissionTestError.fixtureSetup(
                    switchResult.message ?? "distinct durable workspace did not become active"
                )
            }
            try await completeDurableAdmissionWindowSetup(window)
            _ = try WorkspaceManagerViewModel.loadWorkspaceFromFile(
                at: workspaceFileURL,
                scheduleNormalizationWriteback: false
            )
            return DurableAdmissionWindow(
                window: window,
                runtime: runtime,
                authorityRoot: authorityRoot,
                workspaceID: workspace.id,
                workspaceFileURL: workspaceFileURL
            )
        }

        private static func close(_ window: WindowState) async {
            await window.agentModeViewModel.test_retireAndCancelFixture()
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
        }
    }

    @MainActor
    private final class DurableAgentAdmissionFixture {
        let authorityRoot: URL
        let storageOverride: AdmissionWorkspaceStorageOverride
        let runtime: MCPDomainRuntime
        let window: WindowState
        let workspaceID: UUID
        let workspaceFileURL: URL
        private var peerWindows: [WindowState] = []
        private var isClosed = false
        private var isCleanedUp = false

        private init(
            authorityRoot: URL,
            storageOverride: AdmissionWorkspaceStorageOverride,
            runtime: MCPDomainRuntime,
            window: WindowState,
            workspaceID: UUID,
            workspaceFileURL: URL
        ) {
            self.authorityRoot = authorityRoot
            self.storageOverride = storageOverride
            self.runtime = runtime
            self.window = window
            self.workspaceID = workspaceID
            self.workspaceFileURL = workspaceFileURL
        }

        static func make(repoPaths: [String] = []) async throws -> DurableAgentAdmissionFixture {
            let container = FileManager.default.temporaryDirectory.appendingPathComponent(
                "ConcurrentSameWorkspaceAgentRunAdmissionTests-Durable-\(UUID().uuidString)",
                isDirectory: true
            )
            let authorityRoot = container.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: authorityRoot, withIntermediateDirectories: true)
            let storageOverride = AdmissionWorkspaceStorageOverride(authorityRoot: authorityRoot)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app,
                profileIdentifier: "same-workspace-admission",
                storageDirectory: authorityRoot,
                eventDirectory: authorityRoot.appendingPathComponent("events", isDirectory: true),
                temporaryDirectory: authorityRoot.appendingPathComponent("tmp", isDirectory: true),
                externalReloadInterval: nil
            ))
            do {
                try await runtime.start()
            } catch {
                storageOverride.restore()
                throw error
            }

            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let window = WindowState(domainRuntime: runtime)
            window.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                print("WORKSPACE_SAVE_CONFLICT \(fields.sorted { $0.key < $1.key })")
            }
            WindowStatesManager.shared.registerWindowState(window)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            do {
                await window.workspaceManager.awaitInitialized()
                let originalTab = ComposeTabState(name: "Durable foreground")
                let workspace = WorkspaceModel(
                    name: "Concurrent durable admission \(UUID().uuidString.prefix(8))",
                    repoPaths: repoPaths,
                    composeTabs: [originalTab],
                    activeComposeTabID: originalTab.id
                )
                let workspaceFileURL = window.workspaceManager.workspaceFileURL(for: workspace)
                let creation = try await DomainWorkspaceAuthorityClient(
                    store: runtime.workspaceStore,
                    windowID: window.windowID
                ).create(workspace, fileURL: workspaceFileURL)
                guard creation.disposition == .applied else {
                    throw AdmissionTestError.fixtureSetup("explicit workspace creation did not commit")
                }
                await WorkspaceDiskWriterComposition.processWriter.flush(url: workspaceFileURL)
                try await awaitDurableAdmissionCatalog(window: window, runtime: runtime, workspaceID: workspace.id)
                let storedWorkspace = try XCTUnwrap(
                    window.workspaceManager.workspaces.first { $0.id == workspace.id }
                )
                let switchResult = await window.workspaceManager.switchWorkspace(
                    to: storedWorkspace,
                    saveState: false,
                    reason: "sameWorkspaceAdmissionAcceptance"
                )
                guard switchResult.didSwitch else {
                    throw AdmissionTestError.fixtureSetup(
                        switchResult.message ?? "durable workspace did not become active"
                    )
                }
                try await completeDurableAdmissionWindowSetup(window)
                let canonicalSnapshot = await runtime.workspaceStore.canonicalWorkspaceSnapshot(workspace.id)
                let canonical = try XCTUnwrap(canonicalSnapshot)
                guard canonical.health == .writable else {
                    throw AdmissionTestError.fixtureSetup("canonical workspace was not writable")
                }
                return DurableAgentAdmissionFixture(
                    authorityRoot: authorityRoot,
                    storageOverride: storageOverride,
                    runtime: runtime,
                    window: window,
                    workspaceID: workspace.id,
                    workspaceFileURL: workspaceFileURL
                )
            } catch {
                await window.agentModeViewModel.test_retireAndCancelFixture()
                window.beginClose()
                await window.tearDown()
                WindowStatesManager.shared.unregisterWindowState(window)
                _ = await runtime.shutdown()
                storageOverride.restore()
                throw error
            }
        }

        func makeFreshRuntime(generation: UInt64) -> MCPDomainRuntime {
            MCPDomainRuntime(
                configuration: .init(
                    mode: .app,
                    profileIdentifier: "same-workspace-admission",
                    storageDirectory: authorityRoot,
                    eventDirectory: authorityRoot.appendingPathComponent("events-restart", isDirectory: true),
                    temporaryDirectory: authorityRoot.appendingPathComponent("tmp-restart", isDirectory: true),
                    externalReloadInterval: nil
                ),
                runtimeID: UUID(),
                lifecycleGeneration: generation
            )
        }

        /// Shows the fixture's own workspace unless another one is named.
        func makePeerWindow(
            showing requestedWorkspaceID: UUID? = nil,
            discoversProviderModels: Bool = true
        ) async throws -> WindowState {
            let workspaceID = requestedWorkspaceID ?? workspaceID
            let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
            GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
            let peer = WindowState(domainRuntime: runtime, automaticProviderModelDiscoveryEnabled: discoversProviderModels)
            peer.workspaceManager.allowsLegacyDuplicateWorkspaceForTesting = workspaceID == self.workspaceID
            peer.workspaceManager.setWorkspaceSaveConflictHandlerForTesting { fields in
                print("WORKSPACE_SAVE_CONFLICT \(fields.sorted { $0.key < $1.key })")
            }
            WindowStatesManager.shared.registerWindowState(peer)
            GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false)
            peerWindows.append(peer)
            await peer.workspaceManager.awaitInitialized()

            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while peer.workspaceManager.workspace(withID: workspaceID) == nil {
                guard clock.now < deadline else {
                    throw AdmissionTestError.timedOut("peer window workspace projection")
                }
                await Task.yield()
            }
            let workspace = try XCTUnwrap(peer.workspaceManager.workspace(withID: workspaceID))
            let switchResult = await peer.workspaceManager.switchWorkspace(
                to: workspace,
                saveState: false,
                reason: "sameWorkspacePeerAdmissionAcceptance"
            )
            guard switchResult.didSwitch else {
                throw AdmissionTestError.fixtureSetup(
                    switchResult.message ?? "peer durable workspace did not become active"
                )
            }
            try await completeDurableAdmissionWindowSetup(peer)
            return peer
        }

        func withFreshRuntime<T>(
            generation: UInt64,
            operation: (MCPDomainRuntime) async throws -> T
        ) async throws -> T {
            let restarted = makeFreshRuntime(generation: generation)
            do {
                try await restarted.start()
                let result = try await operation(restarted)
                _ = await restarted.shutdown()
                return result
            } catch {
                _ = await restarted.shutdown()
                throw error
            }
        }

        func closeWindowAndRuntime() async {
            guard !isClosed else { return }
            isClosed = true
            for peer in peerWindows.reversed() {
                await peer.agentModeViewModel.test_retireAndCancelFixture()
                peer.beginClose()
                await peer.tearDown()
                WindowStatesManager.shared.unregisterWindowState(peer)
            }
            peerWindows.removeAll()
            await window.agentModeViewModel.test_retireAndCancelFixture()
            window.beginClose()
            await window.tearDown()
            WindowStatesManager.shared.unregisterWindowState(window)
            _ = await runtime.shutdown()
        }

        func cleanup() async {
            guard !isCleanedUp else { return }
            isCleanedUp = true
            await closeWindowAndRuntime()
            storageOverride.restore()
        }
    }

    private final class AdmissionWorkspaceStorageOverride {
        private let defaults: UserDefaults
        private let priorStoragePath: String?
        private let cleanupRoot: URL
        private var isRestored = false

        init(authorityRoot: URL, defaults: UserDefaults = .standard) {
            self.defaults = defaults
            priorStoragePath = defaults.string(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            cleanupRoot = authorityRoot.deletingLastPathComponent()
            defaults.set(
                authorityRoot.appendingPathComponent("Workspaces", isDirectory: true).path,
                forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey
            )
        }

        func restore() {
            guard !isRestored else { return }
            isRestored = true
            if let priorStoragePath {
                defaults.set(priorStoragePath, forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            } else {
                defaults.removeObject(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey)
            }
            try? FileManager.default.removeItem(at: cleanupRoot)
        }

        deinit {
            restore()
        }
    }

    private struct AdmissionIdentityPair: Hashable {
        let tabID: UUID
        let sessionID: UUID
    }

    private extension [ComposeTabState] {
        func containsIdentity(_ pair: AdmissionIdentityPair) -> Bool {
            contains { tab in
                tab.id == pair.tabID && tab.activeAgentSessionID == pair.sessionID
            }
        }
    }

    private final class AdmissionLifecycleEventRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [AgentSessionLifecycleAuthority.Event] = []

        func record(_ event: AgentSessionLifecycleAuthority.Event) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> [AgentSessionLifecycleAuthority.Event] {
            lock.withLock { events }
        }
    }

    private final class ProvisionalAdmissionIdentityRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var captured: AdmissionIdentityPair?

        func record(_ pair: AdmissionIdentityPair) {
            lock.withLock {
                if captured == nil {
                    captured = pair
                }
            }
        }

        func value() -> AdmissionIdentityPair? {
            lock.withLock { captured }
        }
    }

    private actor AdmissionProviderRecorder {
        struct Observation {
            let tabID: UUID
            let sessionID: UUID
            let lifecycleIdentity: AgentSessionLifecycleAuthority.Identity?
        }

        private let expectedCount: Int
        private let blockProviders: Bool
        private var values: [Observation] = []
        private var counts: [AdmissionIdentityPair: Int] = [:]
        private var isReleased = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        init(expectedCount: Int, blockProviders: Bool = true) {
            self.expectedCount = expectedCount
            self.blockProviders = blockProviders
        }

        func recordAndWait(_ observation: Observation) async throws {
            let pair = AdmissionIdentityPair(tabID: observation.tabID, sessionID: observation.sessionID)
            counts[pair, default: 0] += 1
            guard counts[pair] == 1 else {
                throw AdmissionTestError.duplicateProviderDispatch(pair)
            }
            guard values.count < expectedCount else {
                throw AdmissionTestError.excessProviderDispatch(expectedCount)
            }
            values.append(observation)
            guard blockProviders, !isReleased else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func count() -> Int {
            values.count
        }

        func observations() -> [Observation] {
            values
        }

        func attemptCounts() -> [AdmissionIdentityPair: Int] {
            counts
        }

        func releaseAll() {
            isReleased = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private actor AdmissionSaveGate {
        private var didEnter = false
        private var isOpen = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterFirstAndWait() async {
            guard !didEnter else { return }
            didEnter = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            waiters.forEach { $0.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }

        func hasEntered() -> Bool {
            didEnter
        }

        func open() {
            isOpen = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private enum AdmissionTestError: Error {
        case expected
        case queuePhaseSentinel(UUID)
        case timedOut(String)
        case fixtureSetup(String)
        case duplicateProviderDispatch(AdmissionIdentityPair)
        case excessProviderDispatch(Int)
    }

    private actor AdmissionStartTaskTerminationProbe {
        private var count = 0

        func recordTermination() {
            count += 1
        }

        func terminationCount() -> Int {
            count
        }
    }

    private actor AdmissionOrderRecorder {
        private var recorded: [UUID] = []

        func append(_ id: UUID) {
            recorded.append(id)
        }

        func values() -> [UUID] {
            recorded
        }
    }

    private actor AdmissionHandoffGate {
        private var entered = false
        private var isOpen = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            entered = true
            let pendingEntryWaiters = entryWaiters
            entryWaiters.removeAll()
            pendingEntryWaiters.forEach { $0.resume() }
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }

        func hasEntered() -> Bool {
            entered
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { continuation in
                entryWaiters.append(continuation)
            }
        }

        func open() {
            isOpen = true
            let pendingReleaseWaiters = releaseWaiters
            releaseWaiters.removeAll()
            pendingReleaseWaiters.forEach { $0.resume() }
        }
    }

    private actor AdmissionTestSuiteGate {
        static let shared = AdmissionTestSuiteGate()

        private var isHeld = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            guard isHeld else {
                isHeld = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            guard !waiters.isEmpty else {
                isHeld = false
                return
            }
            waiters.removeFirst().resume()
        }
    }
#endif

@MainActor
final class WorkspaceAgentAdmissionTimingTests: XCTestCase {
    func testFortyFourSecondStallIsAttributedToEachExclusivePhase() throws {
        for slowPhase in WorkspaceAgentAdmissionTiming.Phase.allCases {
            var now = Duration.zero
            var reports: [WorkspaceAgentAdmissionTiming.Report] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: { reports.append($0) })
            let workspaceID = UUID()
            let admissionID = UUID()
            timing.configure(workspaceID: workspaceID, admissionID: admissionID, kind: .freshTab)
            now += slowPhase == .queueWait ? .seconds(44) : .seconds(1)
            timing.acquired()
            timing.begin(.refresh)
            now += slowPhase == .refresh ? .seconds(44) : .seconds(1)
            timing.begin(.catalogRefresh)
            now += slowPhase == .catalogRefresh ? .seconds(44) : .seconds(1)
            timing.end()
            // Baseline adoption can refresh again, with save work nested inside that refresh.
            timing.begin(.refresh)
            timing.begin(.save)
            now += slowPhase == .save ? .seconds(44) : .seconds(1)
            timing.end()
            timing.end()
            timing.end()
            now += slowPhase == .other ? .seconds(44) : .seconds(1)
            timing.recordSaveAttempt()
            timing.recordSaveAttempt()
            timing.finish(outcome: .committed)

            let report = try XCTUnwrap(reports.first)
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(report.slowestPhase, slowPhase)
            XCTAssertEqual(report.milliseconds[slowPhase.rawValue], 44000)
            XCTAssertEqual(report.totalMilliseconds, 48000)
            XCTAssertEqual(report.holdMilliseconds, slowPhase == .queueWait ? 4000 : 47000)
            XCTAssertEqual(report.counts, [1, 1, 1, 1, 1])
            XCTAssertEqual(report.saveAttempts, 2)
            XCTAssertEqual(report.context.workspaceKey, WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))
            XCTAssertEqual(report.context.correlationKey, WorkspaceAgentAdmissionCoordinator.redactedID(admissionID))
            XCTAssertFalse(report.logMessage.contains(workspaceID.uuidString))
            XCTAssertFalse(report.logMessage.contains(admissionID.uuidString))
            XCTAssertTrue(report.logMessage.contains("slowest=\(slowPhase.name)"))
        }
    }

    func testThresholdBoundaryAndRepeatedFinishEmitAtMostOneReport() {
        for elapsed in [Duration.milliseconds(4999), .seconds(5)] {
            var now = Duration.zero
            var messages: [String] = []
            let timing = WorkspaceAgentAdmissionTiming(now: { now }, emit: { messages.append($0.logMessage) })
            let workspaceID = UUID()
            let admissionID = UUID()
            timing.configure(workspaceID: workspaceID, admissionID: admissionID, kind: .discard)
            now = elapsed
            timing.finish(outcome: .cancelled) // Includes cancellation before acquiring a lease.
            timing.finish(outcome: .threw)
            timing.acquired()
            timing.begin(.save)
            timing.end()
            timing.finish(outcome: .committed)
            if elapsed < .seconds(5) {
                XCTAssertEqual(messages, [])
            } else {
                XCTAssertEqual(messages, [
                    "event=agentAdmission.slow workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID)) correlation=\(WorkspaceAgentAdmissionCoordinator.redactedID(admissionID)) kind=discard outcome=cancelled totalMS=5000.000 holdMS=0.000 slowest=queue_wait saveAttempts=0 queue_waitMS=5000.000 queue_waitCount=1 refreshMS=0.000 refreshCount=0 catalog_refreshMS=0.000 catalog_refreshCount=0 saveMS=0.000 saveCount=0 otherMS=0.000 otherCount=0"
                ])
            }
        }
    }
}

@AgentSessionActor
final class AgentRunResourceAndStarterIsolationTests: XCTestCase {
    func testAgentRunResourcePreparationEnforcesSingleClaimAndRefusalSettlement() async {
        var receivedValues: [Int] = []
        var refusalCount = 0
        let accepted = AgentRunResourcePreparation<Int>(
            isCurrent: { true },
            refused: { refusalCount += 1 },
            receive: { value in
                receivedValues.append(value)
                return nil
            }
        )
        XCTAssertTrue(accepted.claimConstruction())
        XCTAssertFalse(accepted.claimConstruction())
        let next = await accepted.accept(7)
        XCTAssertNil(next)
        XCTAssertEqual(receivedValues, [7])
        XCTAssertEqual(refusalCount, 0)

        var staleReceived = false
        var staleRefusals = 0
        let stale = AgentRunResourcePreparation<Int>(
            isCurrent: { false },
            refused: { staleRefusals += 1 },
            receive: { _ in
                staleReceived = true
                return nil
            }
        )
        XCTAssertFalse(stale.claimConstruction())
        await stale.settleRefusal()
        await stale.settleRefusal()
        XCTAssertEqual(staleRefusals, 1)
        XCTAssertFalse(staleReceived)
    }

    func testExternalMCPRunStarterFinishPendingStartEnforcesOrderAndOwnerCurrency() async throws {
        let store = AgentSessionRuntimeStore()
        let scope = store.makeScope()
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        let session = scope.makeSession(tabID: tabID)
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        scope.installSession(session)

        let writer = try scope.admit(session: session).writer
        let activationID = UUID()
        let registration = await AgentRunSessionStore.register(sessionID: sessionID)
        addTeardownBlock { await AgentRunSessionStore.cleanup(registration: registration) }
        guard case let .accepted(epoch) = await AgentRunSessionStore.beginEpoch(
            registration: registration,
            activationID: activationID,
            expectedCurrentEpoch: nil,
            transitionKind: .initial
        ) else {
            return XCTFail("Expected initial epoch")
        }
        let ownedActivation = AgentMCPControlContext(
            sessionID: sessionID,
            activationID: activationID,
            writerIdentity: writer.identity,
            registration: registration,
            currentEpoch: epoch,
            preparedEpoch: nil,
            pendingEpochTransition: nil,
            originatingConnectionID: nil,
            interactionTransport: .mcp(sessionID: sessionID, originatingConnectionID: nil),
            suppressUserNotifications: true,
            forceAutoEditEnabled: false,
            autoEditEnabledBeforeOverride: false,
            taskLabelKind: .pair,
            autoEditOverride: nil
        )
        session.mcpControlContext = ownedActivation
        session.mcpFollowUpRunPending = true

        var stages: [String] = []
        let outcome = try await AgentExternalMCPRunStarter.finishPendingStart(
            sessionID: sessionID,
            tabID: tabID,
            session: session,
            ownedActivation: ownedActivation,
            expiry: nil,
            actions: .init(
                ownerIsCurrent: { true },
                configure: { stages.append("configure") },
                prepareRequestBinding: { stages.append("prepareRequestBinding") },
                commitConfiguration: { stages.append("commitConfiguration") },
                dispatch: { requirePendingStart in
                    try requirePendingStart()
                    stages.append("dispatch")
                    return .startedRun
                },
                snapshot: {
                    stages.append("snapshot")
                    return .expired(sessionID: sessionID)
                }
            )
        )
        XCTAssertEqual(stages, ["configure", "prepareRequestBinding", "commitConfiguration", "dispatch", "snapshot"])
        XCTAssertEqual(outcome.delivery, .startedRun)

        var ownerCurrent = true
        var committedAfterLoss = false
        var dispatchedAfterLoss = false
        do {
            _ = try await AgentExternalMCPRunStarter.finishPendingStart(
                sessionID: sessionID,
                tabID: tabID,
                session: session,
                ownedActivation: ownedActivation,
                expiry: nil,
                actions: .init(
                    ownerIsCurrent: { ownerCurrent },
                    configure: {},
                    prepareRequestBinding: { ownerCurrent = false },
                    commitConfiguration: { committedAfterLoss = true },
                    dispatch: { _ in
                        dispatchedAfterLoss = true
                        return .startedRun
                    },
                    snapshot: { .expired(sessionID: sessionID) }
                )
            )
            XCTFail("Expected pending start to abort once owner currency is lost")
        } catch {
            XCTAssertFalse(committedAfterLoss)
            XCTAssertFalse(dispatchedAfterLoss)
        }
    }
}
