import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptShared
import XCTest

@AgentSessionActor
final class AgentSessionPersistenceRuntimeTests: XCTestCase {
    func testExternalInputMetadataSurvivesCanonicalDiskSaveAndReload() async throws {
        let fixture = try Fixture(canonicalOnly: true)
        defer { fixture.cleanUp() }
        let metadata = AgentExternalInputMetadata(origin: .externalClient, clientLabel: "Launcher", context: "reference <x>")
        let input = AgentChatItem.user("plain body", sequenceIndex: 0, externalInputMetadata: metadata, dispatchedProviderText: "prepared provider input")
        fixture.session.setItemsSilently([input, .assistant("done", sequenceIndex: 1)], reason: .persistedSessionHydration)
        fixture.session.isDirty = true
        fixture.scope.persistence.saver = { payload, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        try await fixture.scope.persistence.flushSaveRequired(for: fixture.session.tabID, workspaceID: fixture.placement.workspace.id).get()
        let id = try XCTUnwrap(fixture.session.activeAgentSessionID)
        let loaded = try await AgentSessionDataService.shared.loadAgentSession(id: id, for: fixture.placement.workspace)
        let transcript = try XCTUnwrap(loaded?.transcript)
        let restored = try XCTUnwrap(AgentTranscriptIO.flattenFullTranscript(transcript).first { $0.kind == .user })
        XCTAssertEqual(restored.id, input.id)
        XCTAssertEqual(restored.text, input.text)
        XCTAssertEqual(restored.externalInputMetadata, metadata)
        XCTAssertTrue(restored.hasNonLocalProvenance)
        XCTAssertNil(restored.userInputOrigin)
        XCTAssertNil(restored.dispatchedProviderText, "Canonical replay must safely drop an unavailable prepared payload")
    }

    func testConcurrentSourceBurstsCoalesceAndDoNotRearmIdleSessions() async throws {
        let fixtures = try (0 ..< 3).map { _ in try Fixture() }
        let gate = TestReleaseFence(name: "streaming burst debounce")
        defer {
            gate.release()
            fixtures.forEach { $0.cleanUp() }
        }
        var writes: [UUID: Int] = [:]
        for fixture in fixtures {
            fixture.session.hasLoadedPersistedState = true
            fixture.session.runState = .running
            fixture.scope.observation.install(on: fixture.session)
            fixture.scope.persistence.debounce = { await gate.enterAndWait() }
            fixture.scope.persistence.saver = { payload, workspace, count in
                writes[payload.id, default: 0] += 1
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }
        }
        for delta in 0 ..< 30 {
            for fixture in fixtures {
                fixture.session.appendItem(.init(kind: .assistant, text: "Stream delta \(delta)", sequenceIndex: delta + 2))
            }
            await Task.yield()
        }
        let pending = try fixtures.map { try XCTUnwrap($0.session.saveDebounceTask) }
        gate.release()
        for task in pending {
            await task.value
        }
        for fixture in fixtures {
            let sessionID = try XCTUnwrap(fixture.session.activeAgentSessionID)
            XCTAssertEqual(writes[sessionID], 1, "All deltas must share one source debounce")
            XCTAssertFalse(fixture.session.isDirty)
            XCTAssertNil(fixture.session.saveDebounceTask, "An idle session must not retain/rearm a save loop")
            XCTAssertFalse(fixture.scope.persistence.queue.hasPendingSave(sessionID: sessionID))
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: fixture.placement.workspace)
            XCTAssertEqual(saved?.effectiveItemCount, 32, "Coalescing must retain every delta")
        }
    }

    /// Output that never pauses must not keep a returned message out of the chat's file.
    func testConstantOutputCannotPostponeASaveForever() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var written: [AgentSession] = []
        f.session.hasLoadedPersistedState = true
        f.session.runState = .running
        f.scope.observation.install(on: f.session)
        f.scope.persistence.debounce = { try await Task.sleep(for: .seconds(60)) }
        f.scope.persistence.saver = { payload, workspace, count in
            written.append(payload)
            return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        f.scope.drafts.restore(tabID: f.session.tabID, text: "Returned", message: "", strategy: .prependAlways)
        let deadline = try XCTUnwrap(f.session.saveDeadline)
        f.session.appendItem(.init(kind: .assistant, text: "More output", sequenceIndex: 2))
        XCTAssertEqual(f.session.saveDeadline, deadline, "New output must not move the deadline")

        // Less time is left than one pause takes, so the save must not wait for a whole pause.
        f.session.saveDeadline = .now + .milliseconds(100)
        f.session.appendItem(.init(kind: .assistant, text: "Even more output", sequenceIndex: 3))
        await f.session.saveDebounceTask?.value
        XCTAssertEqual(written.map { $0.pendingComposerQueueRecovery?.map(\.text) }, [["Returned"]])
        XCTAssertNil(f.session.saveDeadline, "The next change starts a new wait")
    }

    /// A chat whose agent is running, and the messages in every save of it.
    @AgentSessionActor
    private final class RunningChat {
        let f: Fixture
        var written: [[String]] = []
        var writtenNames: [String] = []
        var onWorkspaceRead: () -> Void = {}
        var onWrite: () -> Void = {}
        /// The save prepares its transcript after this check, without a suspension in between.
        var onAdmission: () -> String? = { nil }

        init(observesOutput: Bool = true) throws {
            f = try Fixture(canonicalOnly: true)
            f.session.hasLoadedPersistedState = true
            f.session.runState = .running
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: f.session)
            if observesOutput { f.scope.observation.install(on: f.session) }
            let persistence = f.scope.persistence
            let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
            persistence.debounce = { [weak persistence] in
                while persistence?.queue.inFlightSessionIDs.contains(sessionID) == true {
                    await Task.yield()
                }
            }
            persistence.saver = { [unowned self] payload, workspace, count in
                let transcript = try XCTUnwrap(payload.transcript)
                written.append(AgentTranscriptIO.flattenFullTranscript(transcript).map(\.text))
                writtenNames.append(payload.name)
                onWrite()
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }
            let workspace = f.placement.workspace
            persistence.composition?.canonicalStorage = .init(workspaceID: workspace.id) { [unowned self] _ in
                await AgentSessionActor.run { self.onWorkspaceRead() }
                return workspace
            }
            persistence.composition?.saveAdmission = { [unowned self] _ in onAdmission() }
        }

        func append(_ text: String, kind: AgentChatItemKind = .assistant) {
            f.session.appendItem(.init(kind: kind, text: text, sequenceIndex: f.session.items.count))
        }

        func assertSaved(_ newMessages: [String], line: UInt = #line) async throws {
            try await f.assertSaved(
                name: f.placement.tabName, messages: ["Persist me without a window", "A real saved response"] + newMessages, line: line
            )
        }
    }

    func testOutputDuringEveryStorageCheckCannotStopAPeriodicSave() async throws {
        let chat = try RunningChat()
        defer { chat.f.cleanUp() }
        var output = ["Output 0"]
        var readsBeforeFirstWrite = 0
        chat.onWorkspaceRead = {
            guard chat.written.isEmpty else { return }
            readsBeforeFirstWrite += 1
            output.append("Output \(output.count)")
            chat.append(output[output.count - 1])
        }

        chat.append(output[0])
        try await chat.f.settleSaves()

        XCTAssertEqual(readsBeforeFirstWrite, 2, "The first attempt writes: one read to prepare it and one to check it")
        XCTAssertEqual(chat.written.first?.contains("Output 0"), true)
        XCTAssertFalse(chat.f.session.isDirty)
        try await chat.assertSaved(output)
    }

    func testOlderSaveHeldInAWorkspaceReadNeverReplacesANewerOne() async throws {
        for renamesMeanwhile in [false, true] {
            let chat = try RunningChat()
            defer { chat.f.cleanUp() }
            let f = chat.f
            let tabID = f.session.tabID
            f.placement.workspace.composeTabs = [ComposeTabState(id: tabID, name: "First name")]
            try f.placement.writeDocument()
            let read = TestReleaseFence(name: "older save checks its workspace before writing")
            defer { read.release() }
            let preparedFlag = SendableFlagBox()
            var hasHeldASave = false
            f.scope.persistence.composition?.canonicalDisplayName = { workspace, tabID in
                preparedFlag.set()
                return (workspace as? WorkspaceModel)?.composeTabs.first { $0.id == tabID }?.name
            }
            f.scope.persistence.composition?.canonicalStorage = .init(workspaceID: f.placement.workspace.id, snapshot: { _ in
                let snapshot = try? await f.placement.snapshot()
                if preparedFlag.get(), !hasHeldASave {
                    hasHeldASave = true
                    await read.enterAndWait()
                }
                return snapshot
            })

            chat.append("Older output")
            await read.waitUntilEntered()
            chat.append("Newer output")
            if renamesMeanwhile {
                f.placement.workspace.composeTabs[0].name = "Second name"
                try f.placement.writeDocument()
            }
            // Only the older save is held, so without the queue this one would be written first.
            _ = await f.scope.persistence.saveSession(for: tabID)
            read.release()
            try await f.settleSaves()

            let name = renamesMeanwhile ? "Second name" : "First name"
            XCTAssertEqual(Set(chat.writtenNames), [name], "A save prepared with an older name must not be written")
            XCTAssertEqual(chat.written.map(\.count), chat.written.map(\.count).sorted(), "A later write must not have less output")
            try await f.assertSaved(
                name: name, messages: ["Persist me without a window", "A real saved response", "Older output", "Newer output"]
            )
        }
    }

    /// The test holds the main thread, so a read that needs it can only time out.
    @MainActor
    func testSaveDecodesTheNewestWorkspaceOffTheMainThread() async throws {
        let (f, older, newer, workspaceID) = try await AgentSessionActor.run {
            let f = try Fixture()
            let older = try f.placement.snapshot()
            f.placement.workspace.name = "Renamed during the first decode"
            let newer = try f.placement.snapshot()
            return (f, older, newer, f.placement.workspace.id)
        }
        addTeardownBlock {
            await AgentSessionActor.run { f.cleanUp() }
        }
        let reads = Reads()
        let storage = AgentSessionPersistenceRuntime.CanonicalStorage(
            workspaceID: workspaceID, snapshot: { @Sendable _ in reads.next() == 1 ? older : newer }
        )
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            reads.name = await storage.readWorkspace(workspaceID)?.name
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(reads.name, "Renamed during the first decode")
    }

    /// Thread-safe boolean flag for `@Sendable` storage test closures.
    private final class SendableFlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }

        func get() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Used by one task at a time.
    private final class Reads: @unchecked Sendable {
        private var count = 0
        var name: String?
        func next() -> Int {
            count += 1
            return count
        }
    }

    func testSecondStructuralChangeInARowGetsACompleteSave() async throws {
        let chat = try RunningChat()
        defer { chat.f.cleanUp() }
        var hasReadWorkspace = false
        var arrived: [String] = []
        chat.onWorkspaceRead = { hasReadWorkspace = true }
        chat.onAdmission = {
            guard hasReadWorkspace, arrived.count < 2 else { return nil }
            hasReadWorkspace = false
            arrived.append("Message \(arrived.count)")
            chat.append(arrived[arrived.count - 1], kind: .user)
            return nil
        }

        chat.append("Output")
        try await chat.f.settleSaves()

        XCTAssertEqual(arrived.count, 2)
        XCTAssertEqual(chat.written.count, 1, "The first save is put off and the second one writes everything")
        XCTAssertFalse(chat.f.session.isDirty)
        try await chat.assertSaved(["Output"] + arrived)
    }

    func testQuitSavesAChatWhoseProviderKeepsSendingOutput() async throws {
        let chat = try RunningChat(observesOutput: false)
        defer { chat.f.cleanUp() }
        // Quitting must not depend on the follow-up save.
        chat.f.scope.persistence.debounce = { try await Task.sleep(for: .seconds(60)) }
        var refusals = 1
        chat.onAdmission = {
            defer { refusals -= 1 }
            return refusals > 0 ? "Refused once" : nil
        }
        chat.append("Before quitting")
        chat.onWorkspaceRead = { chat.append("Late") }

        await chat.f.scope.persistence.finishSavesForQuit()

        XCTAssertEqual(chat.written.count, 1, "The refused save was tried again")
        // One message arrived before the snapshot was taken. The later ones came too late for it.
        try await chat.assertSaved(["Before quitting", "Late"])
        XCTAssertTrue(chat.f.session.isDirty, "The later messages are not marked as saved")
    }

    func testQuitAlsoSavesOutputThatArrivesDuringItsFirstWrite() async throws {
        let chat = try RunningChat(observesOutput: false)
        defer { chat.f.cleanUp() }
        // Quitting must not depend on the follow-up save.
        chat.f.scope.persistence.debounce = { try await Task.sleep(for: .seconds(60)) }
        chat.append("Before quitting")
        chat.onWrite = {
            if chat.written.count == 1 { chat.append("During the first write") }
        }

        await chat.f.scope.persistence.finishSavesForQuit()

        XCTAssertEqual(chat.written.count, 2)
        XCTAssertFalse(chat.f.session.isDirty)
        try await chat.assertSaved(["Before quitting", "During the first write"])
    }

    #if DEBUG
        /// Output arrives after the save has waited for the background refresh, as it does when an
        /// agent never pauses. A message must not be missing from a save that no longer queues it.
        func testPeriodicSaveOfARunningChatLeavesNewOutputForTheNextSave() async throws {
            for kind in [AgentChatItemKind.assistant, .user] {
                let chat = try RunningChat()
                defer { chat.f.cleanUp() }
                var hasReadWorkspace = false, arrived = false
                chat.onWorkspaceRead = { hasReadWorkspace = true }
                chat.onAdmission = {
                    if hasReadWorkspace, !arrived {
                        arrived = true
                        chat.append("Late", kind: kind)
                    }
                    return nil
                }
                let mainThreadBuilds = OSAllocatedUnfairLock(initialState: 0)
                AgentTranscriptDebugInstrumentation.configure(.init(projectionIdentityHandler: { _ in
                    if Thread.isMainThread { mainThreadBuilds.withLock { $0 += 1 } }
                }))
                defer { AgentTranscriptDebugInstrumentation.reset() }

                chat.append("Output")
                try await chat.f.settleSaves()

                XCTAssertTrue(arrived)
                XCTAssertEqual(mainThreadBuilds.withLock { $0 }, 0)
                let first = try XCTUnwrap(chat.written.first)
                XCTAssertTrue(first.contains("Output"))
                XCTAssertEqual(first.contains("Late"), kind == .user)
                XCTAssertFalse(chat.f.session.isDirty)
                try await chat.assertSaved(["Output", "Late"])
            }
        }
    #endif

    func testRunHookPersistsWithoutPresentationAndRetainsScopeUntilDebounceSettles() async throws {
        var fixture: Fixture? = try Fixture()
        let root = try XCTUnwrap(fixture?.root)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try XCTUnwrap(fixture?.scope.persistence)
        let session = try XCTUnwrap(fixture?.session)
        let workspace = try XCTUnwrap(fixture?.placement.workspace)
        weak let scope = fixture?.scope
        let entered = expectation(description: "Debounce admitted")
        var release: CheckedContinuation<Void, Never>?
        runtime.debounce = {
            await withCheckedContinuation { release = $0
                entered.fulfill()
            }
        }
        runtime.makeRunHooks().scheduleSave(session)
        let task = try XCTUnwrap(session.saveDebounceTask)
        await fulfillment(of: [entered], timeout: 5)
        fixture = nil
        XCTAssertNotNil(scope, "An admitted debounce retains its exact scope, not a presentation")
        XCTAssertNil(runtime.presentation)
        release?.resume()
        await task.value
        XCTAssertFalse(session.isDirty)
        XCTAssertNil(scope, "The completed debounce releases its exact scope")
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 2)
        XCTAssertEqual(saved?.name, "Headless persistence")
    }

    func testDebounceRequalifiesSameObjectButCannotPersistRecycledTab() async throws {
        for replaceObject in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let entered = expectation(description: "Original debounce admitted")
            let rearmed = replaceObject ? nil : expectation(description: "Requalified debounce admitted")
            var releases: [CheckedContinuation<Void, Never>] = []
            var writes = 0
            f.scope.persistence.debounce = {
                await withCheckedContinuation { continuation in
                    releases.append(continuation)
                    if releases.count == 1 { entered.fulfill() } else { rearmed?.fulfill() }
                }
            }
            f.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            }
            f.scope.persistence.scheduleSave(for: f.session)
            let originalTask = try XCTUnwrap(f.session.saveDebounceTask)
            await fulfillment(of: [entered], timeout: 5)
            if replaceObject {
                let successor = AgentTabSession(tabID: f.session.tabID)
                successor.isDirty = true
                f.scope.replaceSessions([successor.tabID: successor])
            } else {
                let prior = f.session.currentRestorationBindingToken
                try f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID), workspaceID: f.placement.workspace.id))
                XCTAssertNotEqual(prior, f.session.currentRestorationBindingToken)
                f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
            releases[0].resume()
            await originalTask.value
            XCTAssertEqual(writes, 0, "The old timer cannot write a different incarnation")
            if replaceObject {
                XCTAssertEqual(releases.count, 1)
                XCTAssertNil(f.scope.sessions[f.session.tabID]?.saveDebounceTask)
                XCTAssertTrue(try XCTUnwrap(f.scope.sessions[f.session.tabID]).isDirty)
            } else {
                try await fulfillment(of: [XCTUnwrap(rearmed)], timeout: 5)
                let newTask = try XCTUnwrap(f.session.saveDebounceTask)
                releases[1].resume()
                await newTask.value
                XCTAssertEqual(writes, 1)
                XCTAssertFalse(f.session.isDirty, "A transition follow-up must not be lost")
            }
        }
    }

    func testDetachedSaveNotifiesTranscriptReadersAfterFoldingPendingRefresh() async throws {
        let fixture = try Fixture(canonicalOnly: true)
        defer { fixture.cleanUp() }
        let session = fixture.session
        let workspace = fixture.placement.workspace
        let persistence = fixture.scope.persistence
        session.hasLoadedPersistedState = true
        session.runState = .running
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
        fixture.scope.observation.install(on: session)
        persistence.debounce = { throw CancellationError() }
        XCTAssertNil(persistence.presentation)

        let originalText = try XCTUnwrap(session.workingTranscriptProjection.workingRows.last?.text)
        let updatedText = originalText + " while detached"
        let readWorkspace = SendableFlagBox()
        var pendingRefresh: Task<Void, Never>?
        persistence.composition?.canonicalStorage = .init(workspaceID: workspace.id) { _ in
            readWorkspace.set()
            return workspace
        }
        persistence.composition?.saveAdmission = { session in
            // Queue a source refresh after the canonical read, with no suspension before save folds it.
            if readWorkspace.get(), pendingRefresh == nil {
                session.updateLastItem { $0.text = updatedText }
                pendingRefresh = session.derivedTranscriptRefreshTask
            }
            return nil
        }

        var publishedText: String?
        let observation = fixture.scope.presentation.transcriptChanges(for: session).sink {
            publishedText = session.workingTranscriptProjection.workingRows.last?.text
        }
        defer { observation.cancel() }

        try await persistence.flushSaveRequired(for: session.tabID, workspaceID: workspace.id).get()

        XCTAssertTrue(try XCTUnwrap(pendingRefresh).isCancelled)
        XCTAssertEqual(session.workingTranscriptProjection.workingRows.last?.text, updatedText)
        XCTAssertEqual(publishedText, updatedText)
    }

    func testObservedSourceMutationPersistsAndRefreshesWithoutPresentation() async throws {
        var fixture: Fixture? = try Fixture()
        let root = try XCTUnwrap(fixture?.root)
        defer { try? FileManager.default.removeItem(at: root) }
        weak let owner = fixture?.scope
        let session = try XCTUnwrap(fixture?.session)
        let workspace = try XCTUnwrap(fixture?.placement.workspace)
        try XCTUnwrap(owner).observation.install(on: session)
        try XCTUnwrap(owner).persistence.debounce = {}
        session.hasLoadedPersistedState = true
        session.appendItem(AgentChatItem(kind: .assistant, text: "Observed without a VM", sequenceIndex: 2))
        let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let save = try XCTUnwrap(session.saveDebounceTask)
        XCTAssertNil(owner?.persistence.presentation)
        fixture = nil
        XCTAssertNotNil(owner, "Pending source-derived work retains the exact runtime scope")
        await refresh.value
        await save.value
        XCTAssertNil(owner, "Completed source work does not retain a hidden owner")
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: session))
        let saved = try await AgentSessionDataService.shared.loadAgentSession(id: XCTUnwrap(session.activeAgentSessionID), for: workspace)
        XCTAssertEqual(saved?.effectiveItemCount, 3)
    }

    func testRuntimeConstructionCoalescesSourceChangesAndFencesRecycledObjects() async throws {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = scope.makeSession(tabID: UUID())
        scope.replaceSessions([session.tabID: session])
        session.appendItem(.init(kind: .user, text: "First", sequenceIndex: 0))
        let generation = session.derivedTranscriptRefreshGeneration
        let refresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        session.appendItem(.init(kind: .assistant, text: "Second", sequenceIndex: 1))
        XCTAssertEqual(session.derivedTranscriptRefreshGeneration, generation)
        await refresh.value
        XCTAssertEqual(session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: session))
        session.appendItem(.init(kind: .assistant, text: "Old object", sequenceIndex: 2))
        let staleRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        let replacement = scope.makeSession(tabID: session.tabID)
        scope.replaceSessions([replacement.tabID: replacement])
        await staleRefresh.value
        XCTAssertNil(session.derivedTranscriptRefreshTask, "A refused scheduled refresh cannot wedge later readmission")
        XCTAssertTrue(replacement.items.isEmpty)
        XCTAssertNil(replacement.derivedTranscriptRefreshTask)
        let priorSummary = session.pendingSourceItemsMutationSummary
        session.appendItem(.init(kind: .assistant, text: "Retired source", sequenceIndex: 3))
        XCTAssertEqual(session.pendingSourceItemsMutationSummary, priorSummary)
        XCTAssertNil(session.derivedTranscriptRefreshTask)
        XCTAssertNil(session.saveDebounceTask)
        XCTAssertNil(replacement.saveDebounceTask)
        XCTAssertTrue(replacement.items.isEmpty)
        scope.replaceSessions([session.tabID: session])
        session.appendItem(.init(kind: .assistant, text: "Readmitted", sequenceIndex: 4))
        let readmittedRefresh = try XCTUnwrap(session.derivedTranscriptRefreshTask)
        await readmittedRefresh.value
        XCTAssertEqual(session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: session))
    }

    func testObservedRunStateHonorsRestorationAndCanPersistDuringOriginatingDrain() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        f.scope.observation.install(on: f.session)
        f.session.hasLoadedPersistedState = true
        f.session.isDirty = false
        f.scope.persistence.composition?.isRestoringConfiguration = { true }
        f.session.runState = .running
        XCTAssertFalse(f.session.isDirty)
        XCTAssertNil(f.session.saveDebounceTask)
        f.scope.persistence.composition?.isRestoringConfiguration = { false }
        f.scope.persistence.debounce = {}
        f.scope.beginRetirement()
        f.session.runState = .completed
        let save = try XCTUnwrap(f.session.saveDebounceTask)
        XCTAssertTrue(f.session.isDirty)
        await save.value
        XCTAssertFalse(f.session.isDirty, "Retirement must retain the originating final writer")
        // Persistence keeps its completed debounce handle. Discard that settled handle so
        // the following assertion witnesses new scheduling, not historical task storage.
        f.session.saveDebounceTask = nil
        XCTAssertTrue(f.scope.releaseWriterClaimsAfterDrain())
        let generation = f.session.saveRequestGeneration
        f.session.appendItem(.init(kind: .assistant, text: "Released source", sequenceIndex: 2))
        f.session.runState = .running
        XCTAssertEqual(f.session.saveRequestGeneration, generation, "Configured persistence cannot be rearmed by a released object")
        XCTAssertNil(f.session.saveDebounceTask)
        XCTAssertNil(f.session.derivedTranscriptRefreshTask)
    }

    func testMissingCompositionCannotAcknowledgeRequiredPersistence() async {
        let scope = AgentSessionRuntimeStore().makeScope()
        let session = AgentTabSession(tabID: UUID())
        session.isDirty = true
        scope.replaceSessions([session.tabID: session])
        scope.persistence.scheduleSave(for: session)
        XCTAssertNil(session.saveDebounceTask)
        let result = await scope.persistence.flushSaveRequired(for: session.tabID, workspaceID: UUID())
        guard case .failure = result else { return XCTFail("Missing runtime composition is not a durable acknowledgment") }
        XCTAssertTrue(session.isDirty)
    }

    func testConfiguredCreationRenewsDraftApprovalSyncWithoutViewModelLookup() async throws {
        for scenario in ["draft", "bound-seed", "unacknowledged"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("CreationApproval-\(UUID())")
            let workspace = WorkspaceModel(name: "Creation approval", repoPaths: [], customStoragePath: root)
            let scope = AgentSessionRuntimeStore().makeScope()
            let session = AgentTabSession(tabID: UUID())
            session.autoEditEnabled = true
            scope.replaceSessions([session.tabID: session])
            let approvals = ApplyEditsApprovalStore()
            let interactions = scope.interactions(routeID: 42, approvalStore: approvals)
            addTeardownBlock { @AgentSessionActor in
                await interactions.teardownApprovalSync(for: session, cleanupScope: true)
                session.saveDebounceTask?.cancel()
                try? FileManager.default.removeItem(at: root)
                withExtendedLifetime(scope) {}
            }
            interactions.ensureApprovalSync(for: session)
            await interactions.drainPendingEffects(for: session)
            let address = interactions.approvalScope(for: session)
            let draftValue = await approvals.autoEditEnabled(for: address)
            XCTAssertTrue(draftValue)

            let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
            let handle = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspace.id))
            // A refused save must preserve a current binding's subscription, not a draft
            // subscription whose membership was already invalidated by binding installation.
            if scenario != "draft" {
                let seeded = expectation(description: "Bound seed projected before configuring the payload")
                var didSeed = false
                let attachment = scope.presentation.attach(session, sink: .init(
                    activityChanged: { _, _ in }, refresh: { _, _, _ in },
                    turnComplete: { _ in }, turnFailed: { _, _ in },
                    permissions: { _ in
                        if !didSeed {
                            didSeed = true
                            seeded.fulfill()
                        }
                    }
                ))
                interactions.ensureApprovalSync(for: session)
                await interactions.drainPendingEffects(for: session)
                await fulfillment(of: [seeded], timeout: 3)
                scope.presentation.detach(attachment)
            }
            let beforeSaveSubscription = try XCTUnwrap(session.applyEditsApprovalSubscriptionID)
            let projected = XCTestExpectation(description: "Configured approval snapshot projected: \(scenario)")
            projected.isInverted = scenario == "unacknowledged"
            var didProject = false
            // Observation only: no VM or command callback is needed to earn readiness.
            // This callback runs after auto-edit projection, unlike joining the finite seed task.
            _ = scope.presentation.attach(session, sink: .init(
                activityChanged: { _, _ in }, refresh: { _, _, _ in },
                turnComplete: { _ in }, turnFailed: { _, _ in },
                permissions: { current in
                    if !didProject, current.applyEditsApprovalSubscriptionID != beforeSaveSubscription {
                        didProject = true
                        projected.fulfill()
                    }
                }
            ))
            session.autoEditEnabled = false
            session.isDirty = true
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id,
                workspaceWithID: { $0 == workspace.id ? workspace : nil },
                displayName: { _ in "Creation approval" }, isSuppressed: { false },
                attachmentWorkspaceDirectory: { root }
            )
            scope.persistence.composition = storage.persistenceComposition(scope: scope, saveAdmission: { _ in nil })
            if scenario == "unacknowledged" {
                scope.persistence.saver = { payload, workspace, count in
                    let url = try await AgentSessionDataService.shared.saveAgentSession(
                        payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                    )
                    session.autoEditEnabled = true
                    return url
                }
            }
            let result = await scope.persistence.saveSessionCore(for: session.tabID, creationSave: .configured(handle))
            await interactions.drainPendingEffects(for: session)
            let configuredValue = await approvals.autoEditEnabled(for: address)
            if scenario == "unacknowledged" {
                guard case .deferred = result else { return XCTFail("Configuration drift must not earn readiness") }
                XCTAssertEqual(session.applyEditsApprovalSubscriptionID, beforeSaveSubscription)
                XCTAssertTrue(configuredValue)
                await fulfillment(of: [projected], timeout: 0.05)
                continue
            }
            guard case .durablySaved = result else { return XCTFail("The actual configured payload must earn readiness (\(scenario)): \(result)") }
            await fulfillment(of: [projected], timeout: 3)
            XCTAssertFalse(configuredValue, "The draft resource must adopt the configured value without a VM lookup")
            XCTAssertNotEqual(session.applyEditsApprovalSubscriptionID, beforeSaveSubscription)
            XCTAssertNotNil(session.applyEditsApprovalSubscriptionID)
            XCTAssertFalse(session.autoEditEnabled)
            XCTAssertFalse(session.isDirty, "Renewal must not overwrite and resave the newly configured payload")
            let saved = try await AgentSessionDataService.shared.loadAgentSession(id: claim.sessionID, for: workspace)
            XCTAssertFalse(try XCTUnwrap(saved).autoEditEnabled)
        }
    }

    func testConfiguredCreationAndRequiredFlushUseSameRuntimeTransaction() async throws {
        let f = try Fixture(fresh: true, canonicalOnly: true)
        defer { f.cleanUp() }
        let handle = try XCTUnwrap(f.creation)
        let prematureFlush = await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id)
        guard case .failure = prematureFlush else { return XCTFail("Required flush cannot qualify an unconfigured creation") }
        XCTAssertFalse(f.session.qualifiedRestorationReadiness.isAuthoritative)
        var phases: [AgentSessionRequiredSavePhase] = []
        let result = await f.scope.persistence.saveSessionCore(for: f.session.tabID, creationSave: .configured(handle), observingPhase: { phases.append($0) })
        guard case let .durablySaved(binding) = result else { return XCTFail("Configured first save must acknowledge its exact incarnation") }
        XCTAssertEqual(binding, f.session.currentRestorationBindingToken)
        XCTAssertTrue(f.session.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertFalse(f.session.isDirty)
        XCTAssertEqual(phases, [.writeMayHaveCommitted, .writeReturned, .durablySaved(binding)])
        // Completion retains the actual acknowledgment after creationState is cleared; it
        // must neither re-admit a pending creation nor replay the already committed write.
        f.scope.persistence.saver = { _, _, _ in XCTFail("An acknowledged creation must not be written again")
            return f.root
        }
        guard case .durablySaved(binding) = await f.scope.persistence.commitConfiguredCreation(handle) else {
            return XCTFail("The exact durable creation receipt must remain available")
        }
        f.scope.persistence.saver = { payload, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        f.session.isDirty = true
        let flush = await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id)
        try flush.get()
        XCTAssertFalse(f.session.isDirty)
    }

    func testExactRequiredSaveCannotAcknowledgeSuppressedDirtyState() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        guard case let .unique(writer) = try f.scope.resolveWriter(
            workspaceID: f.placement.workspace.id, sessionID: XCTUnwrap(f.session.activeAgentSessionID)
        ) else { return XCTFail("The restored fixture must have one canonical writer") }
        var writes = 0
        f.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        try await f.scope.persistence.flushSaveRequired(writer: writer).get()
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(f.session.isDirty)

        f.placement.suppressed = true
        var phases: [AgentSessionRequiredSavePhase] = []
        try await f.scope.persistence.flushSaveRequired(writer: writer, observingSavePhase: { phases.append($0) }).get()
        XCTAssertEqual(writes, 1, "An already clean, restored writer needs no additional write")
        XCTAssertEqual(phases, [.beforeWrite])

        f.session.isDirty = true
        phases.removeAll()
        let skipped = await f.scope.persistence.flushSaveRequired(writer: writer, observingSavePhase: { phases.append($0) })
        guard case let .failure(failure) = skipped else { return XCTFail("Suppression is not a required-save acknowledgment") }
        XCTAssertEqual(failure.message, "Required persistence was skipped without a clean, restored session.")
        XCTAssertEqual(writes, 1)
        XCTAssertTrue(f.session.isDirty, "A refusal preserves the outstanding save obligation")
        XCTAssertEqual(phases, [.beforeWrite], "A skipped write must not publish a durable-save phase")

        f.placement.suppressed = false
        f.scope.beginRetirement()
        try await f.scope.persistence.flushSaveRequired(writer: writer).get()
        XCTAssertEqual(writes, 2, "The originating writer may still commit its final retirement save")
        XCTAssertFalse(f.session.isDirty)
    }

    func testBoundTabRequiredSaveKeepsItsWriterAcrossQueueWait() async throws {
        for reacquire in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
            let binding = f.session.currentRestorationBindingToken
            var writes = 0
            f.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                return try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
            }
            let debounce = TestReleaseFence(name: "ordinary save retained through tab required-save wait")
            f.scope.persistence.debounce = {
                await debounce.enterAndWait()
                try Task.checkCancellation()
            }
            f.scope.persistence.scheduleSave(for: f.session)
            let pendingTask = try XCTUnwrap(f.session.saveDebounceTask)
            let pendingID = try XCTUnwrap(f.session.saveDebounceRequestID)
            XCTAssertTrue(f.scope.persistence.queue.begin(sessionID: sessionID))
            var ownsQueueSlot = true
            let entered = expectation(description: "Tab required save entered its queue wait")
            let task = Task {
                await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id, observingSavePhase: { phase in
                    if phase == .beforeWrite { entered.fulfill() }
                })
            }
            defer {
                if ownsQueueSlot { _ = f.scope.persistence.queue.finish(sessionID: sessionID) }
                task.cancel()
                pendingTask.cancel()
                debounce.release()
            }
            await fulfillment(of: [entered], timeout: 5)
            if reacquire {
                f.scope.replaceSessions([:])
                f.scope.replaceSessions([f.session.tabID: f.session])
                XCTAssertEqual(f.session.currentRestorationBindingToken, binding, "Binding checks alone cannot detect this ABA")
            }
            _ = f.scope.persistence.queue.finish(sessionID: sessionID)
            ownsQueueSlot = false
            let result = await task.value
            if reacquire {
                guard case let .failure(failure) = result else { return XCTFail("A queued tab save must not adopt a reacquired writer") }
                XCTAssertEqual(failure.message, "The live session owner changed during required persistence.")
                XCTAssertEqual(writes, 0)
                XCTAssertTrue(f.session.isDirty)
                XCTAssertEqual(f.session.saveDebounceRequestID, pendingID)
                XCTAssertFalse(pendingTask.isCancelled, "Refusal must preserve the independent ordinary save")
            } else {
                try result.get()
                XCTAssertEqual(writes, 1)
                XCTAssertFalse(f.session.isDirty)
                XCTAssertNil(f.session.saveDebounceTask)
                XCTAssertTrue(pendingTask.isCancelled)
            }
            debounce.release()
            await pendingTask.value
            XCTAssertEqual(writes, 1, "Either the exact flush or the retained ordinary save writes, not both")
            XCTAssertFalse(f.session.isDirty)
        }
    }

    func testBoundTabRequiredSaveRefusesObserverReacquisitionAndUnownedCleanClaims() async throws {
        enum Refusal: CaseIterable { case observerReacquire, conflicting, unscoped, wrongWorkspace, suppressedDirty }
        for refusal in Refusal.allCases {
            let f = try Fixture()
            defer { f.cleanUp() }
            var writes = 0
            f.scope.persistence.saver = { [root = f.root] _, _, _ in writes += 1
                return root
            }
            f.session.isDirty = refusal == .suppressedDirty
            let otherScope = f.store.makeScope()
            if refusal == .conflicting {
                let other = AgentTabSession(tabID: UUID())
                try other.installPersistentSessionBinding(.init(tabID: other.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID), workspaceID: f.placement.workspace.id))
                otherScope.replaceSessions([other.tabID: other])
            } else if refusal == .unscoped {
                try f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID)))
                f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
            f.placement.suppressed = refusal == .suppressedDirty
            var phases: [AgentSessionRequiredSavePhase] = []
            let result = await f.scope.persistence.flushSaveRequired(
                for: f.session.tabID, workspaceID: refusal == .wrongWorkspace ? UUID() : f.placement.workspace.id,
                observingSavePhase: { phase in
                    phases.append(phase)
                    if refusal == .observerReacquire, phase == .beforeWrite {
                        f.scope.replaceSessions([:])
                        f.scope.replaceSessions([f.session.tabID: f.session])
                    }
                }
            )
            withExtendedLifetime(otherScope) {}
            guard case let .failure(failure) = result else { return XCTFail("Unowned or suppressed persistence must refuse: \(refusal)") }
            let expectedMessage = switch refusal {
            case .observerReacquire: "The originating writer changed before required persistence."
            case .conflicting, .unscoped, .wrongWorkspace: "The session does not have a unique runtime writer for this workspace."
            case .suppressedDirty: "Required persistence was skipped without a clean, restored session."
            }
            XCTAssertEqual(failure.message, expectedMessage)
            XCTAssertEqual(writes, 0)
            XCTAssertEqual(phases, [.beforeWrite])
            XCTAssertEqual(f.session.isDirty, refusal == .suppressedDirty)
        }
    }

    func testTabRequiredSavePreservesCleanAndBlankNoOpPolicy() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        var writes = 0
        f.scope.persistence.saver = { [root = f.root] _, _, _ in writes += 1
            return root
        }
        f.session.isDirty = false
        f.placement.suppressed = true
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id).get()
        f.placement.suppressed = false
        let blank = AgentTabSession(tabID: UUID())
        f.scope.replaceSessions([blank.tabID: blank])
        try await f.scope.persistence.flushSaveRequired(for: blank.tabID, workspaceID: f.placement.workspace.id).get()
        try await f.scope.persistence.flushSaveRequired(for: UUID(), workspaceID: f.placement.workspace.id).get()
        XCTAssertNil(blank.activeAgentSessionID, "Closing a blank tab must not allocate a persistent identity")
        XCTAssertEqual(writes, 0)
        let insertedBinding = await f.scope.persistence.flushSaveRequired(for: blank.tabID, workspaceID: f.placement.workspace.id, observingSavePhase: { phase in
            if phase == .beforeWrite {
                blank.installPersistentSessionBinding(.init(tabID: blank.tabID, sessionID: UUID(), workspaceID: f.placement.workspace.id))
                blank.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
        })
        guard case .failure = insertedBinding else { return XCTFail("An observer cannot promote an unbound ingress into an uncaptured writer") }
        XCTAssertEqual(writes, 0)
    }

    func testCanonicalWorkspaceReadsRetainQueueAndOriginatingSaveAdmission() async throws {
        enum Invalidation: CaseIterable { case writer, suppression, deletion }
        for heldRead in [1, 2] {
            for invalidation in Invalidation.allCases {
                let f = try Fixture(canonicalOnly: true)
                defer { f.cleanUp() }
                let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
                let entered = expectation(description: "Canonical workspace read \(heldRead)")
                @AgentSessionActor
                final class CanonicalReadGate {
                    let entered: XCTestExpectation
                    var reads = 0
                    var release: CheckedContinuation<Void, Never>?

                    init(entered: XCTestExpectation) {
                        self.entered = entered
                    }

                    func recordRead(heldRead: Int) async {
                        reads += 1
                        if reads == heldRead {
                            await withCheckedContinuation {
                                release = $0
                                entered.fulfill()
                            }
                        }
                    }
                }
                let readGate = CanonicalReadGate(entered: entered)
                let placement = f.placement
                var writes = 0
                f.scope.persistence.composition?.canonicalStorage = .init(workspaceID: placement.workspace.id) { _ in
                    await readGate.recordRead(heldRead: heldRead)
                    return await placement.workspace
                }
                f.scope.persistence.saver = { _, _, _ in writes += 1
                    return f.root
                }
                let task = Task { await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id) }
                await fulfillment(of: [entered], timeout: 5)
                XCTAssertTrue(f.scope.persistence.queue.inFlightSessionIDs.contains(sessionID), "Canonical reads must remain inside the save queue slot")
                var deletion: AgentSessionDeletionRegistry.AttemptToken?
                switch invalidation {
                case .writer:
                    f.scope.replaceSessions([:])
                    f.scope.replaceSessions([f.session.tabID: f.session])
                case .suppression:
                    f.placement.suppressed = true
                case .deletion:
                    deletion = try AgentSessionDeletionRegistry.shared.beginDurableDeletion(sessionID: sessionID)
                }
                readGate.release?.resume()
                let result = await task.value
                if let deletion { AgentSessionDeletionRegistry.shared.didFailDurableDeletion(deletion) }
                guard case .failure = result else { return XCTFail("A suspended read must retain the original save admission: \(invalidation)") }
                XCTAssertEqual(writes, 0)
                XCTAssertTrue(f.session.isDirty)
                XCTAssertFalse(f.scope.persistence.queue.inFlightSessionIDs.contains(sessionID))
            }
        }
    }

    func testHeldRequiredSaveDoesNotAcknowledgeMovedStorageOrReboundIncarnation() async throws {
        for rebind in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let placement = f.placement
            f.scope.persistence.composition?.canonicalStorage = .init(workspaceID: placement.workspace.id) { _ in
                await placement.workspace
            }
            let entered = expectation(description: "Disk write completed")
            var release: CheckedContinuation<Void, Never>?
            var savedURL: URL?
            f.scope.persistence.saver = { payload, workspace, count in
                savedURL = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                await withCheckedContinuation { release = $0
                    entered.fulfill()
                }
                return try XCTUnwrap(savedURL)
            }
            let work = Task { await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id) }
            await fulfillment(of: [entered], timeout: 5)
            if rebind {
                try f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: XCTUnwrap(f.session.activeAgentSessionID), workspaceID: f.placement.workspace.id))
            } else {
                f.placement.workspace.customStoragePath = f.root.appendingPathComponent("moved")
            }
            release?.resume()
            guard case .failure = await work.value else { return XCTFail("A stale disk write is not a required-save receipt") }
            f.session.saveDebounceTask?.cancel()
            XCTAssertNotNil(savedURL, "Partial disk effect must remain observable")
            XCTAssertTrue(f.session.isDirty)
        }
    }

    func testHeldRequiredSaveRetriesWhenConcurrentContentMutationArrivesOnSameSession() async throws {
        for mutatesItems in [false, true] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let firstWrite = TestReleaseFence(name: "required save superseded by concurrent content mutation")
            defer { firstWrite.release() }
            var writeCount = 0
            var writtenPayloads: [AgentSession] = []
            f.scope.persistence.saver = { payload, workspace, count in
                writeCount += 1
                writtenPayloads.append(payload)
                if writeCount == 1 {
                    await firstWrite.enterAndWait()
                }
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }

            var phases: [AgentSessionRequiredSavePhase] = []
            let work = Task {
                await f.scope.persistence.flushSaveRequired(
                    for: f.session.tabID,
                    workspaceID: f.placement.workspace.id,
                    observingSavePhase: { phases.append($0) }
                )
            }
            guard await firstWrite.waitUntilEntered() else { return }

            let revisionBefore = f.session.sourceItemsRevision
            let generationBefore = f.session.persistenceMutationGeneration
            if mutatesItems {
                f.session.appendItem(.user("Concurrent during save"))
                XCTAssertNotEqual(f.session.sourceItemsRevision, revisionBefore)
            } else {
                f.session.selectedModelRaw = "updated-during-save"
                f.session.isDirty = true
                XCTAssertEqual(f.session.sourceItemsRevision, revisionBefore)
            }
            XCTAssertNotEqual(f.session.persistenceMutationGeneration, generationBefore)

            firstWrite.release()
            try await work.value.get()

            XCTAssertEqual(writeCount, 2)
            XCTAssertFalse(f.session.isDirty)
            let expectedBinding = try XCTUnwrap(f.session.currentRestorationBindingToken)
            XCTAssertEqual(phases, [.beforeWrite, .writeMayHaveCommitted, .writeReturned, .durablySaved(expectedBinding)])
            if mutatesItems {
                try await f.assertSaved(
                    name: "Headless persistence",
                    messages: ["Persist me without a window", "A real saved response", "Concurrent during save"]
                )
            } else {
                XCTAssertEqual(writtenPayloads.last?.agentModel, "updated-during-save")
            }
        }
    }

    func testHeldRequiredSaveDoesNotRetryWhenSessionIsRenamedDuringWrite() async throws {
        for renameViaRuntime in [true, false] {
            let f = try Fixture()
            defer { f.cleanUp() }
            let firstWrite = TestReleaseFence(name: "required save superseded by concurrent rename")
            defer { firstWrite.release() }
            var writeCount = 0
            f.scope.persistence.saver = { payload, workspace, count in
                writeCount += 1
                if writeCount == 1 {
                    await firstWrite.enterAndWait()
                }
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }

            var phases: [AgentSessionRequiredSavePhase] = []
            let work = Task {
                await f.scope.persistence.flushSaveRequired(
                    for: f.session.tabID,
                    workspaceID: f.placement.workspace.id,
                    observingSavePhase: { phases.append($0) }
                )
            }
            guard await firstWrite.waitUntilEntered() else { return }

            if renameViaRuntime {
                f.scope.persistence.rename(f.session, to: "Renamed during save")
            } else {
                f.placement.tabName = "Renamed in tab"
                f.session.isDirty = true
            }
            firstWrite.release()

            guard case .failure = await work.value else {
                return XCTFail("A required save superseded by a concurrent rename must report an unconfirmed write instead of retrying")
            }
            f.session.saveDebounceTask?.cancel()
            XCTAssertEqual(writeCount, 1)
            XCTAssertEqual(phases, [.beforeWrite, .writeMayHaveCommitted, .writeReturned])
            XCTAssertTrue(f.session.isDirty)
        }
    }

    func testHostDrainRetainsRealFailedSaveUntilExplicitRecovery() async throws {
        let f = try Fixture()
        let membership = try XCTUnwrap(f.scope.membership(of: f.session)).identity
        let cleanSibling = f.scope.makeSession(tabID: UUID())
        f.scope.replaceSessions([f.session.tabID: f.session, cleanSibling.tabID: cleanSibling])
        defer { f.cleanUp() }
        var writes = 0
        var savedURL: URL?
        f.scope.persistence.saver = { payload, workspace, count in
            writes += 1
            let url = try await AgentSessionDataService.shared.saveAgentSession(
                payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
            savedURL = url
            return url
        }
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id).get()
        let url = try XCTUnwrap(savedURL)
        // Replace the real payload's destination with a directory: real atomic IO must fail.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        f.session.isDirty = true
        let drain = AgentSessionHostDrainRuntime.begin(scope: f.scope, owner: NSObject(), adapters: .init(
            managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
            finishProvider: { _ in }, probe: { _, current in current() }
        ))
        let presenterID = UUID()
        var destinationIsCurrent = true
        var resumedVisits = 0
        var reentrantVisits = 0
        let first = UUID(), second = UUID()
        for (presenter, other) in [(first, second), (second, first)] {
            drain.deferVisit(presenterID: presenter, isDestinationCurrent: { true }) { [weak drain] in
                reentrantVisits += 1
                drain?.withdrawDeferredVisit(presenterID: other)
            }
        }
        drain.deferVisit(presenterID: presenterID, isDestinationCurrent: { true }) {
            XCTFail("A replaced visit must not resume")
        }
        drain.deferVisit(presenterID: presenterID, isDestinationCurrent: { true }) {
            XCTAssertTrue(f.scope.hasReleasedWriterClaims)
            XCTAssertTrue(f.store.retainedDrains.isEmpty)
            resumedVisits += 1
        }
        drain.deferVisit(presenterID: UUID(), isDestinationCurrent: { destinationIsCurrent }) {
            XCTFail("The destination was superseded during recovery")
        }
        drain.attemptRecovery()
        guard case .retained = await drain.wait(until: .now.advanced(by: .seconds(5))) else { return XCTFail("Failed real save must retain recovery") }
        XCTAssertEqual(resumedVisits, 0)
        destinationIsCurrent = false
        XCTAssertEqual(writes, 2)
        let status = try XCTUnwrap(drain.sessionOutcomes[f.session.tabID])
        XCTAssertEqual(status.membership, membership)
        XCTAssertEqual(status.sessionID, f.session.activeAgentSessionID)
        guard case .retained = status.outcome else { return XCTFail("Inventory must expose the exact failed session's recovery obligation") }
        XCTAssertTrue(f.session.isDirty)
        XCTAssertTrue(f.scope.sessions[f.session.tabID] === f.session)
        XCTAssertFalse(f.scope.hasReleasedWriterClaims)
        XCTAssertEqual(f.store.retainedDrains.count, 1)
        XCTAssertFalse(f.session.runState.isActive)
        let hasUnsettledBeforeRecovery = await MainActor.run { AppDelegate.hasUnsettledAgentExecution(store: f.store) }
        XCTAssertTrue(hasUnsettledBeforeRecovery, "A failed final save still owns process lifetime")
        let windowManager = await MainActor.run {
            WindowStatesManager.makeForTesting(
                windowSessionFileURL: f.root.appendingPathComponent("windows.json"), agentRuntimeStore: f.store
            )
        }
        let visitID = try XCTUnwrap(f.session.activeAgentSessionID)
        let productionVisitCount = OSAllocatedUnfairLock(initialState: 0)
        let scheduledResumeBox = OSAllocatedUnfairLock<(@MainActor () async -> Void)?>(initialState: nil)
        let (older, queued) = await MainActor.run {
            windowManager.test_scheduleCanonicalVisitResume = { resume in
                scheduledResumeBox.withLock { $0 = resume }
            }
            XCTAssertTrue(windowManager.hasPreparedRuntime(visitID))
            let older = windowManager.beginRuntimeVisitIntent(visitID)
            let queued = windowManager.beginRuntimeVisitIntent(visitID)
            XCTAssertTrue(windowManager.claimPreparedRuntimeVisit(visitID))
            XCTAssertNil(windowManager.beginRuntimeVisitIntent(visitID), "A visit blocked by an active handoff must preserve its intent")
            XCTAssertTrue(windowManager.isRuntimeVisitIntentCurrent(visitID, intent: queued))
            windowManager.finishPreparedRuntimeVisit(visitID)
            return (older, queued)
        }
        let released = await windowManager.releasePreparedOversightOwnerForVisit(sessionID: visitID)
        XCTAssertFalse(released, "Visit admission must use the same runtime store as the drain lookup")
        await MainActor.run {
            windowManager.queuePreparedRuntimeVisit(visitID, intent: queued) {
                let claimsReleased = await AgentSessionActor.run { f.scope.hasReleasedWriterClaims }
                XCTAssertTrue(claimsReleased)
                productionVisitCount.withLock { $0 += 1 }
            }
            windowManager.queuePreparedRuntimeVisit(visitID, intent: older) { XCTFail("An older in-flight visit must not replace the latest visit") }
            XCTAssertTrue(windowManager.preparedOversightPendingVisits.isEmpty, "Canonical visits must not enter legacy cleanup")
        }
        XCTAssertEqual(productionVisitCount.withLock { $0 }, 0)
        XCTAssertNil(f.scope.sessions[cleanSibling.tabID], "A failed sibling save does not withhold this exact clean release")
        XCTAssertEqual(drain.sessionOutcomes[cleanSibling.tabID]?.outcome, .released)
        f.scope.noteSettlementChanged()
        XCTAssertEqual(writes, 2, "Observation cannot retry a failed save")
        try FileManager.default.removeItem(at: url)
        let prefix = await MainActor.run { WindowStatesManager.agentHostRecoveryWarningPrefix }
        await windowManager.retryRetainedAgentHostDrain(warningID: prefix + UUID().uuidString)
        XCTAssertEqual(writes, 2, "An unrelated warning cannot retry the retained writer")
        await windowManager.retryRetainedAgentHostDrain(warningID: prefix + drain.recoveryID.uuidString)
        let result = await drain.wait(until: .now.advanced(by: .seconds(5)))
        XCTAssertEqual(result, .released)
        XCTAssertEqual(writes, 3)
        XCTAssertEqual(resumedVisits, 1)
        let oldResume = try XCTUnwrap(scheduledResumeBox.withLock { $0 }, "A released drain schedules the latest queued visit")
        await MainActor.run {
            XCTAssertFalse(windowManager.hasPreparedRuntime(visitID))
            windowManager.queuePreparedRuntimeVisit(visitID, intent: nil) { XCTFail("Passive readiness must not enqueue a visit") }
            XCTAssertTrue(windowManager.isRuntimeVisitIntentCurrent(visitID, intent: queued))
            let direct = windowManager.beginRuntimeVisitIntent(visitID)
            XCTAssertTrue(windowManager.isRuntimeVisitIntentCurrent(visitID, intent: direct))
        }
        await oldResume()
        XCTAssertEqual(productionVisitCount.withLock { $0 }, 0, "A newer direct visit supersedes the scheduled resume")
        XCTAssertEqual(reentrantVisits, 1, "Withdrawal must still apply to a visit queued for dispatch")
        XCTAssertFalse(f.session.isDirty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(f.store.retainedDrains.isEmpty)
        let hasUnsettledAfterRecovery = await MainActor.run { AppDelegate.hasUnsettledAgentExecution(store: f.store) }
        XCTAssertFalse(hasUnsettledAfterRecovery)
        XCTAssertEqual(drain.sessionOutcomes[cleanSibling.tabID]?.outcome, .released, "Recovery preserves the original exact sibling acknowledgement")
    }

    func testQuitWaitsForASlowSaveButNotForAHangingProvider() async throws {
        for hasUnsavedMessages in [true, false] {
            let f = try Fixture()
            defer { f.cleanUp() }
            f.session.isDirty = hasUnsavedMessages
            var writes = 0
            f.scope.persistence.saver = { payload, workspace, count in
                writes += 1
                try await Task.sleep(for: .seconds(3))
                return try await AgentSessionDataService.shared.saveAgentSession(
                    payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
                )
            }
            let provider = AgentSessionLinkStopSignal<Void>()
            let drain = AgentSessionHostDrainRuntime.begin(scope: f.scope, owner: NSObject(), adapters: .init(
                managedInput: AgentSessionHostDrainTestEffects.empty, selfCompact: AgentSessionHostDrainTestEffects.empty,
                finishProvider: { _ in await provider.value() }, probe: { _, current in current() }
            ))
            let manager = await MainActor.run {
                WindowStatesManager.makeForTesting(
                    windowSessionFileURL: f.root.appendingPathComponent("windows.json"), agentRuntimeStore: f.store
                )
            }
            let start = ContinuousClock.now

            await manager.shutdownAllAgentSessions(oracleInvocations: OracleBackgroundInvocationRegistry())

            let elapsed = start.duration(to: .now)
            XCTAssertNil(drain.outcome, "The provider is still hanging")
            XCTAssertEqual(writes, hasUnsavedMessages ? 1 : 0)
            XCTAssertLessThan(elapsed, .seconds(hasUnsavedMessages ? 8 : 4))
            if hasUnsavedMessages {
                try await f.assertSaved(
                    name: f.placement.tabName, messages: ["Persist me without a window", "A real saved response"]
                )
            }
            provider.finish(())
            let settled = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(settled, .released)
        }
    }

    func testAdmissionRefusalLeavesDirtyWithoutStartingIO() async throws {
        let f = try Fixture(canonicalOnly: true)
        defer { f.cleanUp() }
        var writes = 0
        f.scope.persistence.saver = { _, _, _ in writes += 1
            return f.root
        }
        f.placement.refusal = "provider transition"
        let result = await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id)
        guard case let .failure(error) = result else { return XCTFail("An existing authority's refusal must defer persistence") }
        XCTAssertEqual(error.message, "provider transition")
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(f.session.isDirty)
        f.placement.refusal = nil
        f.scope.persistence.saver = { payload, workspace, count in
            try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
        }
        try await f.scope.persistence.flushSaveRequired(for: f.session.tabID, workspaceID: f.placement.workspace.id).get()
        XCTAssertFalse(f.session.isDirty)
    }

    func testRenameFromAnotherWindowDuringSaveKeepsLastNameAndEveryMessage() async throws {
        let f = try Fixture(store: .shared)
        defer { f.cleanUp() }
        try await f.saveNow()
        let window = await openWindow(on: f)
        f.scope.persistence.debounce = {}
        let write = TestReleaseFence(name: "owner save held while another window renames")
        defer { write.release() }
        f.scope.persistence.saver = { payload, workspace, count in
            await write.enterAndWait()
            return try await AgentSessionDataService.shared.saveAgentSession(
                payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count
            )
        }
        f.session.appendItem(.user("Sent before the rename"))
        f.session.isDirty = true
        let saving = Task { _ = await f.scope.persistence.saveSession(for: f.session.tabID) }
        await write.waitUntilEntered()
        await MainActor.run {
            window.renameSession(tabID: f.session.tabID, to: "First new name")
            window.renameSession(tabID: f.session.tabID, to: "Last new name")
        }
        f.session.appendItem(.user("Sent after the rename"))
        write.release()
        await saving.value
        try await f.settleSaves()

        let messages = ["Persist me without a window", "A real saved response", "Sent before the rename", "Sent after the rename"]
        try await f.assertSaved(name: "Last new name", messages: messages)
        // The owner's tab still shows the old name. A later save must not bring that back.
        XCTAssertEqual(f.placement.tabName, "Headless persistence")
        f.session.isDirty = true
        try await f.saveNow()
        try await f.assertSaved(name: "Last new name", messages: messages)
        // Once the tab has caught up, it decides the name again.
        for name in ["Last new name", "Name from the tab"] {
            f.placement.tabName = name
            f.session.isDirty = true
            try await f.saveNow()
            try await f.assertSaved(name: name, messages: messages)
        }
    }

    func testRenamingAClosedChatKeepsMessagesSavedByAWindowThatOpenedAndClosedIt() async throws {
        let f = try Fixture(store: .shared)
        defer { f.cleanUp() }
        try await f.saveNow()
        let window = await openWindow(on: f)
        try await renameClosedChat(f, from: window, to: "Renamed while closed") {
            f.scope.replaceSessions([f.session.tabID: f.session])
            f.session.appendItem(.user("Sent from the other window"))
            f.session.isDirty = true
            try await f.saveNow()
            f.scope.replaceSessions([:])
        }
        try await f.assertSaved(
            name: "Renamed while closed",
            messages: ["Persist me without a window", "A real saved response", "Sent from the other window"]
        )
    }

    func testChatOpenedWhileItsFileIsRenamedKeepsNewerMessagesAndTakesTheName() async throws {
        let f = try Fixture(store: .shared)
        defer { f.cleanUp() }
        try await f.saveNow()
        let window = await openWindow(on: f)
        try await renameClosedChat(f, from: window, to: "Renamed while opening") {
            f.scope.replaceSessions([f.session.tabID: f.session])
            f.session.appendItem(.user("Sent after opening"))
            f.session.isDirty = true
            try await f.saveNow()
        }
        try await f.assertSaved(
            name: "Renamed while opening",
            messages: ["Persist me without a window", "A real saved response", "Sent after opening"]
        )
    }

    func testRenameFinishesInItsOwnWorkspaceAfterTheWindowSwitches() async throws {
        let f = try Fixture(store: .shared)
        defer { f.cleanUp() }
        try await f.saveNow()
        let window = await openWindow(on: f)
        let manager = try await MainActor.run { try XCTUnwrap(window.workspaceManager) }
        let other = WorkspaceModel(name: "Other workspace", repoPaths: [], customStoragePath: f.directory.appendingPathComponent("Other"))
        try await renameClosedChat(f, from: window, to: "Renamed before switching") {
            await MainActor.run {
                manager.workspaces.append(other)
                manager.activeWorkspace = other
            }
            f.scope.replaceSessions([f.session.tabID: f.session])
        }
        let activeWorkspaceID = await MainActor.run { manager.activeWorkspace?.id }
        XCTAssertEqual(activeWorkspaceID, other.id)
        try await f.assertSaved(name: "Renamed before switching", messages: ["Persist me without a window", "A real saved response"])
    }

    func testRenameBeforeTheChatHasLoadedIsSavedOnceItHas() async throws {
        let f = try Fixture(store: .shared)
        defer { f.cleanUp() }
        try await f.saveNow()
        let window = await openWindow(on: f)
        f.scope.persistence.debounce = {}
        let session = f.session
        let sessionID = try XCTUnwrap(session.activeAgentSessionID)
        session.finishPersistentBindingTransition(generation: session.beginPersistentBindingTransition())
        session.hasLoadedPersistedState = false
        XCTAssertNotNil(session.restorationAdmissionFailureMessage, "This case needs a chat that is still loading")
        let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
            session, in: f.scope, transition: session.persistentBindingTransitionToken()
        ))
        let prepared = try await AgentSessionDataService.shared.preparePersistedHydration(AgentSessionHydrationRequest(
            workspace: f.placement.workspace, tabID: session.tabID, sessionID: sessionID,
            resolvedDisplayName: f.placement.tabName, hasPendingQuestionUI: false,
            isCompressedHistoryRevealed: false, initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        ))
        let payload = try XCTUnwrap(prepared)

        await MainActor.run {
            window.renameSession(tabID: session.tabID, to: "Renamed while loading")
        }
        await window.test_waitForPendingRenames()
        await session.saveDebounceTask?.value
        XCTAssertFalse(session.isDirty, "Unsaved changes would stop the chat from loading")
        let availability = await MainActor.run { AgentModelCatalog.AvailabilityContext.current }
        let applied = try XCTUnwrap(AgentSessionHydrationRuntime.apply(
            payload, attempt: attempt,
            selection: AgentSessionHydrationRuntime.selection(for: payload, availability: availability, codexDynamicModels: nil),
            codexPolicy: .init(options: [], defaultEffort: nil, lastUsed: nil),
            indexedPlacement: nil, usage: f.scope.usage
        ))
        XCTAssertTrue(applied.commitReadiness())
        try await f.settleSaves()
        try await f.assertSaved(name: "Renamed while loading", messages: ["Persist me without a window", "A real saved response"])
    }

    func testRenameWithTwoLiveOwnersChangesOnlyTheTab() async throws {
        let f = try Fixture(store: .shared)
        defer { f.cleanUp() }
        try await f.saveNow()
        let window = await openWindow(on: f)
        f.scope.persistence.debounce = {}
        let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
        let other = AgentSessionRuntimeStore.shared.makeScope()
        let duplicate = AgentTabSession(tabID: UUID())
        duplicate.installPersistentSessionBinding(.init(tabID: duplicate.tabID, sessionID: sessionID, workspaceID: f.placement.workspace.id))
        other.replaceSessions([duplicate.tabID: duplicate])
        guard case .conflicting = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID) else {
            return XCTFail("This case needs two live owners")
        }
        let messages = ["Persist me without a window", "A real saved response"]
        let renamedTabName = await MainActor.run {
            window.renameSession(tabID: f.session.tabID, to: "Renamed while shared")
            return window.workspaceManager?.composeTab(with: f.session.tabID)?.name
        }
        await window.test_waitForPendingRenames()
        XCTAssertEqual(renamedTabName, "Renamed while shared")
        XCTAssertFalse(f.session.isDirty, "A rename cannot choose between two owners")
        XCTAssertFalse(duplicate.isDirty)
        try await f.assertSaved(name: "Headless persistence", messages: messages)

        // The remaining owner is not told the earlier name, but takes the next one.
        other.replaceSessions([:])
        await MainActor.run {
            window.renameSession(tabID: f.session.tabID, to: "Renamed after sharing")
        }
        await window.test_waitForPendingRenames()
        try await f.settleSaves()
        try await f.assertSaved(name: "Renamed after sharing", messages: messages)
    }

    func testHydrationApplyUsesPassedWorkflowsValueAndNonisolatedSelectionAndOriginRunOffMain() async throws {
        let f = try Fixture()
        defer { f.cleanUp() }
        let customWorkflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Injected Custom Workflow")
        let queued = AgentQueuedDraft(text: "Queued with workflow", tags: [], workflow: customWorkflow)
        f.session.composerState.recoveredQueue = [queued]
        f.session.isDirty = true
        try await f.saveNow()

        let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
        let workspace = f.placement.workspace
        let prepared = try await AgentSessionDataService.shared.preparePersistedHydration(AgentSessionHydrationRequest(
            workspace: workspace, tabID: f.session.tabID, sessionID: sessionID,
            resolvedDisplayName: f.placement.tabName, hasPendingQuestionUI: false,
            isCompressedHistoryRevealed: false, initialPerformanceSnapshot: f.session.transcriptPerformanceSnapshot
        ))
        let payload = try XCTUnwrap(prepared)

        // Pure hydration selection and missing-payload origin construction run off the main thread today.
        guard case let .unique(writer) = f.scope.resolveWriter(workspaceID: workspace.id, sessionID: sessionID) else {
            return XCTFail("Expected unique writer")
        }
        let writerIdentity = writer.identity
        let documentURL = f.root.appendingPathComponent("workspace.json")
        final class OffMainBox: @unchecked Sendable {
            var selection: AgentSessionHydrationRuntime.Selection?
            var originDirectory: URL?
        }
        let offMain = OffMainBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            offMain.selection = AgentSessionHydrationRuntime.selection(
                for: payload, availability: .none, codexDynamicModels: nil
            )
            offMain.originDirectory = AgentMissingPayloadOrigin(
                writer: writerIdentity, workspace: workspace, document: documentURL
            ).directory
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        let resolvedSelection = try XCTUnwrap(offMain.selection)
        XCTAssertEqual(offMain.originDirectory, f.root.standardizedFileURL)

        let freshScope = f.store.makeScope()
        let hydrated = AgentTabSession(tabID: f.session.tabID)
        hydrated.installPersistentSessionBinding(.init(tabID: hydrated.tabID, sessionID: sessionID, workspaceID: workspace.id))
        f.scope.replaceSessions([:])
        freshScope.replaceSessions([hydrated.tabID: hydrated])
        let attempt = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
            hydrated, in: freshScope, transition: hydrated.persistentBindingTransitionToken()
        ))

        let applied = try XCTUnwrap(AgentSessionHydrationRuntime.apply(
            payload, attempt: attempt, selection: resolvedSelection,
            codexPolicy: .init(options: [], defaultEffort: nil, lastUsed: nil),
            indexedPlacement: nil, usage: freshScope.usage, availableWorkflows: [customWorkflow]
        ))
        XCTAssertTrue(applied.commitReadiness())
        XCTAssertEqual(hydrated.selectedWorkflow, customWorkflow)
        XCTAssertEqual(hydrated.composerState.recoveredQueue, [queued])

        // Passing an explicit empty workflow list must not fall back to AgentWorkflowStore.shared.
        let builtInQueued = AgentQueuedDraft(text: "Built-in workflow queued", tags: [], workflow: AgentWorkflow.review.definition)
        let f2 = try Fixture()
        defer { f2.cleanUp() }
        f2.session.composerState.recoveredQueue = [builtInQueued]
        f2.session.isDirty = true
        try await f2.saveNow()
        let sessionID2 = try XCTUnwrap(f2.session.activeAgentSessionID)
        let prepared2 = try await AgentSessionDataService.shared.preparePersistedHydration(AgentSessionHydrationRequest(
            workspace: f2.placement.workspace, tabID: f2.session.tabID, sessionID: sessionID2,
            resolvedDisplayName: f2.placement.tabName, hasPendingQuestionUI: false,
            isCompressedHistoryRevealed: false, initialPerformanceSnapshot: f2.session.transcriptPerformanceSnapshot
        ))
        let payload2 = try XCTUnwrap(prepared2)
        let scope2 = f2.store.makeScope()
        let hydrated2 = AgentTabSession(tabID: f2.session.tabID)
        hydrated2.installPersistentSessionBinding(.init(tabID: hydrated2.tabID, sessionID: sessionID2, workspaceID: f2.placement.workspace.id))
        f2.scope.replaceSessions([:])
        scope2.replaceSessions([hydrated2.tabID: hydrated2])
        let attempt2 = try XCTUnwrap(AgentSessionHydrationRuntime.Attempt.capture(
            hydrated2, in: scope2, transition: hydrated2.persistentBindingTransitionToken()
        ))
        let applied2 = try XCTUnwrap(AgentSessionHydrationRuntime.apply(
            payload2, attempt: attempt2,
            selection: AgentSessionHydrationRuntime.selection(for: payload2, availability: .none, codexDynamicModels: nil),
            codexPolicy: .init(options: [], defaultEffort: nil, lastUsed: nil),
            indexedPlacement: nil, usage: scope2.usage, availableWorkflows: []
        ))
        XCTAssertTrue(applied2.commitReadiness())
        XCTAssertNil(hydrated2.selectedWorkflow, "Explicit value list must bypass AgentWorkflowStore.shared")
        XCTAssertEqual(hydrated2.composerState.recoveredQueue, [builtInQueued])
    }

    /// Exercises value-backed storage inputs, save, reload, and hydration while main is blocked.
    /// Skipped until W4 flips session types from `@MainActor` to `@AgentSessionActor`.
    @MainActor
    func testValueStorageInputsSaveAndHydrationCompleteWhileMainThreadIsBlocked() async throws {
        guard ProcessInfo.processInfo.environment["REPOPROMPT_RUN_OFF_MAIN_SESSION_TESTS"] == "1" else {
            throw XCTSkip("Skipped until W4 switches session persistence and hydration from @MainActor to @AgentSessionActor.")
        }
        let customWorkflow = AgentWorkflowDefinition(customID: UUID(), displayName: "Off-Main Workflow")
        let queued = AgentQueuedDraft(text: "Survives off-main roundtrip", tags: [], workflow: customWorkflow)
        let (f, workspace, sessionID, tabID, persistence, scope, store, initialPerformanceSnapshot) = try await AgentSessionActor.run {
            let f = try Fixture(canonicalOnly: true)
            let workspace = f.placement.workspace
            let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
            let tabID = f.session.tabID
            f.session.composerState.recoveredQueue = [queued]
            f.session.isDirty = true

            let storage = AgentSessionStorageInputs(
                workspace: workspace,
                displayName: "Off-main storage",
                isSuppressed: false,
                attachmentWorkspaceDirectory: FileManager.default.temporaryDirectory
            )
            f.scope.persistence.composition = storage.persistenceComposition(
                scope: f.scope,
                canonicalStorage: .init(workspaceID: workspace.id) { id in
                    id == workspace.id ? workspace : nil
                }
            )
            return (
                f, workspace, sessionID, tabID, f.scope.persistence, f.scope, f.store,
                f.session.transcriptPerformanceSnapshot
            )
        }
        addTeardownBlock {
            await AgentSessionActor.run { f.cleanUp() }
        }
        final class RoundtripBox: @unchecked Sendable {
            var saveResult: Result<Void, AgentSessionPersistenceFailure>?
            var restoredWorkflowID: String?
            var restoredQueueTexts: [String]?
        }
        let box = RoundtripBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.saveResult = await persistence.flushSaveRequired(for: tabID, workspaceID: workspace.id)
            if let payload = try? await AgentSessionDataService.shared.preparePersistedHydration(AgentSessionHydrationRequest(
                workspace: workspace, tabID: tabID, sessionID: sessionID,
                resolvedDisplayName: "Off-main storage", hasPendingQuestionUI: false,
                isCompressedHistoryRevealed: false, initialPerformanceSnapshot: initialPerformanceSnapshot
            )) {
                let selection = AgentSessionHydrationRuntime.selection(
                    for: payload, availability: .none, codexDynamicModels: nil
                )
                let (workflowID, queueTexts) = await Self.hydrateSessionActorHelper(
                    payload: payload, selection: selection,
                    tabID: tabID, sessionID: sessionID, workspaceID: workspace.id,
                    previousScope: scope, store: store, availableWorkflows: [customWorkflow]
                )
                box.restoredWorkflowID = workflowID
                box.restoredQueueTexts = queueTexts
            }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        if case let .failure(error) = box.saveResult {
            XCTFail("Off-main save failed: \(error.message)")
        } else {
            XCTAssertNotNil(box.saveResult)
        }
        XCTAssertEqual(box.restoredWorkflowID, customWorkflow.id)
        XCTAssertEqual(box.restoredQueueTexts, ["Survives off-main roundtrip"])
    }

    /// Runs on the session actor (`@AgentSessionActor`), never `MainActor.run`.
    private static func hydrateSessionActorHelper(
        payload: AgentSessionHydrationPayload,
        selection: AgentSessionHydrationRuntime.Selection,
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID,
        previousScope: AgentSessionRuntimeStore.Scope,
        store: AgentSessionRuntimeStore,
        availableWorkflows: [AgentWorkflowDefinition]
    ) -> (String?, [String]?) {
        previousScope.replaceSessions([:])
        let restoreScope = store.makeScope()
        let restored = AgentTabSession(tabID: tabID)
        restored.installPersistentSessionBinding(.init(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID))
        restoreScope.replaceSessions([tabID: restored])
        guard let attempt = AgentSessionHydrationRuntime.Attempt.capture(
            restored, in: restoreScope, transition: restored.persistentBindingTransitionToken()
        ),
            let applied = AgentSessionHydrationRuntime.apply(
                payload, attempt: attempt, selection: selection,
                codexPolicy: .init(options: [], defaultEffort: nil, lastUsed: nil),
                indexedPlacement: nil, usage: restoreScope.usage, availableWorkflows: availableWorkflows
            ),
            applied.commitReadiness()
        else { return (nil, nil) }
        return (restored.selectedWorkflow?.id, restored.composerState.recoveredQueue.map(\.text))
    }

    /// Closes the chat, renames it from `window`, and runs `change` after the rename has read the
    /// file but before it writes. Returns once the new name is in the file.
    private func renameClosedChat(
        _ f: Fixture, from window: AgentModeViewModel, to name: String, during change: @AgentSessionActor () async throws -> Void
    ) async throws {
        f.scope.replaceSessions([:])
        f.scope.persistence.debounce = {}
        let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
        let read = TestReleaseFence(name: "rename has read the closed chat but not written it")
        defer { read.release() }
        await AgentSessionDataService.shared.test_setBeforeLoadRepairWriteHook { url in
            guard url.lastPathComponent.contains(sessionID.uuidString) else { return }
            await read.enterAndWait()
        }
        addTeardownBlock { await AgentSessionDataService.shared.test_setBeforeLoadRepairWriteHook(nil) }
        await MainActor.run {
            window.renameSession(tabID: f.session.tabID, to: name)
        }
        await read.waitUntilEntered()
        try await change()
        read.release()
        let workspace = f.placement.workspace
        try await AsyncTestWait.waitUntil("the new name reaches the file") {
            let saved = try? await AgentSessionDataService.shared.readSavedConversation(id: sessionID, for: workspace)
            return saved?.name == name
        }
        try await f.settleSaves()
    }

    /// Another window that shows the chat's tab but has no live copy of the chat.
    private func openWindow(on f: Fixture) async -> AgentModeViewModel {
        let tabID = f.session.tabID
        let tabName = f.placement.tabName
        let sessionID = f.session.activeAgentSessionID
        let baseWorkspace = f.placement.workspace
        let vm = await Task { @MainActor in
            var workspace = baseWorkspace
            workspace.composeTabs = [ComposeTabState(
                id: tabID, name: tabName, activeAgentSessionID: sessionID
            )]
            workspace.activeComposeTabID = tabID
            let files = WorkspaceFilesViewModel()
            let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
            let api = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false)
            let prompt = PromptViewModel(fileManager: files, apiSettingsViewModel: api, windowID: -1, settingsManager: WindowSettingsManager(windowID: -1))
            let manager = WorkspaceManagerViewModel(fileManager: files, promptViewModel: prompt, performInitialWorkspaceActivation: false)
            await manager.awaitInitialized()
            manager.workspaces = [workspace]
            manager.activeWorkspace = workspace
            prompt.loadComposeTabsFromWorkspace(workspace)
            let vm = AgentModeViewModel(
                testWindowID: -1406,
                codexControllerFactory: { _, _, _, _, _, _ in preconditionFailure("A rename must not launch a provider") }
            )
            vm.workspaceManager = manager
            vm.promptManager = prompt
            await vm.test_ensureRuntimeBootstrapped()
            // The view model holds the manager weakly, so teardown also keeps it alive for the test.
            self.addTeardownBlock { @MainActor in
                await vm.test_retireAndCancelFixture()
                manager.prepareForWindowClose()
            }
            return vm
        }.value
        XCTAssertNil(vm.test_session(for: tabID))
        return vm
    }

    @AgentSessionActor
    private final class Placement {
        var workspace: WorkspaceModel
        var refusal: String?
        var suppressed = false
        var tabName = "Headless persistence"
        init(_ workspace: WorkspaceModel) {
            self.workspace = workspace
        }

        /// A chat is only saved into a registered project whose document is on disk.
        func writeDocument() throws {
            let document = try snapshot().document
            try FileManager.default.createDirectory(
                at: document.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try document.documentBytes.write(to: document.fileURL, options: .atomic)
        }

        func snapshot() throws -> DomainWorkspaceSnapshot {
            let root = try XCTUnwrap(workspace.customStoragePath)
            return try .init(
                document: .decode(
                    documentBytes: JSONEncoder().encode(workspace), fileURL: root.appendingPathComponent("workspace.json")
                ),
                revisions: .init(workingRevision: 1, savedRevision: 1, dirtyRevision: nil), health: .writable, contexts: []
            )
        }
    }

    @AgentSessionActor
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("M9Persistence-\(UUID())")
        let root: URL
        let store: AgentSessionRuntimeStore
        let scope: AgentSessionRuntimeStore.Scope
        let session = AgentTabSession(tabID: UUID())
        let placement: Placement
        let creation: AgentSessionCreationHandle?

        /// Windows look up owners in the shared store; other tests keep a private one.
        init(fresh: Bool = false, canonicalOnly: Bool = false, store: AgentSessionRuntimeStore? = nil) throws {
            let store = store ?? AgentSessionRuntimeStore()
            self.store = store
            root = AppProfileLocations.current.customWorkspaceDirectory(selectedDirectory: directory)
            let workspace = WorkspaceModel(name: "Headless persistence", repoPaths: [], customStoragePath: root)
            placement = Placement(workspace)
            scope = store.makeScope()
            let claim = AgentSessionCreationClaim(workspaceID: workspace.id)
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: claim.sessionID, workspaceID: workspace.id))
            if fresh { creation = try XCTUnwrap(session.acceptFreshCreation(claim, workspaceID: workspace.id)) }
            else { creation = nil
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
            }
            session.runState = .completed
            session.setItemsSilently([
                AgentChatItem(kind: .user, text: "Persist me without a window", sequenceIndex: 0),
                AgentChatItem(kind: .assistant, text: "A real saved response", sequenceIndex: 1)
            ], reason: .persistedSessionHydration)
            session.nextSequenceIndex = 2
            session.isDirty = true
            scope.replaceSessions([session.tabID: session])
            let placement = placement
            let storage = AgentSessionStorageInputs(
                workspaceID: workspace.id,
                workspaceWithID: { !canonicalOnly && $0 == placement.workspace.id ? placement.workspace : nil },
                displayName: { _ in placement.tabName }, isSuppressed: { placement.suppressed },
                attachmentWorkspaceDirectory: { FileManager.default.temporaryDirectory }
            )
            scope.persistence.composition = storage.persistenceComposition(
                scope: scope, saveAdmission: { _ in placement.refusal },
                canonicalStorage: canonicalOnly ? .init(workspaceID: workspace.id, readWorkspace: { _ in await placement.workspace }) : nil
            )
        }

        func saveNow() async throws {
            try await scope.persistence.flushSaveRequired(for: session.tabID, workspaceID: placement.workspace.id).get()
        }

        func settleSaves() async throws {
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            try await AsyncTestWait.waitUntil("the owner's saves settle") { @AgentSessionActor [self] in
                session.saveDebounceTask == nil && !scope.persistence.queue.hasPendingSave(sessionID: sessionID)
            }
        }

        func assertSaved(name: String, messages: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
            let sessionID = try XCTUnwrap(session.activeAgentSessionID)
            let read = try await AgentSessionDataService.shared.readSavedConversationProjection(id: sessionID, for: placement.workspace)
            let saved = try XCTUnwrap(read, file: file, line: line)
            XCTAssertEqual(saved.name, name, file: file, line: line)
            let transcript = try XCTUnwrap(saved.transcript, file: file, line: line)
            let rows = AgentTranscriptIO.flattenFullTranscript(transcript).filter { $0.kind == .user || $0.kind == .assistant }
            XCTAssertEqual(rows.map(\.text), messages, file: file, line: line)
        }

        func cleanUp() {
            session.saveDebounceTask?.cancel()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
