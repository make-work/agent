import Foundation
import os
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainWorkspaceAdmissionDiagnosticsTests: XCTestCase {
    func testIntentionalWorkingEditIsRejectedThenNormalSaveClearsExactRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let created = try await authority.execute(fixture.command(.createWorkspace(fixture.document("saved-secret"))))
        let initial = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(initial.diagnostic.admissionState, .clean)
        let edit = try fixture.command(.replaceWorkingDocument(fixture.document("unsaved-secret")))
        let updated = await authority.execute(edit)
        let dirty = try XCTUnwrap(updated.after)
        XCTAssertEqual(dirty.workingRevision, try XCTUnwrap(created.after?.workingRevision) + 1)
        XCTAssertEqual(dirty.dirtyRevision, dirty.workingRevision)
        let rejected = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(rejected.diagnostic.transition, .admissionRejected)
        XCTAssertEqual(rejected.diagnostic.admissionState, .dirtyWithoutLiveSave)
        XCTAssertEqual(rejected.diagnostic.revisions, dirty)
        XCTAssertEqual(rejected.diagnostic.dirtyOrigin?.operationID, edit.operationID)
        XCTAssertEqual(rejected.diagnostic.dirtyOrigin?.revision, dirty.dirtyRevision)
        XCTAssertEqual(rejected.diagnostic.pendingSaveCount, 0)
        XCTAssertEqual(rejected.diagnostic.workingDiffersFromSaved, true)

        // A routing-only registration must not erase the dirty canonical evidence.
        _ = try await authority.registerReadDocument(fixture.document("routing-secret"))
        let overlayRejected = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(overlayRejected.snapshot?.document.contentDigest, updated.resultingDigest)
        XCTAssertEqual(overlayRejected.diagnostic.revisions, dirty)
        let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(saved.disposition, .applied)
        let accepted = await authority.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(accepted.diagnostic.transition, .admissionPassed)
        XCTAssertEqual(accepted.diagnostic.revisions, .init(workingRevision: dirty.workingRevision, savedRevision: dirty.workingRevision, dirtyRevision: nil))
        XCTAssertEqual(accepted.diagnostic.pendingSaveCount, 0)
        XCTAssertNil(accepted.diagnostic.dirtyOrigin)
        let trace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(trace.filter { $0.operation == .saveWorkspace }.map(\.transition), [.saveScheduled, .saveStarted, .saveCompleted])
        XCTAssertEqual(trace.first { $0.transition == .dirtyCleared }?.revisions, accepted.diagnostic.revisions)
        XCTAssertEqual(trace.first { $0.transition == .dirtyCleared }?.dirtyOrigin?.operationID, edit.operationID)
        XCTAssertTrue(zip(trace, trace.dropFirst()).allSatisfy { $0.sequence < $1.sequence && $0.uptimeNanoseconds <= $1.uptimeNanoseconds })
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(trace), encoding: .utf8))
        for secret in ["saved-secret", "unsaved-secret", "routing-secret", fixture.root.path, "private-prompt", "private-repository"] {
            XCTAssertFalse(json.contains(secret))
        }
    }

    func testConcurrentBootstrapCallersRecordOneBeginAndOneEnd() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let names = OSAllocatedUnfairLock(initialState: [String]())
        let authority = fixture.authority(metrics: .init { metric in names.withLock { $0.append(metric.name) } })
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask { _ = await authority.readySubscription() }
            }
        }
        _ = await authority.readySnapshot()
        XCTAssertEqual(names.withLock { $0 }, [
            DomainRuntimeMetric.workspaceBootstrapBegin, DomainRuntimeMetric.workspaceBootstrapEnd
        ])
    }

    func testAgentCarrierJournalCommitSurvivesRestartWithoutSavingPendingWorkspaceChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let store = DomainWorkspaceStore(authority: authority)
        let dirty = try await fixture.makeDirty(authority)
        let sessionID = UUID()
        let candidate = try fixture.document("working-secret", addingAgentSession: sessionID)
        let saved = try Data(contentsOf: candidate.fileURL)
        let refused = await store.replaceWorkingAgentCarrier(
            document: candidate, workspaceRevision: dirty.workingRevision,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { false }
        )
        XCTAssertEqual(refused.errorCode, .stateConflict)
        XCTAssertEqual(refused.diagnostic, "originating_context_revoked")
        let afterRefusal = await store.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(afterRefusal?.revisions, dirty)

        let accepted = await store.replaceWorkingAgentCarrier(
            document: candidate, workspaceRevision: dirty.workingRevision,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { true }
        )
        XCTAssertEqual(accepted.disposition, .applied)
        XCTAssertEqual(accepted.after?.savedRevision, dirty.savedRevision)
        XCTAssertEqual(accepted.after?.dirtyRevision, dirty.workingRevision + 1)
        XCTAssertEqual(try Data(contentsOf: candidate.fileURL), saved)
        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let recovered = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(recovered?.document.contentDigest, candidate.contentDigest)
        XCTAssertEqual(recovered?.revisions, accepted.after)
        XCTAssertEqual(recovered?.document.metadata.name, "working-secret")
        XCTAssertTrue(recovered?.document.metadata.agentIdentityClaims.contains { $0.activeAgentSessionID == sessionID } == true)

        let changedOnDisk = try fixture.document("external-workspace")
        try changedOnDisk.documentBytes.write(to: candidate.fileURL, options: [.atomic])
        let writeAfterMove = await restarted.replaceWorkingAgentCarrier(
            document: try fixture.document("second-child"), workspaceRevision: dirty.workingRevision + 1,
            origin: .appMCP(connectionID: nil), operationID: UUID(), validatesOrigin: { true }
        )
        XCTAssertEqual(writeAfterMove.errorCode, .stateConflict)
        XCTAssertEqual(try Data(contentsOf: candidate.fileURL), changedOnDisk.documentBytes)
    }

    /// The write waits for a worker and the file lock after its origin was checked.
    func testAnOriginThatChangesWhileTheWriteWaitsChangesNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let store = DomainWorkspaceStore(authority: authority)
        let dirty = try await fixture.makeDirty(authority)
        let isCurrent = OSAllocatedUnfairLock(initialState: true)
        let refused = try await store.replaceWorkingContext(
            document: fixture.document("previous-checkout"), workspaceRevision: dirty.workingRevision, contextRevision: nil,
            connectionID: UUID(), validatesOrigin: {
                isCurrent.withLock { $0 = false }
                return true
            }, isCurrent: { isCurrent.withLock { $0 } }
        )
        XCTAssertEqual(refused.errorCode, .cancelled)
        let known = await store.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(known?.revisions, dirty)
        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let saved = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(saved?.revisions, dirty)
        XCTAssertNotEqual(saved?.document.metadata.name, "previous-checkout")
    }

    #if DEBUG
        func testOverlappingWorkingCommitAndCASRefreshPreserveCancelledSaveEvidence() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            let initial = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            let workingEntered = expectation(description: "working mutation captured its record")
            let workingGate = Gate()
            await authority.testSetBeforeWorkingPersistence { _ in
                workingEntered.fulfill()
                await workingGate.wait()
            }
            let nextDocument = try fixture.document("next-working-secret")
            let working = Task { await authority.execute(fixture.command(.replaceWorkingDocument(nextDocument))) }
            await fulfillment(of: [workingEntered], timeout: 5)

            let saveEntered = expectation(description: "overlapping save reached persistence")
            let saveGate = Gate()
            await authority.testSetBeforeSavedPersistence { _ in
                saveEntered.fulfill()
                await saveGate.wait()
            }
            let saveCommand = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
            let save = Task { await authority.execute(saveCommand) }
            await fulfillment(of: [saveEntered], timeout: 5)
            save.cancel()
            await saveGate.release()
            let cancelled = await save.value
            XCTAssertEqual(cancelled.errorCode, .cancelled)
            let beforeResume = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            let terminal = try XCTUnwrap(beforeResume.diagnostic.lastSave)
            XCTAssertEqual(terminal.operationID, saveCommand.operationID)
            XCTAssertEqual(terminal.transition, .saveCancelled)
            XCTAssertEqual(terminal.attemptedRevision, dirty.workingRevision)
            XCTAssertEqual(terminal.error, .cancelled)

            await workingGate.release()
            let committed = await working.value
            XCTAssertEqual(committed.disposition, .applied)
            let afterResume = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(afterResume.diagnostic.revisions?.workingRevision, dirty.workingRevision + 1)
            XCTAssertEqual(afterResume.diagnostic.lastSave, terminal)
            XCTAssertEqual(afterResume.diagnostic.dirtyOrigin, initial.diagnostic.dirtyOrigin)
            XCTAssertEqual(afterResume.diagnostic.pendingSaveState, .none)
            XCTAssertEqual(afterResume.diagnostic.pendingSaveCount, 0)
            await authority.testSetBeforeWorkingPersistence(nil)
            await authority.testSetBeforeSavedPersistence(nil)

            // A second authority advances durable state. The original authority's failed
            // CAS reconstructs a new record, but must retain its newer local diagnostics.
            let competing = fixture.authority()
            let external = try await competing.execute(fixture.command(.replaceWorkingDocument(fixture.document("external-working-secret"))))
            XCTAssertEqual(external.disposition, .applied)
            let stale = try await authority.execute(.init(
                operationID: UUID(), expectedWorkspaceRevision: committed.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(fixture.document("stale-working-secret"))
            ))
            XCTAssertEqual(stale.errorCode, .stateConflict)
            let afterRefresh = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(afterRefresh.diagnostic.revisions, external.after)
            XCTAssertEqual(afterRefresh.diagnostic.lastSave, terminal)
            XCTAssertEqual(afterRefresh.diagnostic.dirtyOrigin, initial.diagnostic.dirtyOrigin)
            XCTAssertEqual(afterRefresh.diagnostic.admissionState, .dirtyWithoutLiveSave)
            let trace = await authority.transitionDiagnostics(fixture.workspaceID)
            XCTAssertEqual(trace.last { $0.transition == .reconstructed }?.lastSave, terminal)

            // A completed save followed by another edit is a different dirty lineage.
            // Retain factual save history, but do not attribute that new lineage to our edit.
            let externalSave = await competing.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
            XCTAssertEqual(externalSave.disposition, .applied)
            let nextLineage = try await competing.execute(fixture.command(.replaceWorkingDocument(fixture.document("new-lineage-secret"))))
            XCTAssertEqual(nextLineage.disposition, .applied)
            let nextConflict = try await authority.execute(.init(
                operationID: UUID(), expectedWorkspaceRevision: external.after?.workingRevision,
                conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(fixture.document("another-stale-secret"))
            ))
            XCTAssertEqual(nextConflict.errorCode, .stateConflict)
            let newLineage = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(newLineage.diagnostic.revisions, nextLineage.after)
            XCTAssertEqual(newLineage.diagnostic.lastSave, terminal)
            XCTAssertEqual(newLineage.diagnostic.dirtyOrigin?.operation, .reconstruction)
            XCTAssertEqual(newLineage.diagnostic.dirtyOrigin?.revision, nextLineage.after?.dirtyRevision)
            XCTAssertNil(newLineage.diagnostic.dirtyOrigin?.operationID)
        }

        func testInFlightCancellationRetainsDirtyStateAndRetryOwnsNewGeneration() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            let entered = expectation(description: "save reached persistence boundary")
            let gate = Gate()
            await authority.testSetBeforeSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            let inFlight = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(inFlight.diagnostic.admissionState, .dirtySaveInFlight)
            XCTAssertEqual(inFlight.diagnostic.pendingSaveCount, 1)
            XCTAssertEqual(inFlight.diagnostic.saveGeneration, 1)
            XCTAssertEqual(inFlight.diagnostic.pendingSaveState, .started)
            XCTAssertEqual(inFlight.diagnostic.revisions, dirty)
            save.cancel()
            await gate.release()
            let cancelled = await save.value
            XCTAssertEqual(cancelled.errorCode, .cancelled)
            let retained = await authority.agentAdmissionSnapshot(fixture.workspaceID)
            XCTAssertEqual(retained.diagnostic.admissionState, .dirtyWithoutLiveSave)
            XCTAssertEqual(retained.diagnostic.revisions, dirty)
            XCTAssertEqual(retained.diagnostic.lastSave?.transition, .saveCancelled)
            XCTAssertEqual(retained.diagnostic.lastSave?.attemptedRevision, dirty.workingRevision)
            XCTAssertEqual(retained.diagnostic.lastSave?.error, .cancelled)
            XCTAssertEqual(retained.diagnostic.pendingSaveState, .none)
            let trace = await authority.transitionDiagnostics(fixture.workspaceID)
            XCTAssertEqual(trace.last { $0.operation == .saveWorkspace }?.transition, .saveCancelled)
            XCTAssertEqual(trace.last { $0.operation == .saveWorkspace }?.pendingSaveCount, 0)
            await authority.testSetBeforeSavedPersistence(nil)
            let retry = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
            XCTAssertEqual(retry.disposition, .applied)
            let final = await authority.transitionDiagnostics(fixture.workspaceID)
            XCTAssertEqual(final.last?.transition, .saveCompleted)
            XCTAssertEqual(final.last?.saveGeneration, 2)
            XCTAssertNil(final.last?.revisions?.dirtyRevision)
        }
    #endif

    func testFailedAndSupersededSavesDoNotClaimDirtyClear() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let dirty = try await fixture.makeDirty(authority)
        let stale = await authority.execute(.init(
            operationID: UUID(),
            expectedWorkspaceRevision: dirty.workingRevision - 1,
            origin: .appPresentation(windowID: 1),
            command: .saveWorkspaceDocument(workspaceID: fixture.workspaceID)
        ))
        XCTAssertEqual(stale.errorCode, .stateConflict)
        let staleTrace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(staleTrace.last?.transition, .saveSuperseded)
        XCTAssertFalse(staleTrace.contains { $0.transition == .saveStarted })
        // Force an actual document-write failure, without a timer or error-description fixture.
        let document = try fixture.document("working-secret")
        let original = try Data(contentsOf: document.fileURL)
        let failedSave = fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
        try await fixture.failAfterSaveIntent(authority, failedSave, at: document.fileURL)
        let failureTrace = await authority.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(failureTrace.last?.transition, .saveFailed)
        XCTAssertEqual(failureTrace.last?.pendingSaveCount, 0)
        XCTAssertEqual(failureTrace.last?.revisions, dirty)
        XCTAssertFalse(failureTrace.contains { $0.transition == .dirtyCleared })

        let unchanged = DomainWorkspaceCommandEnvelope(
            operationID: failedSave.operationID, origin: .appPresentation(windowID: 1),
            command: .replaceWorkingDocument(document)
        )
        let recorded = await authority.execute(unchanged)
        XCTAssertEqual(recorded.disposition, .unchanged)
        let restarted = fixture.authority()
        let replay = await restarted.execute(unchanged)
        XCTAssertEqual(replay.disposition, .deduplicated)
        let collision = await restarted.execute(failedSave)
        XCTAssertEqual(collision.errorCode, .operationIDCollision)
        XCTAssertEqual(try Data(contentsOf: document.fileURL), original)
        let recovered = await restarted.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(recovered.disposition, .applied)
        XCTAssertNil(recovered.after?.dirtyRevision)
    }

    func testFailedSaveIntentDoesNotBecomeAReceiptAfterAnotherWorkingEdit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let before = try await fixture.makeDirty(authority)
        let save = fixture.failClosedSave(at: before)
        let next = try fixture.document("newer")
        let url = next.fileURL
        let original = try Data(contentsOf: url)
        try await fixture.failAfterSaveIntent(authority, save, at: url)

        let update = await authority.execute(fixture.command(.replaceWorkingDocument(next)))
        XCTAssertEqual(update.disposition, .applied)
        let retry = await fixture.authority().execute(save)
        XCTAssertEqual(retry.disposition, .conflict)
        XCTAssertEqual(retry.errorCode, .stateConflict)
        XCTAssertEqual(retry.workspace?.document.contentDigest, next.contentDigest)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testRestartReconstructsDirtyEvidenceAndRetentionIsGloballyBounded() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = fixture.authority()
        let dirty = try await fixture.makeDirty(writer)
        let restarted = fixture.authority()
        _ = await restarted.readySnapshot()
        let rejection = await restarted.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertEqual(rejection.diagnostic.revisions, dirty)
        XCTAssertEqual(rejection.diagnostic.dirtyOrigin?.operation, .reconstruction)
        XCTAssertNil(rejection.diagnostic.dirtyOrigin?.operationID, "Do not invent pre-restart provenance")
        XCTAssertEqual(rejection.diagnostic.admissionState, .dirtyWithoutLiveSave)
        let beforeRestart = await writer.agentAdmissionSnapshot(fixture.workspaceID)
        XCTAssertNotEqual(rejection.diagnostic.runtimeID, beforeRestart.diagnostic.runtimeID)
        let reconstructed = await restarted.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(reconstructed.first?.transition, .reconstructed)
        for _ in 0 ..< DomainWorkspaceTransitionBuffer.capacity {
            _ = await restarted.agentAdmissionSnapshot(fixture.workspaceID)
        }
        let bounded = await restarted.transitionDiagnostics(fixture.workspaceID)
        XCTAssertEqual(bounded.count, DomainWorkspaceTransitionBuffer.capacity)
        XCTAssertEqual(bounded.last?.dirtyOrigin?.revision, dirty.dirtyRevision, "Eviction must not lose the live dirty origin")
        for _ in 0 ..< DomainWorkspaceTransitionBuffer.capacity {
            _ = await restarted.agentAdmissionSnapshot(UUID())
        }
        let evicted = await restarted.transitionDiagnostics(fixture.workspaceID)
        XCTAssertTrue(evicted.isEmpty, "Retention is global, not an unbounded map of workspace histories")
        let missing = await restarted.agentAdmissionSnapshot(UUID())
        XCTAssertEqual(missing.diagnostic.admissionState, .unavailable)
    }

    #if DEBUG
        func testConcurrentWorkingCommitAfterSavedCommitNeverRegressesSavedRevision() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority, contextName: "first edit")
            XCTAssertEqual(dirty.workingRevision, 2)
            XCTAssertEqual(dirty.savedRevision, 1)

            // The edit captures working=2, saved=1. A save of working=2 then reaches disk first.
            let enteredWorking = expectation(description: "working commit captured dirty revisions")
            let allowWorking = Gate()
            await authority.testSetBeforeWorkingPersistence { workspaceID in
                guard workspaceID == fixture.workspaceID else { return }
                enteredWorking.fulfill()
                await allowWorking.wait()
            }

            let childSessionID = UUID()
            let nextDocument = try fixture.document("working-after-save", contextName: "first edit", addingAgentSession: childSessionID)
            let edit = DomainWorkspaceCommandEnvelope(
                operationID: UUID(),
                expectedWorkspaceRevision: dirty.workingRevision,
                conflictRecoveryPolicy: .failClosed,
                origin: .appMCP(connectionID: nil),
                command: .replaceWorkingDocument(nextDocument)
            )
            let workingTask = Task { await authority.execute(edit) }
            await fulfillment(of: [enteredWorking], timeout: 5)
            await authority.testSetBeforeWorkingPersistence(nil)

            let save = fixture.failClosedSave(at: dirty)
            let saved = await authority.execute(save)
            XCTAssertEqual(saved.disposition, .applied)
            XCTAssertEqual(saved.after, DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil))

            await allowWorking.release()
            let workingOutcome = await workingTask.value
            XCTAssertEqual(workingOutcome.disposition, .applied)
            XCTAssertEqual(
                workingOutcome.after,
                DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3),
                "Concurrent working commit must preserve the savedRevision committed before it acquired the file lock"
            )

            let liveSnapshot = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let live = try XCTUnwrap(liveSnapshot)
            XCTAssertEqual(live.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(live.document.contentDigest, nextDocument.contentDigest)

            let savedBytes = try Data(contentsOf: nextDocument.fileURL)
            let restarted = fixture.authority()
            let replayedSave = await restarted.execute(save)
            XCTAssertEqual(replayedSave.disposition, .deduplicated)
            XCTAssertEqual(replayedSave.after, saved.after)
            XCTAssertEqual(replayedSave.resultingDigest, saved.resultingDigest)
            XCTAssertEqual(try Data(contentsOf: nextDocument.fileURL), savedBytes)
            let replayedEdit = await restarted.execute(edit)
            XCTAssertEqual(replayedEdit.disposition, .deduplicated)
            XCTAssertEqual(replayedEdit.after, workingOutcome.after)
            let reloadedSnapshot = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let reloaded = try XCTUnwrap(reloadedSnapshot)
            XCTAssertEqual(reloaded.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(reloaded.document.contentDigest, nextDocument.contentDigest)
            let unchanged = reloaded.contexts.first { $0.metadata.identity.contextID == fixture.contextID }
            XCTAssertEqual(
                unchanged?.revisions,
                DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil, executionRevision: 1),
                "Only its name changed"
            )

            // Metadata edits compare disk with the live saved baseline. A stale one mistakes
            // this runtime's own save for an external change.
            let hidden = await authority.execute(fixture.command(.updateWorkspaceMetadata(
                workspaceID: fixture.workspaceID, patch: .init(isHiddenInMenus: .set(true))
            )))
            XCTAssertEqual(hidden.disposition, .applied, hidden.diagnostic ?? "")
        }

        func testWorkingEditOvertakingSaveIsNeverReplacedByCapturedBytes() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let edit = try fixture.document("newer", contextName: "keep me")
            let original = try Data(contentsOf: edit.fileURL)
            let entered = expectation(description: "save captured original working document")
            let gate = Gate()
            await authority.testSetBeforeSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            await authority.testSetBeforeSavedPersistence(nil)
            let newer = await authority.execute(fixture.command(.replaceWorkingDocument(edit)))
            await gate.release()
            let result = await save.value
            XCTAssertEqual(newer.disposition, .applied)
            XCTAssertEqual(result.errorCode, .stateConflict)
            XCTAssertEqual(result.diagnostic, "durable_save_revision_mismatch")
            XCTAssertEqual(result.workspace?.document.contentDigest, edit.contentDigest)
            XCTAssertEqual(try Data(contentsOf: edit.fileURL), original)
            let restarted = await fixture.authority().readySnapshot()
            XCTAssertEqual(restarted.workspaces.first?.document.contentDigest, edit.contentDigest)
            XCTAssertEqual(restarted.workspaces.first?.revisions, newer.after)
        }

        func testExternalSaveRecoveryDoesNotReplayOverAnInterveningLocalEdit() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let external = try fixture.document("external")
            let newer = try fixture.document("local", contextName: "unsaved")
            try external.documentBytes.write(to: external.fileURL, options: [.atomic])
            let entered = expectation(description: "save about to reconcile the external change")
            let gate = Gate()
            await authority.testSetBeforeExternalReconciliation { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))) }
            await fulfillment(of: [entered], timeout: 5)
            let edit = await authority.execute(fixture.command(.replaceWorkingDocument(newer)))
            await gate.release()
            let result = await save.value
            XCTAssertEqual(edit.disposition, .applied)
            XCTAssertEqual(result.errorCode, .stateConflict)
            XCTAssertEqual(result.workspace?.document.contentDigest, newer.contentDigest)
            XCTAssertEqual(result.workspace?.revisions, edit.after)
            XCTAssertEqual(try Data(contentsOf: external.fileURL), external.documentBytes)
        }

        func testLateSaveReceiptDescribesSavedBytesButPublishesCurrentDirtySnapshot() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority, contextName: "saved")
            let edit = try fixture.document("newer", contextName: "dirty")
            let captured = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            let entered = expectation(description: "save reached disk")
            let gate = Gate()
            await authority.testSetAfterSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = fixture.failClosedSave(at: dirty)
            let task = Task { await authority.execute(save) }
            await fulfillment(of: [entered], timeout: 5)
            let newer = await authority.execute(fixture.command(.replaceWorkingDocument(edit)))
            await gate.release()
            let result = await task.value
            XCTAssertEqual(newer.disposition, .applied)
            XCTAssertEqual(result.disposition, .applied)
            XCTAssertEqual(result.resultingDigest, captured?.document.contentDigest)
            XCTAssertEqual(result.after, DomainRevisionState(workingRevision: 2, savedRevision: 2, dirtyRevision: nil))
            let live = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertEqual(result.workspace, live)
            XCTAssertEqual(live?.document.contentDigest, edit.contentDigest)
            XCTAssertEqual(live?.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))
            XCTAssertEqual(
                live?.contexts.first?.revisions,
                DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3, executionRevision: 1),
                "Only its name changed"
            )
            let replay = await fixture.authority().execute(save)
            XCTAssertEqual(replay.disposition, .deduplicated)
            XCTAssertEqual(replay.after, result.after)
            XCTAssertEqual(replay.resultingDigest, result.resultingDigest)
        }

        func testUnpublishedSavedReceiptPreventsDuplicateWritesAndOperationIDReuse() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            let next = try fixture.document("competing")
            let entered = expectation(description: "receipt durable before actor publication")
            let gate = Gate()
            await authority.testSetAfterSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let command = fixture.failClosedSave(at: dirty)
            let save = Task { await authority.execute(command) }
            await fulfillment(of: [entered], timeout: 5)
            await authority.testSetAfterSavedPersistence(nil)
            let duplicate = await authority.execute(command)
            let different = await authority.execute(.init(
                operationID: command.operationID,
                origin: .appPresentation(windowID: 1),
                command: .replaceWorkingDocument(next)
            ))
            await gate.release()
            let completed = await save.value
            XCTAssertEqual(completed.disposition, .applied)
            XCTAssertEqual(duplicate.disposition, .deduplicated)
            XCTAssertEqual(duplicate.after, completed.after)
            XCTAssertEqual(different.errorCode, .operationIDCollision)
            let after = await fixture.authority().readySnapshot()
            XCTAssertEqual(after.workspaces.first?.document.contentDigest, completed.resultingDigest)
            XCTAssertEqual(after.workspaces.first?.revisions, completed.after)
        }

        func testLateSaveCompletionDoesNotResurrectDeletedWorkspace() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            let entered = expectation(description: "saved document committed before deletion")
            let gate = Gate()
            await authority.testSetAfterSavedPersistence { _ in
                entered.fulfill()
                await gate.wait()
            }
            let save = Task { await authority.execute(fixture.failClosedSave(at: dirty)) }
            await fulfillment(of: [entered], timeout: 5)
            let deleted = await authority.execute(fixture.command(.deleteWorkspace(workspaceID: fixture.workspaceID)))
            await gate.release()
            let result = await save.value
            XCTAssertEqual(deleted.disposition, .applied)
            XCTAssertEqual(result.disposition, .applied)
            XCTAssertNil(result.workspace)
            let live = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertNil(live)
            let restarted = await fixture.authority().readySnapshot()
            XCTAssertTrue(restarted.workspaces.isEmpty)
        }
    #endif

    func testConflictThatLoadsNewerContentsPublishesThem() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let known = try await fixture.makeDirty(authority)
        let external = try await fixture.authority().execute(
            fixture.command(.replaceWorkingDocument(fixture.document("external")))
        )
        XCTAssertEqual(external.disposition, .applied)
        _ = try await authority.registerReadDocument(fixture.document("older-routing"))

        let subscription = await authority.readySubscription()
        let stale = try await authority.execute(.init(
            operationID: UUID(), expectedWorkspaceRevision: known.workingRevision,
            conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
            command: .replaceWorkingDocument(fixture.document("stale"))
        ))
        XCTAssertEqual(stale.errorCode, .stateConflict)
        let published = await Self.publishedEvents(subscription, by: authority)
        XCTAssertEqual(published.map(\.kind), [.externalReloaded])
        XCTAssertEqual(published.first?.workspaceID, fixture.workspaceID)
        XCTAssertEqual(published.first?.revisions, external.after)
        XCTAssertNil(published.first?.origin, "no window owns contents another process wrote")
        let current = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(current?.document.contentDigest, external.resultingDigest)
        let routed = await authority.workspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(routed?.document.contentDigest, external.resultingDigest, "routing must not keep the older contents")
    }

    func testConflictThatFindsTheWorkspaceDeletedPublishesTheDeletion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        let known = try await fixture.makeDirty(authority)
        let deleted = await fixture.authority().execute(
            fixture.command(.deleteWorkspace(workspaceID: fixture.workspaceID))
        )
        XCTAssertEqual(deleted.disposition, .applied)

        let subscription = await authority.readySubscription()
        let stale = try await authority.execute(.init(
            operationID: UUID(), expectedWorkspaceRevision: known.workingRevision,
            conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
            command: .replaceWorkingDocument(fixture.document("stale"))
        ))
        XCTAssertEqual(stale.errorCode, .stateConflict)
        let published = await Self.publishedEvents(subscription, by: authority)
        XCTAssertEqual(published.map(\.kind), [.workspaceDeleted])
        XCTAssertEqual(published.first?.workspaceID, fixture.workspaceID)
        let current = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertNil(current)
    }

    func testConflictThatChangesNothingPublishesNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        _ = try await fixture.makeDirty(authority)
        // Another process adds an unrelated workspace, so only the catalog revision has moved.
        let unrelated = Fixture(sharing: fixture)
        let added = try await fixture.authority().execute(
            unrelated.command(.createWorkspace(unrelated.document("unrelated")))
        )
        XCTAssertEqual(added.disposition, .applied)

        let subscription = await authority.readySubscription()
        let before = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
        let conflict = await authority.execute(
            fixture.command(.deleteWorkspace(workspaceID: fixture.workspaceID))
        )
        XCTAssertEqual(conflict.diagnostic, "durable_delete_conflict", "the refresh must have run")
        XCTAssertEqual(conflict.catalogRevision, added.catalogRevision)
        let published = await Self.publishedEvents(subscription, by: authority)
        XCTAssertEqual(published.map(\.kind), [])
        let after = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
        XCTAssertEqual(after?.document, before?.document)
        XCTAssertEqual(after?.revisions, before?.revisions)
    }

    #if DEBUG
        /// A save needs no catalog turn, so it can finish while another command's conflict read is running.
        func testSaveFinishingDuringAConflictReadIsNotReplacedByWhatWasRead() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            let dirty = try await fixture.makeDirty(authority)
            // Another process adds an unrelated workspace, so the delete below loses its catalog check.
            let unrelated = Fixture(sharing: fixture)
            let added = try await fixture.authority().execute(
                unrelated.command(.createWorkspace(unrelated.document("unrelated")))
            )
            XCTAssertEqual(added.disposition, .applied)

            let subscription = await authority.readySubscription()
            await authority.testSetAfterConflictRefreshRead { _ in
                let saved = await authority.execute(
                    fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID))
                )
                XCTAssertEqual(saved.disposition, .applied)
            }
            let conflict = await authority.execute(
                fixture.command(.deleteWorkspace(workspaceID: fixture.workspaceID))
            )
            await authority.testSetAfterConflictRefreshRead(nil)

            let clean = DomainRevisionState(
                workingRevision: dirty.workingRevision, savedRevision: dirty.workingRevision, dirtyRevision: nil
            )
            XCTAssertEqual(conflict.diagnostic, "durable_delete_conflict", "the refresh must have run")
            XCTAssertEqual(conflict.after, clean, "the losing command must report the newer state")
            XCTAssertEqual(conflict.workspace?.revisions, clean)
            let current = await authority.canonicalWorkspaceSnapshot(fixture.workspaceID)
            XCTAssertEqual(current?.revisions, clean)
            let published = await Self.publishedEvents(subscription, by: authority)
            XCTAssertEqual(published.map(\.kind), [.savedDocumentCommitted])
        }
    #endif

    func testWorkspaceFoundUnavailableDuringAReloadIsAnnouncedOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        _ = try await fixture.makeDirty(authority)
        let other = fixture.authority()
        let missing = Fixture(sharing: fixture)
        let document = try missing.document("missing")
        let created = await other.execute(missing.command(.createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        try FileManager.default.removeItem(at: document.fileURL.deletingLastPathComponent())

        let subscription = await authority.readySubscription()
        _ = await authority.reloadExternalChanges()
        let unavailable = await authority.snapshot().unavailableWorkspaceIDs
        XCTAssertEqual(unavailable, [missing.workspaceID])
        // A second change makes the next reload read the whole catalog and find the same gap again.
        let readable = Fixture(sharing: fixture)
        let added = try await other.execute(readable.command(.createWorkspace(readable.document("readable"))))
        XCTAssertEqual(added.disposition, .applied)
        _ = await authority.reloadExternalChanges()

        let published = await Self.publishedEvents(subscription, by: authority)
        XCTAssertEqual(published.map(\.kind), [.degraded, .externalReloaded])
        XCTAssertEqual(published.map(\.workspaceID), [missing.workspaceID, readable.workspaceID])
    }

    /// A save and a lost write each learn the newest catalog revision while reading only their own workspace.
    func testWorkOnOneWorkspaceDoesNotHideAnotherWorkspacesDeletion() async throws {
        for losesWrite in [true, false] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let other = fixture.authority()
            let second = Fixture(sharing: fixture)
            let created = try await other.execute(second.command(.createWorkspace(second.document("second"))))
            XCTAssertEqual(created.disposition, .applied)
            _ = await authority.reloadExternalChanges()
            let known = await authority.canonicalWorkspaceSnapshot(second.workspaceID)
            XCTAssertNotNil(known)
            let deleted = await other.execute(second.command(.deleteWorkspace(workspaceID: second.workspaceID)))
            XCTAssertEqual(deleted.disposition, .applied)

            let own = await authority.execute(fixture.command(
                losesWrite ? .deleteWorkspace(workspaceID: fixture.workspaceID) : .saveWorkspaceDocument(workspaceID: fixture.workspaceID)
            ))
            XCTAssertEqual(own.disposition, losesWrite ? .conflict : .applied)
            let subscription = await authority.readySubscription()
            _ = await authority.reloadExternalChanges()
            let published = await Self.publishedEvents(subscription, by: authority)
            XCTAssertEqual(published.map(\.kind), [.workspaceDeleted], "losesWrite: \(losesWrite)")
            XCTAssertEqual(published.map(\.workspaceID), [second.workspaceID], "losesWrite: \(losesWrite)")
        }
    }

    func testDeletionOfAnUnavailableWorkspaceIsAnnouncedOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let authority = fixture.authority()
        _ = try await fixture.makeDirty(authority)
        let other = fixture.authority()
        let missing = Fixture(sharing: fixture)
        let document = try missing.document("missing")
        let created = await other.execute(missing.command(.createWorkspace(document)))
        XCTAssertEqual(created.disposition, .applied)
        try FileManager.default.removeItem(at: document.fileURL.deletingLastPathComponent())
        _ = await authority.reloadExternalChanges()
        let unavailable = await authority.snapshot().unavailableWorkspaceIDs
        XCTAssertEqual(unavailable, [missing.workspaceID])

        let subscription = await authority.readySubscription()
        let deleted = await other.execute(missing.command(.deleteWorkspace(workspaceID: missing.workspaceID)))
        XCTAssertEqual(deleted.disposition, .applied)
        _ = await authority.reloadExternalChanges()
        _ = await authority.reloadExternalChanges()

        let published = await Self.publishedEvents(subscription, by: authority)
        XCTAssertEqual(published.map(\.kind), [.workspaceDeleted])
        XCTAssertEqual(published.map(\.workspaceID), [missing.workspaceID])
        let remaining = await authority.snapshot().unavailableWorkspaceIDs
        XCTAssertEqual(remaining, [])
    }

    #if DEBUG
        func testOlderReloadFinishingLastDoesNotBringBackADeletedWorkspace() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let other = fixture.authority()
            let removed = Fixture(sharing: fixture)
            let removedCreate = try await other.execute(removed.command(.createWorkspace(removed.document("removed"))))
            XCTAssertEqual(removedCreate.disposition, .applied)
            _ = await authority.reloadExternalChanges()
            let added = Fixture(sharing: fixture)
            let addedCreate = try await other.execute(added.command(.createWorkspace(added.document("added"))))
            XCTAssertEqual(addedCreate.disposition, .applied)

            let subscription = await authority.readySubscription()
            // The first reload has read the catalog. Before it applies that, a newer one runs to the end.
            await authority.testSetAfterCatalogReloadRead {
                await authority.testSetAfterCatalogReloadRead(nil)
                let deleted = await other.execute(
                    removed.command(.deleteWorkspace(workspaceID: removed.workspaceID))
                )
                XCTAssertEqual(deleted.disposition, .applied)
                _ = await authority.reloadExternalChanges()
            }
            _ = await authority.reloadExternalChanges()

            let restored = await authority.canonicalWorkspaceSnapshot(removed.workspaceID)
            XCTAssertNil(restored)
            let published = await Self.publishedEvents(subscription, by: authority)
            XCTAssertEqual(published.map(\.kind), [.workspaceDeleted, .externalReloaded])
            XCTAssertEqual(published.map(\.workspaceID), [removed.workspaceID, added.workspaceID])
        }

        func testOwnDeletionThatAReloadFindsFirstIsAnnouncedOnce() async throws {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let authority = fixture.authority()
            _ = try await fixture.makeDirty(authority)
            let subscription = await authority.readySubscription()
            await authority.testSetAfterDeletePersistence {
                _ = await authority.reloadExternalChanges()
            }
            let deleted = await authority.execute(
                fixture.command(.deleteWorkspace(workspaceID: fixture.workspaceID))
            )
            await authority.testSetAfterDeletePersistence(nil)
            XCTAssertEqual(deleted.disposition, .applied)

            let published = await Self.publishedEvents(subscription, by: authority)
            XCTAssertEqual(published.map(\.kind), [.workspaceDeleted])
            XCTAssertEqual(published.map(\.workspaceID), [fixture.workspaceID])
        }
    #endif

    /// Reads exactly the events published since `subscription`, so a missing one fails instead of hanging.
    private static func publishedEvents(
        _ subscription: DomainWorkspaceSnapshotSubscription,
        by authority: DomainWorkspaceContextAuthority
    ) async -> [DomainWorkspaceEvent] {
        let latest = await authority.snapshot().publicationSequence
        var events = subscription.events.makeAsyncIterator()
        var published: [DomainWorkspaceEvent] = []
        for _ in subscription.snapshot.publicationSequence ..< latest {
            guard let event = await events.next() else { break }
            published.append(event)
        }
        return published
    }

    func testLoadJournalReconcilesLaggedSavedRevisionFromSavedSidecar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (_, childDoc) = try await makeLaggedJournal(fixture)
        let restarted = DomainWorkspaceStore(authority: fixture.authority())
        _ = await restarted.snapshot()
        let healedSnapshot = await restarted.canonicalWorkspaceSnapshot(fixture.workspaceID)
        let healed = try XCTUnwrap(healedSnapshot)
        XCTAssertEqual(
            healed.revisions,
            DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3),
            "Loading a lagged journal must reconcile savedRevision from the matching saved-revision sidecar"
        )
        XCTAssertEqual(healed.document.contentDigest, childDoc.contentDigest)
    }

    func testLaggedJournalWithNewerSchemaStaysReadOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (url, childDoc) = try await makeLaggedJournal(fixture)
        let newBytes = try rewriteJSON(at: url) {
            $0["version"] = DomainWorkingJournal.schemaVersion + 1
            $0["futureField"] = "must survive"
        }

        let restarted = fixture.authority()
        let state = await restarted.readySnapshot()
        XCTAssertEqual(state.workspaces.first?.health, .degradedReadOnly(reason: "future_working_journal"))
        let result = await restarted.execute(fixture.command(.replaceWorkingDocument(childDoc)))
        XCTAssertEqual(result.disposition, .readOnly)
        XCTAssertEqual(try Data(contentsOf: url), newBytes)
    }

    func testLaggedJournalIgnoresSavedRevisionForAnotherWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (url, dirty) = try await makeLaggedJournal(fixture)
        let sidecar = url.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("revisions").appendingPathComponent(url.lastPathComponent)
        _ = try rewriteJSON(at: sidecar) { $0["workspaceID"] = UUID().uuidString }
        let state = await fixture.authority().readySnapshot()
        XCTAssertEqual(state.workspaces.first?.document.contentDigest, dirty.contentDigest)
        XCTAssertEqual(state.workspaces.first?.revisions, DomainRevisionState(workingRevision: 3, savedRevision: 1, dirtyRevision: 3))
    }

    private func rewriteJSON(at url: URL, change: (inout [String: Any]) throws -> Void) throws -> Data {
        let bytes = try Data(contentsOf: url)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        try change(&json)
        let updated = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        try updated.write(to: url, options: [.atomic])
        return updated
    }

    private func makeLaggedJournal(_ fixture: Fixture) async throws -> (URL, DomainWorkspaceDocument) {
        let authority = fixture.authority()
        let dirty = try await fixture.makeDirty(authority)
        let saved = await authority.execute(fixture.command(.saveWorkspaceDocument(workspaceID: fixture.workspaceID)))
        XCTAssertEqual(saved.disposition, .applied)
        XCTAssertEqual(saved.after?.savedRevision, dirty.workingRevision)

        let childDoc = try fixture.document("dirty-after-save", addingAgentSession: UUID())
        let updated = await authority.execute(fixture.command(.replaceWorkingDocument(childDoc)))
        XCTAssertEqual(updated.disposition, .applied)
        XCTAssertEqual(updated.after, DomainRevisionState(workingRevision: 3, savedRevision: 2, dirtyRevision: 3))

        // Simulate an already-regressed working journal on disk (savedRevision=1 < sidecar savedRevision=2
        // while savedDigest matches the saved sidecar), preserving the dirty working document.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: fixture.root, includingPropertiesForKeys: nil))
        let journalURL = try XCTUnwrap(enumerator.compactMap { $0 as? URL }.first {
            $0.lastPathComponent == "\(fixture.workspaceID.uuidString).json"
                && $0.deletingLastPathComponent().lastPathComponent == "working-journals"
        })
        _ = try rewriteJSON(at: journalURL) { json in
            var revisions = try XCTUnwrap(json["revisions"] as? [String: Any])
            revisions["savedRevision"] = 1
            json["revisions"] = revisions
        }
        return (journalURL, childDoc)
    }
}

private actor Gate {
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private struct Fixture {
    let root: URL
    let workspaceID = UUID()
    let contextID = UUID()
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AdmissionDiagnostics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// A second workspace in the same storage.
    init(sharing other: Fixture) {
        root = other.root
    }

    func authority(metrics: DomainRuntimeMetricsSink = .disabled) -> DomainWorkspaceContextAuthority {
        let configuration = DomainRuntimeConfiguration(
            mode: .app,
            profileIdentifier: "admission-diagnostics",
            storageDirectory: root,
            workspaceStorageDirectory: root.appendingPathComponent("Workspaces"),
            eventDirectory: root.appendingPathComponent("Events"),
            temporaryDirectory: root.appendingPathComponent("tmp"),
            externalReloadInterval: nil
        )
        let identity = DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 0, mode: .app, createdAt: Date())
        return .init(identity: identity, persistence: .init(configuration: configuration, identity: identity), metrics: metrics)
    }

    func command(_ command: DomainWorkspaceCommand) -> DomainWorkspaceCommandEnvelope {
        .init(operationID: UUID(), origin: .appPresentation(windowID: 1), command: command)
    }

    func failClosedSave(at revisions: DomainRevisionState) -> DomainWorkspaceCommandEnvelope {
        .init(
            operationID: UUID(), expectedWorkspaceRevision: revisions.workingRevision,
            conflictRecoveryPolicy: .failClosed, origin: .appPresentation(windowID: 1),
            command: .saveWorkspaceDocument(workspaceID: workspaceID)
        )
    }

    func document(_ name: String, contextName: String = "private-prompt", addingAgentSession sessionID: UUID? = nil) throws -> DomainWorkspaceDocument {
        var tabs = [["id": contextID.uuidString, "name": contextName]]
        if let sessionID {
            tabs.append(["id": UUID().uuidString, "name": "child-carrier", "activeAgentSessionID": sessionID.uuidString])
        }
        let object: [String: Any] = [
            "id": workspaceID.uuidString,
            "name": name,
            "schemaVersion": 1,
            "repoPaths": ["/private-repository"],
            "isSystemWorkspace": false,
            "composeTabs": tabs,
            "activeComposeTabID": contextID.uuidString
        ]
        return try .decode(
            documentBytes: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            fileURL: root.appendingPathComponent("Workspaces/\(workspaceID.uuidString)/workspace.json")
        )
    }

    func failAfterSaveIntent(
        _ authority: DomainWorkspaceContextAuthority,
        _ save: DomainWorkspaceCommandEnvelope,
        at fileURL: URL
    ) async throws {
        // Keep the canonical bytes readable for conflict checks. Only the document
        // directory is read-only, so the pending journal can land before the document write fails.
        let directory = fileURL.deletingLastPathComponent().path
        XCTAssertEqual(chmod(directory, 0o500), 0)
        defer { XCTAssertEqual(chmod(directory, 0o700), 0) }
        let failed = await authority.execute(save)
        XCTAssertEqual(failed.errorCode, .persistenceFailure, failed.diagnostic ?? "")
        let runtime = DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: "admission-diagnostics")
        let url = root.appendingPathComponent(runtime).appendingPathComponent("working-journals/\(workspaceID.uuidString).json")
        let journal = try JSONDecoder().decode(DomainWorkingJournal.self, from: Data(contentsOf: url))
        XCTAssertEqual(journal.pendingSave?.operationID, save.operationID)
    }

    func makeDirty(_ authority: DomainWorkspaceContextAuthority, contextName: String = "private-prompt") async throws -> DomainRevisionState {
        let created = try await authority.execute(command(.createWorkspace(document("saved-secret"))))
        XCTAssertEqual(created.disposition, .applied)
        let edited = try await authority.execute(command(.replaceWorkingDocument(document("working-secret", contextName: contextName))))
        XCTAssertEqual(edited.disposition, .applied)
        return try XCTUnwrap(edited.after)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
