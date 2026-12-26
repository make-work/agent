import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import XCTest

@AgentSessionActor
final class AgentSessionSaveRuntimeTests: XCTestCase {
    func testConfiguredFirstSaveAcknowledgesExactPayloadWithoutPresentation() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let prepared = try AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        let service = AgentSessionDataService()
        var phases: [AgentSessionRequiredSavePhase] = []
        let result = try await f.commit(prepared, phases: { phases.append($0) }) { payload, workspace, count in
            try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        guard case let .committed(receipt) = result else { return XCTFail("Configured payload must earn acknowledgment") }
        let saved = try await service.loadAgentSession(from: XCTUnwrap(receipt.payload.fileURL))
        XCTAssertEqual(saved.id, f.creation.bindingToken.bindingIdentity.sessionID)
        XCTAssertEqual(saved.workspaceID, f.workspace.id)
        XCTAssertEqual(saved.transcript, f.payload.transcript)
        XCTAssertEqual(saved.effectiveItemCount, 2)
        XCTAssertNotNil(saved.lastUserMessageAt)
        XCTAssertTrue(receipt.acknowledgedCreation)
        XCTAssertEqual(receipt.binding, f.session.currentRestorationBindingToken)
        XCTAssertEqual(receipt.writerIdentity, f.writer.identity)
        XCTAssertEqual(receipt.writerIdentity.workspaceID, f.workspace.id)
        XCTAssertEqual(receipt.writerIdentity.sessionID, saved.id)
        XCTAssertEqual(receipt.writerIdentity.restoration, receipt.binding)
        XCTAssertTrue(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(f.session.isDirty)
        XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned], "Terminal owner, not storage, publishes the final durable phase")
    }

    func testCreationAdmissionBecomesOrdinaryAdmissionOnlyAfterDurableAcknowledgement() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        XCTAssertEqual(try XCTUnwrap(f.writer.query()).commandRejection, .restorationUnavailable)
        let creationCommand = try f.writer.admitCommand(.creation(f.creation)).get()
        XCTAssertTrue(creationCommand.isCurrent)
        XCTAssertEqual(creationCommand.identity, f.writer.query()?.identity)
        let prepared = try AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        let service = AgentSessionDataService()
        let result = try await f.commit(prepared) { payload, workspace, count in
            try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        guard case let .committed(receipt) = result else { return XCTFail("Expected durable acknowledgement") }
        let command = try f.writer.admitCommand().get()
        XCTAssertEqual(command.identity, receipt.writerIdentity)
        XCTAssertTrue(command.isCurrent)
        f.scope.beginRetirement()
        XCTAssertFalse(command.isCurrent, "Retirement stops new commands, not originating persistence")
        XCTAssertTrue(f.writer.isCurrent)
        XCTAssertEqual(f.writer.query()?.commandRejection, .retiring)
        XCTAssertEqual(receipt.writerIdentity, command.identity, "Retirement cannot erase a completed receipt")
    }

    func testHeldFirstSaveRejectsConfigurationAndIncarnationChangesAfterDiskWrite() async throws {
        enum Change: CaseIterable { case configuration, name, rebind, request }
        for change in Change.allCases {
            let f = try Fixture()
            defer { f.cleanUp() }
            let prepared = try AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
            let entered = expectation(description: "Durable effect before \(change)")
            var release: CheckedContinuation<Void, Never>?
            var currentName = f.payload.name
            var savedURL: URL?
            let service = AgentSessionDataService()
            let work = Task { @AgentSessionActor in
                try await f.commit(prepared, name: { currentName }) { payload, workspace, count in
                    savedURL = try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                    await withCheckedContinuation { release = $0
                        entered.fulfill()
                    }
                    return try XCTUnwrap(savedURL)
                }
            }
            await fulfillment(of: [entered], timeout: 5)
            switch change {
            case .configuration: f.session.autoEditEnabled.toggle()
            case .name: currentName = "Renamed during save"
            case .rebind:
                let original = f.session.currentRestorationBindingToken
                f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: f.payload.id, workspaceID: f.workspace.id))
                XCTAssertNotEqual(f.session.currentRestorationBindingToken, original, "Same UUID must still exercise a new binding incarnation")
            case .request: f.session.saveRequestGeneration &+= 1
            }
            release?.resume()
            let result = try await work.value
            guard case .deferred = result else { return XCTFail("\(change) must refuse stale acknowledgment") }
            let saved = try await service.loadAgentSession(from: XCTUnwrap(savedURL))
            XCTAssertEqual(saved.name, f.payload.name)
            XCTAssertTrue(f.session.isDirty)
            XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        }
    }

    func testCancellationAfterWritePreservesCreatingAndDirtyState() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let prepared = try AgentSessionSaveRuntime.prepare(payload: f.payload, session: f.session, creation: .configured(f.creation))
        let service = AgentSessionDataService()
        var savedURL: URL?
        var phases: [AgentSessionRequiredSavePhase] = []
        do {
            _ = try await f.commit(prepared, phases: { phases.append($0) }) { payload, workspace, count in
                savedURL = try await service.saveAgentSession(payload, for: AgentSessionWorkspaceDescriptor(workspace), preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                throw CancellationError()
            }
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
        XCTAssertNotNil(savedURL)
        XCTAssertEqual(phases, [.writeMayHaveCommitted])
        XCTAssertTrue(f.session.isDirty)
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertNotNil(f.session.captureCreationRetryHandle())
    }

    func testUserAttachmentPromotesQueuedInactiveTranscriptRefresh() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        scope.persistence.presentation = .init(
            currentTabID: { nil },
            isActivelyPresenting: { _ in false },
            didRefreshDerivedState: { _ in },
            requestRefresh: { _ in },
            didCommit: { _, _, _ in }
        )

        session.beginRunAttempt(source: "test-background-refresh")
        session.runState = .running
        session.appendItem(.assistant("Background streaming", isStreaming: true))
        let delayedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let delayedGeneration = session.derivedTranscriptRefreshGeneration
        XCTAssertTrue(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)
        session.appendItem(.assistant("Another fragment", isStreaming: true))
        XCTAssertEqual(session.derivedTranscriptRefreshGeneration, delayedGeneration)
        XCTAssertFalse(delayedRefresh.isCancelled)

        let attachment = AgentFileAttachment(source: .localFile(path: "/fixture/notes.txt"), title: "notes.txt", kind: .text)
        session.appendItem(.user("Review the file", attachments: [attachment]))
        let promotedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(delayedRefresh.isCancelled)
        XCTAssertNotEqual(session.derivedTranscriptRefreshGeneration, delayedGeneration)
        XCTAssertFalse(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)

        await promotedRefresh.value
        await delayedRefresh.value
        XCTAssertEqual(session.transcript.turns.last?.request?.attachments, [attachment])
        XCTAssertNil(session.derivedTranscriptRefreshTask)
    }

    func testIdleAssistantCompletionPromotesQueuedInactiveTranscriptRefresh() async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        scope.persistence.presentation = .init(
            currentTabID: { nil },
            isActivelyPresenting: { _ in false },
            didRefreshDerivedState: { _ in },
            requestRefresh: { _ in },
            didCommit: { _, _, _ in }
        )

        session.appendItem(.user("Ordinary request"))
        await session.derivedTranscriptRefreshTask?.value
        let ownership = session.beginRunAttempt(source: "test-background-refresh")
        session.runState = .running
        session.appendItem(.assistant("In progress", isStreaming: true))
        let delayedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)

        session.endRunAttempt(ifCurrent: ownership, source: "test-background-refresh")
        session.runState = .idle
        let completion = AgentChatItem.assistant("Later ordinary completion")
        session.appendItem(completion)
        let promotedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        XCTAssertTrue(delayedRefresh.isCancelled)
        XCTAssertFalse(session.pendingDerivedTranscriptRefreshUsesLiveOutputDelay)

        await promotedRefresh.value
        await delayedRefresh.value
        XCTAssertEqual(session.transcript.turns.last?.conclusionActivityID, completion.id)
        XCTAssertNil(session.derivedTranscriptRefreshTask)
    }

    func testFailedAdmissionPreservesOnlyAnIndependentSaveOfTheSameDraft() async throws {
        enum Overlap: CaseIterable { case edit, replacement, none }
        for overlap in Overlap.allCases {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            defer { withExtendedLifetime(scope) {} }
            let persistence = scope.persistence
            let workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Admission")
            let tabID = UUID()
            let session = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
            session.initializeUnboundConversation()
            session.appendItem(.user("First"))
            scope.replaceSessions([tabID: session])
            let entered = expectation(description: "Admission held")
            var release: CheckedContinuation<Void, Never>?
            var admissions = 0
            persistence.debounce = {}
            persistence.composition = .withValues(
                workspace: workspace, isPreparedSavedHost: false,
                creationIsCurrent: { $0.session.creationHandleIsCurrent($0) },
                admitBinding: { draft in
                    admissions += 1
                    if admissions == 1 {
                        await withCheckedContinuation { release = $0
                            entered.fulfill()
                        }
                        return nil
                    }
                    let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
                    _ = draft.beginPersistentBindingTransition()
                    draft.installPersistentSessionBinding(.init(tabID: tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
                    return .init(sessionID: claim.sessionID, creation: draft.acceptFreshCreation(claim, workspaceID: workspace.id))
                }
            )
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            var writes = 0
            persistence.saver = { payload, _, _ in
                writes += 1
                try JSONEncoder().encode(payload).write(to: file)
                return file
            }
            persistence.scheduleSave(for: session)
            let first = try XCTUnwrap(session.saveDebounceTask)
            await fulfillment(of: [entered], timeout: 5)
            if overlap != .none {
                session.appendItem(.user("Second"))
                persistence.scheduleSave(for: session)
            }
            if overlap == .replacement {
                scope.replaceSessions([tabID: AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })])
            }
            release?.resume()
            await first.value
            await session.saveDebounceTask?.value
            XCTAssertEqual(admissions, overlap == .edit ? 2 : 1)
            XCTAssertEqual(writes, overlap == .edit ? 1 : 0)
            if overlap == .edit {
                let saved = try JSONDecoder().decode(AgentSession.self, from: Data(contentsOf: file))
                XCTAssertEqual(saved.effectiveItemCount, 2)
                XCTAssertEqual(saved.id, session.activeAgentSessionID)
                XCTAssertFalse(session.isDirty)
            } else {
                XCTAssertNil(scope.sessions[tabID]?.activeAgentSessionID)
                XCTAssertNil(scope.sessions[tabID]?.saveDebounceTask)
            }
        }
    }

    func testRequiredFirstSaveRetriesEditedQueueButNeverChangedConfiguration() async throws {
        for changesConfiguration in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let persistence = f.scope.persistence
            let session = f.session
            let edited = AgentQueuedDraft(text: "Updated draft", tags: [], workflow: nil)
            var writes: [AgentSession] = []
            persistence.composition = .withValues(
                workspace: f.workspace, isPreparedSavedHost: false,
                creationIsCurrent: { $0.session.creationHandleIsCurrent($0) },
                admitBinding: { draft in draft.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) } }
            )
            persistence.saver = { payload, _, _ in
                writes.append(payload)
                if writes.count == 1 {
                    session.composerState.recoveredQueue = [edited]
                    if changesConfiguration { session.autoEditEnabled.toggle() }
                    session.isDirty = true
                }
                return f.root.appendingPathComponent("session.json")
            }
            let result = await persistence.saveSessionCore(for: session.tabID, creationSave: .configured(f.creation))
            if changesConfiguration {
                XCTAssertEqual(writes.count, 1)
                XCTAssertFalse(session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertTrue(session.isDirty)
            } else {
                guard case .durablySaved = result else { return XCTFail("The first write lost only to an edit") }
                XCTAssertEqual(writes.count, 2)
                XCTAssertEqual(writes.last?.pendingComposerQueueRecovery, [edited])
                XCTAssertEqual(writes.first?.transcript, writes.last?.transcript)
                XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertFalse(session.isDirty)
            }
        }
    }

    func testRequiredFlushJoinsFirstSaveDuringBindingAdmission() async throws {
        try await checkFirstSaveOverlap(.required)
    }

    func testPeriodicSaveFollowsFirstSaveDuringBindingAdmission() async throws {
        try await checkFirstSaveOverlap(.periodic)
    }

    func testQuitJoinsFirstSaveAndWritesOnlyTheLaterEdit() async throws {
        try await checkFirstSaveOverlap(.quitting)
    }

    private func checkFirstSaveOverlap(_ kind: AgentSessionSaveKind) async throws {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        defer { withExtendedLifetime(scope) {} }
        let persistence = scope.persistence
        let workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "First save")
        let tabID = UUID()
        let session = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        session.initializeUnboundConversation()
        session.setItemsSilently([.user("First message", sequenceIndex: 0)], reason: .persistedSessionHydration)
        session.nextSequenceIndex = 1
        session.isDirty = true
        scope.replaceSessions([tabID: session])
        let entered = expectation(description: "First save suspended before binding")
        var release: CheckedContinuation<Void, Never>?
        var admissions = 0
        var writes: [AgentSession] = []
        let queued = AgentQueuedDraft(text: "Next message", tags: [], workflow: nil)
        persistence.debounce = {}
        persistence.composition = .withValues(
            workspace: workspace, isPreparedSavedHost: false,
            creationIsCurrent: { $0.session.creationHandleIsCurrent($0) },
            admitBinding: { draft in
                if let id = draft.activeAgentSessionID { return .init(sessionID: id, creation: nil) }
                admissions += 1
                guard admissions == 1 else { return nil }
                await withCheckedContinuation { continuation in
                    release = continuation
                    entered.fulfill()
                }
                XCTAssertFalse(Task.isCancelled)
                let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
                _ = draft.beginPersistentBindingTransition()
                draft.installPersistentSessionBinding(.init(tabID: tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
                let creation = draft.acceptFreshCreation(claim, workspaceID: workspace.id)
                return .init(sessionID: claim.sessionID, creation: creation)
            }
        )
        persistence.saver = { payload, _, _ in
            writes.append(payload)
            return FileManager.default.temporaryDirectory.appendingPathComponent("\(payload.id).json")
        }
        persistence.presentation = .init(
            currentTabID: { nil }, isActivelyPresenting: { _ in false },
            didRefreshDerivedState: { _ in }, requestRefresh: { _ in },
            didCommit: { current, receipt, _ in
                // Only the overlapping request can save this edit, made after the first snapshot.
                if receipt.acknowledgedCreation {
                    current.composerState.recoveredQueue = [queued]
                    current.isDirty = true
                }
            }
        )
        persistence.scheduleSave(for: session)
        let first = try XCTUnwrap(session.saveDebounceTask)
        await fulfillment(of: [entered], timeout: 5)
        let secondStarted = expectation(description: "Overlapping request entered persistence")
        let second = Task { @AgentSessionActor in
            secondStarted.fulfill()
            switch kind {
            case .quitting:
                await persistence.finishSavesForQuit()
                XCTAssertFalse(session.isDirty)
                XCTAssertEqual(writes.count, 2)
            case .required:
                try await persistence.flushSaveRequired(for: tabID, workspaceID: workspace.id).get()
            case .periodic:
                guard case .deferred = await persistence.saveSessionCore(for: tabID, kind: .periodic) else {
                    return XCTFail("Periodic overlap must coalesce into a follow-up")
                }
            }
        }
        await fulfillment(of: [secondStarted], timeout: 5)
        release?.resume()
        await first.value
        try await second.value
        await session.saveDebounceTask?.value
        let id = try XCTUnwrap(session.activeAgentSessionID)
        XCTAssertEqual(admissions, 1)
        XCTAssertEqual(session.bindingTransitionGeneration, 1)
        XCTAssertEqual(writes.map(\.id), [id, id])
        XCTAssertEqual(writes.first?.effectiveItemCount, 1)
        XCTAssertEqual(writes.last?.pendingComposerQueueRecovery, [queued])
        XCTAssertEqual(writes.last?.transcript, writes.first?.transcript)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(session.isDirty)
    }

    func testSaveQueueCoalescesAndDrainsIndependentlyOfPresentation() async {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let queue = scope.saveQueue
        let id = UUID()
        let other = UUID()
        XCTAssertTrue(queue.begin(sessionID: id))
        XCTAssertFalse(queue.begin(sessionID: id))
        XCTAssertFalse(queue.begin(sessionID: id))
        XCTAssertTrue(queue.begin(sessionID: other), "Different session IDs do not serialize unrelated effects")
        let waiting = expectation(description: "Waiter started")
        var completed = false
        let waiter = Task { @AgentSessionActor in
            waiting.fulfill()
            await queue.waitForInFlightSave(sessionID: id)
            completed = true
        }
        await fulfillment(of: [waiting], timeout: 5)
        waiter.cancel()
        XCTAssertFalse(completed, "Cancellation is not a writer drain receipt")
        XCTAssertFalse(queue.finish(sessionID: other))
        XCTAssertTrue(queue.finish(sessionID: id), "All overlapping saves coalesce into one follow-up")
        await waiter.value
        XCTAssertTrue(completed)
        XCTAssertTrue(queue.inFlightSessionIDs.isEmpty)
        XCTAssertTrue(queue.begin(sessionID: id))
        XCTAssertFalse(queue.finish(sessionID: id), "Follow-up request was consumed by completion")
        XCTAssertTrue(queue.begin(sessionID: id))
        XCTAssertFalse(queue.begin(sessionID: id))
        queue.discardFollowUp(sessionID: id)
        XCTAssertTrue(queue.inFlightSessionIDs.contains(id), "Deletion withdraws retry intent, not in-flight effects")
        XCTAssertFalse(queue.finish(sessionID: id))
    }

    func testValueBasedPersistenceCompositionSavesQueuedDraftWithoutPresentation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M3W1DValueSave-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Value save", customStoragePath: root)
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspace.id))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.runState = .completed
        session.setItemsSilently([
            AgentChatItem(kind: .user, text: "Persist via value composition", sequenceIndex: 0),
            AgentChatItem(kind: .assistant, text: "Saved without window callbacks", sequenceIndex: 1)
        ], reason: .persistedSessionHydration)
        session.nextSequenceIndex = 2
        let queued = AgentQueuedDraft(text: "Queued follow-up", tags: [], workflow: nil)
        session.composerState.recoveredQueue = [queued]
        session.isDirty = true
        scope.replaceSessions([session.tabID: session])

        let service = AgentSessionDataService()
        scope.persistence.saver = { payload, target, count in
            try await service.saveAgentSession(
                payload, for: AgentSessionWorkspaceDescriptor(target),
                preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
        }
        scope.persistence.composition = .withValues(
            workspace: workspace,
            displayName: "Value composition",
            isSuppressed: false,
            bypassesSuppression: false,
            isPreparedSavedHost: true,
            creationIsCurrent: { _ in false },
            admitBinding: { current in
                current.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) }
            },
            canonicalStorage: .init(workspaceID: workspace.id) { id in
                id == workspace.id ? workspace : nil
            },
            canonicalDisplayName: { _, _ in "Canonical title" }
        )

        try await scope.persistence.flushSaveRequired(for: session.tabID, workspaceID: workspace.id).get()
        XCTAssertFalse(session.isDirty)
        let maybeLoaded = try await service.loadAgentSession(id: sessionID, for: workspace)
        let loaded = try XCTUnwrap(maybeLoaded)
        XCTAssertEqual(loaded.name, "Canonical title")
        XCTAssertEqual(loaded.pendingComposerQueueRecovery, [queued])
    }

    /// Holds the main thread while persistence saves and reloads a session with queued recovery.
    @MainActor
    func testPersistenceSaveCompletesWhileMainThreadIsBlocked() async throws {
        try XCTSkipUnless(AgentSessionActor.isRunningOffMain, "This launch runs sessions on the main thread")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M3W1DBlockedMain-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Off-main save", customStoragePath: root)
        let service = AgentSessionDataService()
        let setup = await Self.prepareBlockedMainSaveFixture(workspace: workspace, service: service)

        final class OutcomeBox: @unchecked Sendable {
            var saveResult: Result<Void, AgentSessionPersistenceFailure>?
            var loadedName: String?
            var loadedQueueTexts: [String]?
        }
        let box = OutcomeBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.saveResult = await setup.persistence.flushSaveRequired(for: setup.tabID, workspaceID: workspace.id)
            if let loaded = try? await service.loadAgentSession(id: setup.sessionID, for: workspace) {
                box.loadedName = loaded.name
                box.loadedQueueTexts = loaded.pendingComposerQueueRecovery?.map(\.text)
            }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        withExtendedLifetime((setup.store, setup.scope)) {}
        if case let .failure(error) = box.saveResult {
            XCTFail("Off-main save failed: \(error.message)")
        } else {
            XCTAssertNotNil(box.saveResult)
        }
        XCTAssertEqual(box.loadedName, "Off-main save")
        XCTAssertEqual(box.loadedQueueTexts, ["Keep queued text off main"])
    }

    private static func prepareBlockedMainSaveFixture(
        workspace: AgentSessionWorkspaceDescriptor,
        service: AgentSessionDataService
    ) -> (
        store: AgentSessionRuntimeStore,
        scope: AgentSessionRuntimeStore.Scope,
        persistence: AgentSessionPersistenceRuntime,
        tabID: UUID,
        sessionID: UUID
    ) {
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope = store.makeScope()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let sessionID = UUID()
        let tabID = session.tabID
        session.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspace.id))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.hasLoadedPersistedState = true
        session.runState = .completed
        session.setItemsSilently([
            AgentChatItem(kind: .user, text: "Persist off main", sequenceIndex: 0),
            AgentChatItem(kind: .assistant, text: "Completed off main", sequenceIndex: 1)
        ], reason: .persistedSessionHydration)
        session.nextSequenceIndex = 2
        let queued = AgentQueuedDraft(text: "Keep queued text off main", tags: [], workflow: nil)
        session.composerState.recoveredQueue = [queued]
        session.isDirty = true
        scope.replaceSessions([tabID: session])

        let persistence = scope.persistence
        persistence.saver = { payload, target, count in
            try await service.saveAgentSession(
                payload, for: AgentSessionWorkspaceDescriptor(target),
                preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
        }
        persistence.composition = .withValues(
            workspace: workspace,
            displayName: "Off-main save",
            isSuppressed: false,
            creationIsCurrent: { _ in false },
            admitBinding: { current in
                current.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) }
            },
            canonicalStorage: .init(workspaceID: workspace.id) { id in
                id == workspace.id ? workspace : nil
            },
            canonicalDisplayName: { _, _ in "Off-main save" }
        )
        return (store, scope, persistence, tabID, sessionID)
    }

    @AgentSessionActor
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("M9SaveRuntime-\(UUID())")
        let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
        let scope: AgentSessionRuntimeStore.Scope
        let workspace: AgentSessionWorkspaceDescriptor
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let creation: AgentSessionCreationHandle
        let writer: AgentSessionRuntimeStore.Writer
        let payload: AgentSession
        let token: AgentSessionSaveCommitToken

        init() throws {
            workspace = AgentSessionWorkspaceDescriptor(id: UUID(), name: "Runtime save", customStoragePath: root)
            scope = store.makeScope()
            let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
            creation = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspace.id))
            scope.replaceSessions([session.tabID: session])
            guard case let .unique(resolved) = store.resolveWriter(workspaceID: workspace.id, sessionID: claim.sessionID) else {
                throw NSError(domain: "M9SaveRuntime", code: 1)
            }
            writer = resolved
            session.runState = .completed
            session.setItemsSilently([
                AgentChatItem(kind: .user, text: "Persist this exact request", sequenceIndex: 0),
                AgentChatItem(kind: .assistant, text: "And its response", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            session.nextSequenceIndex = 2
            let preparation = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: session, isActiveOwnedForSave: false,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "none"
            )
            payload = AgentSessionPayloadBuilder.makePayload(
                session: session, sessionID: claim.sessionID, workspaceID: workspace.id, name: "Runtime save",
                snapshot: preparation.snapshot
            )
            token = .init(
                tabID: session.tabID,
                sessionIdentity: ObjectIdentifier(session),
                workspaceID: workspace.id,
                workspaceDirectoryPath: WorkspaceSessionSidecarMigration.workspaceDirectory(
                    for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
                ).standardizedFileURL.path,
                binding: resolved.binding,
                bindingTransitionGeneration: session.bindingTransitionGeneration,
                sourceItemsRevision: session.sourceItemsRevision,
                persistenceMutationGeneration: session.persistenceMutationGeneration,
                saveRequestGeneration: session.saveRequestGeneration
            )
        }

        func commit(
            _ prepared: AgentSessionSaveRuntime.PreparedWrite,
            name: AgentSessionSaveRuntime.CurrentNameProvider? = nil,
            phases: AgentSessionPayloadWriter.PhaseObserver? = nil,
            saver: AgentSessionPayloadWriter.Saver
        ) async throws -> AgentSessionSaveRuntime.Outcome {
            try await AgentSessionSaveRuntime.commit(
                prepared, workspace: workspace, canonicalItemCount: payload.effectiveItemCount, writer: writer, token: token,
                storageIsCurrent: { true }, currentName: name ?? { payload.name }, observingPhase: phases, saver: saver
            )
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
