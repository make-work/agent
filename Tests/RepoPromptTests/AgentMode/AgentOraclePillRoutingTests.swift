import AppKit
import Combine
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@MainActor
final class AgentOraclePillRoutingTests: XCTestCase {
    func testRenamedWorkspaceRoutesChatAndAttachmentsToRegisteredDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceModel(name: "Renamed", repoPaths: [])
        let directory = root.appendingPathComponent("Workspace-Original-\(workspace.id)")
        let document = directory.appendingPathComponent("workspace.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(workspace)
        try bytes.write(to: document)
        let registered = try WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(documentBytes: bytes, fileURL: document)
        let chat = ChatSession(workspaceID: workspace.id, composeTabID: UUID(), name: "History", messages: [])
        let service = ChatDataService(workspaceStorageDirectory: root)
        let file = try await service.saveChatSession(chat, for: registered)
        XCTAssertEqual(file.deletingLastPathComponent().deletingLastPathComponent().path, directory.standardizedFileURL.path)
        let read = try await service.oracleSession(id: chat.id, workspace: registered)
        XCTAssertEqual(read?.id, chat.id)
        let retained = try XCTUnwrap(AgentSessionStorageInputs.retainedAttachmentsRoot(workspace: registered, isSuppressed: false))
        XCTAssertEqual(retained.deletingLastPathComponent().deletingLastPathComponent().path, directory.standardizedFileURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Workspace-Renamed-\(workspace.id)").path))
        let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: JSONEncoder().encode(registered))
        XCTAssertNil(decoded.registeredDocumentURL)
    }

    func testCachedChatURLAndRankedPruneCannotBypassLateSibling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let document = root.appendingPathComponent("Workspace-Original-\(id)/workspace.json")
        let workspace = WorkspaceModel(id: id, name: "Renamed", repoPaths: []).registered(at: document)
        try FileManager.default.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(workspace).write(to: document)
        let service = ChatDataService(workspaceStorageDirectory: root)
        let chat = ChatSession(workspaceID: id, composeTabID: UUID(), name: "History", messages: [])
        let file = try await service.saveChatSession(chat, for: workspace)
        let files = try await service.chatSessionFiles(for: workspace)
        let ranked = try XCTUnwrap(files.first)
        let original = try Data(contentsOf: file)
        let sibling = root.appendingPathComponent("Workspace-Renamed-\(id)/Chats/\(file.lastPathComponent)")
        try FileManager.default.createDirectory(at: sibling.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([2]).write(to: sibling)
        let location = WorkspaceSessionLocation(workspace, root: root)
        XCTAssertFalse(ChatDataService.pruneInactiveSingle(at: ranked, id: chat.id, location: location))
        do {
            _ = try await service.chatSessionFiles(for: workspace, requiringCompleteHistory: true)
            XCTFail("A split history must block a bulk clear before group deletion")
        } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
        do {
            try await service.deleteChatSessionFile(file, id: chat.id, for: workspace)
            XCTFail("Cached file bypassed the conflict")
        } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
        XCTAssertEqual(try Data(contentsOf: file), original)
        try FileManager.default.removeItem(at: sibling)
        let foreign = root.appendingPathComponent(file.lastPathComponent)
        try original.write(to: foreign)
        do {
            try await service.deleteChatSessionFile(foreign, id: chat.id, for: workspace)
            XCTFail("A cached path outside this workspace was deleted")
        } catch WorkspaceSessionLocation.Failure.unavailable {}
        XCTAssertEqual(try Data(contentsOf: foreign), original)
        try await service.deleteChatSessionFile(file, id: chat.id, for: workspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testForeignChatCannotBeLoadedOverwrittenOrRemovedByCachedFileName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let document = root.appendingPathComponent("Workspace-Original-\(id)/workspace.json")
        let workspace = WorkspaceModel(id: id, name: "Renamed", repoPaths: []).registered(at: document)
        try FileManager.default.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(workspace).write(to: document)
        let service = ChatDataService(workspaceStorageDirectory: root)
        let chat = ChatSession(workspaceID: id, composeTabID: UUID(), name: "History", messages: [])
        let file = try await service.saveChatSession(chat, for: workspace)
        for wrongWorkspace in [true, false] {
            var other = ChatSession(workspaceID: id, composeTabID: chat.composeTabID, name: "Foreign", messages: [])
            if wrongWorkspace {
                other = chat
                other.workspaceID = UUID()
            }
            let original = try JSONEncoder().encode(other)
            try original.write(to: file, options: .atomic)
            let files = try await service.chatSessionFiles(for: workspace)
            let batch = try await service.listedChatSessionStubs(from: files, for: workspace, maxConcurrent: 2)
            XCTAssertTrue(batch.sessions.isEmpty)
            XCTAssertEqual(batch.failedCount, 1)
            let listed = try await service.listChatSessions(for: workspace)
            XCTAssertTrue(listed.isEmpty)
            let recent = try await service.mostRecentSession(for: workspace)
            XCTAssertNil(recent)
            let found = try await service.findSession(for: workspace, id: other.id.uuidString)
            XCTAssertNil(found)
            do {
                _ = try await service.oracleSession(id: chat.id, workspace: workspace)
                XCTFail("Read accepted a foreign chat")
            } catch let error as ChatToolError { XCTAssertEqual(error.code, .invalidParams) }
            do {
                _ = try await service.saveChatSession(chat, for: workspace)
                XCTFail("Save overwrote a foreign chat")
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
            do {
                _ = try await service.chatSessionFiles(for: workspace, requiringCompleteHistory: true)
                XCTFail("Bulk clear accepted a foreign chat")
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
            do {
                try await service.deleteChatSessionFile(file, id: chat.id, for: workspace)
                XCTFail("Delete accepted a foreign chat")
            } catch WorkspaceSessionLocation.Failure.conflictingHistory {}
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testSingleOracleModelNameTracksRequestNotPreviousAnswer() {
        let previous = AIChatMessage(content: "old", isUser: false, modelName: "Previous")
        var reply = AIChatMessage(content: "", isUser: false, modelName: "Recorded Model")
        XCTAssertEqual(AgentOraclePillLogic.singleOracleModelName(messages: [previous, reply], activeQueryID: reply.id, isStreaming: true), "Recorded Model")
        reply.setIsFinalized(true)
        XCTAssertEqual(AgentOraclePillLogic.singleOracleModelName(messages: [previous, reply], activeQueryID: nil, isStreaming: false), "Recorded Model")
        let missing = AIChatMessage(content: "error", isUser: false)
        XCTAssertNil(AgentOraclePillLogic.singleOracleModelName(messages: [previous, missing], activeQueryID: missing.id, isStreaming: true))
        XCTAssertNil(AgentOraclePillLogic.singleOracleModelName(messages: [previous, missing], activeQueryID: nil, isStreaming: false))
        XCTAssertNil(AgentOraclePillLogic.singleOracleModelName(messages: [previous], activeQueryID: UUID(), isStreaming: true))
        XCTAssertNil(AgentOraclePillLogic.singleOracleModelName(messages: [previous, AIChatMessage(content: "next", isUser: true)], activeQueryID: nil, isStreaming: false))
    }

    func testSingleOracleModelLabelSurvivesReloadAndSelectionChange() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        var session = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Recorded Oracle", messages: [StoredMessage(isUser: false, rawText: "answer", modelName: "Recorded Model")])
        session.fileURL = try await fixture.oracleViewModel.chatData.saveChatSession(session, for: fixture.workspace)
        fixture.oracleViewModel.sessions = [session.listStub()]
        let loaded = await fixture.oracleViewModel.ensureSessionMessagesLoaded(session.id)
        XCTAssertTrue(loaded)
        let pill = AgentOraclePill(oracleViewModel: fixture.oracleViewModel, windowID: -1, currentTabID: fixture.tabID, activeAgentSessionID: nil, activeRunID: nil)
        XCTAssertEqual(pill.popoverModelName(for: session), "Recorded Model")
        let previousSelection = fixture.composition.promptManager.preferredModel
        defer { fixture.composition.promptManager.preferredModel = previousSelection }
        session.preferredAIModel = "Different Model"
        fixture.composition.promptManager.preferredModel = "Different Model"
        XCTAssertEqual(pill.popoverModelName(for: session), "Recorded Model")
    }

    func testOracleTranscriptPublishesBackgroundChangesOnlyToTheirLane() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        var selected = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Selected", messages: [StoredMessage(isUser: false, rawText: "Retained answer")])
        var sibling = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Sibling", messages: [StoredMessage(isUser: false, rawText: "Another answer")])
        selected.fileURL = try await vm.chatData.saveChatSession(selected, for: fixture.workspace)
        sibling.fileURL = try await vm.chatData.saveChatSession(sibling, for: fixture.workspace)
        vm.sessions = [selected.listStub(), sibling.listStub()]
        XCTAssertNotEqual(vm.currentSessionID, selected.id)
        XCTAssertNotEqual(vm.currentSessionID, sibling.id)

        var selectedPublications = 0
        var siblingPublications = 0
        var wholeModelPublications = 0
        let observers = [
            vm.transcriptChanges(for: selected.id).sink { _ in selectedPublications += 1 },
            vm.transcriptChanges(for: sibling.id).sink { _ in siblingPublications += 1 },
            vm.objectWillChange.sink { _ in wholeModelPublications += 1 }
        ]
        defer { observers.forEach { $0.cancel() } }

        let loadedSelected = await vm.ensureSessionMessagesLoaded(selected.id)
        XCTAssertTrue(loadedSelected)
        let retainedAnswer = try XCTUnwrap(vm.messagesSnapshot(for: selected.id).last)
        XCTAssertTrue(retainedAnswer.isFinalized)
        XCTAssertEqual(selectedPublications, 1)
        XCTAssertEqual(siblingPublications, 0)
        let loadedSibling = await vm.ensureSessionMessagesLoaded(sibling.id)
        XCTAssertTrue(loadedSibling)
        let siblingAnswer = try XCTUnwrap(vm.messagesSnapshot(for: sibling.id).last)
        XCTAssertEqual(selectedPublications, 1)
        XCTAssertEqual(siblingPublications, 1)

        wholeModelPublications = 0
        vm.updateMessage(withId: siblingAnswer.id) { $0.updateContent("Sibling delta") }
        XCTAssertEqual(wholeModelPublications, 0)
        XCTAssertEqual(siblingPublications, 2)
        XCTAssertEqual(selectedPublications, 1)
        XCTAssertEqual(vm.messagesSnapshot(for: selected.id).last?.content, "Retained answer")

        vm.updateMessage(withId: retainedAnswer.id) { $0.updateReasoningContent("Selected reasoning delta") }
        XCTAssertEqual(wholeModelPublications, 0)
        XCTAssertEqual(siblingPublications, 2)
        XCTAssertEqual(selectedPublications, 2)
        XCTAssertEqual(vm.messagesSnapshot(for: selected.id).last?.reasoningRevisionCount, 1)
        XCTAssertEqual(vm.messagesSnapshot(for: selected.id).last?.reasoningContent, "Selected reasoning delta")

        vm.purgeSessionStorage(selected.id)
        XCTAssertEqual(selectedPublications, 3)
        XCTAssertEqual(siblingPublications, 2)
        XCTAssertTrue(vm.messagesSnapshot(for: selected.id).isEmpty)
    }

    func testExplicitRequestStateRejectsBlankStaleTabAndMismatchedSession() throws {
        let tabID = UUID()
        let otherTabID = UUID()
        let workspaceID = UUID()
        let session = ChatSession(workspaceID: workspaceID, composeTabID: tabID, name: "Exact Session")
        let otherSession = ChatSession(workspaceID: workspaceID, composeTabID: tabID, name: "Other Session")

        XCTAssertNil(
            AgentOraclePillLogic.explicitOpenRequest(
                chatID: "  \n ",
                workspaceID: workspaceID,
                tabID: tabID,
                generation: 1
            )
        )

        let request = try XCTUnwrap(
            AgentOraclePillLogic.explicitOpenRequest(
                chatID: session.id.uuidString.lowercased(),
                workspaceID: workspaceID,
                tabID: tabID,
                generation: 4,
                presentation: .generatedAnswerReadOnly
            )
        )
        XCTAssertEqual(request.presentation, .generatedAnswerReadOnly)
        XCTAssertTrue(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: workspaceID,
                currentTabID: tabID
            )
        )
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 5,
                currentWorkspaceID: workspaceID,
                currentTabID: tabID
            )
        )
        XCTAssertNil(AgentOraclePillLogic.reconciledPresentedSessionID(
            currentSessionID: session.id,
            isExplicit: true,
            currentWorkspaceID: UUID(),
            sameTabSessions: [session],
            eligibleSessions: [session],
            streamingSessionIDs: []
        ))
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: workspaceID,
                currentTabID: otherTabID
            )
        )
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: otherSession,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: workspaceID,
                currentTabID: tabID
            )
        )
        XCTAssertFalse(
            AgentOraclePillLogic.shouldPresent(
                session: session,
                for: request,
                currentGeneration: 4,
                currentWorkspaceID: UUID(),
                currentTabID: tabID
            )
        )
    }

    func testCompletedOracleHistorySurvivesRunAdvanceWithinSameAgentSession() {
        let workspaceID = UUID()
        let tabID = UUID()
        let agentID = UUID()
        let previousRunID = UUID()
        let nextRunID = UUID()
        let previous = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            agentModeSessionID: agentID,
            agentModeRunID: previousRunID,
            name: "Completed Oracle",
            messages: [StoredMessage(isUser: false, rawText: "Completed answer", sequenceIndex: 0)]
        )
        let otherAgent = ChatSession(
            agentModeSessionID: UUID(),
            agentModeRunID: nextRunID,
            name: "Other agent",
            messages: previous.messages
        )
        let legacy = ChatSession(name: "Unowned", messages: previous.messages)
        let sessions = [otherAgent, previous, legacy]
        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: sessions,
            streamingSessionIDs: [],
            liveMessageCount: { _ in nil },
            activeAgentSessionID: agentID,
            activeRunID: nextRunID
        )
        XCTAssertEqual(eligible.map(\.id), [previous.id])
        XCTAssertEqual(AgentOraclePillLogic.latestSession(in: eligible, streamingSessionIDs: [])?.id, previous.id)
        XCTAssertEqual(AgentOraclePillLogic.reconciledPresentedSessionID(
            currentSessionID: previous.id,
            isExplicit: false,
            currentWorkspaceID: workspaceID,
            sameTabSessions: sessions,
            eligibleSessions: eligible,
            streamingSessionIDs: []
        ), previous.id)
        XCTAssertEqual(AgentOraclePillLogic.selectedSessionID(
            currentSelectionID: previous.id,
            in: eligible,
            streamingSessionIDs: []
        ), previous.id)
    }

    func testCurrentRunOracleDisplacesHistoryOnlyWhenRenderableOrStreaming() {
        let agentID = UUID()
        let runID = UUID()
        let history = ChatSession(
            agentModeSessionID: agentID,
            agentModeRunID: UUID(),
            name: "History",
            messages: [StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)]
        )
        let current = ChatSession(agentModeSessionID: agentID, agentModeRunID: runID, name: "Current")
        for (streamingIDs, expectedID) in [(Set<UUID>(), history.id), (Set([current.id]), current.id)] {
            let eligible = AgentOraclePillLogic.eligibleSessions(
                sessions: [history, current],
                streamingSessionIDs: streamingIDs,
                liveMessageCount: { _ in nil },
                activeAgentSessionID: agentID,
                activeRunID: runID
            )
            XCTAssertEqual(eligible.map(\.id), [expectedID])
        }
        let eligible = AgentOraclePillLogic.eligibleSessions(
            sessions: [history, current],
            streamingSessionIDs: [],
            liveMessageCount: { $0.id == current.id ? 1 : nil },
            activeAgentSessionID: agentID,
            activeRunID: runID
        )
        XCTAssertEqual(eligible.map(\.id), [current.id])
        XCTAssertEqual(AgentOraclePillLogic.selectedSessionID(
            currentSelectionID: history.id,
            in: eligible,
            streamingSessionIDs: []
        ), current.id)
    }

    func testOracleHistoryFallbackPreservesOwnerAndLegacyPrecedence() {
        let agentID = UUID()
        let runID = UUID()
        let messages = [StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 0)]
        let history = ChatSession(agentModeSessionID: agentID, agentModeRunID: UUID(), name: "History", messages: messages)
        let runless = ChatSession(agentModeSessionID: agentID, name: "Runless", messages: messages)
        let unowned = ChatSession(name: "Unowned", messages: messages)
        let other = ChatSession(agentModeSessionID: UUID(), agentModeRunID: runID, name: "Other", messages: messages)
        let cases: [(sessions: [ChatSession], agent: UUID?, run: UUID?, expected: [UUID])] = [
            ([history, runless, unowned, other], agentID, runID, [runless.id]),
            ([other, unowned], agentID, runID, [unowned.id]),
            ([other], agentID, runID, []),
            ([history, other, unowned], nil, UUID(), [unowned.id]),
            ([history, other, unowned], nil, runID, [other.id]),
            ([history, other, unowned], agentID, nil, [history.id])
        ]
        for item in cases {
            XCTAssertEqual(AgentOraclePillLogic.eligibleSessions(
                sessions: item.sessions,
                streamingSessionIDs: [],
                liveMessageCount: { _ in nil },
                activeAgentSessionID: item.agent,
                activeRunID: item.run
            ).map(\.id), item.expected)
        }
    }

    func testTranscriptActionPolicyMatchesPopoverPresentation() {
        XCTAssertEqual(
            AgentOraclePillLogic.transcriptActionPolicy(for: .standard),
            .standard
        )
        XCTAssertEqual(
            AgentOraclePillLogic.transcriptActionPolicy(for: .generatedAnswerReadOnly),
            .nonMutating
        )
    }

    func testExactInMemoryResolutionUsesUUIDOrShortIDInsteadOfLatestSession() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let exact = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Exact Session",
            savedAt: Date(timeIntervalSince1970: 100),
            messages: [StoredMessage(isUser: false, rawText: "exact", sequenceIndex: 0)]
        )
        let newer = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Newer Session",
            savedAt: Date(timeIntervalSince1970: 200),
            messages: [StoredMessage(isUser: false, rawText: "newer", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [exact, newer]
        let didLoadExactSessionMessages = await fixture.oracleViewModel.ensureSessionMessagesLoaded(exact.id)
        XCTAssertTrue(didLoadExactSessionMessages)

        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(
                in: fixture.oracleViewModel.sessions(forTabID: fixture.tabID),
                streamingSessionIDs: [newer.id]
            )?.id,
            newer.id
        )

        let byUUID = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: exact.id.uuidString.lowercased(),
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(byUUID?.id, exact.id)

        let byShortID = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: exact.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(byShortID?.id, exact.id)
        XCTAssertEqual(fixture.oracleViewModel.messagesSnapshot(for: exact.id).count, 1)
    }

    func testLatestStreamingSessionDoesNotFallbackToStaleCompletedSession() {
        let workspaceID = UUID()
        let tabID = UUID()
        let olderStreaming = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Older Streaming",
            savedAt: Date(timeIntervalSince1970: 100)
        )
        let staleCompleted = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Stale Completed",
            savedAt: Date(timeIntervalSince1970: 300)
        )
        let newerStreaming = ChatSession(
            workspaceID: workspaceID,
            composeTabID: tabID,
            name: "Newer Streaming",
            savedAt: Date(timeIntervalSince1970: 200)
        )
        let sessions = [olderStreaming, staleCompleted, newerStreaming]

        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(
                in: sessions,
                streamingSessionIDs: [olderStreaming.id, newerStreaming.id]
            )?.id,
            newerStreaming.id
        )
        XCTAssertEqual(
            AgentOraclePillLogic.latestStreamingSession(
                in: sessions,
                streamingSessionIDs: [olderStreaming.id, newerStreaming.id]
            )?.id,
            newerStreaming.id
        )
        XCTAssertNil(AgentOraclePillLogic.latestStreamingSession(
            in: sessions,
            streamingSessionIDs: []
        ))
        XCTAssertEqual(
            AgentOraclePillLogic.latestSession(
                in: sessions,
                streamingSessionIDs: []
            )?.id,
            staleCompleted.id
        )
    }

    func testExactPersistedResolutionHydratesAndRegistersUUIDAndShortID() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let persisted = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Persisted Exact Session",
            savedAt: Date(timeIntervalSince1970: 100),
            messages: [StoredMessage(isUser: false, rawText: "persisted", sequenceIndex: 0)]
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            persisted,
            for: fixture.workspace
        )
        let distractor = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Newer Distractor",
            savedAt: Date(timeIntervalSince1970: 300),
            messages: [StoredMessage(isUser: false, rawText: "distractor", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [distractor]

        let byShortID = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: persisted.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(byShortID?.id, persisted.id)
        XCTAssertEqual(
            fixture.oracleViewModel.sessions.first(where: { $0.id == persisted.id })?.messages.count,
            1
        )
        XCTAssertEqual(fixture.oracleViewModel.messagesSnapshot(for: persisted.id).count, 1)

        fixture.oracleViewModel.sessions = [distractor]
        let byUUID = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: persisted.id.uuidString.lowercased(),
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(byUUID?.id, persisted.id)
        XCTAssertTrue(fixture.oracleViewModel.sessions.contains(where: { $0.id == persisted.id }))

        let collidingShortID = "shared-oracle-chat"
        let persistedCollision = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Persisted Collision",
            messages: [StoredMessage(isUser: false, rawText: "same-tab collision", sequenceIndex: 0)],
            shortID: collidingShortID
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            persistedCollision,
            for: fixture.workspace
        )
        let wrongTabCollision = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.otherTabID,
            name: "Wrong Tab Collision",
            messages: [StoredMessage(isUser: false, rawText: "wrong-tab collision", sequenceIndex: 0)],
            shortID: collidingShortID
        )
        fixture.oracleViewModel.sessions = [distractor, wrongTabCollision]

        let collisionResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: collidingShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertEqual(collisionResult?.id, persistedCollision.id)
        XCTAssertEqual(collisionResult?.composeTabID, fixture.tabID)
    }

    func testExactPersistedResolutionRejectsWrongTabAndUnknownWithoutLatestFallback() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let wrongTab = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.otherTabID,
            name: "Wrong Tab Session",
            messages: [StoredMessage(isUser: false, rawText: "wrong tab", sequenceIndex: 0)]
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            wrongTab,
            for: fixture.workspace
        )
        let latest = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Latest Session",
            savedAt: Date(timeIntervalSince1970: 500),
            messages: [StoredMessage(isUser: false, rawText: "latest", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [latest]

        let wrongTabResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: wrongTab.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(wrongTabResult)

        let unknownResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: UUID().uuidString,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(unknownResult)
        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [latest.id])

        let persistedBeforeReassignment = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Reassigned Session",
            messages: [StoredMessage(isUser: false, rawText: "persisted tab", sequenceIndex: 0)]
        )
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(
            persistedBeforeReassignment,
            for: fixture.workspace
        )
        var reassignedInMemory = persistedBeforeReassignment
        reassignedInMemory.composeTabID = fixture.otherTabID
        fixture.oracleViewModel.sessions = [latest, reassignedInMemory]

        let staleDiskResult = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: persistedBeforeReassignment.shortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(staleDiskResult)
        XCTAssertEqual(
            fixture.oracleViewModel.sessions.first(where: { $0.id == persistedBeforeReassignment.id })?.composeTabID,
            fixture.otherTabID
        )
    }

    func testExactResolutionRejectsSameTabShortIDCollisionsInMemoryAndOnDisk() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let sharedShortID = "same-tab-collision"
        let first = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "First Collision",
            messages: [StoredMessage(isUser: false, rawText: "first", sequenceIndex: 0)],
            shortID: sharedShortID
        )
        let second = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Second Collision",
            messages: [StoredMessage(isUser: false, rawText: "second", sequenceIndex: 0)],
            shortID: sharedShortID
        )

        fixture.oracleViewModel.sessions = [first, second]
        let inMemoryCollision = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: sharedShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(inMemoryCollision)

        _ = try await fixture.oracleViewModel.chatData.saveChatSession(first, for: fixture.workspace)
        _ = try await fixture.oracleViewModel.chatData.saveChatSession(second, for: fixture.workspace)
        fixture.oracleViewModel.sessions = [first]
        let mixedCollision = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: sharedShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(mixedCollision)

        fixture.oracleViewModel.sessions = []
        let persistedCollision = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: sharedShortID,
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        XCTAssertNil(persistedCollision)
    }

    func testExactResolutionRejectsWorkspaceMismatch() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let session = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Workspace Bound",
            messages: [StoredMessage(isUser: false, rawText: "workspace", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [session]

        let wrongWorkspace = await fixture.oracleViewModel.resolveExactSessionForPopover(
            chatID: session.shortID,
            workspaceID: UUID(),
            tabID: fixture.tabID
        )
        XCTAssertNil(wrongWorkspace)
    }

    func testAggregateOraclePillCountAndLabelsUseConfiguredOrLatestRequest() {
        let historical = ChatSession(
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 5,
            name: "Historical",
            savedAt: Date(timeIntervalSince1970: 100)
        )
        let latestSingle = ChatSession(
            name: "Latest Single",
            savedAt: Date(timeIntervalSince1970: 200)
        )
        let latestGroupID = UUID()
        let latestProjected = ChatSession(
            oracleGroupID: latestGroupID,
            oracleLaneIndex: 0,
            oracleGroupSize: 4,
            name: "Latest Group",
            savedAt: Date(timeIntervalSince1970: 300)
        )
        let staleSiblingProjection = ChatSession(
            oracleGroupID: latestGroupID,
            oracleLaneIndex: 1,
            oracleGroupSize: 5,
            name: "Stale Group Sibling",
            savedAt: Date(timeIntervalSince1970: 200)
        )
        let invalidProjected = ChatSession(
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 99,
            name: "Invalid Projection",
            savedAt: Date(timeIntervalSince1970: 400)
        )

        XCTAssertEqual(
            AgentOraclePillLogic.aggregateOracleCount(
                configuredAdditionalCount: 2,
                sessions: [historical, latestSingle]
            ),
            1
        )
        XCTAssertEqual(
            AgentOraclePillLogic.aggregateOracleCount(
                configuredAdditionalCount: 4,
                sessions: [historical, staleSiblingProjection, latestProjected]
            ),
            4
        )
        XCTAssertEqual(
            AgentOraclePillLogic.aggregateOracleCount(configuredAdditionalCount: 2, sessions: []),
            3
        )
        XCTAssertEqual(
            AgentOraclePillLogic.aggregateOracleCount(configuredAdditionalCount: 0, sessions: [invalidProjected]),
            5
        )
        XCTAssertFalse(AgentOraclePillLogic.canCopyAll(latestSingle))
        XCTAssertTrue(AgentOraclePillLogic.canCopyAll(latestProjected))
        XCTAssertEqual(
            (0 ... 4).map(OracleConversationExecution.oracleLabel(laneIndex:)),
            ["Oracle", "Oracle 2", "Oracle 3", "Oracle 4", "Oracle 5"]
        )
    }

    func testAggregateOraclePillCountUsesPrimaryOnlyRequestInsteadOfConfiguredOracles() {
        let primaryOnly = ChatSession(
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 1,
            name: "Primary Only"
        )

        XCTAssertEqual(
            AgentOraclePillLogic.aggregateOracleCount(configuredAdditionalCount: 2, sessions: [primaryOnly]),
            1
        )
    }

    func testGroupedExecutionCapturesExactQueryMessageNameAndNeverFallsBackToPredecessor() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        // sendMessage rechecks availability before the placeholder and transport override exist.
        fixture.composition.apiSettingsViewModel.isOpenAIKeyValid = true
        let vm = fixture.oracleViewModel
        defer { vm.setOraclePostPackagingTransportOverrideForTesting(nil) }
        let profile = AgentModelsSettingsProfile(
            planningModelRaw: AIModel.gpt54.rawValue,
            additionalOracleModelRaws: [AIModel.gpt54Mini.rawValue]
        )
        let snapshot = OracleSelectionSnapshot(
            agentModelsProfile: profile, modelPresets: [],
            modelPresetsExposed: false, modelPresetsTemporarilyDisabled: false,
            chatPresets: ChatPreset.BuiltIn.all(),
            defaultChatPresets: [.chat: ChatPreset.BuiltIn.chat]
        )
        let execution = try OracleExecutionResolver(
            resolveModel: AIModel.fromModelName,
            isModelAvailable: { _ in true },
            capturePromptConfiguration: { preset, mode in
                OraclePromptConfiguration(
                    chatPreset: preset, mode: mode,
                    promptContext: PromptContextResolved(
                        includeFiles: false, includeUserPrompt: true, includeMetaPrompts: false,
                        includeFileTree: false, fileTreeMode: .auto,
                        gitInclusion: GitInclusion.none, storedPromptIds: []
                    ),
                    systemPrompt: "Identity capture test", metaInstructions: []
                )
            }
        ).resolve(choice: .oracleSend("current_chat_model"), mode: "chat", snapshot: snapshot)
        let exactName = "  Exact current assistant footer—not the request ID  "
        var queryIDs: [Int: UUID] = [:]
        vm.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let session = try XCTUnwrap(vm.sessions.first { $0.preferredAIModel == model.rawValue })
            let laneIndex = try XCTUnwrap(session.oracleLaneIndex)
            let messages = vm.messagesSnapshot(for: session.id)
            XCTAssertTrue(messages.contains { !$0.isUser && $0.modelName == "PREDECESSOR_MODEL" })
            let activeQueryID = try XCTUnwrap(vm.activeQueryId(for: session.id))
            let query = try XCTUnwrap(messages.first { $0.id == activeQueryID && !$0.isUser })
            XCTAssertNotEqual(query.modelName, "PREDECESSOR_MODEL")
            XCTAssertEqual(vm.oracleMemberPresentation(for: session).capturedModelName, query.modelName, "Placeholder callback publishes this exact query before transport")
            queryIDs[laneIndex] = query.id
            vm.updateMessage(withId: query.id) { message in
                message = AIChatMessage(
                    id: query.id, content: "", isUser: false,
                    modelName: laneIndex == 1 ? exactName : nil
                )
            }
            let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                continuation.yield(ChatStreamOutput(
                    text: "answer-\(laneIndex)", reasoning: nil,
                    tokens: ChatTokenInfo(), terminalOutcome: .completed
                ))
                continuation.finish()
            }
            return (UUID(), stream)
        }
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        let owner = try OracleViewModel.oracleGroupOwner(workspaceID: fixture.workspace.id, tabID: fixture.tabID)
        let completion = try await vm.tool_chatSendWithConfiguredRosterCompletion(
            args: ["message": .string("capture identity"), "new_chat": .bool(true)],
            promptVM: fixture.composition.promptManager,
            tabContext: oracleTabContext(fixture),
            callbacks: AppOracleGroupExecutionCallbacks(
                prepared: { groupID, _, members in
                    self.addTeardownBlock {
                        if let retained = try await store.load(groupID: groupID, owner: owner) {
                            try await store.delete(groupID: groupID, owner: owner, expectedRevision: retained.revision)
                        }
                    }
                    for member in members {
                        let index = try XCTUnwrap(vm.sessions.firstIndex { $0.id == member.memberID.rawValue })
                        XCTAssertNil(vm.oracleMemberPresentation(for: vm.sessions[index]).capturedModelName)
                        vm.sessions[index].messages = [StoredMessage(
                            isUser: false, rawText: "previous turn", modelName: "PREDECESSOR_MODEL"
                        )]
                        let loaded = await vm.ensureSessionMessagesLoaded(member.memberID.rawValue)
                        XCTAssertTrue(loaded)
                    }
                },
                progress: { _ in }, laneProgress: { _, _, _ in }
            ),
            capturedProfile: profile,
            selectionSnapshotOverride: snapshot,
            resolvedStartExecution: execution
        )
        // Settled background lanes may already be unloaded; wait for their saves before reading disk or cleaning up.
        await vm.drainTrackedAutosaves(for: fixture.workspace.id)
        let laneErrors = completion.result.oracleResults.compactMap(\.error).map(\.message).joined(separator: "\n")
        XCTAssertEqual(completion.result.oracleResults.map(\.status), [.completed, .completed], laneErrors)
        XCTAssertEqual(completion.result.oracleResults.map(\.capturedModelName), [nil, exactName])
        XCTAssertEqual(queryIDs.count, 2)
        for member in completion.terminalDocument.members {
            let queryID = try XCTUnwrap(queryIDs[member.laneID.index])
            let session = try XCTUnwrap(vm.sessions.first { $0.id == member.memberID.rawValue })
            let fileURL = try XCTUnwrap(session.fileURL)
            let storedSession = try await vm.chatData.loadChatSession(from: fileURL)
            let query = try XCTUnwrap(storedSession.messages.first { $0.id == queryID && !$0.isUser })
            XCTAssertEqual(completion.result.oracleResults[member.laneID.index].capturedModelName, query.modelName)
            XCTAssertEqual(completion.result.oracleResults[member.laneID.index].assistantReplyID, queryID)
            let current = vm.oracleMemberPresentation(for: session)
            XCTAssertEqual(current.assistantReplyID, queryID)
            let elapsed = try XCTUnwrap(current.elapsedSeconds)
            XCTAssertEqual(current.completedElapsedSeconds(for: AIChatMessage(id: queryID, content: "", isUser: false, isFinalized: true)), elapsed)
        }
        let projections = vm.sessions
        vm.sessions = []
        vm.sessions = projections
        let selected = try XCTUnwrap(projections.first { $0.oracleLaneIndex == 0 })
        await vm.loadOracleGroupPresentation(containing: selected)
        XCTAssertNil(vm.oracleMemberPresentation(for: selected).capturedModelName, "Primary must not borrow its predecessor or the background lane's name")
        let sibling = try XCTUnwrap(projections.first { $0.oracleLaneIndex == 1 })
        XCTAssertEqual(vm.oracleMemberPresentation(for: sibling).capturedModelName, exactName)
    }

    func testGroupedCurrentTurnModelNameRejectsStaleCallbacksAndNeverBorrowsAnotherLane() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let models = try [
            OracleModelReference(modelID: "codex_custom_requested"),
            OracleModelReference(modelID: "grokbuild_custom_requested")
        ]
        let group = try makeCanonicalOracleGroup(fixture: fixture, models: models).group
        let member = group.members[0]
        var session = makeProjection(member: member, group: group, fixture: fixture)
        session.messages = [StoredMessage(isUser: false, rawText: "previous answer", modelName: "PREDECESSOR_MODEL")]
        let sibling = makeProjection(member: group.members[1], group: group, fixture: fixture)
        let turnID = try XCTUnwrap(group.turns.last?.id)
        let invocationID = UUID()
        var presentation = OracleGroupPresentation(document: group, invocationID: invocationID)
        XCTAssertNil(presentation.member(session).providerID)
        XCTAssertNil(presentation.member(session).capturedModelName, "No current placeholder; request IDs and prior messages are not display authority")
        presentation.captureModelName("SIBLING_MODEL", providerID: "grokBuild", member: group.members[1], turnID: turnID, invocationID: invocationID)
        XCTAssertNil(presentation.member(session).capturedModelName)
        XCTAssertNil(presentation.member(session).providerID)
        XCTAssertEqual(presentation.member(sibling).capturedModelName, "SIBLING_MODEL")
        XCTAssertEqual(presentation.member(sibling).providerID, "grokBuild")

        let mismatchedMember = try OracleGroupMember(
            laneID: member.laneID, memberID: member.memberID,
            publicChatID: "not-the-current-member", model: member.model
        )
        let staleCallbacks: [(OracleGroupMember, OracleTurnID, UUID)] = [
            (member, OracleTurnID(rawValue: UUID()), invocationID),
            (member, turnID, UUID()),
            (mismatchedMember, turnID, invocationID)
        ]
        for (callbackMember, callbackTurn, callbackInvocation) in staleCallbacks {
            presentation.captureModelName("STALE_MODEL", providerID: "bogus-provider", member: callbackMember, turnID: callbackTurn, invocationID: callbackInvocation)
            XCTAssertNil(presentation.member(session).capturedModelName)
            XCTAssertNil(presentation.member(session).providerID)
        }

        let exactName = "CLI·Captured display name (High)"
        presentation.captureModelName(exactName, providerID: "codex", member: member, turnID: turnID, invocationID: invocationID)
        var mismatchedSession = session
        mismatchedSession.shortID = "replacement-projection"
        XCTAssertNil(presentation.member(mismatchedSession).capturedModelName)
        XCTAssertNil(presentation.member(mismatchedSession).providerID)
        mismatchedSession = session
        mismatchedSession.workspaceID = UUID()
        XCTAssertNil(presentation.member(mismatchedSession).capturedModelName)
        XCTAssertNil(presentation.member(mismatchedSession).providerID)
        for (sequence, kind) in [OracleProgressKind.laneStarted, .laneSettled].enumerated() {
            presentation.receive(OracleProgressEvent(
                kind: kind, groupID: group.group.id, turnID: turnID,
                laneID: member.laneID, sequence: UInt64(sequence)
            ))
            XCTAssertEqual(presentation.member(session).capturedModelName, exactName)
            XCTAssertEqual(presentation.member(session).providerID, "codex")
        }
        XCTAssertEqual(presentation.member(session).status, .settled)
        XCTAssertEqual(presentation.member(sibling).capturedModelName, "SIBLING_MODEL")
        XCTAssertEqual(presentation.member(sibling).providerID, "grokBuild")
        for (callbackMember, callbackTurn, callbackInvocation) in staleCallbacks {
            presentation.captureModelName("STALE_MODEL", providerID: "bogus-provider", member: callbackMember, turnID: callbackTurn, invocationID: callbackInvocation)
            XCTAssertEqual(presentation.member(session).capturedModelName, exactName)
            XCTAssertEqual(presentation.member(session).providerID, "codex")
        }
        presentation.captureModelName(nil, member: member, turnID: turnID, invocationID: invocationID)
        XCTAssertNil(presentation.member(session).capturedModelName, "No surviving exact-query message must not preserve an older name")
        XCTAssertEqual(presentation.member(session).providerID, "codex")
        presentation.captureModelName(exactName, providerID: "codex", member: member, turnID: turnID, invocationID: invocationID)
        presentation.endExecution()
        XCTAssertNil(presentation.member(session).capturedModelName)
        XCTAssertNil(presentation.member(session).providerID)
        presentation.captureModelName("LATE_MODEL", providerID: "bogus-provider", member: member, turnID: turnID, invocationID: invocationID)
        XCTAssertNil(presentation.member(session).capturedModelName, "Ended invocations cannot republish identity")
        XCTAssertNil(presentation.member(session).providerID)
    }

    func testGroupedTerminalModelNameIsAuthoritativeAcrossColdReloadAndLegacyRemainsUnavailable() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let prepared = try makeCanonicalOracleGroup(fixture: fixture).group
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        try await store.create(prepared)
        addTeardownBlock { try? await self.deleteCanonicalOracleGroup(prepared) }
        let vm = fixture.oracleViewModel
        var projections = prepared.members.map { makeProjection(member: $0, group: prepared, fixture: fixture) }
        projections[1].messages = [StoredMessage(isUser: false, rawText: "older response", modelName: "OLD_FOOTER")]
        vm.sessions = projections
        let invocationID = UUID()
        let turnID = try XCTUnwrap(prepared.turns.last?.id)
        var live = OracleGroupPresentation(document: prepared, invocationID: invocationID)
        live.captureModelName("LIVE_MODEL", providerID: "codex", member: prepared.members[0], turnID: turnID, invocationID: invocationID)
        vm.oracleGroupPresentations[live.key] = live
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[0]).capturedModelName, "LIVE_MODEL")
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[0]).providerID, "codex")

        let terminalName = "  Claude Code exact terminal footer  "
        let terminal = try terminalGroup(prepared, secondaryStatus: .failed, capturedModelNames: [0: terminalName])
        _ = try await OracleGroupTerminalPublisher.publish(
            terminal: terminal, expectedRevision: prepared.revision, store: store
        )
        vm.recordOracleGroupPresentation(terminal)
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[0]).capturedModelName, terminalName)
        XCTAssertNil(vm.oracleMemberPresentation(for: projections[0]).providerID, "Canonical legacy result replaces transient provider identity")
        XCTAssertNil(vm.oracleMemberPresentation(for: projections[1]).capturedModelName, "Legacy result must not borrow a stored footer")
        var terminalPresentation = try XCTUnwrap(vm.oracleGroupPresentations[live.key])
        terminalPresentation.captureModelName("LATE_MODEL", providerID: "bogus-provider", member: prepared.members[0], turnID: turnID, invocationID: invocationID)
        XCTAssertEqual(terminalPresentation.member(projections[0]).capturedModelName, terminalName)
        XCTAssertNil(terminalPresentation.member(projections[0]).providerID)
        vm.recordOracleGroupPresentation(prepared, invocationID: invocationID)
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[0]).capturedModelName, terminalName, "Older prepared publication cannot replace terminal identity")

        vm.sessions = []
        XCTAssertTrue(vm.oracleGroupPresentations.isEmpty)
        vm.sessions = projections
        await vm.loadOracleGroupPresentation(containing: projections[0])
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[0]).capturedModelName, terminalName)
        XCTAssertNil(vm.oracleMemberPresentation(for: projections[0]).providerID)
        XCTAssertNil(vm.oracleMemberPresentation(for: projections[1]).capturedModelName)
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[1]).status, .failed)
    }

    func testGroupedContinuationPreservesLegacyNilProviderRoster() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        // Configure only the fixture's availability flags; all transport remains stubbed.
        fixture.composition.apiSettingsViewModel.isOpenAIKeyValid = true
        fixture.composition.apiSettingsViewModel.isAnthropicKeyValid = true
        let models = try [AIModel.gpt54, .claude4Sonnet].map {
            try OracleModelReference(modelID: $0.rawValue)
        }
        let prepared = try makeCanonicalOracleGroup(fixture: fixture, models: models).group
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        try await store.create(prepared)
        addTeardownBlock { try? await self.deleteCanonicalOracleGroup(prepared) }
        let terminal = try terminalGroup(prepared, secondaryStatus: .completed)
        let previousTurnID = try XCTUnwrap(terminal.turns.last?.id)
        _ = try await OracleGroupTerminalPublisher.publish(
            terminal: terminal, expectedRevision: prepared.revision, store: store
        )
        let projections = terminal.members.map { makeProjection(member: $0, group: terminal, fixture: fixture) }
        vm.sessions = projections
        let profile = AgentModelsSettingsProfile(
            planningModelRaw: AIModel.gpt54Mini.rawValue,
            additionalOracleModelRaws: [AIModel.gpt54Mini.rawValue]
        )
        let snapshot = OracleSelectionSnapshot(
            agentModelsProfile: profile, modelPresets: [],
            modelPresetsExposed: false, modelPresetsTemporarilyDisabled: false,
            chatPresets: ChatPreset.BuiltIn.all(),
            defaultChatPresets: [.chat: ChatPreset.BuiltIn.chat]
        )
        let transportsReady = expectation(description: "Both continuation lanes reached stub transport")
        transportsReady.expectedFulfillmentCount = 2
        let firstLaneSettled = expectation(description: "Primary settled while sibling transport remains gated")
        var streams: [Int: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = [:]
        vm.setOraclePostPackagingTransportOverrideForTesting { _, model in
            let laneIndex = try XCTUnwrap(models.firstIndex { $0.modelID == model.rawValue })
            let (stream, continuation) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            streams[laneIndex] = continuation
            transportsReady.fulfill()
            return (UUID(), stream)
        }
        defer {
            vm.setOraclePostPackagingTransportOverrideForTesting(nil)
            for stream in streams.values {
                stream.finish()
            }
        }
        var capturedMembers: [OracleGroupMember]?
        let invocation = Task { @MainActor in
            try await vm.tool_chatSendWithConfiguredRosterCompletion(
                args: ["message": .string("continue"), "chat_id": .string(terminal.members[0].publicChatID)],
                promptVM: fixture.composition.promptManager,
                tabContext: oracleTabContext(fixture),
                callbacks: AppOracleGroupExecutionCallbacks(
                    prepared: { _, _, members in capturedMembers = members },
                    progress: { event in
                        if event.kind == .laneSettled, event.laneID == terminal.members[0].laneID {
                            firstLaneSettled.fulfill()
                        }
                    },
                    laneProgress: { _, _, _ in }
                ),
                capturedProfile: profile,
                selectionSnapshotOverride: snapshot
            )
        }
        defer { invocation.cancel() }
        await fulfillment(of: [transportsReady], timeout: 5)
        XCTAssertEqual(streams.count, 2)
        XCTAssertEqual(projections.map { vm.oracleMemberPresentation(for: $0).status }, [.streaming, .streaming])
        XCTAssertEqual(projections.map { vm.oracleMemberPresentation(for: $0).providerID }, ["openAI", "anthropic"])

        streams[0]?.yield(ChatStreamOutput(
            text: "primary continuation", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed
        ))
        streams[0]?.finish()
        await fulfillment(of: [firstLaneSettled], timeout: 5)
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[0]).status, .settled)
        XCTAssertEqual(vm.oracleMemberPresentation(for: projections[1]).status, .streaming)
        XCTAssertEqual(projections.map { vm.oracleMemberPresentation(for: $0).providerID }, ["openAI", "anthropic"])

        if let key = OracleGroupPresentation.Key(session: projections[0]),
           let current = vm.oracleGroupPresentations[key],
           let turnID = current.turnID, let invocationID = current.invocationID
        {
            var challenged = current
            challenged.captureModelName("stale turn", providerID: "bogus-prior-turn-provider", member: terminal.members[0], turnID: previousTurnID, invocationID: invocationID)
            XCTAssertEqual(challenged, current, "Prior-turn callbacks cannot replace current identity")
            challenged.captureModelName("stale invocation", providerID: "bogus-other-invocation-provider", member: terminal.members[0], turnID: turnID, invocationID: UUID())
            XCTAssertEqual(challenged, current, "Other invocations cannot replace current identity")
        } else {
            XCTFail("A current invocation must remain observable while its sibling is gated")
        }

        streams[1]?.yield(ChatStreamOutput(
            text: "sibling continuation", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed
        ))
        streams[1]?.finish()
        let completion = try await invocation.value
        await vm.drainTrackedAutosaves(for: fixture.workspace.id)
        XCTAssertEqual(try XCTUnwrap(capturedMembers), terminal.members)
        let laneErrors = completion.result.oracleResults.compactMap(\.error).map(\.message).joined(separator: "\n")
        XCTAssertEqual(completion.result.oracleResults.map(\.status), [.completed, .completed], laneErrors)
        XCTAssertEqual(completion.result.oracleResults.map { $0.executionProfile?.providerID }, ["openAI", "anthropic"])
        let loaded = try await store.load(groupID: terminal.group.id, owner: terminal.owner)
        let continued = try XCTUnwrap(loaded)
        XCTAssertEqual(continued.roster, terminal.roster)
        XCTAssertEqual(continued.members, terminal.members)
        XCTAssertTrue(continued.roster.orderedModels.allSatisfy { $0.providerID == nil })
        XCTAssertEqual(continued.turns.count, terminal.turns.count + 1)
        XCTAssertEqual(continued.turns.first, terminal.turns.first, "Continuation does not backfill historical metadata")
    }

    func testGroupedMemberStatusUsesPersistedFailureWithoutAssistantErrorText() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let prepared = try makeCanonicalOracleGroup(fixture: fixture).group
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        try await store.create(prepared)
        addTeardownBlock { try? await self.deleteCanonicalOracleGroup(prepared) }
        let terminal = try terminalGroup(
            prepared,
            secondaryStatus: .failed,
            elapsedSeconds: 61.25,
            assistantReplyIDs: [0: UUID(), 1: UUID()]
        )
        _ = try await OracleGroupTerminalPublisher.publish(
            terminal: terminal,
            expectedRevision: prepared.revision,
            store: store
        )
        var completed = makeProjection(member: prepared.members[0], group: prepared, fixture: fixture)
        var failed = makeProjection(member: prepared.members[1], group: prepared, fixture: fixture)
        fixture.oracleViewModel.sessions = [completed, failed]
        let canonical = try await fixture.oracleViewModel.oracleGroupCopyPayload(containing: failed)
        XCTAssertEqual(canonical.lanes.map(\.status), [.completed, .failed])
        XCTAssertEqual(OracleLaneMarkdownFormatter.format(canonical), """
        ### Oracle
        - Status: Completed
        - Provider: Provider default / not specified
        - Model: `model-a`
        - Effective effort: Provider default / not specified
        - Chat: `\(completed.shortID)`

        Completed sibling answer

        ### Oracle 2
        - Status: Failed
        - Provider: Provider default / not specified
        - Model: `model-b`
        - Effective effort: Provider default / not specified
        - Chat: `\(failed.shortID)`

        Partial response:
        Unmarked partial answer

        Error [provider_failed]: Synthetic lane failure
        """)
        await fixture.oracleViewModel.loadOracleGroupPresentation(containing: failed)
        XCTAssertEqual(fixture.oracleViewModel.oracleMemberPresentation(for: failed).elapsedSeconds, 61.25)

        let pill = AgentOraclePill(
            oracleViewModel: fixture.oracleViewModel,
            windowID: -1,
            currentTabID: fixture.tabID,
            activeAgentSessionID: nil,
            activeRunID: nil
        )
        completed.messages = [StoredMessage(isUser: false, rawText: "Completed sibling answer")]
        fixture.oracleViewModel.sessions = [completed, failed]
        XCTAssertEqual(pill.memberDotState(for: completed), .completed, "loaded completed sibling")
        completed.messages = []
        fixture.oracleViewModel.sessions = [completed, failed]
        XCTAssertEqual(pill.memberDotState(for: completed), .completed, "unloaded completed sibling")

        let user = StoredMessage(isUser: true, rawText: "test")
        let cases: [(String, [StoredMessage])] = [
            ("empty", []),
            ("user-only", [user]),
            ("partial", [user, StoredMessage(isUser: false, rawText: "Unmarked partial answer")])
        ]
        for (label, messages) in cases {
            failed.messages = messages
            fixture.oracleViewModel.sessions = [completed, failed]
            XCTAssertEqual(pill.memberDotState(for: failed), .failed, label)
        }
    }

    func testGroupedCompletedFooterUsesPersistedExactReplyAndNeverBorrowsPriorTurn() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let prepared = try makeCanonicalOracleGroup(fixture: fixture).group
        let sessions = prepared.members.map { makeProjection(member: $0, group: prepared, fixture: fixture) }
        vm.sessions = sessions
        let replyID = UUID()
        let reply = AIChatMessage(id: replyID, content: "answer", isUser: false, isFinalized: true)
        let other = AIChatMessage(content: "prior answer", isUser: false, isFinalized: true)
        let terminal = try terminalGroup(
            prepared,
            secondaryStatus: .completed,
            elapsedSeconds: 12.5,
            assistantReplyIDs: [0: replyID]
        )
        let decoded = try JSONDecoder().decode(OracleGroupDocument.self, from: JSONEncoder().encode(terminal))
        vm.recordOracleGroupPresentation(decoded)
        XCTAssertEqual(vm.oracleMemberPresentation(for: sessions[0]).completedElapsedSeconds(for: reply), 12.5)
        XCTAssertNil(vm.oracleMemberPresentation(for: sessions[0]).completedElapsedSeconds(for: other))
        XCTAssertNil(vm.oracleMemberPresentation(for: sessions[1]).completedElapsedSeconds(for: reply), "Missing legacy link cannot borrow another lane's reply")
        let nextTurn = try OracleTurnRecord(
            input: OracleInput(mode: .chat, userMessage: "next"),
            state: .prepared,
            startedAt: terminal.updatedAt
        )
        let next = try OracleGroupDocument(
            group: terminal.group, owner: terminal.owner, name: terminal.name,
            revision: terminal.revision + 1, createdAt: terminal.createdAt, updatedAt: terminal.updatedAt,
            roster: terminal.roster, members: terminal.members, turns: terminal.turns + [nextTurn]
        )
        vm.recordOracleGroupPresentation(next, invocationID: UUID())
        XCTAssertNil(vm.oracleMemberPresentation(for: sessions[0]).completedElapsedSeconds(for: reply), "Active next turn cannot reuse prior duration")
        vm.recordOracleGroupPresentation(decoded)
        XCTAssertNil(vm.oracleMemberPresentation(for: sessions[0]).completedElapsedSeconds(for: reply), "Older load cannot restore prior timing")
        let ended = try terminalGroup(next, secondaryStatus: .completed, assistantReplyIDs: [0: replyID])
        vm.recordOracleGroupPresentation(ended)
        XCTAssertNil(vm.oracleMemberPresentation(for: sessions[0]).completedElapsedSeconds(for: reply), "Missing canonical measurement stays absent")
    }

    func testGroupedStatusUsesCurrentOutcomeIdentityAndMatchingLiveEvidence() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let cases: [(OracleLaneResultStatus, OracleMemberPresentation.Status)] = [
            (.completed, .completed), (.failed, .failed), (.cancelled, .cancelled)
        ]
        for (canonicalStatus, expected) in cases {
            let prepared = try makeCanonicalOracleGroup(fixture: fixture).group
            var member = makeProjection(member: prepared.members[1], group: prepared, fixture: fixture)
            member.messages = [StoredMessage(isUser: false, rawText: "Error: not an outcome")]
            let sibling = makeProjection(member: prepared.members[0], group: prepared, fixture: fixture)
            vm.sessions = [sibling, member]
            let pill = AgentOraclePill(
                oracleViewModel: vm, windowID: -1, currentTabID: fixture.tabID,
                activeAgentSessionID: nil, activeRunID: nil
            )
            let turnID = try XCTUnwrap(prepared.turns.last?.id)
            let started = OracleProgressEvent(
                kind: .laneStarted, groupID: prepared.group.id, turnID: turnID,
                laneID: prepared.members[1].laneID, sequence: 0
            )
            var invocationID = UUID()
            vm.recordOracleGroupPresentation(prepared)
            vm.receiveOracleGroupProgress(started, owner: prepared.owner, invocationID: invocationID)
            XCTAssertEqual(vm.oracleMemberPresentation(for: member).status, .unknown, "prepared is not live")

            vm.recordOracleGroupPresentation(prepared, invocationID: invocationID)
            vm.receiveOracleGroupProgress(started, owner: prepared.owner, invocationID: invocationID)
            XCTAssertEqual(vm.oracleMemberPresentation(for: member).status, .streaming)
            vm.receiveOracleGroupProgress(OracleProgressEvent(
                kind: .laneStarted, groupID: prepared.group.id, turnID: turnID,
                laneID: prepared.members[0].laneID, sequence: 0
            ), owner: prepared.owner, invocationID: invocationID)
            let settled = OracleProgressEvent(
                kind: .laneSettled, groupID: prepared.group.id, turnID: turnID,
                laneID: prepared.members[1].laneID, sequence: 1, text: canonicalStatus.rawValue
            )
            vm.receiveOracleGroupProgress(settled, owner: prepared.owner, invocationID: UUID())
            XCTAssertEqual(pill.memberDotState(for: member), .streaming, "Another invocation cannot settle this lane")
            vm.receiveOracleGroupProgress(settled, owner: prepared.owner, invocationID: invocationID)
            vm.receiveOracleGroupProgress(started, owner: prepared.owner, invocationID: invocationID)
            XCTAssertEqual(pill.memberDotState(for: member), .settled, "settled progress is not publication")
            XCTAssertEqual(pill.memberDotState(for: member).rawValue, "Settled · awaiting group")
            XCTAssertEqual(pill.memberDotState(for: sibling), .streaming, "sibling is still running")
            XCTAssertNil(vm.oracleMemberPresentation(for: member).errorMessage)
            vm.recordOracleGroupPresentation(prepared)
            let ignoredEvents = [
                OracleProgressEvent(
                    kind: .laneStarted, groupID: prepared.group.id, turnID: turnID,
                    laneID: prepared.members[1].laneID, sequence: 1
                ),
                OracleProgressEvent(
                    kind: .laneSettled, groupID: prepared.group.id, turnID: turnID,
                    laneID: prepared.members[1].laneID
                ),
                OracleProgressEvent(
                    kind: .laneStarted, groupID: prepared.group.id, turnID: OracleTurnID(rawValue: UUID()),
                    laneID: prepared.members[1].laneID, sequence: 2
                ),
                OracleProgressEvent(
                    kind: .groupSettled, groupID: prepared.group.id, turnID: turnID,
                    sequence: 2, text: canonicalStatus.rawValue
                )
            ]
            for event in ignoredEvents {
                vm.receiveOracleGroupProgress(event, owner: prepared.owner, invocationID: invocationID)
            }
            XCTAssertEqual(pill.memberDotState(for: member), .settled, "stale, missing and mismatched evidence cannot reset settlement")
            XCTAssertEqual(pill.memberDotState(for: sibling), .streaming)

            let terminal = try terminalGroup(prepared, secondaryStatus: canonicalStatus)
            vm.recordOracleGroupPresentation(terminal)
            vm.receiveOracleGroupProgress(started, owner: prepared.owner, invocationID: invocationID)
            vm.recordOracleGroupPresentation(prepared)
            XCTAssertEqual(vm.oracleMemberPresentation(for: member).status, expected, "terminal beats text, live and older loads")
            XCTAssertEqual(
                vm.oracleMemberPresentation(for: member).errorMessage,
                canonicalStatus == .completed ? nil : "[provider_failed] Synthetic lane failure"
            )

            let nextTurn = try OracleTurnRecord(
                input: OracleInput(mode: .chat, userMessage: "next"),
                state: .prepared, startedAt: terminal.updatedAt.addingTimeInterval(1)
            )
            let replacement = try OracleGroupDocument(
                group: terminal.group, owner: terminal.owner, name: terminal.name,
                revision: terminal.revision + 1, createdAt: terminal.createdAt,
                updatedAt: nextTurn.startedAt, roster: terminal.roster, members: terminal.members,
                turns: terminal.turns + [nextTurn]
            )
            invocationID = UUID()
            vm.recordOracleGroupPresentation(replacement, invocationID: invocationID)
            vm.receiveOracleGroupProgress(started, owner: prepared.owner, invocationID: invocationID)
            vm.recordOracleGroupPresentation(terminal)
            XCTAssertEqual(vm.oracleMemberPresentation(for: member).status, .unknown, "new turn fences old results/events")
            vm.receiveOracleGroupProgress(OracleProgressEvent(
                kind: .laneSettled, groupID: replacement.group.id, turnID: nextTurn.id,
                laneID: prepared.members[1].laneID, sequence: 0, text: "completed"
            ), owner: prepared.owner, invocationID: invocationID)
            await vm.finishOracleGroupPresentation(invocationID: UUID())
            XCTAssertEqual(pill.memberDotState(for: member), .settled, "unrelated invocation cannot end settlement")
            await vm.finishOracleGroupPresentation(invocationID: invocationID)
            vm.recordOracleGroupPresentation(replacement)
            vm.receiveOracleGroupProgress(OracleProgressEvent(
                kind: .laneStarted, groupID: replacement.group.id, turnID: nextTurn.id,
                laneID: prepared.members[1].laneID, sequence: 0
            ), owner: prepared.owner, invocationID: invocationID)
            XCTAssertEqual(vm.oracleMemberPresentation(for: member).status, .unknown, "failed publication cannot stay live")

            var mismatched = member
            mismatched.shortID = "different-member"
            vm.sessions = [mismatched]
            XCTAssertEqual(vm.oracleMemberPresentation(for: member).status, .unknown, "replaced projection")
            XCTAssertEqual(vm.oracleMemberPresentation(for: mismatched).status, .unknown, "member identity")
            mismatched.workspaceID = UUID()
            vm.sessions = [mismatched]
            vm.recordOracleGroupPresentation(terminal)
            XCTAssertEqual(vm.oracleMemberPresentation(for: mismatched).status, .unknown, "owner identity")
            XCTAssertTrue(vm.oracleGroupPresentations.isEmpty, "no retained status for absent owners/groups")
        }
    }

    func testOpenGroupPresentationObservesExceptionalOutcomesAndColdReloadWithoutProvider() async throws {
        for expected in [OracleMemberPresentation.Status.failed, .cancelled] {
            let fixture = try await makeFixture()
            defer { fixture.cleanup() }
            let prepared = try makeCanonicalOracleGroup(fixture: fixture).group
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await store.create(prepared)
            addTeardownBlock { try? await self.deleteCanonicalOracleGroup(prepared) }
            let projections = prepared.members.map { makeProjection(member: $0, group: prepared, fixture: fixture) }
            let selected = projections[1]
            let vm = fixture.oracleViewModel
            vm.sessions = projections
            let pill = AgentOraclePill(
                oracleViewModel: vm, windowID: -1, currentTabID: fixture.tabID,
                activeAgentSessionID: nil, activeRunID: nil
            )
            let key = try XCTUnwrap(OracleGroupPresentation.Key(session: selected))
            var observed: [OracleMemberPresentation.Status] = []
            let observation = vm.$oracleGroupPresentations.sink { snapshots in
                observed.append(snapshots[key]?.member(selected).status ?? .unknown)
            }
            defer { observation.cancel() }
            await vm.loadOracleGroupPresentation(containing: selected)
            XCTAssertEqual(pill.memberDotState(for: selected), .unknown)
            var sawPrepared = false
            let invocation = Task { @MainActor in
                do {
                    _ = try await vm.tool_chatSendWithConfiguredRosterCompletion(
                        args: ["message": .string("next"), "chat_id": .string(selected.shortID)],
                        promptVM: fixture.composition.promptManager,
                        tabContext: oracleTabContext(fixture),
                        callbacks: AppOracleGroupExecutionCallbacks(
                            prepared: { _, _, _ in
                                sawPrepared = true
                                XCTAssertEqual(pill.memberDotState(for: selected), .unknown)
                                // Cancel the invoking task, not just the thrown error: reconciliation must
                                // still observe the runtime's published cancellation without a provider run.
                                if expected == .cancelled {
                                    withUnsafeCurrentTask { $0?.cancel() }
                                    XCTAssertTrue(Task.isCancelled)
                                    throw CancellationError()
                                }
                                throw OracleProjectionRoutingTestStop.afterPrepared
                            },
                            progress: { _ in }, laneProgress: { _, _, _ in }
                        ),
                        capturedProfile: AgentModelsSettingsProfile(
                            planningModelRaw: "model-a", additionalOracleModelRaws: ["model-b"]
                        )
                    )
                    XCTFail("Expected prepared callback stop")
                } catch OracleProjectionRoutingTestStop.afterPrepared {
                    XCTAssertEqual(expected, .failed)
                } catch is CancellationError {
                    XCTAssertEqual(expected, .cancelled)
                    XCTAssertTrue(Task.isCancelled)
                }
            }
            try await invocation.value
            XCTAssertTrue(sawPrepared)
            let loaded = try await store.load(groupID: prepared.group.id, owner: prepared.owner)
            let canonical = try XCTUnwrap(loaded)
            XCTAssertEqual(
                canonical.turns.last?.results.map(\.status),
                expected == .cancelled ? [.cancelled, .cancelled] : [.failed, .failed]
            )
            XCTAssertEqual(observed.first, .unknown)
            XCTAssertEqual(observed.last, expected, "existing subscriber sees actual publication")
            XCTAssertEqual(pill.memberDotState(for: selected), expected, "same presentation, without a reload call")
            XCTAssertNotNil(vm.oracleMemberPresentation(for: selected).errorMessage)
            XCTAssertTrue(vm.sessions.allSatisfy(\.messages.isEmpty), "no fabricated error transcript")

            vm.sessions = []
            XCTAssertTrue(vm.oracleGroupPresentations.isEmpty)
            vm.sessions = projections
            await vm.loadOracleGroupPresentation(containing: selected)
            XCTAssertEqual(pill.memberDotState(for: selected), expected, "cold presentation uses stored latest turn")
            try await deleteCanonicalOracleGroup(prepared)
            await vm.loadOracleGroupPresentation(containing: selected)
            XCTAssertEqual(pill.memberDotState(for: selected), .unknown, "missing authority cannot preserve stale success/failure")
        }
    }

    func testGroupedDeleteFallsBackToProjectionCleanupWhenCanonicalDocumentIsMissing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        var projection = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 2,
            name: "Missing Canonical Group",
            messages: [StoredMessage(isUser: false, rawText: "preserve me", sequenceIndex: 0)]
        )
        projection.fileURL = try await fixture.oracleViewModel.chatData.saveChatSession(
            projection,
            for: fixture.workspace
        )
        fixture.oracleViewModel.sessions = [projection]

        let handledAsGroup = try await fixture.oracleViewModel.deleteOracleGroupIfNeeded(containing: projection)
        XCTAssertFalse(handledAsGroup)
        await fixture.oracleViewModel.deleteSession(projection)
        XCTAssertTrue(fixture.oracleViewModel.sessions.isEmpty)
        XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(projection.fileURL).path))
    }

    func testExplicitGroupedContinuationFailsClosedWhenProjectionCanonicalGroupIsMissing() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let projection = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 2,
            oracleModelRaw: "model-a",
            name: "Orphan Group Projection",
            messages: [StoredMessage(isUser: false, rawText: "preserve me", sequenceIndex: 0)]
        )
        fixture.oracleViewModel.sessions = [projection]

        await assertChatToolError(
            code: .internalError,
            message: "Canonical Oracle group was not found."
        ) {
            _ = try await fixture.oracleViewModel.tool_chatSendWithConfiguredRoster(
                args: [
                    "message": .string("continue"),
                    "chat_id": .string(projection.id.uuidString.lowercased())
                ],
                promptVM: fixture.composition.promptManager,
                tabContext: oracleTabContext(fixture),
                capturedProfile: AgentModelsSettingsProfile(planningModelRaw: "model-a")
            )
        }
        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [projection.id])
        XCTAssertEqual(fixture.oracleViewModel.sessions.first?.messages.map(\.rawText), ["preserve me"])
    }

    func testGroupedContinuationRejectsProjectionIdentityMismatches() async throws {
        struct ProjectionMismatchCase {
            let name: String
            let mutate: (inout ChatSession, OracleGroupDocument, OracleGroupMember, Fixture) -> Void
        }
        let cases: [ProjectionMismatchCase] = [
            ProjectionMismatchCase(name: "member ID") { projection, _, _, _ in
                projection = ChatSession(
                    id: UUID(),
                    workspaceID: projection.workspaceID,
                    composeTabID: projection.composeTabID,
                    oracleGroupID: projection.oracleGroupID,
                    oracleLaneIndex: projection.oracleLaneIndex,
                    oracleGroupSize: projection.oracleGroupSize,
                    oracleModelRaw: projection.oracleModelRaw,
                    name: projection.name,
                    shortID: projection.shortID
                )
            },
            ProjectionMismatchCase(name: "short/public chat ID") { projection, _, _, _ in
                projection.shortID = "wrong-public-chat"
            },
            ProjectionMismatchCase(name: "member and public chat IDs") { projection, _, _, _ in
                projection = ChatSession(
                    id: UUID(),
                    workspaceID: projection.workspaceID,
                    composeTabID: projection.composeTabID,
                    oracleGroupID: projection.oracleGroupID,
                    oracleLaneIndex: projection.oracleLaneIndex,
                    oracleGroupSize: projection.oracleGroupSize,
                    oracleModelRaw: projection.oracleModelRaw,
                    name: projection.name,
                    shortID: "wrong-public-chat"
                )
            },
            ProjectionMismatchCase(name: "workspace") { projection, _, _, _ in
                projection.workspaceID = UUID()
            },
            ProjectionMismatchCase(name: "tab") { projection, _, _, fixture in
                projection.composeTabID = fixture.otherTabID
            },
            ProjectionMismatchCase(name: "group") { projection, _, _, _ in
                projection.oracleGroupID = UUID()
            },
            ProjectionMismatchCase(name: "lane") { projection, _, _, _ in
                projection.oracleLaneIndex = 1
            },
            ProjectionMismatchCase(name: "size") { projection, _, _, _ in
                projection.oracleGroupSize = 3
            },
            ProjectionMismatchCase(name: "model") { projection, _, _, _ in
                projection.oracleModelRaw = "different-model"
            }
        ]

        for mismatch in cases {
            let fixture = try await makeFixture()
            let canonical = try makeCanonicalOracleGroup(fixture: fixture)
            try await AppDomainRuntimeComposition.shared.oracleConversationStore.create(canonical.group)
            addTeardownBlock { try? await self.deleteCanonicalOracleGroup(canonical.group) }
            var projection = makeProjection(
                member: canonical.group.members[0],
                group: canonical.group,
                fixture: fixture
            )
            mismatch.mutate(&projection, canonical.group, canonical.group.members[0], fixture)
            let unchangedIdentity = ProjectionIdentitySnapshot(projection)
            fixture.oracleViewModel.sessions = [projection]

            await assertChatToolError(
                code: .internalError,
                message: "Oracle group projection identity conflict.",
                mismatch.name
            ) {
                _ = try await fixture.oracleViewModel.tool_chatSendWithConfiguredRosterCompletion(
                    args: [
                        "message": .string("continue"),
                        "chat_id": .string(canonical.group.members[0].publicChatID)
                    ],
                    promptVM: fixture.composition.promptManager,
                    tabContext: oracleTabContext(fixture),
                    callbacks: stopAfterPreparedCallbacks(),
                    capturedProfile: AgentModelsSettingsProfile(
                        planningModelRaw: "model-a",
                        additionalOracleModelRaws: ["model-b"]
                    )
                )
            }
            XCTAssertEqual(
                fixture.oracleViewModel.sessions.first.map(ProjectionIdentitySnapshot.init),
                unchangedIdentity,
                mismatch.name
            )
            try await deleteCanonicalOracleGroup(canonical.group)
            fixture.cleanup()
        }
    }

    func testGroupedContinuationRejectsDuplicateCanonicalLaneClaims() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let canonical = try makeCanonicalOracleGroup(fixture: fixture)
        try await AppDomainRuntimeComposition.shared.oracleConversationStore.create(canonical.group)
        addTeardownBlock { try? await self.deleteCanonicalOracleGroup(canonical.group) }
        let member = canonical.group.members[0]
        let projection = makeProjection(member: member, group: canonical.group, fixture: fixture)
        let duplicate = ChatSession(
            id: UUID(),
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: canonical.group.group.id.rawValue,
            oracleLaneIndex: member.laneID.index,
            oracleGroupSize: canonical.group.group.size,
            oracleModelRaw: member.model.modelID,
            name: projection.name,
            shortID: "duplicate-canonical-lane"
        )
        fixture.oracleViewModel.sessions = [projection, duplicate]

        await assertChatToolError(
            code: .internalError,
            message: "Oracle group projection identity conflict."
        ) {
            _ = try await fixture.oracleViewModel.tool_chatSendWithConfiguredRosterCompletion(
                args: [
                    "message": .string("continue"),
                    "chat_id": .string(member.publicChatID)
                ],
                promptVM: fixture.composition.promptManager,
                tabContext: oracleTabContext(fixture),
                callbacks: stopAfterPreparedCallbacks(),
                capturedProfile: AgentModelsSettingsProfile(
                    planningModelRaw: "model-a",
                    additionalOracleModelRaws: ["model-b"]
                )
            )
        }
        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [projection.id, duplicate.id])
    }

    func testGroupedProjectionRestorationRepairsNameOnlyWhenIdentityMatches() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let canonical = try makeCanonicalOracleGroup(fixture: fixture)
        try await AppDomainRuntimeComposition.shared.oracleConversationStore.create(canonical.group)
        addTeardownBlock { try? await self.deleteCanonicalOracleGroup(canonical.group) }
        var projection = makeProjection(
            member: canonical.group.members[0],
            group: canonical.group,
            fixture: fixture
        )
        projection.name = "Mutable presentation name"
        let beforeIdentity = ProjectionIdentitySnapshot(projection)
        fixture.oracleViewModel.sessions = [projection]

        do {
            _ = try await fixture.oracleViewModel.tool_chatSendWithConfiguredRosterCompletion(
                args: [
                    "message": .string("continue"),
                    "chat_id": .string(canonical.group.members[0].publicChatID)
                ],
                promptVM: fixture.composition.promptManager,
                tabContext: oracleTabContext(fixture),
                callbacks: stopAfterPreparedCallbacks(),
                capturedProfile: AgentModelsSettingsProfile(
                    planningModelRaw: "model-a",
                    additionalOracleModelRaws: ["model-b"]
                )
            )
            XCTFail("Expected prepared callback stop")
        } catch OracleProjectionRoutingTestStop.afterPrepared {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let restored = try XCTUnwrap(fixture.oracleViewModel.sessions.first)
        XCTAssertEqual(restored.name, OracleConversationExecution.oracleProjectionName(base: canonical.group.name, laneIndex: 0))
        XCTAssertEqual(ProjectionIdentitySnapshot(restored), beforeIdentity)
    }

    func testLegacyMessageOnlySelectionPrefersTabActiveThenMostRecentEligibleSession() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let active = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Active",
            savedAt: Date(timeIntervalSince1970: 100)
        )
        let recentGroupProjection = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 2,
            name: "Recent Group Projection",
            savedAt: Date(timeIntervalSince1970: 200)
        )
        fixture.oracleViewModel.sessions = [active, recentGroupProjection]
        fixture.composition.workspaceManager.setActiveChatSessionID(active.id, forTabID: fixture.tabID)

        let selectedActive = try await fixture.oracleViewModel.locateOrCreateChat(
            nil,
            tabID: fixture.tabID,
            activateInUI: false
        )
        XCTAssertEqual(selectedActive, active.id)

        fixture.composition.workspaceManager.setActiveChatSessionID(nil, forTabID: fixture.tabID)
        XCTAssertEqual(
            fixture.oracleViewModel.resolveImplicitOracleContinuationCandidate(
                tabID: fixture.tabID,
                activateInUI: false
            )?.id,
            recentGroupProjection.id
        )
        let selectedRecent = try await fixture.oracleViewModel.locateOrCreateChat(
            nil,
            tabID: fixture.tabID,
            activateInUI: false
        )
        XCTAssertEqual(selectedRecent, recentGroupProjection.id)
        XCTAssertEqual(fixture.oracleViewModel.sessions.count, 2)
    }

    func testFrozenImplicitSessionIdentitySurvivesShortIDCollision() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let sharedShortID = "collision-shared"
        let first = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "First",
            savedAt: Date(timeIntervalSince1970: 200),
            shortID: sharedShortID
        )
        let selected = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Selected",
            savedAt: Date(timeIntervalSince1970: 100),
            shortID: sharedShortID
        )
        fixture.oracleViewModel.sessions = [first, selected]
        fixture.composition.workspaceManager.setActiveChatSessionID(selected.id, forTabID: fixture.tabID)

        let candidate = try XCTUnwrap(fixture.oracleViewModel.resolveImplicitOracleContinuationCandidate(
            tabID: fixture.tabID,
            activateInUI: false
        ))
        XCTAssertEqual(candidate.id, selected.id)
        XCTAssertEqual(fixture.oracleViewModel.resolveSession(id: sharedShortID)?.id, first.id)

        let resumed = try await fixture.oracleViewModel.locateOrCreateChat(
            nil,
            tabID: fixture.tabID,
            activateInUI: false,
            implicitSessionID: candidate.id
        )
        XCTAssertEqual(resumed, selected.id)
    }

    func testFrozenImplicitSessionIdentityPreservesSessionOwnerMatchWithoutExplicitRejection() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let agentSessionID = UUID()
        let session = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentSessionID,
            agentModeRunID: UUID(),
            name: "Session-Owned Legacy Run"
        )
        fixture.oracleViewModel.sessions = [session]

        let candidate = try XCTUnwrap(fixture.oracleViewModel.resolveImplicitOracleContinuationCandidate(
            tabID: fixture.tabID,
            activateInUI: false,
            agentModeSessionID: agentSessionID,
            agentModeRunID: nil
        ))
        XCTAssertEqual(candidate.id, session.id)
        XCTAssertFalse(OracleConversationHistory.sessionMatchesOracleOwnerForExplicitContinuation(
            session,
            agentModeSessionID: agentSessionID,
            agentModeRunID: nil
        ))

        let resumed = try await fixture.oracleViewModel.locateOrCreateChat(
            nil,
            tabID: fixture.tabID,
            activateInUI: false,
            agentModeSessionID: agentSessionID,
            agentModeRunID: nil,
            implicitSessionID: candidate.id
        )
        XCTAssertEqual(resumed, session.id)
    }

    func testGroupedDeleteRejectsProjectionThatIsNotACanonicalMember() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let owner = try OracleConversationOwner(
            kind: "app-tab",
            identifier: "workspace:\(fixture.workspace.id.uuidString):tab:\(fixture.tabID.uuidString)"
        )
        let models = try ["model-a", "model-b"].map {
            try OracleModelReference(providerID: "fixture", modelID: $0)
        }
        let descriptor = try OracleGroupDescriptor(size: models.count)
        let members = try models.enumerated().map { index, model in
            try OracleGroupMember(
                laneID: OracleLaneID(index: index),
                publicChatID: "canonical-\(index)",
                model: model
            )
        }
        let timestamp = Date(timeIntervalSince1970: 1000)
        let group = try OracleGroupDocument(
            group: descriptor,
            owner: owner,
            name: "Canonical Group",
            revision: 1,
            createdAt: timestamp,
            updatedAt: timestamp,
            roster: OracleRoster(primary: models[0], additional: Array(models.dropFirst())),
            members: members,
            turns: [OracleTurnRecord(
                input: OracleInput(mode: .chat, userMessage: "test"),
                state: .prepared,
                startedAt: timestamp
            )]
        )
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        try await store.create(group)
        var mismatchedProjection = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: descriptor.id.rawValue,
            oracleLaneIndex: 0,
            oracleGroupSize: 2,
            name: "Forged Projection",
            messages: [StoredMessage(isUser: false, rawText: "preserve me", sequenceIndex: 0)]
        )
        mismatchedProjection.fileURL = try await fixture.oracleViewModel.chatData.saveChatSession(
            mismatchedProjection,
            for: fixture.workspace
        )
        fixture.oracleViewModel.sessions = [mismatchedProjection]

        let handledAsGroup = try await fixture.oracleViewModel.deleteOracleGroupIfNeeded(containing: mismatchedProjection)
        let retained = try await store.load(groupID: descriptor.id, owner: owner)
        if let retained {
            try await store.delete(
                groupID: retained.group.id,
                owner: owner,
                expectedRevision: retained.revision
            )
        }

        XCTAssertFalse(handledAsGroup)
        XCTAssertNotNil(retained)
        XCTAssertEqual(fixture.oracleViewModel.sessions.map(\.id), [mismatchedProjection.id])
        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(mismatchedProjection.fileURL).path))
    }

    private func assertChatToolError(
        code: ChatToolErrorCode,
        message: String,
        _ context: String = "",
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected ChatToolError \(context)")
        } catch let error as ChatToolError {
            XCTAssertEqual(error.code, code, context)
            XCTAssertEqual(error.message, message, context)
        } catch {
            XCTFail("Unexpected error \(context): \(error)")
        }
    }

    private func terminalGroup(
        _ prepared: OracleGroupDocument,
        secondaryStatus: OracleLaneResultStatus,
        capturedModelNames: [Int: String] = [:],
        elapsedSeconds: Double? = nil,
        assistantReplyIDs: [Int: UUID] = [:]
    ) throws -> OracleGroupDocument {
        let results = try prepared.members.map { member in
            let status: OracleLaneResultStatus = member.laneID.index == 0 ? .completed : secondaryStatus
            return try OracleLaneResult(
                laneIndex: member.laneID.index,
                chatID: member.publicChatID,
                providerID: member.model.providerID,
                modelID: member.model.modelID,
                status: status,
                elapsedSeconds: elapsedSeconds,
                capturedModelName: capturedModelNames[member.laneID.index],
                response: status == .completed ? "Completed sibling answer" : nil,
                error: status == .completed ? nil : OracleLaneError(
                    code: "provider_failed", message: "Synthetic lane failure", partialResponse: "Unmarked partial answer"
                ),
                assistantReplyID: assistantReplyIDs[member.laneID.index]
            )
        }
        return try prepared.settling(OracleGroupResult(
            groupID: prepared.group.id,
            status: secondaryStatus == .completed ? .completed : .partialFailure,
            oracleResults: results
        ), finishedAt: prepared.updatedAt.addingTimeInterval(10))
    }

    private func makeCanonicalOracleGroup(
        fixture: Fixture,
        models suppliedModels: [OracleModelReference]? = nil
    ) throws -> (owner: OracleConversationOwner, group: OracleGroupDocument) {
        let owner = try OracleViewModel.oracleGroupOwner(
            workspaceID: fixture.workspace.id,
            tabID: fixture.tabID
        )
        let models = try suppliedModels ?? ["model-a", "model-b"].map {
            try OracleModelReference(modelID: $0)
        }
        let descriptor = try OracleGroupDescriptor(size: models.count)
        let memberIDs = models.map { _ in UUID() }
        let members = try models.enumerated().map { index, model in
            let name = OracleConversationExecution.oracleProjectionName(base: "Canonical Group", laneIndex: index)
            return try OracleGroupMember(
                laneID: OracleLaneID(index: index),
                memberID: OracleMemberID(rawValue: memberIDs[index]),
                publicChatID: ChatSession.makeShortID(name: name, uuid: memberIDs[index]),
                model: model
            )
        }
        let timestamp = Date(timeIntervalSince1970: 1000)
        let roster = try OracleRoster(primary: models[0], additional: Array(models.dropFirst()))
        let group = try OracleGroupDocument(
            group: descriptor,
            owner: owner,
            name: "Canonical Group",
            revision: 1,
            createdAt: timestamp,
            updatedAt: timestamp,
            roster: roster,
            members: members,
            turns: [OracleTurnRecord(
                input: OracleInput(mode: .chat, userMessage: "test"),
                state: .prepared,
                startedAt: timestamp
            )]
        )
        return (owner, group)
    }

    private func makeProjection(
        member: OracleGroupMember,
        group: OracleGroupDocument,
        fixture: Fixture
    ) -> ChatSession {
        ChatSession(
            id: member.memberID.rawValue,
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: group.group.id.rawValue,
            oracleLaneIndex: member.laneID.index,
            oracleGroupSize: group.group.size,
            oracleModelRaw: member.model.modelID,
            name: OracleConversationExecution.oracleProjectionName(base: group.name, laneIndex: member.laneID.index),
            shortID: member.publicChatID
        )
    }

    private func deleteCanonicalOracleGroup(_ group: OracleGroupDocument) async throws {
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        if let retained = try await store.load(groupID: group.group.id, owner: group.owner) {
            try await store.delete(
                groupID: retained.group.id,
                owner: retained.owner,
                expectedRevision: retained.revision
            )
        }
    }

    private func oracleTabContext(_ fixture: Fixture) -> OracleSendTabContext {
        OracleSendTabContext(
            tabID: fixture.tabID,
            workspaceID: fixture.workspace.id,
            packaging: OracleSendPackagingContext(
                sourceTabID: fixture.tabID,
                sourceWorkspaceID: fixture.workspace.id,
                sourceSelectionRevision: 0,
                sourceAgentSessionID: nil,
                sourceAgentRunID: nil,
                promptText: "",
                selection: StoredSelection(),
                lookupContext: nil,
                reviewGitContext: .automaticOnly(),
                provenance: .direct
            )
        )
    }

    private func stopAfterPreparedCallbacks() -> AppOracleGroupExecutionCallbacks {
        AppOracleGroupExecutionCallbacks(
            prepared: { _, _, _ in throw OracleProjectionRoutingTestStop.afterPrepared },
            progress: { _ in },
            laneProgress: { _, _, _ in }
        )
    }

    private struct ProjectionIdentitySnapshot: Equatable {
        let id: UUID
        let shortID: String
        let workspaceID: UUID?
        let composeTabID: UUID?
        let oracleGroupID: UUID?
        let oracleLaneIndex: Int?
        let oracleGroupSize: Int?
        let oracleModelRaw: String?

        init(_ session: ChatSession) {
            id = session.id
            shortID = session.shortID
            workspaceID = session.workspaceID
            composeTabID = session.composeTabID
            oracleGroupID = session.oracleGroupID
            oracleLaneIndex = session.oracleLaneIndex
            oracleGroupSize = session.oracleGroupSize
            oracleModelRaw = session.oracleModelRaw
        }
    }

    private enum OracleProjectionRoutingTestStop: Error {
        case afterPrepared
    }

    private static var nextFixtureWindowID = -1200

    private static func allocateFixtureWindowID() -> Int {
        nextFixtureWindowID -= 1
        return nextFixtureWindowID
    }

    @MainActor
    private final class CountingOraclePillViewModel: OracleViewModel {
        var tabSessionReads = 0
        var snapshotReads = 0

        override func sessions(forTabID tabID: UUID?) -> [ChatSession] {
            tabSessionReads += 1
            return super.sessions(forTabID: tabID)
        }

        override func messagesSnapshot(for sessionID: UUID?) -> [AIChatMessage] {
            snapshotReads += 1
            return super.messagesSnapshot(for: sessionID)
        }
    }

    func testOraclePillRowRefreshSnapshotsTabOnceAndSkipsUnchangedInputs() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = CountingOraclePillViewModel(
            aiQueriesService: fixture.composition.aiQueriesService,
            promptViewModel: fixture.composition.promptManager,
            workspaceManager: fixture.composition.workspaceManager,
            chatData: fixture.composition.chatDataService
        )
        let agentID = UUID()
        let base = Date(timeIntervalSince1970: 8000)
        func session(id: UUID = UUID(), tabID: UUID, index: Int) -> ChatSession {
            let start = base.addingTimeInterval(TimeInterval(index))
            return ChatSession(
                id: id,
                workspaceID: fixture.workspace.id,
                composeTabID: tabID,
                agentModeSessionID: agentID,
                name: "Oracle \(index)",
                savedAt: start.addingTimeInterval(100),
                messages: [
                    StoredMessage(isUser: true, rawText: "question \(index)", timestamp: start, sequenceIndex: 0),
                    StoredMessage(isUser: false, rawText: "answer \(index)", timestamp: start.addingTimeInterval(40), sequenceIndex: 1)
                ]
            )
        }
        let overlapping = (0 ..< 20).map { session(tabID: fixture.tabID, index: $0) }
        let unrelated = (0 ..< 280).map { session(tabID: fixture.otherTabID, index: $0) }
        vm.sessions = overlapping + unrelated
        vm.tabSessionReads = 0
        vm.snapshotReads = 0
        // The row cache is view state, so only an installed view keeps it between refreshes.
        let host = NSHostingView(rootView: AgentOraclePill(
            oracleViewModel: vm, windowID: -1, currentTabID: fixture.tabID,
            activeAgentSessionID: agentID, activeRunID: nil
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 60),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        try await AsyncTestWait.waitUntil("the appearing pill reads every overlapping chat") {
            vm.snapshotReads >= 20
        }
        XCTAssertEqual(vm.tabSessionReads, 1, "One tab snapshot serves the body and the refresh")
        let firstSnapshotReads = vm.snapshotReads
        XCTAssertEqual(firstSnapshotReads, 20)

        vm.setSessionStreaming(overlapping[0].id, queryId: UUID(), streamId: nil)
        defer { vm.clearSessionStreaming(overlapping[0].id) }
        try await AsyncTestWait.waitUntil("the changed streaming state refreshes the row") {
            vm.snapshotReads > firstSnapshotReads
        }
        XCTAssertEqual(vm.tabSessionReads, 1, "Unchanged chats are not scanned again")

        // A chat saved later changes no streaming state.
        let readsBeforeLateSave = vm.snapshotReads
        vm.sessions.append(session(tabID: fixture.tabID, index: overlapping.count))
        let rowReads = readsBeforeLateSave + overlapping.count + 1
        try? await AsyncTestWait.waitUntil("the row takes in the late chat") { vm.snapshotReads >= rowReads }
        XCTAssertGreaterThanOrEqual(vm.snapshotReads, rowReads, "The row takes in the late chat")
        XCTAssertEqual(vm.tabSessionReads, 2)
    }

    func testAChatListedTwiceIsShownOnce() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = CountingOraclePillViewModel(
            aiQueriesService: fixture.composition.aiQueriesService,
            promptViewModel: fixture.composition.promptManager,
            workspaceManager: fixture.composition.workspaceManager,
            chatData: fixture.composition.chatDataService
        )
        let agentID = UUID()
        let start = Date(timeIntervalSince1970: 7000)
        let chat = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Listed twice",
            savedAt: start.addingTimeInterval(10),
            messages: [StoredMessage(isUser: true, rawText: "question", timestamp: start, sequenceIndex: 0)]
        )
        vm.sessions = [chat, chat]
        let pill = AgentOraclePill(
            oracleViewModel: vm, windowID: -1, currentTabID: fixture.tabID,
            activeAgentSessionID: agentID, activeRunID: nil
        )
        vm.snapshotReads = 0
        pill.refreshRow()
        XCTAssertEqual(vm.snapshotReads, 1, "One chat, however often it is listed")
    }

    func testFailedFollowUpStaysInItsOverlapRowWithRunningOracle() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let agentID = UUID()
        let base = Date(timeIntervalSince1970: 9000)
        let continued = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Continued Oracle",
            savedAt: base.addingTimeInterval(20),
            messages: [
                StoredMessage(isUser: true, rawText: "first question", timestamp: base, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "first answer", timestamp: base.addingTimeInterval(10), sequenceIndex: 1),
                StoredMessage(isUser: true, rawText: "follow-up question", timestamp: base.addingTimeInterval(30), sequenceIndex: 2)
            ],
            preferredAIModel: AIModel.gpt54.rawValue
        )
        let runningStart = base.addingTimeInterval(40)
        let running = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Running Oracle",
            savedAt: runningStart.addingTimeInterval(1),
            messages: [StoredMessage(isUser: true, rawText: "other question", timestamp: runningStart, sequenceIndex: 0)],
            preferredAIModel: AIModel.gpt54Mini.rawValue
        )
        vm.sessions = [continued, running]
        vm.messageStore[continued.id] = [
            AIChatMessage(content: "first question", isUser: true, timestamp: base),
            AIChatMessage(content: "first answer", isUser: false, timestamp: base.addingTimeInterval(10)),
            AIChatMessage(content: "follow-up question", isUser: true, timestamp: base.addingTimeInterval(30))
        ]
        vm.messageStore[running.id] = [
            AIChatMessage(content: "other question", isUser: true, timestamp: runningStart)
        ]
        vm.setSessionStreaming(continued.id, queryId: UUID(), streamId: nil)
        vm.setSessionStreaming(running.id, queryId: UUID(), streamId: nil)
        defer {
            vm.clearSessionStreaming(continued.id)
            vm.clearSessionStreaming(running.id)
            vm.messageStore.removeValue(forKey: continued.id)
            vm.messageStore.removeValue(forKey: running.id)
            vm.streamWatchdogNowForTesting = nil
        }
        let finish = base.addingTimeInterval(50)
        vm.streamWatchdogNowForTesting = { finish }
        vm.clearSessionStreaming(continued.id)

        let continuedSpan = try XCTUnwrap(vm.oracleSpan(for: continued))
        let runningSpan = try XCTUnwrap(vm.oracleSpan(for: running))
        XCTAssertEqual(continuedSpan.start, base.addingTimeInterval(30))
        XCTAssertEqual(continuedSpan.end, finish)
        XCTAssertEqual(AgentOraclePillLogic.sideBySide([continuedSpan, runningSpan], with: continued.id), [continued.id, running.id])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide([continuedSpan, runningSpan], with: running.id), [continued.id, running.id])
        XCTAssertEqual(vm.oracleRowPresentation(for: continued).status, .unknown)
        XCTAssertEqual(vm.oracleRowPresentation(for: running).status, .streaming)
        let pill = AgentOraclePill(
            oracleViewModel: vm, windowID: -1, currentTabID: fixture.tabID,
            activeAgentSessionID: agentID, activeRunID: nil
        )
        XCTAssertEqual(pill.memberDotState(for: continued), .unknown)
        XCTAssertEqual(pill.memberDotState(for: running), .streaming)
    }

    private func makeFixture() async throws -> Fixture {
        let previousAutoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(previousAutoStart, commit: false) }
        let composition = WindowStateCompositionFactory.make(
            windowID: Self.allocateFixtureWindowID(),
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()

        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentOraclePillRoutingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)

        var workspace = WorkspaceModel(name: "Oracle Pill Test", repoPaths: [], customStoragePath: storageRoot)
        let tabID = UUID()
        let otherTabID = UUID()
        workspace.composeTabs = [ComposeTabState(id: tabID), ComposeTabState(id: otherTabID)]
        workspace.activeComposeTabID = tabID
        composition.workspaceManager.workspaces.append(workspace)
        composition.workspaceManager.activeWorkspace = workspace
        composition.promptManager.loadComposeTabsFromWorkspace(workspace)
        await composition.oracleViewModel.loadSessionsFromWorkspace()
        composition.oracleViewModel.sessions = []

        return Fixture(
            composition: composition,
            workspace: workspace,
            tabID: tabID,
            otherTabID: otherTabID,
            storageRoot: storageRoot
        )
    }

    func testCurrentSessionStreamingDeltasDoNotBroadcastObjectWillChangeToSiblingOracleLanes() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let groupID = UUID()
        var lane0 = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: groupID,
            oracleLaneIndex: 0,
            name: "Oracle Lane 0",
            messages: [StoredMessage(isUser: false, rawText: "Initial lane 0")]
        )
        var lane1 = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: groupID,
            oracleLaneIndex: 1,
            name: "Oracle Lane 1",
            messages: [StoredMessage(isUser: false, rawText: "Retained lane 1 answer")]
        )
        lane0.fileURL = try await vm.chatData.saveChatSession(lane0, for: fixture.workspace)
        lane1.fileURL = try await vm.chatData.saveChatSession(lane1, for: fixture.workspace)
        vm.sessions = [lane0.listStub(), lane1.listStub()]

        let loadedLane0 = await vm.ensureSessionMessagesLoaded(lane0.id)
        let loadedLane1 = await vm.ensureSessionMessagesLoaded(lane1.id)
        XCTAssertTrue(loadedLane0)
        XCTAssertTrue(loadedLane1)
        XCTAssertFalse(vm.sessionNeedsMessageLoad(for: lane0.id))
        XCTAssertFalse(vm.sessionNeedsMessageLoad(for: lane1.id))

        // Foreground multi-Oracle groups select Lane 0 as currentSessionID while streaming.
        vm.currentSessionID = lane0.id
        vm.setDisplayedSession(lane0.id)
        let lane0MessageID = try XCTUnwrap(vm.messagesSnapshot(for: lane0.id).last?.id)
        vm.setSessionStreaming(lane0.id, queryId: lane0MessageID, streamId: nil)
        defer { vm.clearSessionStreaming(lane0.id) }

        var lane0Publications = 0
        var lane1Publications = 0
        var wholeModelPublications = 0
        let observers = [
            vm.transcriptChanges(for: lane0.id).sink { _ in lane0Publications += 1 },
            vm.transcriptChanges(for: lane1.id).sink { _ in lane1Publications += 1 },
            vm.objectWillChange.sink { _ in wholeModelPublications += 1 }
        ]
        defer { observers.forEach { $0.cancel() } }

        for step in 1 ... 30 {
            vm.updateMessage(withId: lane0MessageID) { msg in
                msg.updateContent("Lane 0 streaming token \(step)")
                msg.updateReasoningContent("Reasoning \(step)")
            }
        }

        XCTAssertEqual(wholeModelPublications, 0, "In-place streaming deltas on currentSessionID must not broadcast objectWillChange to unrelated Oracle popover lanes")
        XCTAssertEqual(lane1Publications, 0)
        XCTAssertEqual(lane0Publications, 30)
        XCTAssertEqual(vm.messages.last?.content, "Lane 0 streaming token 30")
        XCTAssertEqual(vm.messagesSnapshot(for: lane1.id).last?.content, "Retained lane 1 answer")

        // Structural changes (appending a new message) must still notify objectWillChange.
        vm.withSessionMessages(lane0.id) { messages in
            messages.append(AIChatMessage(content: "Follow-up", isUser: true))
        }
        XCTAssertEqual(wholeModelPublications, 1)
    }

    func testChatTranscriptNearBottomZoneHysteresisPreventsScrollFlicker() {
        XCTAssertEqual(ChatTranscriptNearBottomZone.classify(contentHeight: 500, visibleMaxY: 500), .near)
        XCTAssertEqual(ChatTranscriptNearBottomZone.classify(contentHeight: 1000, visibleMaxY: 976), .near)
        XCTAssertEqual(ChatTranscriptNearBottomZone.classify(contentHeight: 1000, visibleMaxY: 975), .hysteresis)
        XCTAssertEqual(ChatTranscriptNearBottomZone.classify(contentHeight: 1000, visibleMaxY: 940), .hysteresis)
        XCTAssertEqual(ChatTranscriptNearBottomZone.classify(contentHeight: 1000, visibleMaxY: 939), .away)

        // Inside the hysteresis deadband, neither state flips.
        XCTAssertTrue(ChatTranscriptNearBottomZone.hysteresis.updatedNearBottom(current: true))
        XCTAssertFalse(ChatTranscriptNearBottomZone.hysteresis.updatedNearBottom(current: false))
        XCTAssertTrue(ChatTranscriptNearBottomZone.near.updatedNearBottom(current: false))
        XCTAssertFalse(ChatTranscriptNearBottomZone.away.updatedNearBottom(current: true))
    }

    func testOraclePopoverChatMessagesViewScrollsAndStreamsWithoutRunawayLayout() async throws {
        final class CountingHostingView<Content: View>: NSHostingView<Content> {
            var layoutCallCount = 0

            override func layout() {
                layoutCallCount += 1
                super.layout()
            }
        }

        func firstScrollView(in view: NSView) -> NSScrollView? {
            if let scrollView = view as? NSScrollView {
                return scrollView
            }
            for subview in view.subviews {
                if let found = firstScrollView(in: subview) {
                    return found
                }
            }
            return nil
        }

        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let longMarkdown = (1 ... 18).map { index in
            """
            ### Section \(index)

            Retained Oracle explanation paragraph \(index) with **formatting** and `inlineCode` for layout measurement verification.

            ```swift
            struct LaneItem\(index) {
                let value: Int = \(index)
            }
            ```
            """
        }.joined(separator: "\n\n")

        let groupID = UUID()
        var lane0 = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: groupID,
            oracleLaneIndex: 0,
            name: "Streaming Lane 0",
            messages: [StoredMessage(isUser: false, rawText: "Initial stream")]
        )
        let lane1Question = "Review the architecture"
        var lane1 = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            oracleGroupID: groupID,
            oracleLaneIndex: 1,
            name: "Settled Lane 1",
            messages: [
                // Legacy histories can decode multiple messages with the same sequence index.
                StoredMessage(isUser: true, rawText: lane1Question, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: longMarkdown, sequenceIndex: 0)
            ]
        )
        lane0.fileURL = try await vm.chatData.saveChatSession(lane0, for: fixture.workspace)
        lane1.fileURL = try await vm.chatData.saveChatSession(lane1, for: fixture.workspace)
        vm.sessions = [lane0.listStub(), lane1.listStub()]
        _ = await vm.ensureSessionMessagesLoaded(lane0.id)
        _ = await vm.ensureSessionMessagesLoaded(lane1.id)
        XCTAssertEqual(vm.messagesSnapshot(for: lane1.id).map(\.id), lane1.messages.map(\.id))
        vm.currentSessionID = lane0.id
        let lane0MessageID = try XCTUnwrap(vm.messagesSnapshot(for: lane0.id).last?.id)
        // Mark Lane 0 actively streaming before mounting the popover so neither
        // `setDisplayedSession` nor a later streaming toggle schedules an unrelated
        // `upcomingInputTokenText` or `streamingSessions` layout pass mid-measurement.
        vm.setSessionStreaming(lane0.id, queryId: lane0MessageID, streamId: nil)
        defer { vm.clearSessionStreaming(lane0.id) }
        vm.setDisplayedSession(lane0.id)

        let rootView = ChatMessagesView(
            viewModel: vm,
            autoScrollEnabled: .constant(false),
            bottomOcclusion: 0,
            showsScrollControls: true,
            autoScrollOnAppear: false,
            sessionIDOverride: lane1.id,
            actionPolicy: .nonMutating
        )
        .frame(width: 800, height: 580)

        let hostingView = CountingHostingView(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 580),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.layoutIfNeeded()
        defer { window.orderOut(nil) }

        func awaitQuiescentLayout(after phase: String) async throws -> Int {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            var quietSince = clock.now
            var previous = hostingView.layoutCallCount
            repeat {
                try await Task.sleep(for: .milliseconds(25))
                window.layoutIfNeeded()
                let now = clock.now
                let current = hostingView.layoutCallCount
                if current != previous {
                    quietSince = now
                    previous = current
                } else if quietSince.duration(to: now) >= .milliseconds(100) {
                    return current
                }
            } while clock.now < deadline
            XCTFail("Oracle transcript layout did not stay quiet after \(phase)")
            return previous
        }

        _ = try await awaitQuiescentLayout(after: "mount")

        // Drive manual scrolling across the settled answer and verify layout converges cleanly.
        let scrollView = try XCTUnwrap(firstScrollView(in: hostingView))
        let documentView = try XCTUnwrap(scrollView.documentView)
        let clipView = scrollView.contentView
        let maxY = documentView.bounds.height - clipView.bounds.height
        XCTAssertGreaterThan(maxY, 1, "The retained transcript must be tall enough to scroll")
        let initialY = clipView.bounds.minY
        var didScroll = false
        for fraction in [0.0, 0.35, 0.7, 1.0, 0.5, 0.0] {
            clipView.scroll(to: NSPoint(x: 0, y: maxY * fraction))
            scrollView.reflectScrolledClipView(clipView)
            try await Task.sleep(for: .milliseconds(15))
            if abs(clipView.bounds.minY - initialY) > 1 {
                didScroll = true
            }
        }
        XCTAssertTrue(didScroll, "The fixture must move the transcript viewport")
        let postScrollLayoutCount = try await awaitQuiescentLayout(after: "manual scrolling")
        let layoutPassBudget = 40
        XCTAssertLessThan(
            postScrollLayoutCount,
            layoutPassBudget,
            "Scrolling a settled Oracle answer must keep hosting-view layout passes bounded"
        )

        // Check the view's streaming inputs directly. AppKit can also perform deferred
        // layout from scrolling, independently of whether Lane 1 receives an update.
        var sourcePublications = 0
        var siblingPublications = 0
        var wholeModelPublications = 0
        let observers = [
            vm.transcriptChanges(for: lane0.id).sink { _ in sourcePublications += 1 },
            vm.transcriptChanges(for: lane1.id).sink { _ in siblingPublications += 1 },
            vm.objectWillChange.sink { _ in wholeModelPublications += 1 }
        ]
        for step in 1 ... 20 {
            vm.updateMessage(withId: lane0MessageID) { msg in
                msg.updateContent("Lane 0 delta \(step)")
            }
        }
        observers.forEach { $0.cancel() }
        XCTAssertEqual(sourcePublications, 20)
        XCTAssertEqual(siblingPublications, 0)
        XCTAssertEqual(wholeModelPublications, 0)
        let postStreamLayoutCount = try await awaitQuiescentLayout(after: "sibling streaming")
        XCTAssertLessThan(postStreamLayoutCount, layoutPassBudget, "Sibling streaming must keep layout passes bounded")
        XCTAssertEqual(vm.messagesSnapshot(for: lane1.id).map(\.content), [lane1Question, longMarkdown])
    }

    func testFinishedOracleStaysInTheRowWhileAnotherRuns() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let agentID = UUID()
        let start = Date(timeIntervalSince1970: 1000)
        let finished = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Finished Oracle",
            savedAt: start.addingTimeInterval(20),
            messages: [
                StoredMessage(isUser: true, rawText: "first question", timestamp: start, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "first answer", timestamp: start.addingTimeInterval(10), sequenceIndex: 1)
            ],
            preferredAIModel: AIModel.gpt54.rawValue
        )
        let runningStart = start.addingTimeInterval(4)
        let running = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Running Oracle",
            savedAt: runningStart.addingTimeInterval(1),
            messages: [StoredMessage(isUser: true, rawText: "second question", timestamp: runningStart, sequenceIndex: 0)],
            preferredAIModel: AIModel.gpt54Mini.rawValue
        )
        fixture.oracleViewModel.sessions = [finished, running]
        fixture.oracleViewModel.setSessionStreaming(running.id, queryId: UUID(), streamId: nil)
        defer { fixture.oracleViewModel.clearSessionStreaming(running.id) }

        let finishedSpan = try XCTUnwrap(fixture.oracleViewModel.oracleSpan(for: finished))
        let runningSpan = try XCTUnwrap(fixture.oracleViewModel.oracleSpan(for: running))
        XCTAssertEqual(finishedSpan, OracleSpan(key: finished.id, start: start, end: start.addingTimeInterval(10)))
        XCTAssertEqual(runningSpan, OracleSpan(key: running.id, start: runningStart, end: nil))
        let spans = [finishedSpan, runningSpan]
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(spans, with: finished.id), [finished.id, running.id])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(spans, with: running.id), [finished.id, running.id])
    }

    func testSideBySideKeepsAChainOfThreeAndSeparatesSequentialRuns() {
        let base = Date(timeIntervalSince1970: 2000)
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let later = UUID()
        let chain = [
            OracleSpan(key: first, start: base, end: base.addingTimeInterval(10)),
            OracleSpan(key: second, start: base.addingTimeInterval(5), end: base.addingTimeInterval(15)),
            OracleSpan(key: third, start: base.addingTimeInterval(12), end: base.addingTimeInterval(20)),
            OracleSpan(key: later, start: base.addingTimeInterval(20), end: base.addingTimeInterval(30))
        ]
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(chain, with: first), [first, second, third])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(chain, with: third), [first, second, third])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(chain, with: later), [later])

        let sequential = [
            OracleSpan(key: first, start: base, end: base.addingTimeInterval(10)),
            OracleSpan(key: second, start: base.addingTimeInterval(10), end: base.addingTimeInterval(20))
        ]
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(sequential, with: first), [first])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(sequential, with: second), [second])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(sequential, with: third), [third])
    }

    func testOracleSpanUsesLoadedUserStartAndSavedAssistantEnd() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let sessionID = UUID()
        let savedStart = Date(timeIntervalSince1970: 3000)
        let loadedStart = savedStart.addingTimeInterval(7)
        let savedAnswer = savedStart.addingTimeInterval(12)
        let liveAnswer = savedStart.addingTimeInterval(500)
        let session = ChatSession(
            id: sessionID,
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Span Oracle",
            savedAt: savedStart.addingTimeInterval(600),
            messages: [
                StoredMessage(isUser: true, rawText: "saved question", timestamp: savedStart, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "saved answer", timestamp: savedAnswer, sequenceIndex: 1)
            ]
        )
        fixture.oracleViewModel.messageStore[sessionID] = [
            AIChatMessage(content: "loaded question", isUser: true, timestamp: loadedStart),
            AIChatMessage(content: "live answer", isUser: false, timestamp: liveAnswer)
        ]
        let span = try XCTUnwrap(fixture.oracleViewModel.oracleSpan(for: session))
        XCTAssertEqual(span.key, sessionID)
        XCTAssertEqual(span.start, loadedStart)
        XCTAssertEqual(span.end, savedAnswer, "A live assistant timestamp marks the answer start, not its end")

        fixture.oracleViewModel.messageStore[sessionID] = [
            AIChatMessage(content: "only user", isUser: true, timestamp: loadedStart)
        ]
        let noSavedAnswer = ChatSession(
            id: sessionID,
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "No saved answer",
            savedAt: savedStart.addingTimeInterval(40),
            messages: [StoredMessage(isUser: true, rawText: "saved question", timestamp: savedStart, sequenceIndex: 0)]
        )
        XCTAssertEqual(fixture.oracleViewModel.oracleSpan(for: noSavedAnswer)?.end, noSavedAnswer.savedAt)

        let unloaded = ChatSession(workspaceID: fixture.workspace.id, composeTabID: fixture.tabID, name: "Unloaded")
        XCTAssertNil(fixture.oracleViewModel.oracleSpan(for: unloaded))
    }

    func testGroupAndSingleOverlapInRowKeys() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let groupID = UUID()
        let base = Date(timeIntervalSince1970: 4000)
        let agentID = UUID()
        let lane0 = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            oracleGroupID: groupID,
            oracleLaneIndex: 0,
            oracleGroupSize: 2,
            name: "Lane 0",
            savedAt: base.addingTimeInterval(30),
            messages: [
                StoredMessage(isUser: true, rawText: "question", timestamp: base, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "answer", timestamp: base.addingTimeInterval(10), sequenceIndex: 1)
            ]
        )
        let lane1 = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            oracleGroupID: groupID,
            oracleLaneIndex: 1,
            oracleGroupSize: 2,
            name: "Lane 1",
            savedAt: base.addingTimeInterval(25),
            messages: [
                StoredMessage(isUser: true, rawText: "question", timestamp: base.addingTimeInterval(3), sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "answer", timestamp: base.addingTimeInterval(18), sequenceIndex: 1)
            ]
        )
        let single = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Single",
            savedAt: base.addingTimeInterval(35),
            messages: [
                StoredMessage(isUser: true, rawText: "single question", timestamp: base.addingTimeInterval(5), sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "single answer", timestamp: base.addingTimeInterval(22), sequenceIndex: 1)
            ],
            preferredAIModel: AIModel.gpt54.rawValue
        )
        fixture.oracleViewModel.sessions = [lane0, lane1, single]
        let spans = [lane0, lane1, single].compactMap { fixture.oracleViewModel.oracleSpan(for: $0) }
        XCTAssertEqual(Set(spans.map(\.key)), [groupID, single.id])
        let groupSpans = spans.filter { $0.key == groupID }
        XCTAssertEqual(Set(groupSpans.map(\.start)), [base, base.addingTimeInterval(3)])
        XCTAssertEqual(Set(groupSpans.map(\.end)), [base.addingTimeInterval(10), base.addingTimeInterval(18)])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(spans, with: single.id), [groupID, single.id])
        XCTAssertEqual(AgentOraclePillLogic.sideBySide(spans, with: groupID), [groupID, single.id])
        XCTAssertEqual(fixture.oracleViewModel.oracleRowPresentation(for: lane0), fixture.oracleViewModel.oracleMemberPresentation(for: lane0))
    }

    func testSingleOracleRowPresentationTracksProviderAndState() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let start = Date(timeIntervalSince1970: 5000)
        var session = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Single Oracle",
            savedAt: start.addingTimeInterval(5),
            messages: [StoredMessage(isUser: true, rawText: "question", timestamp: start, sequenceIndex: 0)],
            preferredAIModel: AIModel.gpt54.rawValue
        )
        fixture.oracleViewModel.sessions = [session]
        var presentation = fixture.oracleViewModel.oracleRowPresentation(for: session)
        XCTAssertEqual(presentation.providerID, "openAI")
        XCTAssertEqual(presentation.status, .unknown)
        XCTAssertEqual(presentation.status.rawValue, "Status unknown")

        fixture.oracleViewModel.setSessionStreaming(session.id, queryId: UUID(), streamId: nil)
        presentation = fixture.oracleViewModel.oracleRowPresentation(for: session)
        XCTAssertEqual(presentation.status, .streaming)
        XCTAssertEqual(presentation.status.rawValue, "In progress")
        fixture.oracleViewModel.clearSessionStreaming(session.id)

        session.messages.append(StoredMessage(isUser: false, rawText: "answer", timestamp: start.addingTimeInterval(3), sequenceIndex: 1))
        fixture.oracleViewModel.sessions = [session]
        presentation = fixture.oracleViewModel.oracleRowPresentation(for: session)
        XCTAssertEqual(presentation.status, .completed)
        XCTAssertEqual(presentation.status.rawValue, "Completed")
        let pill = AgentOraclePill(
            oracleViewModel: fixture.oracleViewModel,
            windowID: -1,
            currentTabID: fixture.tabID,
            activeAgentSessionID: nil,
            activeRunID: nil
        )
        XCTAssertEqual(pill.memberDotState(for: session), .completed)

        session.preferredAIModel = "definitely-not-a-model"
        fixture.oracleViewModel.sessions = [session]
        XCTAssertNil(fixture.oracleViewModel.oracleRowPresentation(for: session).providerID)
        session.preferredAIModel = nil
        fixture.oracleViewModel.sessions = [session]
        XCTAssertNil(fixture.oracleViewModel.oracleRowPresentation(for: session).providerID)
    }

    func testRowLoadsUnloadedChatsAfterOpeningAtMostEight() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let agentID = UUID()
        let anchorStart = Date(timeIntervalSince1970: 6000)
        let anchor = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Anchor",
            savedAt: anchorStart.addingTimeInterval(1000),
            messages: [
                StoredMessage(isUser: true, rawText: "anchor question", timestamp: anchorStart, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "anchor answer", timestamp: anchorStart.addingTimeInterval(5), sequenceIndex: 1)
            ],
            preferredAIModel: AIModel.gpt54.rawValue
        )
        var saved: [ChatSession] = []
        for index in 0 ..< 10 {
            var candidate = ChatSession(
                workspaceID: fixture.workspace.id,
                composeTabID: fixture.tabID,
                agentModeSessionID: agentID,
                name: "Later \(index)",
                savedAt: anchorStart.addingTimeInterval(TimeInterval(10 + index)),
                messages: [
                    StoredMessage(isUser: true, rawText: "question \(index)", timestamp: anchorStart.addingTimeInterval(2), sequenceIndex: 0),
                    StoredMessage(isUser: false, rawText: "answer \(index)", timestamp: anchorStart.addingTimeInterval(TimeInterval(8 + index)), sequenceIndex: 1)
                ],
                preferredAIModel: AIModel.gpt54Mini.rawValue
            )
            candidate.fileURL = try await vm.chatData.saveChatSession(candidate, for: fixture.workspace)
            saved.append(candidate)
        }
        var savedAnchor = anchor
        savedAnchor.fileURL = try await vm.chatData.saveChatSession(anchor, for: fixture.workspace)
        let stubs = ([savedAnchor] + saved).map { $0.listStub() }
        vm.sessions = stubs

        let pill = AgentOraclePill(
            oracleViewModel: vm,
            windowID: -1,
            currentTabID: fixture.tabID,
            activeAgentSessionID: agentID,
            activeRunID: nil
        )
        XCTAssertNil(vm.oracleSpan(for: stubs[0]))
        await pill.loadRowInputsOnOpen(for: stubs[0], isCurrent: { true }, onLoaded: {})

        let expectedLoadedIDs = Set([savedAnchor.id] + saved.prefix(7).map(\.id))
        let loaded = ([savedAnchor] + saved).filter { !vm.sessionNeedsMessageLoad(for: $0.id) }
        XCTAssertEqual(Set(loaded.map(\.id)), expectedLoadedIDs)
        XCTAssertTrue(vm.sessionNeedsMessageLoad(for: saved[7].id), "The eighth oldest later chat is beyond the cap")
        let loadedAnchor = try XCTUnwrap(vm.sessions.first { $0.id == savedAnchor.id })
        XCTAssertNotNil(vm.oracleSpan(for: loadedAnchor))
        let spans = vm.sessions.compactMap { vm.oracleSpan(for: $0) }
        XCTAssertEqual(Set(AgentOraclePillLogic.sideBySide(spans, with: savedAnchor.id)), expectedLoadedIDs)
    }

    func testCopyAllHoldsAGroupAndASingleInRowOrder() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let vm = fixture.oracleViewModel
        let prepared = try makeCanonicalOracleGroup(fixture: fixture).group
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        try await store.create(prepared)
        addTeardownBlock { try? await self.deleteCanonicalOracleGroup(prepared) }
        let terminal = try terminalGroup(prepared, secondaryStatus: .failed)
        _ = try await OracleGroupTerminalPublisher.publish(
            terminal: terminal,
            expectedRevision: prepared.revision,
            store: store
        )
        let projections = prepared.members.map { makeProjection(member: $0, group: prepared, fixture: fixture) }
        let singleStart = Date(timeIntervalSince1970: 2000)
        let single = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            name: "Single Oracle",
            savedAt: singleStart.addingTimeInterval(20),
            messages: [
                StoredMessage(isUser: true, rawText: "single question", timestamp: singleStart, sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "Saved single answer", timestamp: singleStart.addingTimeInterval(5), sequenceIndex: 1)
            ],
            preferredAIModel: AIModel.gpt54.rawValue,
            shortID: "single-chat"
        )
        vm.sessions = projections + [single]
        vm.messageStore[single.id] = [
            AIChatMessage(content: "single question", isUser: true, timestamp: singleStart),
            AIChatMessage(content: "Single answer", isUser: false, timestamp: singleStart.addingTimeInterval(5), modelName: "Recorded Model")
        ]

        let payload = try await vm.oracleRowCopyPayload(projections + [single])
        XCTAssertEqual(payload.lanes.map(\.laneIndex), [0, 1, 2])
        XCTAssertEqual(OracleLaneMarkdownFormatter.format(payload), """
        ### Oracle
        - Status: Completed
        - Provider: Provider default / not specified
        - Model: `model-a`
        - Effective effort: Provider default / not specified
        - Chat: `\(projections[0].shortID)`

        Completed sibling answer

        ### Oracle 2
        - Status: Failed
        - Provider: Provider default / not specified
        - Model: `model-b`
        - Effective effort: Provider default / not specified
        - Chat: `\(projections[1].shortID)`

        Partial response:
        Unmarked partial answer

        Error [provider_failed]: Synthetic lane failure

        ### Oracle 3
        - Status: Completed
        - Provider: `openAI`
        - Model: `Recorded Model`
        - Effective effort: Provider default / not specified
        - Chat: `single-chat`

        Single answer
        """)
    }

    func testCopyAllFailsIfAGroupInTheRowCannotBeRead() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let agentID = UUID()
        let single = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            name: "Single",
            savedAt: Date(timeIntervalSince1970: 1000),
            messages: [
                StoredMessage(isUser: true, rawText: "question", timestamp: Date(timeIntervalSince1970: 900), sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "answer", timestamp: Date(timeIntervalSince1970: 950), sequenceIndex: 1)
            ],
            preferredAIModel: AIModel.gpt54.rawValue,
            shortID: "single-only"
        )
        let missingGroup = ChatSession(
            workspaceID: fixture.workspace.id,
            composeTabID: fixture.tabID,
            agentModeSessionID: agentID,
            oracleGroupID: UUID(),
            oracleLaneIndex: 0,
            oracleGroupSize: 2,
            name: "Missing Group",
            savedAt: Date(timeIntervalSince1970: 1100),
            shortID: "missing-group"
        )
        fixture.oracleViewModel.sessions = [missingGroup, single]
        do {
            _ = try await fixture.oracleViewModel.oracleRowCopyPayload([missingGroup, single])
            XCTFail("A row with an unreadable group must fail the whole copy")
        } catch {}
    }

    @MainActor
    private struct Fixture {
        let composition: WindowStateComposition
        let workspace: WorkspaceModel
        let tabID: UUID
        let otherTabID: UUID
        let storageRoot: URL

        var oracleViewModel: OracleViewModel {
            composition.oracleViewModel
        }

        func cleanup() {
            oracleViewModel.sessions = []
            try? FileManager.default.removeItem(at: storageRoot)
        }
    }
}

/// Pasted images must be nameable by the agent in `ask_oracle.images`, and only the owning
/// session's own managed attachment files may be authorized for the Oracle.
@MainActor
final class AgentOracleAttachmentForwardingTests: XCTestCase {
    private var workspaceDirectory: URL!

    override func setUpWithError() throws {
        workspaceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("oracle-attachment-forwarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspaceDirectory {
            try? FileManager.default.removeItem(at: workspaceDirectory)
        }
    }

    func testNativeImageTransportsReceiveAttachmentPathsAsText() {
        let attachments = [
            AgentFileAttachment(source: .localFile(path: "/tmp/agent_attachments/A.png")),
            AgentFileAttachment(source: .url("https://example.com/remote.png")),
            AgentFileAttachment(source: .localFile(path: "/tmp/agent_attachments/B.jpg"))
        ]
        let expected = [
            "what do you see?",
            "",
            AgentModeViewModel.attachmentPathNoteHeader,
            "- /tmp/agent_attachments/A.png",
            "- /tmp/agent_attachments/B.jpg"
        ].joined(separator: "\n")
        for agent in [AgentProviderKind.devin, .codexExec, .grokBuild] {
            XCTAssertEqual(
                AgentSessionProviderInputRuntime.renderProviderMessage(text: "what do you see?", attachments: attachments, agent: agent),
                expected,
                "\(agent)"
            )
        }
        // Image-only turns carry just the note; text-only turns are unchanged.
        XCTAssertTrue(
            AgentSessionProviderInputRuntime.renderProviderMessage(text: "", attachments: attachments, agent: .devin)
                .hasPrefix(AgentModeViewModel.attachmentPathNoteHeader)
        )
        XCTAssertEqual(AgentSessionProviderInputRuntime.renderProviderMessage(text: "hi", attachments: [], agent: .devin), "hi")
        // @path agents keep their existing rendering.
        XCTAssertFalse(
            AgentSessionProviderInputRuntime.renderProviderMessage(text: "hi", attachments: attachments, agent: .claudeCode)
                .contains(AgentModeViewModel.attachmentPathNoteHeader)
        )
    }

    func testOracleAuthorizedAttachmentPathsAreSessionScopedManagedFiles() async {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let agentSessionID = UUID()
        let session = await viewModel.session(for: tabID)

        let store = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory).path
        let inFlight = "\(store)/IN-FLIGHT.png"
        let earlierTurn = "\(store)/EARLIER.png"
        await AgentSessionActor.run {
            session.testInstallPersistentSessionBinding(sessionID: agentSessionID)
            session.attachmentTurnState = .reserved(reservationID: UUID(), attachments: [
                AgentFileAttachment(source: .localFile(path: inFlight)),
                // Outside the managed store: never authorized even though the session references it.
                AgentFileAttachment(source: .localFile(path: "/etc/hosts.png")),
                AgentFileAttachment(source: .localFile(path: "\(store)/nested/DEEP.png")),
                AgentFileAttachment(source: .url("https://example.com/remote.png"))
            ])
            session.appendItem(.user("earlier", attachments: [
                AgentFileAttachment(source: .localFile(path: earlierTurn)),
                AgentFileAttachment(source: .localFile(path: inFlight))
            ]))
        }

        let authorized = await viewModel.oracleAuthorizedAttachmentPaths(tabID: tabID, agentSessionID: agentSessionID)
        XCTAssertEqual(authorized, [inFlight, earlierTurn])
        // A different (or missing) owning session gets nothing from this tab.
        let wrongSessionPaths = await viewModel.oracleAuthorizedAttachmentPaths(tabID: tabID, agentSessionID: UUID())
        let missingSessionPaths = await viewModel.oracleAuthorizedAttachmentPaths(tabID: tabID, agentSessionID: nil)
        let wrongTabPaths = await viewModel.oracleAuthorizedAttachmentPaths(tabID: UUID(), agentSessionID: agentSessionID)
        XCTAssertEqual(wrongSessionPaths, [])
        XCTAssertEqual(missingSessionPaths, [])
        XCTAssertEqual(wrongTabPaths, [])
    }

    private func makeViewModel() async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspaceDirectory: workspaceDirectory,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Oracle attachment forwarding tests must not start Codex")
            },
            headlessProviderFactory: { _, _ in
                UnsupportedHeadlessAgentProvider(reason: "oracle attachment forwarding test")
            }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }
}

/// Composer image intake and session-lifetime retention: the attach guard for paste/drop, pane
/// drops routed to the tab captured at drag start, and finished turns keeping their images.
@MainActor
final class AgentImageAttachmentRetentionTests: XCTestCase {
    private var workspaceDirectory: URL!

    override func setUpWithError() throws {
        workspaceDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("image-attachment-retention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspaceDirectory {
            try? FileManager.default.removeItem(at: workspaceDirectory)
        }
    }

    func testQueuedReceiptAfterTerminalLeavesSuccessorReservationIntact() async throws {
        for sent in [false, true] {
            let vm = await makeViewModel()
            let root = workspaceDirectory.appendingPathComponent("attachments")
            vm.sessionAttachmentsRootOverride = { root }
            await vm.test_syncWorkspaceInputsToRuntime()
            let session = await vm.session(for: UUID())
            let url = try writeTemporaryImage()
            try await Task { @AgentSessionActor in
                session.testInstallPersistentSessionBinding(sessionID: UUID())
                let runtime = vm.test_attachments
                let file = AgentFileAttachment(source: .localFile(path: url.path))
                session.appendItem(.user("look", attachments: [file]))
                let id = try XCTUnwrap(runtime.reserveAttachmentsForTurn([file], session: session))
                let settle = try XCTUnwrap(runtime.protectQueuedFiles(session, reservationID: id))
                let next = AgentFileAttachment(source: .localFile(path: "/other.png"))
                session.attachmentsPendingProviderConsumptionCleanup = [file, next]
                runtime.finalizeAttachmentsForTurn(for: session, reservationID: id, disposition: .deleteFiles)
                XCTAssertTrue(runtime.sweepProtection.temporaryPaths.contains(url.path))
                let successor = try XCTUnwrap(runtime.reserveAttachmentsForTurn([next], session: session))
                settle(sent)
                await runtime.waitForRetention()
                XCTAssertEqual(session.attachmentsPendingProviderConsumptionCleanup, [next])
                guard case let .reserved(current, files) = session.attachmentTurnState else { return XCTFail("Lost successor") }
                XCTAssertEqual(current, successor)
                XCTAssertEqual(files, [next])
                XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), !sent)
                XCTAssertFalse(runtime.hasUnsettledFiles(for: session))
                XCTAssertEqual(session.items.last?.attachments.first?.source == file.source, !sent)
            }.value
        }
    }

    func testSteerFilesAreRetainedBeforeAndAfterTheTerminal() async throws {
        for turnEndsFirst in [false, true] {
            let vm = await makeViewModel()
            let root = workspaceDirectory.appendingPathComponent("attachments", isDirectory: true)
            vm.sessionAttachmentsRootOverride = { root }
            await vm.test_syncWorkspaceInputsToRuntime()
            let session = await vm.session(for: UUID())
            let sessionID = UUID()
            let url = try writeTemporaryImage()
            await Task { @AgentSessionActor in
                session.testInstallPersistentSessionBinding(sessionID: sessionID)
                let runtime = vm.test_attachments
                let file = AgentFileAttachment(source: .localFile(path: url.path))
                session.appendItem(.user("steer", attachments: [file]))
                let ownership = session.beginRunAttempt(source: "test")
                let consume = runtime.steerFilesConsumer([file], session: session, ownership: ownership)

                let next = AgentFileAttachment(source: .localFile(path: "/next.png"))
                var successor: UUID?
                if turnEndsFirst {
                    runtime.finalizeAttachmentsForTurn(for: session, disposition: .deleteFiles)
                    session.beginRunAttempt(source: "test.successor")
                    successor = runtime.reserveAttachmentsForTurn([next], session: session)
                }
                consume()
                consume()
                if !turnEndsFirst {
                    await runtime.waitForRetention()
                    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "The running turn can still read it")
                    XCTAssertEqual(session.attachmentsPendingProviderConsumptionCleanup, [file])
                    runtime.finalizeAttachmentsForTurn(for: session, disposition: .deleteFiles)
                }
                await runtime.waitForRetention()

                let kept = AgentSessionAttachmentStore(rootURL: root).sessionFolderURL(sessionID: sessionID)
                    .appendingPathComponent("\(file.id.uuidString).png").path
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: kept))
                XCTAssertEqual(session.items.last?.attachments.first?.source, .localFile(path: kept))
                XCTAssertTrue(session.attachmentsPendingProviderConsumptionCleanup.isEmpty)
                if turnEndsFirst {
                    guard case let .reserved(current, files) = session.attachmentTurnState else { return XCTFail("Lost successor") }
                    XCTAssertEqual(current, successor)
                    XCTAssertEqual(files, [next])
                    XCTAssertNotNil(session.attachmentRetentionPlacement)
                }
            }.value
        }
    }

    func testLateSteerFilesStayInPlaceOnceTheirSessionIsGone() async throws {
        for rebound in [false, true] {
            let vm = await makeViewModel()
            let root = workspaceDirectory.appendingPathComponent("attachments", isDirectory: true)
            vm.sessionAttachmentsRootOverride = { root }
            await vm.test_syncWorkspaceInputsToRuntime()
            let session = await vm.session(for: UUID())
            let url = try writeTemporaryImage()
            let file = AgentFileAttachment(source: .localFile(path: url.path))
            let (consume, replacement): (@AgentSessionActor () -> Void, AgentModeViewModel.TabSession?) = await AgentSessionActor.run {
                session.testInstallPersistentSessionBinding(sessionID: UUID())
                session.appendItem(.user("steer", attachments: [file]))
                let ownership = session.beginRunAttempt(source: "test")
                let consume = vm.test_attachments.steerFilesConsumer([file], session: session, ownership: ownership)

                session.beginRunAttempt(source: "test.successor")
                if rebound {
                    session.testInstallPersistentSessionBinding(sessionID: UUID())
                    return (consume, nil)
                } else {
                    return (consume, AgentModeViewModel.TabSession(tabID: session.tabID))
                }
            }
            if let replacement {
                await vm.test_installLiveSession(replacement)
            }
            await Task { @AgentSessionActor in
                consume()
                await vm.test_attachments.waitForRetention()

                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "The saved row still points at this file")
                XCTAssertEqual(session.items.last?.attachments.first?.source, file.source)
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
            }.value
        }
    }

    func testFinishedTurnMovesImagesIntoSessionStorageAndRewritesUserRow() async throws {
        let viewModel = await makeViewModel()
        let attachmentsRoot = workspaceDirectory
            .appendingPathComponent("AgentSessions", isDirectory: true)
            .appendingPathComponent(AgentSessionAttachmentStore.directoryName, isDirectory: true)
        viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let tabID = UUID()
        let agentSessionID = UUID()
        let session = await viewModel.session(for: tabID)
        let temporaryFile = try writeTemporaryImage()
        let attachment = AgentFileAttachment(source: .localFile(path: temporaryFile.path), title: "shot.png")
        let reservationID = await AgentSessionActor.run {
            session.testInstallPersistentSessionBinding(sessionID: agentSessionID)
            session.appendItem(.user("look", attachments: [attachment]))
            let reservationID = viewModel.test_attachments.reserveAttachmentsForTurn([attachment], session: session)
            session.runState = .running
            return reservationID
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let nextImage = try writeSourceImage()
        let attachedNextImage = await viewModel.attachImagesIfAllowed(tabID: tabID, urls: [nextImage])
        XCTAssertTrue(attachedNextImage)
        let nextDraft = try await AgentSessionActor.run {
            try XCTUnwrap(session.pendingFileAttachments.first)
        }

        let keptPath = AgentSessionAttachmentStore(rootURL: attachmentsRoot)
            .sessionFolderURL(sessionID: agentSessionID)
            .appendingPathComponent("\(attachment.id.uuidString).png")
            .path
        try await Task { @AgentSessionActor in
            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservationID, disposition: .deleteFiles)
            await viewModel.test_attachments.waitForRetention()
            XCTAssertEqual(session.pendingFileAttachments, [nextDraft])
            guard case let .localFile(nextPath) = nextDraft.source else { return XCTFail("Expected an imported draft file") }
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: nextPath)), try Data(contentsOf: nextImage))

            XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryFile.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: keptPath))
            let userRow = try XCTUnwrap(session.items.last { $0.kind == .user })
            XCTAssertEqual(userRow.attachments.map(\.id), [attachment.id])
            XCTAssertEqual(userRow.attachments.first?.source, .localFile(path: keptPath))
            XCTAssertEqual(userRow.attachments.first?.title, "shot.png")
            XCTAssertTrue(session.isDirty)
        }.value
        // The kept copy stays exact-file Oracle authority for its own session only.
        let authorized = await viewModel.oracleAuthorizedAttachmentPaths(tabID: tabID, agentSessionID: agentSessionID)
        let unauthorized = await viewModel.oracleAuthorizedAttachmentPaths(tabID: tabID, agentSessionID: UUID())
        XCTAssertEqual(authorized, [keptPath])
        XCTAssertEqual(unauthorized, [])
    }

    func testExplicitRetentionRootDoesNotRequireAWorkspacePresentation() async throws {
        let viewModel = await makeViewModel()
        let root = workspaceDirectory.appendingPathComponent("Explicit/AgentSessions/attachments")
        viewModel.sessionAttachmentsRootOverride = { root }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let session = await viewModel.session(for: UUID())
        let sessionID = UUID()
        let image = try AgentFileAttachment(source: .localFile(path: writeTemporaryImage().path))
        let (placementRoot, locationIsCurrent): (URL?, Bool?) = try await Task { @AgentSessionActor in
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
            session.appendItem(.user("retain", attachments: [image]))
            let reservation = viewModel.test_attachments.reserveAttachmentsForTurn([image], session: session)
            let placement = try XCTUnwrap(session.attachmentRetentionPlacement)
            XCTAssertTrue(try XCTUnwrap(placement.location.retainedRoot).hasDirectoryPath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
            let restoration = session.currentRestorationBindingToken
            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservation, disposition: .deleteFiles)
            await viewModel.test_attachments.waitForRetention()
            XCTAssertEqual(session.persistentSessionBindingIdentity, placement.binding)
            XCTAssertEqual(session.currentRestorationBindingToken, restoration)
            let locationIsCurrent = await viewModel.test_attachments.configuration?.locationIsCurrent(placement.location, session)
            return (placement.location.retainedRoot, locationIsCurrent)
        }.value
        let liveSession = await viewModel.session(for: session.tabID, createIfNeeded: false)
        XCTAssertTrue(liveSession === session)
        let currentLocation = await viewModel.attachmentLocation(for: session)
        XCTAssertEqual(currentLocation?.retainedRoot, root.standardizedFileURL)
        XCTAssertEqual(placementRoot?.path, currentLocation?.retainedRoot?.path)
        XCTAssertEqual(locationIsCurrent, true)
        let retained = AgentSessionAttachmentStore(rootURL: root).sessionFolderURL(sessionID: sessionID)
            .appendingPathComponent("\(image.id.uuidString).png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
        let retainedSource = await AgentSessionActor.run { session.items.last?.attachments.first?.source }
        XCTAssertEqual(retainedSource, .localFile(path: retained.path))
    }

    func testAttachmentRootConsultsTheInjectedPersistencePolicyOnEachResolution() async {
        var suppressed = true
        let viewModel = await makeViewModel(attachmentPersistenceIsSuppressed: { suppressed })
        let workspace = WorkspaceModel(name: "Attachment policy", repoPaths: [])
        XCTAssertNil(viewModel.sessionAttachmentsRootURL(for: workspace))
        suppressed = false
        XCTAssertNotNil(viewModel.sessionAttachmentsRootURL(for: workspace))
        suppressed = true
        XCTAssertNil(viewModel.sessionAttachmentsRootURL(for: workspace))
    }

    func testSweepProtectsAllLiveRuntimeScopesWithoutWindowRegistration() async throws {
        let other = await makeViewModel()
        let viewModel = await makeViewModel()
        let localSession = await viewModel.session(for: UUID())
        let otherSession = await other.session(for: UUID())
        let local = try AgentFileAttachment(source: .localFile(path: writeTemporaryImage().path))
        let pending = try AgentFileAttachment(source: .localFile(path: writeTemporaryImage().path))
        let reserved = try AgentFileAttachment(source: .localFile(path: writeTemporaryImage().path))
        let consumed = try AgentFileAttachment(source: .localFile(path: writeTemporaryImage().path))
        await AgentSessionActor.run {
            let localID = UUID()
            localSession.testInstallPersistentSessionBinding(sessionID: localID)
            localSession.pendingFileAttachments = [local]
            let otherID = UUID()
            otherSession.testInstallPersistentSessionBinding(sessionID: otherID)
            otherSession.pendingFileAttachments = [pending]
            _ = other.test_attachments.reserveAttachmentsForTurn([reserved], session: otherSession)
            otherSession.attachmentsPendingProviderConsumptionCleanup = [consumed]

            let protection = AgentSessionRuntimeStore.shared.attachmentSweepProtection()
            XCTAssertTrue(protection.sessionIDs.isSuperset(of: [localID, otherID]))
            XCTAssertTrue(protection.temporaryPaths.isSuperset(of: Set([local, pending, reserved, consumed].compactMap(AgentImageAttachmentAvailabilityResolver.path(for:)))))
        }
    }

    func testWindowCompositionSuppliesLaunchPolicy() async {
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
        let settings = GlobalSettingsStore.shared
        let previousAutoStart = settings.mcpAutoStart()
        settings.setMCPAutoStart(false, commit: false)
        defer { settings.setMCPAutoStart(previousAutoStart, commit: false) }
        let first = WindowState()
        await first.agentModeViewModel.test_ensureRuntimeBootstrapped()
        let firstHost = first.agentModeViewModel.runtimeHost
        let firstScope = first.agentModeViewModel.runtimeSessionStore
        await AgentSessionActor.run {
            XCTAssertTrue(firstHost.scope.executableHost === firstHost)
            XCTAssertTrue(firstScope === firstHost.scope)
            XCTAssertNotNil(firstHost.scope.execution, "Production composition must install execution before workspace hydration")
            XCTAssertNotNil(firstHost.scope.linkExecution)
        }
        WindowStatesManager.shared.registerWindowState(first)
        await first.workspaceManager.awaitInitialized()
        XCTAssertEqual(first.agentModeViewModel.attachmentPersistenceIsSuppressed(), AppLaunchConfiguration.current.suppressesAgentSessionPersistence)
        let second = WindowState()
        XCTAssertFalse(second.agentModeViewModel.runtimeHost === firstHost, "Separate presentations cannot elect one another's executable owner")
        WindowStatesManager.shared.registerWindowState(second)
        await second.workspaceManager.awaitInitialized()
        second.beginClose()
        await second.tearDown()
        WindowStatesManager.shared.unregisterWindowState(second)
        first.beginClose()
        await first.tearDown()
        WindowStatesManager.shared.unregisterWindowState(first)
    }

    func testWorkspaceSwitchSchedulesTheStartupSweepThroughTheLivePath() async throws {
        let viewModel = await makeViewModel()
        let agentSessionsFolder = workspaceDirectory.appendingPathComponent("AgentSessions", isDirectory: true)
        let attachmentsRoot = AgentSessionAttachmentStore.rootURL(forAgentSessionsFolder: agentSessionsFolder)
        viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        viewModel.sessionAttachmentSweepDelayNanoseconds = 0
        let orphan = UUID()
        let orphanFolder = AgentSessionAttachmentStore(rootURL: attachmentsRoot).sessionFolderURL(sessionID: orphan)
        try FileManager.default.createDirectory(at: orphanFolder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3600)],
            ofItemAtPath: orphanFolder.path
        )

        // The private owner-taking path the workspace-did-switch listener calls.
        let owner = viewModel.test_receiveWorkspaceSwitchNotification(nil)
        await viewModel.test_handleWorkspaceSwitch(nil, owner: owner)

        let sweep = try XCTUnwrap(viewModel.sessionAttachmentSweepTask, "The live switch path must schedule the sweep")
        let result = await sweep.value
        XCTAssertEqual(result?.removedSessionFolders, [orphan])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanFolder.path))
    }

    func testRetentionUsesTheRootCapturedWhenTheTurnReservedItsImages() async throws {
        let viewModel = await makeViewModel()
        let reservedRoot = workspaceDirectory.appendingPathComponent("WorkspaceA/AgentSessions/attachments", isDirectory: true)
        let switchedRoot = workspaceDirectory.appendingPathComponent("WorkspaceB/AgentSessions/attachments", isDirectory: true)
        var currentRoot = reservedRoot
        viewModel.sessionAttachmentsRootOverride = { currentRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let session = await viewModel.session(for: UUID())
        let agentSessionID = UUID()
        let attachment = try AgentFileAttachment(source: .localFile(path: writeTemporaryImage().path))
        let reservationID = await AgentSessionActor.run {
            session.testInstallPersistentSessionBinding(sessionID: agentSessionID)
            session.appendItem(.user("look", attachments: [attachment]))
            return viewModel.test_attachments.reserveAttachmentsForTurn([attachment], session: session)
        }

        currentRoot = switchedRoot // The window switched workspace mid-turn.
        await viewModel.test_syncWorkspaceInputsToRuntime()
        await Task { @AgentSessionActor in
            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservationID, disposition: .deleteFiles)
            await viewModel.test_attachments.waitForRetention()

            let keptPath = AgentSessionAttachmentStore(rootURL: reservedRoot)
                .sessionFolderURL(sessionID: agentSessionID)
                .appendingPathComponent("\(attachment.id.uuidString).png").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: keptPath))
            XCTAssertFalse(FileManager.default.fileExists(atPath: switchedRoot.path))
            XCTAssertNil(session.attachmentRetentionRoot)
        }.value
    }

    func testFinalizeForASessionThatIsNoLongerLiveDeletesTheTemporaryCopy() async throws {
        let viewModel = await makeViewModel()
        let attachmentsRoot = workspaceDirectory.appendingPathComponent("AgentSessions/attachments", isDirectory: true)
        viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let temporaryFile = try writeTemporaryImage()
        let attachment = AgentFileAttachment(source: .localFile(path: temporaryFile.path))
        let (reservationID, replacement) = await AgentSessionActor.run {
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            let reservationID = viewModel.test_attachments.reserveAttachmentsForTurn([attachment], session: session)
            return (reservationID, AgentModeViewModel.TabSession(tabID: tabID))
        }
        await viewModel.test_installLiveSession(replacement)

        await Task { @AgentSessionActor in
            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservationID, disposition: .deleteFiles)
            await viewModel.test_attachments.waitForRetention()
        }.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachmentsRoot.path))
    }

    func testHydrationRepairsADeadTemporaryPathFromTheKeptCopy() async throws {
        let viewModel = await makeViewModel()
        let attachmentsRoot = workspaceDirectory.appendingPathComponent("AgentSessions/attachments", isDirectory: true)
        viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let session = await viewModel.session(for: UUID())
        let agentSessionID = UUID()
        let deadPath = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory)
            .appendingPathComponent("\(UUID().uuidString).png").path
        let attachment = AgentFileAttachment(source: .localFile(path: deadPath), title: "lost.png")
        let folder = AgentSessionAttachmentStore(rootURL: attachmentsRoot).sessionFolderURL(sessionID: agentSessionID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("\(attachment.id.uuidString).png")
        try Data("kept".utf8).write(to: kept)

        try await Task { @AgentSessionActor in
            session.testInstallPersistentSessionBinding(sessionID: agentSessionID)
            session.appendItem(.user("look", attachments: [attachment]))
            viewModel.test_attachments.repairRetainedAttachmentPathsAfterHydration(session, sessionID: agentSessionID)
            await viewModel.test_attachments.waitForRetention()

            let row = try XCTUnwrap(session.items.last { $0.kind == .user })
            XCTAssertEqual(row.attachments.first?.source, .localFile(path: kept.path))
            XCTAssertEqual(row.attachments.first?.title, "lost.png")
        }.value
    }

    func testHydrationRepairsCompactedCanonicalImageAndPersistsItsRenderedPath() async throws {
        let viewModel = await makeViewModel()
        let attachmentsRoot = workspaceDirectory.appendingPathComponent("AgentSessions/attachments", isDirectory: true)
        viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let session = await viewModel.session(for: UUID())
        let sessionID = UUID()
        let attachment = AgentFileAttachment(
            source: .localFile(path: workspaceDirectory.appendingPathComponent("lost.png").path),
            title: "compacted image",
            createdAt: Date(timeIntervalSince1970: 10)
        )
        let request = AgentChatItem.user("earlier request", attachments: [attachment], sequenceIndex: 0)
        let transcript = compactedTranscript(for: request)
        let folder = AgentSessionAttachmentStore(rootURL: attachmentsRoot).sessionFolderURL(sessionID: sessionID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent("\(attachment.id.uuidString).png")
        try Data("compacted kept image".utf8).write(to: kept)

        let expected = AgentFileAttachment(
            id: attachment.id, source: .localFile(path: kept.path), title: attachment.title, createdAt: attachment.createdAt
        )
        let repairedTranscript: AgentTranscript = await Task { @AgentSessionActor in
            session.testInstallPersistentSessionBinding(sessionID: sessionID)
            session.runState = .completed
            session.nextSequenceIndex = transcript.nextSequenceIndex
            session.setItemsSilently(AgentTranscriptIO.workingSourceItems(from: transcript), reason: .persistedSessionHydration)
            AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(transcript, to: session, isColdLoad: true)
            session.isDirty = false
            let mutationGeneration = session.persistenceMutationGeneration
            XCTAssertTrue(session.items.isEmpty, "The request exists only in canonical compacted history")
            XCTAssertNotNil(session.turnProjectionCaches[transcript.turns[0].id], "Prime the completed-turn projection cache")
            XCTAssertEqual(session.fullTranscriptProjection.workingRows.first?.attachments, [attachment])

            viewModel.test_attachments.repairRetainedAttachmentPathsAfterHydration(session, sessionID: sessionID)
            await viewModel.test_attachments.waitForRetention()

            XCTAssertTrue(session.items.isEmpty, "Repair must not reintroduce compacted requests into the working suffix")
            XCTAssertEqual(session.transcript.turns.first?.request?.attachments, [expected])
            XCTAssertEqual(session.fullTranscriptProjection.workingRows.first?.attachments, [expected])
            XCTAssertEqual(session.fullTranscriptProjection.workingBlocks.first?.rows.first?.attachments, [expected])
            XCTAssertTrue(session.isDirty)
            XCTAssertGreaterThan(session.persistenceMutationGeneration, mutationGeneration)
            return session.transcript
        }.value

        let workspace = WorkspaceModel(name: "Compacted attachment repair", repoPaths: [], customStoragePath: workspaceDirectory)
        let service = AgentSessionDataService()
        let savedURL = try await service.saveAgentSession(
            AgentSession(
                id: sessionID, workspaceID: workspace.id, composeTabID: session.tabID,
                transcript: repairedTranscript, lastRunState: AgentSessionRunState.completed.rawValue
            ),
            for: workspace,
            preparation: .alreadyCanonicalTranscript
        )
        let reloaded = try await service.loadAgentSession(from: savedURL)
        let reloadedTranscript = try XCTUnwrap(reloaded.transcript)
        XCTAssertTrue(reloaded.items.isEmpty)
        XCTAssertEqual(reloadedTranscript.turns.first?.request?.attachments, [expected])
        let reloadedProjection = AgentTranscriptProjectionBuilder.build(from: reloadedTranscript)
        XCTAssertEqual(reloadedProjection.workingRows.first?.attachments, [expected])
        XCTAssertEqual(reloadedProjection.workingBlocks.first?.rows.first?.attachments, [expected])
        XCTAssertEqual(try Data(contentsOf: kept), Data("compacted kept image".utf8))
    }

    func testHydrationRepairsSharedAttachmentWithoutReplacingEachRequestsMetadata() async throws {
        for workingPathAlreadyRetained in [false, true] {
            let viewModel = await makeViewModel()
            let attachmentsRoot = workspaceDirectory.appendingPathComponent("AgentSessions/attachments", isDirectory: true)
            viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
            await viewModel.test_syncWorkspaceInputsToRuntime()
            let session = await viewModel.session(for: UUID())
            let sessionID = UUID()
            let attachmentID = UUID()
            let folder = AgentSessionAttachmentStore(rootURL: attachmentsRoot).sessionFolderURL(sessionID: sessionID)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let kept = folder.appendingPathComponent("\(attachmentID.uuidString).png")
            try Data("shared kept image".utf8).write(to: kept)
            let missingPath = workspaceDirectory.appendingPathComponent("missing-\(attachmentID).png").path
            let historicalAttachment = AgentFileAttachment(
                id: attachmentID, source: .localFile(path: missingPath), title: "original title", createdAt: Date(timeIntervalSince1970: 10)
            )
            let workingAttachment = AgentFileAttachment(
                id: attachmentID,
                source: .localFile(path: workingPathAlreadyRetained ? kept.path : missingPath),
                title: "reused title", createdAt: Date(timeIntervalSince1970: 20)
            )
            let historicalRequest = AgentChatItem.user("older", attachments: [historicalAttachment], sequenceIndex: 0)
            let workingRequest = AgentChatItem.user("newer", attachments: [workingAttachment], sequenceIndex: 1)
            var transcript = compactedTranscript(for: historicalRequest)
            transcript.turns.append(AgentTranscriptTurn(
                request: AgentTranscriptRequestAnchor(from: workingRequest), terminalState: .completed,
                startedAt: workingRequest.timestamp, completedAt: workingRequest.timestamp
            ))
            transcript.nextSequenceIndex = 2
            let expectedHistorical = AgentFileAttachment(
                id: attachmentID, source: .localFile(path: kept.path), title: historicalAttachment.title, createdAt: historicalAttachment.createdAt
            )
            let expectedWorking = AgentFileAttachment(
                id: attachmentID, source: .localFile(path: kept.path), title: workingAttachment.title, createdAt: workingAttachment.createdAt
            )
            let frozenTranscript = transcript
            await Task { @AgentSessionActor in
                session.testInstallPersistentSessionBinding(sessionID: sessionID)
                session.runState = .completed
                session.nextSequenceIndex = frozenTranscript.nextSequenceIndex
                session.setItemsSilently([workingRequest], reason: .persistedSessionHydration)
                AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(frozenTranscript, to: session, isColdLoad: true)

                viewModel.test_attachments.repairRetainedAttachmentPathsAfterHydration(session, sessionID: sessionID)
                await viewModel.test_attachments.waitForRetention()

                XCTAssertEqual(session.items.map(\.id), [workingRequest.id])
                XCTAssertEqual(session.items.first?.attachments, [expectedWorking])
                XCTAssertEqual(session.transcript.turns.first { $0.request?.id == historicalRequest.id }?.request?.attachments, [expectedHistorical])
                XCTAssertEqual(session.transcript.turns.first { $0.request?.id == workingRequest.id }?.request?.attachments, [expectedWorking])
                XCTAssertEqual(session.fullTranscriptProjection.workingRows.first { $0.id == historicalRequest.id }?.attachments, [expectedHistorical])
                XCTAssertEqual(session.fullTranscriptProjection.workingRows.first { $0.id == workingRequest.id }?.attachments, [expectedWorking])
            }.value
        }
    }

    func testRetentionMarksTheMovedTemporaryPathMissing() async throws {
        let viewModel = await makeViewModel()
        let attachmentsRoot = workspaceDirectory.appendingPathComponent("AgentSessions/attachments", isDirectory: true)
        viewModel.sessionAttachmentsRootOverride = { attachmentsRoot }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let session = await viewModel.session(for: UUID())
        let temporaryFile = try writeTemporaryImage()
        let temporaryPath = temporaryFile.standardizedFileURL.path
        AttachmentTilePreviewCache.shared.retainedImages.availability.record(.available, forPath: temporaryPath)
        let attachment = AgentFileAttachment(source: .localFile(path: temporaryFile.path))
        await Task { @AgentSessionActor in
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            session.appendItem(.user("look", attachments: [attachment]))
            let reservationID = viewModel.test_attachments.reserveAttachmentsForTurn([attachment], session: session)

            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservationID, disposition: .deleteFiles)
            await viewModel.test_attachments.waitForRetention()
        }.value

        XCTAssertEqual(AttachmentTilePreviewCache.shared.retainedImages.availability.cachedAvailability(forPath: temporaryPath), .missing)
    }

    func testPaneEntryClearsAStuckTextViewHover() {
        let controller = AgentAttachmentDropController()
        controller.setTextViewAttachmentDragActive(true)
        controller.paneDragEntered(typeIdentifiers: ["public.utf8-plain-text"], currentTabID: UUID())
        XCTAssertFalse(controller.isTextViewAttachmentDragActive)
        XCTAssertFalse(controller.isOverlayVisible)
    }

    func testFinishedTurnWithoutPersistedSessionDeletesTemporaryCopy() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let temporaryFile = try writeTemporaryImage()
        let attachment = AgentFileAttachment(source: .localFile(path: temporaryFile.path))
        await Task { @AgentSessionActor in
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            session.appendItem(.user("look", attachments: [attachment]))
            let reservationID = viewModel.test_attachments.reserveAttachmentsForTurn([attachment], session: session)

            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservationID, disposition: .deleteFiles)
            await viewModel.test_attachments.waitForRetention()

            XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryFile.path))
            XCTAssertEqual(session.items.last { $0.kind == .user }?.attachments, [attachment])
        }.value
    }

    func testRestoredTurnKeepsItsTemporaryCopyPending() async throws {
        let viewModel = await makeViewModel()
        viewModel.sessionAttachmentsRootOverride = { [workspaceDirectory] in
            workspaceDirectory?.appendingPathComponent("AgentSessions/attachments", isDirectory: true)
        }
        await viewModel.test_syncWorkspaceInputsToRuntime()
        let session = await viewModel.session(for: UUID())
        let temporaryFile = try writeTemporaryImage()
        let attachment = AgentFileAttachment(source: .localFile(path: temporaryFile.path))
        await Task { @AgentSessionActor in
            session.testInstallPersistentSessionBinding(sessionID: UUID())
            let reservationID = viewModel.test_attachments.reserveAttachmentsForTurn([attachment], session: session)

            viewModel.test_attachments.finalizeAttachmentsForTurn(for: session, reservationID: reservationID, disposition: .restoreToPending)
            await viewModel.test_attachments.waitForRetention()

            XCTAssertTrue(FileManager.default.fileExists(atPath: temporaryFile.path))
            XCTAssertEqual(session.pendingFileAttachments, [attachment])
        }.value
    }

    func testEvictionPublishesInvalidationAndFencesAlreadyQueuedCachedThumbnail() async throws {
        let source = workspaceDirectory.appendingPathComponent("\(UUID().uuidString).png")
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
        try png.write(to: source)
        let cache = AttachmentTilePreviewCache.shared.retainedImages
        let key = AgentAttachmentImageKey.preview(path: source.path, backingScale: 1)
        let loaded = expectation(description: "Initial image loaded")
        let initialToken = cache.loadImage(for: key) { result in
            guard case .image = result else { return XCTFail("Fixture must decode as an image") }
            loaded.fulfill()
        }
        defer { initialToken.cancel() }
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertNotNil(cache.cachedImage(for: key))
        let invalidated = expectation(description: "Mounted-card invalidation delivered")
        let subscription = cache.invalidatedPaths.receive(on: DispatchQueue.main).sink { paths in
            guard paths.contains(source.path) else { return }
            XCTAssertEqual(cache.availability.cachedAvailability(forPath: source.path), .missing)
            invalidated.fulfill()
        }
        defer { subscription.cancel() }
        let refreshed = expectation(description: "Queued cached result becomes missing")
        let queuedToken = cache.loadImage(for: key) { result in
            guard case .missing = result else { return XCTFail("Eviction must fence the queued cached image") }
            refreshed.fulfill()
        }
        defer { queuedToken.cancel() }
        try FileManager.default.removeItem(at: source)
        cache.invalidate(paths: [source.path])
        await fulfillment(of: [invalidated, refreshed], timeout: 5)
        XCTAssertNil(cache.cachedImage(for: key))
    }

    func testPasteAndDropAttachWhenAllowed() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let source = try writeSourceImage()

        XCTAssertNil(viewModel.imageAttachmentBlockReason(tabID: tabID))
        let accepted = await viewModel.attachImagesIfAllowed(tabID: tabID, urls: [source])
        XCTAssertTrue(accepted)
        let pendingCount = await AgentSessionActor.run { session.pendingFileAttachments.count }
        XCTAssertEqual(pendingCount, 1)
    }

    func testRunningComposerStagesAndRemovesPickedFileAndPastedImageWithoutChangingTranscript() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let before = await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.runState = .running
            session.appendItem(.user("in progress"))
            return session.items
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let actions = AgentComposerActions.make(vm: viewModel, subject: .tab(tabID), composerUI: viewModel.ui.composer, windowID: 0)
        let file = workspaceDirectory.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: file)
        let attach = try XCTUnwrap(actions.prepareFileAttachment(tabID))
        // A message sent while the file is read is refused. The file still arrives.
        let sent = AgentComposerPendingSubmission(id: UUID(), sourceTabID: tabID, destinationTabID: tabID, text: "sent too early")
        viewModel.ui.composer.pendingSubmissions[sent.id] = sent
        XCTAssertNil(actions.prepareFileAttachment(tabID))
        await attach([file]).value
        viewModel.ui.composer.pendingSubmissions[sent.id] = nil
        let image = try writeSourceImage()
        let accepted = await viewModel.attachImagesIfAllowed(tabID: tabID, urls: [image])
        XCTAssertTrue(accepted)
        let staged = await AgentSessionActor.run { session.pendingFileAttachments }
        XCTAssertEqual(staged.map(\.fileName), [file.lastPathComponent, image.lastPathComponent])
        for attachment in staged {
            actions.removePendingAttachment(tabID, attachment.id)
        }
        try await AsyncTestWait.waitUntil("pending attachments removed on session actor") {
            await AgentSessionActor.run { session.pendingFileAttachments.isEmpty }
        }
        let (pendingEmpty, itemsAfter) = await AgentSessionActor.run {
            (session.pendingFileAttachments.isEmpty, session.items)
        }
        XCTAssertTrue(pendingEmpty)
        XCTAssertEqual(itemsAfter, before)
    }

    func testTextOnlyFollowUpRefusesFilesBeforeConsumingTheComposerDraft() async throws {
        let viewModel = await makeViewModel()
        let source = try writeSourceImage()
        let bytes = try Data(contentsOf: source)
        for draft in ["  please review  ", ""] {
            let tabID = UUID()
            let session = await viewModel.session(for: tabID)
            let attachment = AgentFileAttachment(source: .localFile(path: source.path))
            await AgentSessionActor.run {
                session.selectedAgent = .openCode
                session.runState = .running
                session.pendingFileAttachments = [attachment]
            }
            await syncTabSnapshot(viewModel, tabID: tabID)
            viewModel.storeDraftText(for: tabID, draft)
            try await AsyncTestWait.waitUntil("draft stored on session actor") {
                await AgentSessionActor.run { viewModel.test_drafts.text(for: tabID) == draft }
            }
            let submission = await viewModel.submitUserTurn(text: draft, tabID: tabID)
            XCTAssertEqual(
                submission,
                .blocked(message: "Files are still attached to your draft. Send them after this turn finishes.")
            )
            await AgentSessionActor.run {
                XCTAssertEqual(viewModel.test_drafts.text(for: tabID), draft)
                XCTAssertEqual(session.pendingFileAttachments, [attachment])
                XCTAssertTrue(session.pendingInstructions.isEmpty)
                XCTAssertTrue(session.items.isEmpty)
            }
            XCTAssertEqual(try Data(contentsOf: source), bytes)
        }
    }

    /// The message is back in the composer, so a row left behind would show it twice once it is sent again.
    func testStopTakesTheRowOfAMessageItReturns() async {
        for agent in [AgentProviderKind.openCode, .claudeCode] {
            let viewModel = await makeViewModel()
            let runService = await viewModel.test_initializeRunService()
            let tabID = UUID()
            let session = await viewModel.session(for: tabID)
            await AgentSessionActor.run {
                session.selectedAgent = agent
                _ = session.beginRunAttempt(source: "test.stop.deferred")
                session.runState = .running
                // Holds the steering drain, so Claude does not get the message before Stop.
                session.isMCPInstructionDispatchInProgress = true
                session.appendItem(.user("Already sent", sequenceIndex: session.nextSequenceIndex))
            }
            await syncTabSnapshot(viewModel, tabID: tabID)
            let submitted = await viewModel.submitUserTurn(text: "Do this next", tabID: tabID)
            XCTAssertEqual(submitted, .submitted)
            await AgentSessionActor.run {
                XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Already sent", "Do this next"], "\(agent)")

                runService.withdrawQueuedWorkForManagedStop(tabID: tabID, session: session)
                XCTAssertEqual(viewModel.test_drafts.text(for: tabID), "Do this next", "\(agent)")
                XCTAssertEqual(session.items.filter { $0.kind == .user }.map(\.text), ["Already sent"], "\(agent)")
            }
        }
    }

    func testRunningClaudeSteeringTakesTheStagedFileWithItsUserRow() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/steer.png"))
        let owner = await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            let owner = session.beginRunAttempt(source: "test.claude.steering")
            session.runState = .running
            // Hold the steering drain so the test observes delivery ownership without launching a provider.
            session.isMCPInstructionDispatchInProgress = true
            session.pendingFileAttachments = [attachment]
            return owner
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let submitted = await viewModel.submitUserTurn(text: "Review this", tabID: tabID)
        XCTAssertEqual(submitted, .submitted)
        try await AgentSessionActor.run {
            let row = try XCTUnwrap(session.items.last { $0.kind == .user })
            let steering = try XCTUnwrap(session.pendingClaudeSteeringInstructions.first)
            XCTAssertEqual(steering.targetRunAttemptID, owner.attemptID)
            XCTAssertEqual(steering.optimisticUserItemID, row.id)
            XCTAssertEqual(steering.attachments, [attachment])
            XCTAssertEqual(row.attachments, [attachment])
            XCTAssertTrue(session.pendingFileAttachments.isEmpty)
            XCTAssertTrue(session.pendingInstructions.isEmpty)
        }
    }

    func testNoncomposerFollowUpLeavesHumanFilesAndTagsOutOfTheRequest() async {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let attachment = AgentFileAttachment(source: .url("https://example.invalid/draft.png"))
        let tag = AgentTaggedFileAttachment(relativePath: "Note.swift", displayName: "Note.swift")
        await AgentSessionActor.run {
            session.selectedAgent = .openCode
            session.runState = .running
            session.pendingFileAttachments = [attachment]
            session.pendingTaggedFileAttachments = [tag]
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let submitted = await viewModel.submitUserTurn(text: "Text only", tabID: tabID, isLocalComposerInput: false)
        XCTAssertEqual(submitted, .submitted)
        let notified = await viewModel.notificationSubmitInstruction(tabID: tabID, text: "Notification reply")
        XCTAssertTrue(notified)
        await AgentSessionActor.run {
            XCTAssertEqual(session.pendingInstructions.map(\.providerText), ["Text only", "Notification reply"])
            let rows = session.items.filter { $0.kind == .user }
            XCTAssertEqual(rows.map(\.text), ["Text only", "Notification reply"])
            XCTAssertTrue(rows.allSatisfy { $0.attachments.isEmpty && $0.taggedFileAttachments.isEmpty })
            XCTAssertEqual(session.pendingFileAttachments, [attachment])
            XCTAssertEqual(session.pendingTaggedFileAttachments, [tag])
        }
    }

    func testPasteAndDropAreBlockedForProvidersWithoutImageSupport() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let source = try writeSourceImage()

        await AgentSessionActor.run {
            session.selectedAgent = .grokBuild
            session.runState = .running
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let running = await viewModel.attachImagesIfAllowed(tabID: tabID, urls: [source])
        XCTAssertFalse(running)
        let itemsWhileRunningEmpty = await AgentSessionActor.run { session.items.isEmpty }
        XCTAssertTrue(itemsWhileRunningEmpty)
        let notice = AgentComposerProjection.props(vm: viewModel, subject: .tab(tabID)).imageAttachmentNotice
        XCTAssertEqual(notice?.message, AgentImageAttachmentBlockReason.providerUnsupported(providerName: AgentProviderKind.grokBuild.displayName).message)

        await AgentSessionActor.run {
            session.runState = .idle
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let accepted = await viewModel.attachImagesIfAllowed(tabID: tabID, urls: [source])
        XCTAssertFalse(accepted)

        try await AgentSessionActor.run {
            XCTAssertTrue(session.pendingFileAttachments.isEmpty)
            let errorRow = try XCTUnwrap(session.items.last)
            XCTAssertEqual(errorRow.kind, .error)
            XCTAssertEqual(
                errorRow.text,
                AgentImageAttachmentBlockReason.providerUnsupported(providerName: AgentProviderKind.grokBuild.displayName).message
            )
        }
    }

    func testPaneDropAttachesToTabCapturedAtDragStartAfterTabSwitch() {
        let controller = AgentAttachmentDropController()
        let dragStartTab = UUID()
        let switchedTab = UUID()
        var pendingCompletion: (([AgentAttachmentIntake.Prepared], [AgentAttachmentFailure]) -> Void)?
        var attachedTab: UUID?
        var attachedURLs: [URL] = []

        controller.paneDragEntered(typeIdentifiers: ["public.png"], currentTabID: dragStartTab)
        XCTAssertTrue(controller.isOverlayVisible)
        XCTAssertTrue(controller.acceptsPaneDrop)

        let accepted = controller.performPaneDrop(
            currentTabID: switchedTab,
            load: { completion in
                pendingCompletion = completion
                return true
            },
            prepareAttach: { tabID in
                { prepared, _ in
                    attachedTab = tabID
                    attachedURLs = prepared.map(\.url)
                }
            }
        )
        XCTAssertTrue(accepted)
        XCTAssertFalse(controller.isOverlayVisible)

        // The asynchronous load finishes after the user switched tabs.
        let image = URL(fileURLWithPath: "/tmp/dropped.png")
        pendingCompletion?([AgentAttachmentIntake.Prepared(url: image, isTemporary: false)], [])
        XCTAssertEqual(attachedTab, dragStartTab)
        XCTAssertEqual(attachedURLs, [image])
    }

    func testDelayedPaneDropDoesNotRecreateRemovedSession() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let removedSession = await viewModel.session(for: tabID)
        let source = try writeSourceImage()
        let controller = AgentAttachmentDropController()
        var pendingCompletion: (([AgentAttachmentIntake.Prepared], [AgentAttachmentFailure]) -> Void)?
        var intakeTask: Task<Void, Never>?
        controller.paneDragEntered(typeIdentifiers: ["public.png"], currentTabID: tabID)
        XCTAssertTrue(controller.performPaneDrop(
            currentTabID: tabID,
            load: { pendingCompletion = $0
                return true
            },
            prepareAttach: { tabID in
                let attach = viewModel.prepareAttachmentIntake(tabID: tabID)
                return { prepared, failures in
                    intakeTask = Task { await attach(prepared.map(\.url), failures) }
                }
            }
        ))
        viewModel.test_removeSession(tabID: tabID)
        await viewModel.runtimeHost.w25_removeSession(tabID: tabID)
        pendingCompletion?([AgentAttachmentIntake.Prepared(url: source, isTemporary: false)], [])
        await intakeTask?.value
        let recreated = await viewModel.session(for: tabID, createIfNeeded: false)
        XCTAssertNil(recreated)
        let removedPendingEmpty = await AgentSessionActor.run { removedSession.pendingFileAttachments.isEmpty }
        XCTAssertTrue(removedPendingEmpty)
    }

    func testPreparedDropDoesNotAttachToReplacementOrReboundSession() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let original = await viewModel.session(for: tabID)
        let source = try writeSourceImage()
        let actions = AgentComposerActions.make(vm: viewModel, subject: .tab(tabID), composerUI: viewModel.ui.composer, windowID: 0)
        let pick = try XCTUnwrap(actions.prepareFileAttachment(tabID))
        let attachBeforeReplacement = viewModel.prepareAttachmentIntake(tabID: tabID)
        viewModel.test_removeSession(tabID: tabID)
        await viewModel.runtimeHost.w25_removeSession(tabID: tabID)
        let replacement = await viewModel.session(for: tabID)
        await attachBeforeReplacement([source], [])
        await pick([source]).value
        await AgentSessionActor.run {
            XCTAssertTrue(original.pendingFileAttachments.isEmpty)
            XCTAssertTrue(replacement.pendingFileAttachments.isEmpty)
            replacement.runState = .running
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let attachBeforeCycle = viewModel.prepareAttachmentIntake(tabID: tabID)
        await AgentSessionActor.run {
            replacement.testInstallPersistentSessionBinding(sessionID: nil)
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        await attachBeforeCycle([source], [])
        let pendingAfterCycleEmpty = await AgentSessionActor.run { replacement.pendingFileAttachments.isEmpty }
        XCTAssertTrue(pendingAfterCycleEmpty)
        XCTAssertNil(AgentComposerProjection.props(vm: viewModel, subject: .tab(tabID)).imageAttachmentNotice)
        let attachBeforeRebinding = viewModel.prepareAttachmentIntake(tabID: tabID)
        await AgentSessionActor.run {
            replacement.testInstallPersistentSessionBinding(sessionID: UUID())
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        await attachBeforeRebinding([source], [])
        let pendingAfterRebindingEmpty = await AgentSessionActor.run { replacement.pendingFileAttachments.isEmpty }
        XCTAssertTrue(pendingAfterRebindingEmpty)
    }

    func testPaneAndEditorDropsShareBroadFileIntakeAndReportFailuresForClaudeAndCodex() async throws {
        var sources: [URL] = []
        for (name, bytes) in [
            ("report.pdf", Data("%PDF-1.7\nreport".utf8)),
            ("table.csv", Data("name,value\na,1".utf8)),
            ("config.json", Data("{\"enabled\":true}".utf8)),
            ("source.custom-extension", Data("let answer = 42".utf8)),
            ("notebook.ipynb", Data("{\"cells\":[],\"nbformat\":4}".utf8)),
            ("document.docx", Data([0x50, 0x4B, 0x03, 0x04, 0, 0xFF])),
            ("sheet.xlsx", Data([0x50, 0x4B, 0x03, 0x04, 0, 0xFE]))
        ] {
            let url = workspaceDirectory.appendingPathComponent(name)
            try bytes.write(to: url)
            sources.append(url)
        }
        try sources.append(writeSourceImage())
        let folder = workspaceDirectory.appendingPathComponent("NotAFile", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for agent in [AgentProviderKind.claudeCode, .codexExec] {
            for viaEditor in [false, true] {
                let viewModel = await makeViewModel()
                let tabID = UUID()
                let session = await viewModel.session(for: tabID)
                await AgentSessionActor.run {
                    session.selectedAgent = agent
                }
                await syncTabSnapshot(viewModel, tabID: tabID)
                let controller = AgentAttachmentDropController()
                controller.paneDragEntered(typeIdentifiers: [UTType.fileURL.identifier], currentTabID: tabID)
                XCTAssertTrue(controller.isOverlayVisible, "All file URLs highlight immediately, not just images")
                let finished = expectation(description: "\(agent) editor=\(viaEditor)")
                let delegate = AgentAttachmentPaneDropDelegate(
                    controller: controller,
                    currentTabID: { tabID },
                    prepareAttach: { tabID in
                        let attach = viewModel.prepareAttachmentIntake(tabID: tabID)
                        return { urls, failures in
                            await attach(urls, failures)
                            finished.fulfill()
                        }
                    }
                )
                let dropped = sources + [folder]
                if viaEditor {
                    let pasteboard = NSPasteboard.withUniqueName()
                    defer { pasteboard.releaseGlobally() }
                    XCTAssertTrue(pasteboard.writeObjects(dropped.map { $0 as NSURL }))
                    XCTAssertTrue(delegate.performDrop(pasteboard: pasteboard))
                } else {
                    XCTAssertTrue(delegate.performDrop(providers: dropped.map {
                        NSItemProvider(item: $0 as NSURL, typeIdentifier: UTType.fileURL.identifier)
                    }))
                }
                await fulfillment(of: [finished], timeout: 10)
                XCTAssertFalse(controller.isOverlayVisible)
                let (pending, items) = await AgentSessionActor.run {
                    (session.pendingFileAttachments, session.items)
                }
                XCTAssertEqual(Set(pending.map(\.fileName)), Set(sources.map(\.lastPathComponent)))
                XCTAssertEqual(pending.count, sources.count)
                XCTAssertTrue(items.contains { $0.kind == .error && $0.text.contains("NotAFile") })
                let message = AgentSessionProviderInputRuntime.renderProviderMessage(text: "Inspect these files", attachments: pending, agent: agent)
                for attachment in pending {
                    guard case let .localFile(path) = attachment.source else { return XCTFail("Expected owned local file") }
                    XCTAssertTrue(message.contains(path), "Non-images must reach the provider as file references, not be silently discarded")
                }
                await viewModel.test_retireAndCancelFixture()
            }
        }
    }

    func testEditorRawImageDropUsesSharedOwnerAndCleansTemporaryIntake() async throws {
        let image = try writeSourceImage()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(try pasteboard.setData(Data(contentsOf: image), forType: .png))
        let temporaryRoot = workspaceDirectory.appendingPathComponent("raw-drop", isDirectory: true)
        let controller = AgentAttachmentDropController()
        let finished = expectation(description: "raw image attached")
        var copied: Data?
        let delegate = AgentAttachmentPaneDropDelegate(
            controller: controller,
            currentTabID: { UUID() },
            prepareAttach: { _ in { urls, failures in
                XCTAssertTrue(failures.isEmpty)
                copied = try? Data(contentsOf: urls[0])
                finished.fulfill()
            } },
            attachmentIntake: AgentAttachmentIntake(temporaryRoot: temporaryRoot)
        )
        XCTAssertTrue(delegate.performDrop(pasteboard: pasteboard))
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(copied, try Data(contentsOf: image))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path), [])
    }

    func testDirectEditorEntryReplacesCancelledDragAndKeepsItsTabAcrossSwitch() async throws {
        let source = try writeSourceImage()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([source as NSURL]))
        let viewModel = await makeViewModel()
        let originalTab = UUID()
        let switchedTab = UUID()
        let original = await viewModel.session(for: originalTab)
        let switched = await viewModel.session(for: switchedTab)
        let controller = AgentAttachmentDropController()
        controller.paneDragEntered(typeIdentifiers: [UTType.fileURL.identifier], currentTabID: UUID(), dragID: "cancelled-old-drag")
        controller.paneDragExited()
        // Native entry can happen without a SwiftUI pane entry, or before a late pane exit.
        controller.textViewDragEntered(pasteboard: pasteboard, currentTabID: originalTab)
        controller.paneDragExited()
        XCTAssertTrue(controller.isOverlayVisible)
        let finished = expectation(description: "editor destination retained")
        let delegate = AgentAttachmentPaneDropDelegate(
            controller: controller,
            currentTabID: { switchedTab },
            prepareAttach: { tabID in
                XCTAssertEqual(tabID, originalTab)
                let attach = viewModel.prepareAttachmentIntake(tabID: tabID)
                return { urls, failures in
                    await attach(urls, failures)
                    finished.fulfill()
                }
            }
        )
        XCTAssertTrue(delegate.performDrop(pasteboard: pasteboard))
        await fulfillment(of: [finished], timeout: 5)
        await AgentSessionActor.run {
            XCTAssertEqual(original.pendingFileAttachments.count, 1)
            XCTAssertTrue(switched.pendingFileAttachments.isEmpty)
        }
        await viewModel.test_retireAndCancelFixture()
    }

    func testDirectEditorExitClearsOverlayWithoutASwiftUIPaneExit() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("file:///tmp/notes.txt", forType: .fileURL)
        let controller = AgentAttachmentDropController()
        controller.textViewDragEntered(pasteboard: pasteboard, currentTabID: UUID())
        XCTAssertTrue(controller.isOverlayVisible)
        controller.setTextViewAttachmentDragActive(false)
        XCTAssertFalse(controller.isOverlayVisible)
    }

    func testFailureOnlyAndMixedDropsWhileBusyDoNotAppendTranscriptRows() async throws {
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let before = await AgentSessionActor.run {
            session.runState = .running
            return session.items
        }
        await syncTabSnapshot(viewModel, tabID: tabID)
        let source = try writeSourceImage()
        let attach = viewModel.prepareAttachmentIntake(tabID: tabID)
        let loadFailure = AgentAttachmentFailure(fileName: "folder", reason: "Not a regular file")
        await attach([], [loadFailure])
        XCTAssertEqual(AgentComposerProjection.props(vm: viewModel, subject: .tab(tabID)).imageAttachmentNotice?.message, "Failed to attach folder: Not a regular file")
        let pendingAfterFailureOnlyEmpty = await AgentSessionActor.run { session.pendingFileAttachments.isEmpty }
        XCTAssertTrue(pendingAfterFailureOnlyEmpty)
        await attach([source, workspaceDirectory], [loadFailure])
        await AgentSessionActor.run {
            XCTAssertEqual(session.items, before)
            XCTAssertEqual(session.pendingFileAttachments.count, 1)
        }
        let notice = try XCTUnwrap(AgentComposerProjection.props(vm: viewModel, subject: .tab(tabID)).imageAttachmentNotice?.message)
        XCTAssertTrue(notice.contains("Failed to attach folder: Not a regular file"))
        XCTAssertTrue(notice.contains("Only files can be attached, not folders."))
    }

    func testMixedEditorFileAndRawImageDropKeepsBothWithoutDuplicatingRepresentations() async throws {
        let source = try writeSourceImage()
        let file = workspaceDirectory.appendingPathComponent("notes.txt")
        try Data("Read these notes".utf8).write(to: file)
        let fileItem = NSPasteboardItem()
        XCTAssertTrue(fileItem.setString(file.absoluteString, forType: .fileURL))
        XCTAssertTrue(try fileItem.setData(Data(contentsOf: source), forType: .png))
        let imageItem = NSPasteboardItem()
        XCTAssertTrue(try imageItem.setData(Data(contentsOf: source), forType: .png))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([fileItem, imageItem]))
        let temporaryRoot = workspaceDirectory.appendingPathComponent("mixed-drop", isDirectory: true)
        let viewModel = await makeViewModel()
        let tabID = UUID()
        let session = await viewModel.session(for: tabID)
        let finished = expectation(description: "file and raw image attached")
        let delegate = AgentAttachmentPaneDropDelegate(
            controller: AgentAttachmentDropController(), currentTabID: { tabID },
            prepareAttach: { tabID in
                let attach = viewModel.prepareAttachmentIntake(tabID: tabID)
                return { urls, failures in
                    await attach(urls, failures)
                    finished.fulfill()
                }
            },
            attachmentIntake: AgentAttachmentIntake(temporaryRoot: temporaryRoot)
        )
        XCTAssertTrue(delegate.performDrop(pasteboard: pasteboard))
        await fulfillment(of: [finished], timeout: 5)
        await AgentSessionActor.run {
            XCTAssertEqual(session.pendingFileAttachments.count, 2)
            XCTAssertEqual(Set(session.pendingFileAttachments.map(\.kind)), [.text, .image])
            XCTAssertFalse(session.items.contains { $0.kind == .error })
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path), [])
        await viewModel.test_retireAndCancelFixture()
    }

    func testPlainTextDropsAreNotHighlightedOrAccepted() {
        let controller = AgentAttachmentDropController()
        var loadCalled = false

        controller.paneDragEntered(typeIdentifiers: ["public.utf8-plain-text"], currentTabID: UUID())
        XCTAssertFalse(controller.isOverlayVisible)
        XCTAssertFalse(controller.acceptsPaneDrop)

        let accepted = controller.performPaneDrop(
            currentTabID: UUID(),
            load: { _ in
                loadCalled = true
                return true
            },
            prepareAttach: { _ in { _, _ in XCTFail("Plain-text drops must not attach") } }
        )
        XCTAssertFalse(accepted)
        XCTAssertFalse(loadCalled)
    }

    func testTextViewFileDragKeepsOverlayLitAfterPaneExit() {
        let controller = AgentAttachmentDropController()
        controller.paneDragEntered(typeIdentifiers: ["public.file-url"], currentTabID: UUID())
        controller.paneDragExited()
        controller.setTextViewAttachmentDragActive(true)
        XCTAssertTrue(controller.isOverlayVisible)
        controller.setTextViewAttachmentDragActive(false)
        XCTAssertFalse(controller.isOverlayVisible)
    }

    // MARK: - Helpers

    private func syncTabSnapshot(_ viewModel: AgentModeViewModel, tabID: UUID) async {
        if let snapshot = await viewModel.runtimeHost.w25_tabSessionSnapshot(forTabID: tabID) {
            viewModel.w25_applyTabSessionSnapshot(snapshot)
        }
    }

    private func compactedTranscript(for request: AgentChatItem) -> AgentTranscript {
        AgentTranscript(
            turns: [AgentTranscriptTurn(
                request: AgentTranscriptRequestAnchor(from: request), retentionTier: .condensed, terminalState: .completed,
                startedAt: request.timestamp, completedAt: request.timestamp
            )],
            nextSequenceIndex: request.sequenceIndex + 1
        )
    }

    private func writeTemporaryImage() throws -> URL {
        let temporaryRoot = AgentAttachmentStore.managedStorageRootURL(for: workspaceDirectory)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let fileURL = temporaryRoot.appendingPathComponent("\(UUID().uuidString).png")
        try Data("temporary image".utf8).write(to: fileURL)
        return fileURL
    }

    private func writeSourceImage() throws -> URL {
        let fileURL = workspaceDirectory.appendingPathComponent("source-\(UUID().uuidString).png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: fileURL)
        return fileURL
    }

    private func makeViewModel(
        attachmentPersistenceIsSuppressed: @escaping () -> Bool = { false }
    ) async -> AgentModeViewModel {
        let viewModel = AgentModeViewModel(
            testWorkspaceDirectory: workspaceDirectory,
            attachmentPersistenceIsSuppressed: attachmentPersistenceIsSuppressed,
            codexControllerFactory: { _, _, _, _, _, _ in
                preconditionFailure("Image attachment retention tests must not start Codex")
            },
            headlessProviderFactory: { _, _ in
                UnsupportedHeadlessAgentProvider(reason: "image attachment retention test")
            }
        )
        await viewModel.test_ensureRuntimeBootstrapped()
        return viewModel
    }
}

/// Drives the pane's drop delegate through SwiftUI's real dragging destination.
@MainActor
final class AgentAttachmentPaneDropHoverTests: XCTestCase {
    /// AppKit throws if a file promise is received before the drop, so hovering must not start receipt.
    func testImagePromiseHoverHighlightsAndStaysDroppableWithoutReceivingThePromise() throws {
        let pane = try makePane(promising: .jpeg)
        let receipts = try FilePromiseReceiptSpy.install()
        defer { receipts.uninstall() }

        XCTAssertEqual(pane.destination.draggingEntered(pane.drag), .copy)
        XCTAssertEqual(pane.destination.draggingUpdated(pane.drag), .copy)

        XCTAssertEqual(receipts.count, 0, "Hovering must not receive the file promise")
        XCTAssertTrue(pane.controller.isOverlayVisible)
        XCTAssertTrue(pane.controller.acceptsPaneDrop)
    }

    func testPromiseThePaneCannotAttachIsNotClaimedOnHover() throws {
        let pane = try makePane(promising: .pdf)

        XCTAssertEqual(pane.destination.draggingEntered(pane.drag), [])

        XCTAssertFalse(pane.controller.isOverlayVisible)
        XCTAssertFalse(pane.controller.acceptsPaneDrop)
    }

    // MARK: - Helpers

    private struct Pane {
        let controller: AgentAttachmentDropController
        let destination: NSView
        let drag: PaneDraggingInfo
    }

    private func makePane(promising type: UTType) throws -> Pane {
        let controller = AgentAttachmentDropController()
        let delegate = AgentAttachmentPaneDropDelegate(
            controller: controller,
            currentTabID: { nil },
            prepareAttach: { _ in { _, _ in } }
        )
        let frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        let content = Color.clear
            .frame(width: frame.width, height: frame.height)
            .contentShape(Rectangle())
            .onDrop(of: AgentAttachmentPaneDropDelegate.acceptedTypes, delegate: delegate)
        let host = NSHostingView(rootView: content)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let promiseWriter = PromiseWriter()
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { @MainActor in
            withExtendedLifetime(promiseWriter) { pasteboard.releaseGlobally() }
            window.close()
        }
        XCTAssertTrue(pasteboard.writeObjects([NSFilePromiseProvider(fileType: type.identifier, delegate: promiseWriter)]))
        return try Pane(
            controller: controller,
            destination: XCTUnwrap(dropDestination(in: host), "SwiftUI did not install a dragging destination"),
            drag: PaneDraggingInfo(window: window, pasteboard: pasteboard)
        )
    }

    private func dropDestination(in view: NSView) -> NSView? {
        if !view.registeredDraggedTypes.isEmpty { return view }
        return view.subviews.lazy.compactMap { self.dropDestination(in: $0) }.first
    }
}

/// Counts promise receipts, which AppKit offers no public way to observe from the destination side.
private struct FilePromiseReceiptSpy {
    let uninstall: () -> Void
    private let received: OSAllocatedUnfairLock<Int>

    var count: Int {
        received.withLock { $0 }
    }

    static func install() throws -> FilePromiseReceiptSpy {
        let selector = #selector(NSFilePromiseReceiver.receivePromisedFiles(atDestination:options:operationQueue:reader:))
        let method = try XCTUnwrap(class_getInstanceMethod(NSFilePromiseReceiver.self, selector))
        let received = OSAllocatedUnfairLock(initialState: 0)
        // AppKit does not isolate this method to the main thread, so the counter is locked.
        let block: @convention(block) (AnyObject, NSURL?, NSDictionary?, OperationQueue?, AnyObject?) -> Void = { _, _, _, _, _ in
            received.withLock { $0 += 1 }
        }
        let original = method_setImplementation(method, imp_implementationWithBlock(block))
        return FilePromiseReceiptSpy(
            uninstall: { imp_removeBlock(method_setImplementation(method, original)) },
            received: received
        )
    }
}

private final class PromiseWriter: NSObject, NSFilePromiseProviderDelegate {
    func filePromiseProvider(_: NSFilePromiseProvider, fileNameForType _: String) -> String {
        "promised"
    }

    func filePromiseProvider(
        _: NSFilePromiseProvider,
        writePromiseTo _: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        completionHandler(CocoaError(.fileWriteUnknown))
    }
}

@MainActor
private final class PaneDraggingInfo: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingPasteboard: NSPasteboard
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingLocation = NSPoint(x: 100, y: 100)
    let draggedImageLocation = NSPoint(x: 100, y: 100)
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(window: NSWindow, pasteboard: NSPasteboard) {
        draggingDestinationWindow = window
        draggingPasteboard = pasteboard
    }

    func slideDraggedImage(to _: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions,
        for _: NSView?,
        classes _: [AnyClass],
        searchOptions _: [NSPasteboard.ReadingOptionKey: Any],
        using _: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
