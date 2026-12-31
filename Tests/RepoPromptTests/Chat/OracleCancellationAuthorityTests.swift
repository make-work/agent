import Foundation
import MCP
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptSettingsCore
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class OracleCancellationAuthorityTests: XCTestCase {
    func testForegroundExplicitCancelPreservesResolvedAuthorityForReloadAndContinuation() async throws {
        try await assertCancellationPreservesAuthority(.explicit)
    }

    func testPreTokenTransportCancelPreservesResolvedAuthorityForReloadAndContinuation() async throws {
        try await assertCancellationPreservesAuthority(.transport)
    }

    func testPreTokenTransportCancelPreservesAuthorityAcrossConcurrentSessionReload() async throws {
        try await assertCancellationPreservesAuthority(.transport, pauseReload: true)
    }

    func testSameWorkspaceReloadPreservesHeldStreamOwnership() async throws {
        try await assertCancellationPreservesAuthority(.explicit, pauseReload: true, reloadWhileStreaming: true)
    }

    func testImagePreparationPublicationOwnership() async throws {
        let composition = WindowStateCompositionFactory.make(
            windowID: -9342, sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false, automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleImagePreparation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var workspace = WorkspaceModel(name: "Image Prep Test", repoPaths: [], customStoragePath: root)
        let tab = ComposeTabState(id: UUID())
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id
        composition.workspaceManager.workspaces.append(workspace)
        composition.workspaceManager.activeWorkspace = workspace
        composition.promptManager.loadComposeTabsFromWorkspace(workspace)
        let oracle = composition.oracleViewModel
        defer {
            oracle.oracleImageThumbnailsForTesting = nil
            oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
            composition.workspaceManager.prepareForWindowClose()
            oracle.sessions = []
            try? FileManager.default.removeItem(at: root)
        }
        composition.apiSettingsViewModel.openAIApiKey = "test-key"
        composition.apiSettingsViewModel.isOpenAIKeyValid = true
        await oracle.startNewChatSession(reuseBlankSession: false)
        let sessionID = try XCTUnwrap(oracle.currentSessionID)
        let original = OracleAttachment(payload: .image(.png, Data([1, 2, 3])), fileName: "image.png", title: "original")
        var gates: [CheckedContinuation<[AIChatFileAttachment], Error>] = []
        var sent: [AIMessage] = []
        oracle.oracleImageThumbnailsForTesting = { _ in
            try await withCheckedThrowingContinuation { gates.append($0) }
        }
        oracle.setOraclePostPackagingTransportOverrideForTesting { message, _ in
            sent.append(message)
            return (UUID(), AsyncThrowingStream { continuation in
                continuation.yield(ChatStreamOutput(text: "done", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                continuation.finish()
            })
        }
        func begin(_ text: String, scope: ContextBuilderOracleLaneScope? = nil) -> Task<UUID?, Never> {
            Task { await oracle.sendMessage(
                text,
                sessionID: sessionID,
                overrideModel: .gpt54Mini,
                oracleAttachments: [original],
                contextBuilderScope: scope
            ) }
        }
        func waitForGate(_ count: Int) async throws {
            try await AsyncTestWait.waitUntil("thumbnail preparation \(count)") { gates.count == count }
        }
        func waitForCompletion(_ id: UUID, in target: UUID) async throws {
            try await AsyncTestWait.waitUntil("prepared image send completion") {
                !oracle.isSessionStreaming(target) && oracle.messagesSnapshot(for: target).contains {
                    $0.id == id && $0.isFinalized && $0.content == "done"
                }
            }
        }

        let cancelled = begin("cancelled")
        try await waitForGate(1)
        cancelled.cancel()
        gates[0].resume(returning: [])
        let cancelledResult = await cancelled.value
        XCTAssertNil(cancelledResult)

        let group = ContextBuilderOracleGroupSupervision()
        let revoked = begin("revoked", scope: group.makeLane(sessionID: sessionID))
        try await waitForGate(2)
        group.cancel()
        gates[1].resume(returning: [])
        let revokedResult = await revoked.value
        XCTAssertNil(revokedResult)
        XCTAssertTrue(oracle.messagesSnapshot(for: sessionID).isEmpty)
        XCTAssertTrue(sent.isEmpty)

        let older = begin("older")
        try await waitForGate(3)
        let newer = begin("newer")
        try await waitForGate(4)
        gates[2].resume(returning: [])
        let olderResult = await older.value
        XCTAssertNil(olderResult)
        // An obsolete preparation must not clear the newer owner's token.
        gates[3].resume(returning: [])
        let newerResult = await newer.value
        XCTAssertNotNil(newerResult)
        if let newerResult { try await waitForCompletion(newerResult, in: sessionID) }

        let beforeText = begin("before text")
        try await waitForGate(5)
        let textResult = await oracle.sendMessage("text successor", sessionID: sessionID, overrideModel: .gpt54Mini)
        if let textResult { try await waitForCompletion(textResult, in: sessionID) }
        gates[4].resume(returning: [])
        let beforeTextResult = await beforeText.value
        XCTAssertNil(beforeTextResult)

        let explicitlyCancelled = begin("explicit cancel")
        try await waitForGate(6)
        await oracle.cancelAIResponse(in: sessionID)
        gates[5].resume(returning: [])
        let explicitResult = await explicitlyCancelled.value
        XCTAssertNil(explicitResult)

        let reset = begin("reset")
        try await waitForGate(7)
        await oracle.cancelAllActiveSessionStreams()
        gates[6].resume(returning: [])
        let resetResult = await reset.value
        XCTAssertNil(resetResult)

        let background = begin("background")
        try await waitForGate(8)
        await oracle.startNewChatSession(reuseBlankSession: false)
        gates[7].resume(returning: [])
        let backgroundResult = await background.value
        XCTAssertNotNil(backgroundResult)
        if let backgroundResult { try await waitForCompletion(backgroundResult, in: sessionID) }

        let obsolete = begin("obsolete")
        try await waitForGate(9)
        let latest = begin("latest")
        try await waitForGate(10)
        gates[9].resume(returning: [])
        let latestResult = await latest.value
        XCTAssertNotNil(latestResult)
        if let latestResult { try await waitForCompletion(latestResult, in: sessionID) }
        gates[8].resume(returning: [])
        let obsoleteResult = await obsolete.value
        XCTAssertNil(obsoleteResult)

        XCTAssertEqual(
            oracle.messagesSnapshot(for: sessionID).filter(\.isUser).map(\.content),
            ["newer", "text successor", "background", "latest"]
        )
        XCTAssertTrue(oracle.messagesSnapshot(for: sessionID).filter(\.isUser).allSatisfy(\.fileAttachments.isEmpty))

        // This scenario purges a background session. Blank-session reuse can
        // otherwise keep the original foreground before autosave updates counts.
        XCTAssertNotEqual(oracle.currentSessionID, sessionID)
        let deleted = begin("deleted")
        try await waitForGate(11)
        oracle.purgeSessionStorage(sessionID)
        gates[10].resume(returning: [])
        let deletedResult = await deleted.value
        XCTAssertNil(deletedResult)
        XCTAssertTrue(oracle.messagesSnapshot(for: sessionID).isEmpty)
        XCTAssertEqual(
            sent.map { $0.conversationMessages.last?.content ?? "" },
            ["newer", "text successor", "background", "latest"].map { "<user_instructions>\n\($0)\n</user_instructions>" }
        )
        XCTAssertEqual(sent.first?.attachments.first?.bytes, original.bytes)
        XCTAssertEqual(sent.last?.attachments.first?.bytes, original.bytes)

        // Exercise real preview failure through sendMessage, not just the ordering override.
        oracle.oracleImageThumbnailsForTesting = nil
        let visibleSessionID = try XCTUnwrap(oracle.currentSessionID)
        let placeholder = await oracle.sendMessage(
            "unavailable preview",
            sessionID: visibleSessionID,
            overrideModel: .gpt54Mini,
            oracleAttachments: [original]
        )
        let placeholderID = try XCTUnwrap(placeholder)
        try await waitForCompletion(placeholderID, in: visibleSessionID)
        XCTAssertEqual(sent.count, 5)
        XCTAssertEqual(sent.last?.attachments.first?.bytes, original.bytes)
        let previews = try XCTUnwrap(oracle.messagesSnapshot(for: visibleSessionID).first(where: \.isUser)?.fileAttachments)
        XCTAssertEqual(previews.count, 1)
        XCTAssertTrue(previews[0].thumbnailData.isEmpty)
    }

    private enum CancellationKind: Equatable {
        case explicit
        case transport
    }

    private func assertCancellationPreservesAuthority(
        _ cancellationKind: CancellationKind,
        pauseReload: Bool = false,
        reloadWhileStreaming: Bool = false
    ) async throws {
        let composition = WindowStateCompositionFactory.make(
            windowID: cancellationKind == .explicit ? -9340 : -9341,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OracleCancellationAuthority-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            composition.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting(nil)
            composition.workspaceManager.prepareForWindowClose()
            composition.oracleViewModel.sessions = []
            try? FileManager.default.removeItem(at: root)
        }

        var workspace = WorkspaceModel(name: "Oracle Cancellation Test", repoPaths: [], customStoragePath: root)
        let tab = ComposeTabState(id: UUID())
        workspace.composeTabs = [tab]
        workspace.activeComposeTabID = tab.id
        composition.workspaceManager.workspaces.append(workspace)
        composition.workspaceManager.activeWorkspace = workspace
        composition.promptManager.loadComposeTabsFromWorkspace(workspace)
        composition.apiSettingsViewModel.openAIApiKey = "test-key"
        composition.apiSettingsViewModel.isOpenAIKeyValid = true
        composition.promptManager.preferredModel = AIModel.gpt54.rawValue
        composition.promptManager.selectedChatPresetID = ChatPreset.BuiltIn.chat.id

        let promptID = UUID()
        let promptMarker = "CANCELLED ORACLE CUSTOM REVIEW"
        composition.promptManager.storedPrompts.append(
            StoredPromptRecord(id: promptID, title: "[Cancelled Review]", content: promptMarker)
        )
        let chatPreset = ChatPreset(
            name: "Cancelled Review",
            mode: .review,
            fileTreeMode: .auto,
            codeMapUsage: .auto,
            gitInclusion: GitInclusion.none,
            storedPromptIds: [promptID],
            useStoredPromptsAsSystem: true
        )
        let modelPreset = try ModelPreset(
            name: "Cancelled Oracle",
            model: .gpt54Mini,
            chatPresetMappings: ChatPresetMappings(reviewPresetID: chatPreset.id)
        )
        let profile = AgentModelsSettingsProfile(planningModelRaw: AIModel.gpt54.rawValue)
        let startSnapshot = snapshot(
            profile: profile,
            modelPresets: [modelPreset],
            chatPreset: chatPreset,
            exposed: true
        )
        var reloadTask: Task<Void, Never>?
        let reloadFence = TestReleaseFence(name: "identified chat snapshot publication")
        var expectedReloadGeneration: UInt64?
        var pausedReloadGeneration: UInt64?
        var unrelatedReloadGeneration: UInt64?
        var admittedSessionID: UUID?
        var settleRequest: (() async -> Void)?
        try await AsyncScope.withCleanup({}, cleanup: {
            composition.oracleViewModel.workspaceChatSessionLoadBeforePublicationForTesting = nil
            reloadFence.release()
            await reloadTask?.value
            await settleRequest?()
            await composition.oracleViewModel.drainTrackedAutosaves(for: workspace.id)
        }) {
            if pauseReload {
                // Finish initial hydration, then hold a fresh same-workspace snapshot before publication.
                await composition.oracleViewModel.loadSessionsFromWorkspace()
                let reloadPaused = expectation(description: "Empty chat snapshot ready for publication")
                composition.oracleViewModel.workspaceChatSessionLoadBeforePublicationForTesting = { workspaceID, generation in
                    guard workspaceID == workspace.id else { return }
                    guard generation == expectedReloadGeneration else {
                        unrelatedReloadGeneration = generation
                        return
                    }
                    pausedReloadGeneration = generation
                    reloadPaused.fulfill()
                    await reloadFence.enterAndWait()
                }
                // A different reload of the same workspace must finish without entering the hold.
                await composition.oracleViewModel.loadSessionsFromWorkspace()
                let unrelatedGeneration = try XCTUnwrap(unrelatedReloadGeneration)
                XCTAssertNil(pausedReloadGeneration)
                reloadTask = Task { @MainActor in
                    expectedReloadGeneration = composition.oracleViewModel.workspaceChatSessionLoadGenerationForTesting + 1
                    await composition.oracleViewModel.loadSessionsFromWorkspace()
                }
                await fulfillment(of: [reloadPaused], timeout: 5)
                let pausedGeneration = try XCTUnwrap(pausedReloadGeneration)
                XCTAssertEqual(pausedGeneration, expectedReloadGeneration)
                XCTAssertNotEqual(pausedGeneration, unrelatedGeneration)
            }

            var capturedMessages: [AIMessage] = []
            var capturedModels: [AIModel] = []
            var heldContinuation: AsyncThrowingStream<ChatStreamOutput, Error>.Continuation?
            composition.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { message, model in
                capturedMessages.append(message)
                capturedModels.append(model)
                admittedSessionID = composition.oracleViewModel.sessions.first {
                    $0.selectedChatPresetID == chatPreset.id && $0.workspaceID == workspace.id && $0.composeTabID == tab.id
                }?.id
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    switch cancellationKind {
                    case .explicit:
                        heldContinuation = continuation
                    case .transport:
                        continuation.finish(throwing: CancellationError())
                    }
                }
                return (UUID(), stream)
            }

            let request = Task { @MainActor in
                try await composition.oracleViewModel.tool_chatSendWithConfiguredRoster(
                    args: [
                        "message": .string("Cancel before response"),
                        "mode": .string("review"),
                        "model": .string(modelPreset.name),
                        "new_chat": .bool(true)
                    ],
                    promptVM: composition.promptManager,
                    tabContext: makeTabContext(workspaceID: workspace.id, tabID: tab.id),
                    capturedProfile: profile,
                    selectionSnapshotOverride: startSnapshot
                )
            }

            settleRequest = {
                heldContinuation?.finish(throwing: CancellationError())
                request.cancel()
                _ = await request.result
            }

            if cancellationKind == .explicit {
                try await AsyncTestWait.waitUntil("Oracle explicit-cancel stream start") {
                    heldContinuation != nil && composition.oracleViewModel.sessions.contains {
                        $0.selectedChatPresetID == chatPreset.id
                    }
                }
                let session = try XCTUnwrap(
                    composition.oracleViewModel.sessions.first(where: { $0.selectedChatPresetID == chatPreset.id })
                )
                if reloadWhileStreaming {
                    let queryID = try XCTUnwrap(composition.oracleViewModel.activeQueryId(for: session.id))
                    let messageIDs = composition.oracleViewModel.messagesSnapshot(for: session.id).map(\.id)
                    XCTAssertFalse(messageIDs.isEmpty)
                    XCTAssertTrue(composition.oracleViewModel.isSessionPinnedForTesting(session.id))
                    composition.oracleViewModel.workspaceChatSessionLoadBeforePublicationForTesting = nil
                    reloadFence.release()
                    await reloadTask?.value
                    XCTAssertTrue(composition.oracleViewModel.isSessionStreaming(session.id))
                    XCTAssertTrue(composition.oracleViewModel.isSessionPinnedForTesting(session.id))
                    XCTAssertEqual(composition.oracleViewModel.activeQueryId(for: session.id), queryID)
                    XCTAssertEqual(composition.oracleViewModel.messagesSnapshot(for: session.id).map(\.id), messageIDs)
                }
                await composition.oracleViewModel.cancelAIResponse(in: session.id, skipPartialParseAndSave: false)
                heldContinuation?.finish(throwing: CancellationError())
            }

            do {
                _ = try await request.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {
            } catch let error as ChatToolError {
                XCTAssertTrue(error.message.localizedCaseInsensitiveContains("cancel"), error.message)
            }

            await composition.oracleViewModel.drainTrackedAutosaves(for: workspace.id)
            if pauseReload {
                let admittedID = try XCTUnwrap(admittedSessionID)
                let beforeReload = try XCTUnwrap(composition.oracleViewModel.sessions.first { $0.id == admittedID })
                XCTAssertEqual(capturedMessages.count, 1)
                XCTAssertEqual(beforeReload.workspaceID, workspace.id)
                XCTAssertEqual(beforeReload.composeTabID, tab.id)
                XCTAssertEqual(beforeReload.messages.filter(\.isUser).map(\.rawText), ["Cancel before response"])
                XCTAssertEqual(beforeReload.oracleExecutionAuthority, .frozen)
                XCTAssertEqual(beforeReload.preferredAIModel, AIModel.gpt54Mini.rawValue)
                XCTAssertEqual(beforeReload.selectedChatPresetID, chatPreset.id)
                let beforeReloadURL = try XCTUnwrap(beforeReload.fileURL)
                let savedBeforeReload = try await composition.oracleViewModel.chatData.loadChatSession(from: beforeReloadURL)
                XCTAssertEqual(savedBeforeReload.id, admittedID)
                XCTAssertEqual(savedBeforeReload.oracleExecutionAuthority, .frozen)
                XCTAssertEqual(savedBeforeReload.selectedChatPresetID, chatPreset.id)
                composition.oracleViewModel.workspaceChatSessionLoadBeforePublicationForTesting = nil
                reloadFence.release()
                await reloadTask?.value
                let afterReload = composition.oracleViewModel.sessions.first { $0.id == admittedID }
                XCTAssertEqual(afterReload?.oracleExecutionAuthority, .frozen)
                XCTAssertEqual(afterReload?.preferredAIModel, AIModel.gpt54Mini.rawValue)
                XCTAssertEqual(afterReload?.selectedChatPresetID, chatPreset.id)
            }
            let cancelledSession = try XCTUnwrap(
                composition.oracleViewModel.sessions.first(where: { $0.selectedChatPresetID == chatPreset.id })
            )
            let savedURL = try XCTUnwrap(cancelledSession.fileURL)
            let persisted = try await composition.oracleViewModel.chatData.loadChatSession(from: savedURL)
            XCTAssertFalse(persisted.messages.contains { !$0.isUser && $0.rawText.isEmpty })
            XCTAssertEqual(persisted.preferredAIModel, AIModel.gpt54Mini.rawValue)
            XCTAssertEqual(persisted.selectedChatPresetID, chatPreset.id)

            composition.oracleViewModel.setOraclePostPackagingTransportOverrideForTesting { message, model in
                capturedMessages.append(message)
                capturedModels.append(model)
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    continuation.yield(
                        ChatStreamOutput(text: "continued", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed)
                    )
                    continuation.finish()
                }
                return (UUID(), stream)
            }
            let continuationSnapshot = snapshot(
                profile: AgentModelsSettingsProfile(planningModelRaw: AIModel.gpt54.rawValue),
                modelPresets: [],
                chatPreset: chatPreset,
                exposed: false
            )
            _ = try await composition.oracleViewModel.tool_chatSendWithConfiguredRoster(
                args: [
                    "message": .string("Continue after cancellation"),
                    "mode": .string("review"),
                    "chat_id": .string(cancelledSession.shortID)
                ],
                promptVM: composition.promptManager,
                tabContext: makeTabContext(workspaceID: workspace.id, tabID: tab.id),
                capturedProfile: continuationSnapshot.agentModelsProfile,
                selectionSnapshotOverride: continuationSnapshot
            )

            XCTAssertEqual(capturedModels, [.gpt54Mini, .gpt54Mini])
            XCTAssertEqual(capturedMessages.count, 2)
            XCTAssertTrue(capturedMessages.allSatisfy { $0.systemPrompt.contains(promptMarker) })
        }
    }

    func testCatalogReloadMergesDiskHistoryWithoutReplacingLiveAuthorityAndExplicitReloadRefreshes() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            var live = ChatSession(
                workspaceID: workspace.id,
                composeTabID: tab.id,
                name: "Live",
                messages: [StoredMessage(isUser: true, rawText: "Live turn", sequenceIndex: 0)]
            )
            live.oracleExecutionAuthority = .frozen
            live.fileURL = try await oracle.chatData.saveChatSession(live, for: workspace)
            oracle.sessions.append(live)
            var diskVersion = live
            diskVersion.name = "Updated on disk"
            diskVersion.messages = [StoredMessage(isUser: true, rawText: "Disk turn", sequenceIndex: 0)]
            _ = try await oracle.chatData.saveChatSession(diskVersion, for: workspace)
            let history = ChatSession(workspaceID: workspace.id, composeTabID: tab.id, name: "Disk history")
            _ = try await oracle.chatData.saveChatSession(history, for: workspace)
            await oracle.loadSessionsFromWorkspace()
            let retained = try XCTUnwrap(oracle.sessions.first { $0.id == live.id })
            XCTAssertEqual(retained.name, "Live")
            XCTAssertEqual(retained.messages.map(\.rawText), ["Live turn"])
            XCTAssertEqual(retained.oracleExecutionAuthority, .frozen)
            XCTAssertTrue(oracle.sessions.contains { $0.id == history.id && $0.name == "Disk history" })
            try await oracle.loadChatSession(from: XCTUnwrap(live.fileURL))
            let refreshed = try XCTUnwrap(oracle.sessions.first { $0.id == live.id })
            XCTAssertEqual(refreshed.name, "Updated on disk")
            XCTAssertEqual(refreshed.messages.map(\.rawText), ["Disk turn"])
        }
    }

    func testDeletedSessionsCannotBeResurrectedByInFlightCatalogReload() async throws {
        // Equivalent logical deletions include legacy headers without workspace metadata.
        for deletion in ["baseline", "legacy", "added", "all"] {
            try await withCatalogFixture { composition, workspace, tab in
                let oracle = composition.oracleViewModel
                var victim = ChatSession(workspaceID: deletion == "legacy" ? nil : workspace.id, composeTabID: tab.id, name: deletion)
                victim.fileURL = try await oracle.chatData.saveChatSession(victim, for: workspace)
                if deletion == "baseline" || deletion == "legacy" { oracle.sessions.append(victim) }
                try await withPausedCatalogReload(oracle, workspace: workspace) {
                    if deletion == "added" { oracle.sessions.append(victim) }
                    if deletion == "all" {
                        await oracle.clearAllChats()
                    } else {
                        await oracle.deleteSession(victim)
                    }
                }
                XCTAssertFalse(oracle.sessions.contains { $0.id == victim.id }, deletion)
                XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(victim.fileURL).path), deletion)
            }
        }
    }

    func testDeletedOracleGroupCannotBeResurrectedByInFlightCatalogReload() async throws {
        for replaceRootDuringCleanup in [false, true] {
            try await withCatalogFixture { composition, workspace, tab in
                let oracle = composition.oracleViewModel
                let owner = try OracleViewModel.oracleGroupOwner(workspaceID: workspace.id, tabID: tab.id)
                let models = try ["model-a", "model-b"].map { try OracleModelReference(modelID: $0) }
                let descriptor = try OracleGroupDescriptor(size: 2)
                let members = try models.enumerated().map { index, model in
                    let id = UUID()
                    return try OracleGroupMember(
                        laneID: OracleLaneID(index: index),
                        memberID: OracleMemberID(rawValue: id),
                        publicChatID: ChatSession.makeShortID(name: "Group", uuid: id),
                        model: model
                    )
                }
                let timestamp = Date(timeIntervalSince1970: 1000)
                let group = try OracleGroupDocument(
                    group: descriptor,
                    owner: owner,
                    name: "Group",
                    revision: 1,
                    createdAt: timestamp,
                    updatedAt: timestamp,
                    roster: OracleRoster(primary: models[0], additional: [models[1]]),
                    members: members,
                    turns: [OracleTurnRecord(
                        input: OracleInput(mode: .chat, userMessage: "Group history"),
                        state: .prepared,
                        startedAt: timestamp
                    )]
                )
                let store = AppDomainRuntimeComposition.shared.oracleConversationStore
                do {
                    try await store.create(group)
                } catch {
                    XCTFail("Creating the canonical deletion fixture failed: \(error)")
                    throw error
                }
                addTeardownBlock {
                    if let retained = try await store.load(groupID: descriptor.id, owner: owner) {
                        try await store.delete(groupID: descriptor.id, owner: owner, expectedRevision: retained.revision)
                    }
                }
                var projections: [ChatSession] = []
                for member in members {
                    var projection = ChatSession(
                        id: member.memberID.rawValue,
                        workspaceID: workspace.id,
                        composeTabID: tab.id,
                        oracleGroupID: descriptor.id.rawValue,
                        oracleLaneIndex: member.laneID.index,
                        oracleGroupSize: 2,
                        oracleModelRaw: member.model.modelID,
                        name: "Group",
                        shortID: member.publicChatID
                    )
                    projection.fileURL = try await oracle.chatData.saveChatSession(projection, for: workspace)
                    projections.append(projection)
                }
                oracle.sessions.append(contentsOf: projections)
                let victim = try XCTUnwrap(projections.first)
                if replaceRootDuringCleanup {
                    let paused = expectation(description: "Old group committed before projection cleanup")
                    let fence = TestReleaseFence(name: "Group root successor cleanup")
                    var observedID: UUID?
                    oracle.workspaceChatSessionDeletionBeforeCommitForTesting = { sessionID in
                        guard sessionID == victim.id else { return }
                        observedID = sessionID
                        paused.fulfill()
                        await fence.enterAndWait()
                    }
                    let deletionTask = Task { @MainActor in await oracle.deleteSession(victim) }
                    try await AsyncScope.withCleanup({}, cleanup: {
                        oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
                        fence.release()
                        await deletionTask.value
                    }) {
                        await fulfillment(of: [paused], timeout: 5)
                        XCTAssertEqual(try XCTUnwrap(observedID), victim.id)
                        let deleted = try await store.load(groupID: descriptor.id, owner: owner)
                        XCTAssertNil(deleted)
                        var successor = workspace
                        successor.customStoragePath = try XCTUnwrap(workspace.customStoragePath).appendingPathComponent("Group successor")
                        var successorURLs: [URL] = []
                        for var projection in projections {
                            projection.name = "Successor group copy"
                            try await successorURLs.append(oracle.chatData.saveChatSession(projection, for: successor))
                        }
                        // Same public/group IDs, but a new committed incarnation must survive old cleanup.
                        try await store.create(group)
                        let index = try XCTUnwrap(composition.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                        composition.workspaceManager.workspaces[index] = successor
                        composition.workspaceManager.activeWorkspace = successor
                        composition.promptManager.loadComposeTabsFromWorkspace(successor)
                        await oracle.loadSessionsFromWorkspace()
                        let before = Set(oracle.sessions.filter { $0.oracleGroupID == descriptor.id.rawValue }.map(\.id))
                        XCTAssertEqual(before, Set(members.map(\.memberID.rawValue)))
                        oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
                        fence.release()
                        await deletionTask.value
                        XCTAssertTrue(oracle.sessionOperationError?.contains("workspace storage changed") == true)
                        let retained = Set(oracle.sessions.filter { $0.oracleGroupID == descriptor.id.rawValue }.map(\.id))
                        XCTAssertEqual(retained, before)
                        for url in successorURLs {
                            let saved = try await oracle.chatData.loadChatSession(from: url)
                            XCTAssertEqual(saved.name, "Successor group copy")
                        }
                        let recreated = try await store.load(groupID: descriptor.id, owner: owner)
                        XCTAssertEqual(recreated, group)
                    }
                } else {
                    try await withPausedCatalogReload(oracle, workspace: workspace) { await oracle.deleteSession(victim) }
                    XCTAssertNil(oracle.sessionOperationError)
                    let memberIDs = Set(members.map(\.memberID.rawValue))
                    XCTAssertTrue(memberIDs.isDisjoint(with: oracle.sessions.map(\.id)))
                    let retained = try await store.load(groupID: descriptor.id, owner: owner)
                    XCTAssertNil(retained)
                }
            }
        }
    }

    func testDelayedWorkspaceAndStorageCallbacksCannotClearNewCatalog() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            let root = try XCTUnwrap(workspace.customStoragePath)
            var nextWorkspace = WorkspaceModel(name: "Next", repoPaths: [], customStoragePath: root.appendingPathComponent("Next"))
            nextWorkspace.composeTabs = [tab]
            nextWorkspace.activeComposeTabID = tab.id
            composition.workspaceManager.workspaces.append(nextWorkspace)
            try await withPausedCatalogReload(oracle, workspace: workspace) {
                composition.workspaceManager.activeWorkspace = nextWorkspace
                composition.promptManager.loadComposeTabsFromWorkspace(nextWorkspace)
                await oracle.loadSessionsFromWorkspace()
                let activeID = try XCTUnwrap(oracle.currentSessionID)
                await oracle.loadSessionsFromWorkspaceForTesting(workspace)
                await oracle.loadSessionsFromWorkspaceForTesting(nil)
                XCTAssertEqual(oracle.currentSessionID, activeID)
                XCTAssertTrue(oracle.sessions.contains { $0.id == activeID && $0.workspaceID == nextWorkspace.id })
            }
            XCTAssertTrue(oracle.sessions.allSatisfy { $0.workspaceID == nextWorkspace.id })
            var newStorage = nextWorkspace
            newStorage.customStoragePath = root.appendingPathComponent("Moved")
            composition.workspaceManager.activeWorkspace = newStorage
            await oracle.loadSessionsFromWorkspace()
            let activeID = try XCTUnwrap(oracle.currentSessionID)
            await oracle.loadSessionsFromWorkspaceForTesting(nextWorkspace)
            XCTAssertEqual(oracle.currentSessionID, activeID)
        }
    }

    func testOldDeletionCannotInvalidateSuccessorWorkspaceOrStorageReload() async throws {
        for sameWorkspaceNewRoot in [false, true] {
            try await withCatalogFixture { composition, workspace, tab in
                let oracle = composition.oracleViewModel
                var victim = ChatSession(workspaceID: workspace.id, composeTabID: tab.id, name: "Old owner")
                victim.fileURL = try await oracle.chatData.saveChatSession(victim, for: workspace)
                oracle.sessions.append(victim)
                let root = try XCTUnwrap(workspace.customStoragePath).appendingPathComponent("Successor")
                var successor = sameWorkspaceNewRoot ? workspace : WorkspaceModel(name: "Successor", repoPaths: [])
                successor.customStoragePath = root
                successor.composeTabs = [tab]
                successor.activeComposeTabID = tab.id
                let history = ChatSession(workspaceID: successor.id, composeTabID: tab.id, name: "Successor history")
                _ = try await oracle.chatData.saveChatSession(history, for: successor)
                let deletionPaused = expectation(description: "Exact old-owner deletion ready")
                let deletionFence = TestReleaseFence(name: "Old owner deletion commit")
                var observedDeletionID: UUID?
                oracle.workspaceChatSessionDeletionBeforeCommitForTesting = { sessionID in
                    guard sessionID == victim.id else { return }
                    observedDeletionID = sessionID
                    deletionPaused.fulfill()
                    await deletionFence.enterAndWait()
                }
                let deletionTask = Task { @MainActor in await oracle.deleteSession(victim) }
                try await AsyncScope.withCleanup({}, cleanup: {
                    oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
                    deletionFence.release()
                    await deletionTask.value
                }) {
                    await fulfillment(of: [deletionPaused], timeout: 5)
                    XCTAssertEqual(try XCTUnwrap(observedDeletionID), victim.id)
                    if let index = composition.workspaceManager.workspaces.firstIndex(where: { $0.id == successor.id }) {
                        composition.workspaceManager.workspaces[index] = successor
                    } else {
                        composition.workspaceManager.workspaces.append(successor)
                    }
                    composition.workspaceManager.activeWorkspace = successor
                    composition.promptManager.loadComposeTabsFromWorkspace(successor)
                    // Establish the successor owner before its identified restore begins.
                    oracle.prepareChatSessionCatalog(for: successor)
                    try await withPausedCatalogReload(oracle, workspace: successor) {
                        let generation = oracle.workspaceChatSessionLoadGenerationForTesting
                        oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
                        deletionFence.release()
                        await deletionTask.value
                        XCTAssertEqual(oracle.workspaceChatSessionLoadGenerationForTesting, generation)
                    }
                    XCTAssertTrue(oracle.sessions.contains { $0.id == history.id && $0.name == "Successor history" })
                    XCTAssertFalse(oracle.sessions.contains { $0.id == victim.id })
                }
            }
        }
    }

    func testOldDeletionCannotRemovePublishedSuccessorWithSameSessionID() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            var victim = ChatSession(workspaceID: workspace.id, composeTabID: tab.id, name: "Old owner")
            victim.fileURL = try await oracle.chatData.saveChatSession(victim, for: workspace)
            oracle.sessions.append(victim)
            var successor = workspace
            successor.customStoragePath = try XCTUnwrap(workspace.customStoragePath).appendingPathComponent("Successor")
            var replacement = victim
            replacement.name = "Successor copy"
            replacement.messages = [StoredMessage(isUser: true, rawText: "Successor turn", sequenceIndex: 0)]
            let replacementURL = try await oracle.chatData.saveChatSession(replacement, for: successor)
            let deletionPaused = expectation(description: "Exact old-owner deletion ready")
            let fence = TestReleaseFence(name: "Old root deletion cleanup")
            var observedDeletionID: UUID?
            let reservedTurn = try oracle.beginPhysicalOracleTurn(sessionID: victim.id, workspaceID: workspace.id)
            oracle.workspaceChatSessionDeletionBeforeCommitForTesting = { sessionID in
                guard sessionID == victim.id else { return }
                observedDeletionID = sessionID
                deletionPaused.fulfill()
                await fence.enterAndWait()
            }
            let deletionTask = Task { @MainActor in await oracle.deleteSession(victim) }
            try await AsyncScope.withCleanup({}, cleanup: {
                oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
                fence.release()
                await deletionTask.value
                await oracle.finishPhysicalOracleTurn(reservedTurn)
            }) {
                await fulfillment(of: [deletionPaused], timeout: 5)
                XCTAssertEqual(try XCTUnwrap(observedDeletionID), victim.id)
                XCTAssertThrowsError(try OracleHistoryAdmission.shared.requirePublication(reservedTurn)) {
                    XCTAssertTrue($0 is CancellationError)
                }
                await oracle.finishPhysicalOracleTurn(reservedTurn)
                do {
                    let turn = try oracle.beginPhysicalOracleTurn(sessionID: victim.id, workspaceID: workspace.id)
                    await oracle.finishPhysicalOracleTurn(turn)
                    XCTFail("A chat closed for deletion must not admit a window turn")
                } catch is CancellationError {}
                XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: victim.id))
                let index = try XCTUnwrap(composition.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                composition.workspaceManager.workspaces[index] = successor
                composition.workspaceManager.activeWorkspace = successor
                composition.promptManager.loadComposeTabsFromWorkspace(successor)
                await oracle.loadSessionsFromWorkspace()
                await oracle.loadChatSession(from: replacementURL)
                let before = try XCTUnwrap(oracle.sessions.first { $0.id == victim.id })
                XCTAssertEqual(before.name, "Successor copy")
                XCTAssertEqual(before.fileURL, replacementURL)
                let messageIDs = oracle.messagesSnapshot(for: victim.id).map(\.id)
                XCTAssertFalse(messageIDs.isEmpty)
                oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
                fence.release()
                await deletionTask.value
                let retained = oracle.sessions.first { $0.id == victim.id }
                XCTAssertEqual(retained?.name, "Successor copy")
                XCTAssertEqual(retained?.fileURL, replacementURL)
                XCTAssertEqual(oracle.messagesSnapshot(for: victim.id).map(\.id), messageIDs)
                let saved = try await oracle.chatData.loadChatSession(from: replacementURL)
                XCTAssertEqual(saved.messages.map(\.rawText), ["Successor turn"])
            }
        }
    }

    func testOldGroupCancellationCannotClearHeldSuccessorQueriesWithSameSessionIDs() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            composition.apiSettingsViewModel.openAIApiKey = "test-key"
            composition.apiSettingsViewModel.isOpenAIKeyValid = true
            let owner = try OracleViewModel.oracleGroupOwner(workspaceID: workspace.id, tabID: tab.id)
            let model = try OracleModelReference(modelID: AIModel.gpt54.rawValue)
            let descriptor = try OracleGroupDescriptor(size: 2)
            let members = try (0 ..< 2).map { index in
                let id = UUID()
                return try OracleGroupMember(
                    laneID: OracleLaneID(index: index),
                    memberID: OracleMemberID(rawValue: id),
                    publicChatID: ChatSession.makeShortID(name: "Held", uuid: id),
                    model: model
                )
            }
            let timestamp = Date(timeIntervalSince1970: 1000)
            let group = try OracleGroupDocument(
                group: descriptor,
                owner: owner,
                name: "Held",
                revision: 1,
                createdAt: timestamp,
                updatedAt: timestamp,
                roster: OracleRoster(primary: model, additional: [model]),
                members: members,
                turns: [OracleTurnRecord(
                    input: OracleInput(mode: .chat, userMessage: "Held lanes"),
                    state: .prepared,
                    startedAt: timestamp
                )]
            )
            let store = AppDomainRuntimeComposition.shared.oracleConversationStore
            try await store.create(group)
            addTeardownBlock {
                if let retained = try await store.load(groupID: descriptor.id, owner: owner) {
                    try await store.delete(groupID: descriptor.id, owner: owner, expectedRevision: retained.revision)
                }
            }
            var projections: [ChatSession] = []
            for member in members {
                var projection = ChatSession(
                    id: member.memberID.rawValue,
                    workspaceID: workspace.id,
                    composeTabID: tab.id,
                    oracleGroupID: descriptor.id.rawValue,
                    oracleLaneIndex: member.laneID.index,
                    oracleGroupSize: 2,
                    oracleModelRaw: model.modelID,
                    name: "Held",
                    shortID: member.publicChatID
                )
                projection.fileURL = try await oracle.chatData.saveChatSession(projection, for: workspace)
                projections.append(projection)
            }
            oracle.sessions.append(contentsOf: projections)
            var streamStarted = expectation(description: "Two old held streams admitted")
            streamStarted.expectedFulfillmentCount = 2
            var startedCount = 0
            var finishingStreams = false
            var continuations: [AsyncThrowingStream<ChatStreamOutput, Error>.Continuation] = []
            var waiters: [Task<String, Error>] = []
            var pinnedSessionIDs: [UUID] = []
            let fence = TestReleaseFence(name: "Old cancellation runtime cleanup")
            var deletionTask: Task<Void, Never>?
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                let stream = AsyncThrowingStream<ChatStreamOutput, Error> { continuation in
                    continuations.append(continuation)
                    if finishingStreams {
                        continuation.yield(ChatStreamOutput(text: "fixture cleanup", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                        continuation.finish()
                    }
                }
                startedCount += 1
                streamStarted.fulfill()
                return (UUID(), stream)
            }
            try await AsyncScope.withCleanup({}, cleanup: {
                finishingStreams = true
                for continuation in continuations {
                    continuation.yield(ChatStreamOutput(text: "fixture cleanup", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                    continuation.finish()
                }
                for waiter in waiters {
                    if case let .failure(error) = await waiter.result { XCTFail("Owned stream settlement failed: \(error)") }
                }
                oracle.workspaceChatSessionCancellationBeforeCleanupForTesting = nil
                fence.release()
                await deletionTask?.value
                oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
                pinnedSessionIDs.forEach { oracle.unpinSession($0) }
            }) {
                var oldQueries: [UUID] = []
                for projection in projections {
                    // Keep the exact result resident until its waiter returns, like the production caller.
                    oracle.pinSession(projection.id)
                    pinnedSessionIDs.append(projection.id)
                    let admittedQuery = await oracle.sendMessage("Old lane", sessionID: projection.id, overrideModel: .gpt54)
                    let query = try XCTUnwrap(admittedQuery)
                    oldQueries.append(query)
                    waiters.append(Task { try await oracle.waitForContextBuilderCompletion(query) })
                }
                await fulfillment(of: [streamStarted], timeout: 5)
                _ = try XCTUnwrap(startedCount == 2 ? oldQueries : nil)
                let cancellationPaused = expectation(description: "Exact old query cancellation before runtime cleanup")
                var observedQuery: UUID?
                let firstSessionID = projections[0].id
                let firstQueryID = oldQueries[0]
                oracle.workspaceChatSessionCancellationBeforeCleanupForTesting = { sessionID, queryID in
                    guard sessionID == firstSessionID, queryID == firstQueryID else { return }
                    observedQuery = queryID
                    cancellationPaused.fulfill()
                    await fence.enterAndWait()
                }
                let victim = try XCTUnwrap(projections.first)
                deletionTask = Task { @MainActor in await oracle.deleteSession(victim) }
                await fulfillment(of: [cancellationPaused], timeout: 5)
                XCTAssertEqual(try XCTUnwrap(observedQuery), oldQueries[0])
                // Let the old providers settle while cancellation is still held; join saves before moving roots.
                for continuation in continuations {
                    continuation.yield(ChatStreamOutput(text: "old completed", reasoning: nil, tokens: ChatTokenInfo(), terminalOutcome: .completed))
                    continuation.finish()
                }
                for waiter in waiters {
                    let outcome = try await waiter.value
                    XCTAssertEqual(outcome, "old completed")
                }
                await oracle.drainTrackedAutosaves(for: workspace.id)
                pinnedSessionIDs.forEach { oracle.unpinSession($0) }
                pinnedSessionIDs.removeAll()
                for projection in projections {
                    XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: projection.id))
                }
                var successor = workspace
                successor.customStoragePath = try XCTUnwrap(workspace.customStoragePath).appendingPathComponent("Held successor")
                for projection in projections {
                    _ = try await oracle.chatData.saveChatSession(projection, for: successor)
                }
                let index = try XCTUnwrap(composition.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
                composition.workspaceManager.workspaces[index] = successor
                composition.workspaceManager.activeWorkspace = successor
                composition.promptManager.loadComposeTabsFromWorkspace(successor)
                await oracle.loadSessionsFromWorkspace()
                streamStarted = expectation(description: "Two same-ID successor streams admitted")
                streamStarted.expectedFulfillmentCount = 2
                var successorQueries: [UUID] = []
                for projection in projections {
                    oracle.pinSession(projection.id)
                    pinnedSessionIDs.append(projection.id)
                    let admittedQuery = await oracle.sendMessage("Successor lane", sessionID: projection.id, overrideModel: .gpt54)
                    let query = try XCTUnwrap(admittedQuery)
                    successorQueries.append(query)
                    waiters.append(Task { try await oracle.waitForContextBuilderCompletion(query) })
                }
                await fulfillment(of: [streamStarted], timeout: 5)
                _ = try XCTUnwrap(startedCount == 4 ? successorQueries : nil)
                XCTAssertTrue(Set(oldQueries).isDisjoint(with: successorQueries))
                let messageIDs = projections.map { oracle.messagesSnapshot(for: $0.id).map(\.id) }
                XCTAssertTrue(messageIDs.allSatisfy { !$0.isEmpty })
                oracle.workspaceChatSessionCancellationBeforeCleanupForTesting = nil
                fence.release()
                await deletionTask?.value
                XCTAssertTrue(oracle.sessionOperationError?.contains("Workspace storage changed") == true)
                for (index, projection) in projections.enumerated() {
                    let predecessor = oracle.backgroundOracleQueryIdentity(sessionID: projection.id, queryID: oldQueries[index])
                    XCTAssertFalse(oracle.backgroundOracleQueryIsCurrent(predecessor), "An exact predecessor query must not authorize cleanup of its successor")
                    let (outcome, message) = await oracle.backgroundOracleQuerySnapshot(predecessor)
                    XCTAssertNil(outcome)
                    XCTAssertNil(message)
                    XCTAssertEqual(oracle.activeQueryId(for: projection.id), successorQueries[index])
                    XCTAssertTrue(oracle.isSessionStreaming(projection.id))
                    XCTAssertTrue(oracle.isSessionPinnedForTesting(projection.id))
                    XCTAssertEqual(oracle.messagesSnapshot(for: projection.id).map(\.id), messageIDs[index])
                }
                let retained = try await store.load(groupID: descriptor.id, owner: owner)
                XCTAssertEqual(retained, group)
            }
        }
    }

    func testUnpinnedSessionRemainsResidentWhileFinalizationIsInFlight() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            await oracle.startNewChatSession(reuseBlankSession: false)
            let currentID = try XCTUnwrap(oracle.currentSessionID)

            var backgroundSession = ChatSession(
                workspaceID: workspace.id,
                composeTabID: tab.id,
                name: "Unpinned Background"
            )
            backgroundSession.fileURL = try await oracle.chatData.saveChatSession(backgroundSession, for: workspace)
            oracle.sessions.append(backgroundSession)
            XCTAssertNotEqual(currentID, backgroundSession.id)
            XCTAssertFalse(oracle.isSessionPinnedForTesting(backgroundSession.id))
            XCTAssertFalse(oracle.isSessionStreaming(backgroundSession.id))

            // Exercise the unload boundary after streaming clears and before the finalizer publishes.
            let response = AIChatMessage(content: "finalized background reply", isUser: false, isFinalized: true)
            oracle.registerMessage(response.id, sessionID: backgroundSession.id)
            oracle.withSessionMessages(backgroundSession.id) { $0.append(response) }
            oracle.finalizingAIResponses.insert(response.id)

            oracle.unloadNonCurrentSessions()
            XCTAssertEqual(oracle.messagesSnapshot(for: backgroundSession.id), [response])
            XCTAssertEqual(oracle.sessionIDByMessageId[response.id], backgroundSession.id)

            oracle.finalizingAIResponses.remove(response.id)
            oracle.unloadNonCurrentSessions()
            XCTAssertTrue(oracle.messagesSnapshot(for: backgroundSession.id).isEmpty)
            XCTAssertNil(oracle.sessionIDByMessageId[response.id])
        }
    }

    func testRetainedCurrentCatalogReloadDoesNotSkipNextSwitchAutosave() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            var session = ChatSession(
                workspaceID: workspace.id,
                composeTabID: tab.id,
                name: "Unsaved current",
                messages: [StoredMessage(isUser: true, rawText: "Original", sequenceIndex: 0)]
            )
            session.fileURL = try await oracle.chatData.saveChatSession(session, for: workspace)
            try await oracle.loadChatSession(from: XCTUnwrap(session.fileURL))
            composition.workspaceManager.setActiveChatSessionID(session.id, forTabID: tab.id)
            await oracle.loadSessionsFromWorkspace()
            XCTAssertEqual(oracle.currentSessionID, session.id)
            let messageID = try XCTUnwrap(oracle.messagesSnapshot(for: session.id).first?.id)
            oracle.updateMessage(withId: messageID) { $0.updateContent("Unsaved edit") }
            XCTAssertEqual(oracle.messagesSnapshot(for: session.id).map(\.content), ["Unsaved edit"])
            let beforeSwitch = try await oracle.chatData.loadChatSession(from: XCTUnwrap(session.fileURL))
            XCTAssertEqual(beforeSwitch.messages.map(\.rawText), ["Original"])
            let other = ChatSession(workspaceID: workspace.id, composeTabID: tab.id, name: "Other")
            oracle.sessions.append(other)
            await oracle.switchToSession(other.id)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let persisted = try await oracle.chatData.loadChatSession(from: XCTUnwrap(session.fileURL))
            XCTAssertEqual(persisted.messages.filter(\.isUser).map(\.rawText), ["Unsaved edit"])
        }
    }

    func testRefusedEditLeavesRepliesIntact() async throws {
        try await withEditableChat { oracle, chat, url in
            let scope = OracleHistoryAdmission.Scope.session(chat.workspaceID, chat.id)
            XCTAssertTrue(OracleHistoryAdmission.shared.close(scope))
            defer { OracleHistoryAdmission.shared.reopen(scope) }
            await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Edited", in: chat.id)
            try await self.assertOriginalChat(oracle, chat, url)
        }
    }

    func testCancelledEditLeavesRepliesIntact() async throws {
        try await withEditableChat { oracle, chat, url in
            await Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Edited", in: chat.id)
            }.value
            try await self.assertOriginalChat(oracle, chat, url)
        }
    }

    func testFailedEditSaveLeavesRepliesIntact() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var replaced = false
            oracle.beforeEditPublicationForTesting = {
                // A competing atomic write changes the file identity after staging.
                do {
                    _ = try await oracle.chatData.saveChatSession(chat, for: workspace)
                    replaced = true
                } catch { XCTFail("\(error)") }
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Edited", in: chat.id)
            XCTAssertFalse(accepted)
            XCTAssertTrue(replaced)
            try await self.assertOriginalChat(oracle, chat, url)
        }
    }

    func testCancellationDuringStagedEditKeepsOriginalFile() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let ids = oracle.sessions.map(\.id)
            let files = try await oracle.chatData.chatSessionFiles(for: workspace)
            for index in [0, 2] {
                let staged = self.expectation(description: "Edit staged for publication")
                let fence = TestReleaseFence(name: "Hold edit before rename")
                oracle.beforeEditPublicationForTesting = {
                    staged.fulfill()
                    await fence.enterAndWait()
                }
                let editor = oracle.editor(for: chat.messages[index].id, in: chat.id)
                editor.begin(chat.messages[index].rawText)
                editor.text = "Draft"
                editor.submit(oracle, messageID: chat.messages[index].id, sessionID: chat.id, policy: .standard)
                let task = try XCTUnwrap(editor.submission)
                await self.fulfillment(of: [staged], timeout: 5)
                XCTAssertEqual(oracle.sessions.map(\.id), ids)
                var deferredSave: Bool?
                oracle.autosaveChatHistory(for: chat.id, force: true) { deferredSave = $0 }
                XCTAssertNil(deferredSave)
                editor.begin("Pencil pressed again")
                editor.cancel()
                fence.release()
                await task.value
                XCTAssertTrue(task.isCancelled)
                XCTAssertEqual(deferredSave, true)
                XCTAssertNil(oracle.deferredEditSaves[chat.id])
                XCTAssertFalse(oracle.isSessionPinnedForTesting(chat.id))
                XCTAssertTrue(editor.isEditing)
                XCTAssertEqual(editor.text, "Draft")
                XCTAssertEqual(oracle.sessions.map(\.id), ids)
                XCTAssertEqual(oracle.currentSessionID, chat.id)
                let remaining = try await oracle.chatData.chatSessionFiles(for: workspace)
                XCTAssertEqual(Set(remaining), Set(files))
                try await self.assertOriginalChat(oracle, chat, url)
            }
        }
    }

    func testEditRevokedInsideFileQueueNeverReplacesOriginal() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let scope = OracleHistoryAdmission.Scope.session(workspace.id, chat.id)
            let destination = WorkspaceModel(name: "Destination", repoPaths: [])
            oracle.workspaceManager.workspaces.append(destination)
            enum Revocation { case history, cancellation, workspace }
            for reason in [Revocation.history, .cancellation, .workspace] {
                let reached = self.expectation(description: "Validated file identity for \(reason)")
                let release = DispatchSemaphore(value: 0)
                await oracle.chatData.setBeforeEditRenameForTesting {
                    XCTAssertFalse(Thread.isMainThread)
                    reached.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                }
                let submit = Task { await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Rejected", in: chat.id) }
                await self.fulfillment(of: [reached], timeout: 5)
                switch reason {
                case .history: XCTAssertTrue(OracleHistoryAdmission.shared.close(scope))
                case .cancellation: submit.cancel()
                case .workspace: oracle.workspaceManager.activeWorkspace = destination
                }
                release.signal()
                let accepted = await submit.value
                await oracle.chatData.setBeforeEditRenameForTesting(nil)
                if reason == .history { OracleHistoryAdmission.shared.reopen(scope) }
                if reason == .workspace { oracle.workspaceManager.activeWorkspace = workspace }
                XCTAssertFalse(accepted)
                let persisted = try await oracle.chatData.loadChatSession(from: url)
                XCTAssertEqual(persisted.messages, chat.messages)
                XCTAssertNil(oracle.activeQueryId(for: chat.id))
            }
        }
    }

    func testLosingEditThenRenamePreservesWinningTranscriptWithoutDeferredSave() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var winner = chat
            winner.messages = [StoredMessage(isUser: true, rawText: "Winner", sequenceIndex: 0)]
            oracle.beforeEditPublicationForTesting = {
                _ = try await oracle.chatData.saveChatSession(winner, for: workspace)
            }
            let editor = oracle.editor(for: chat.messages[0].id, in: chat.id)
            editor.begin("Original")
            editor.text = "Rejected"
            editor.submit(oracle, messageID: chat.messages[0].id, sessionID: chat.id, policy: .standard)
            await editor.submission?.value
            XCTAssertTrue(editor.isEditing)
            XCTAssertEqual(oracle.messages.map(\.content), ["Winner"])
            oracle.renameSession(id: chat.id, newName: "Renamed after conflict")
            await oracle.drainTrackedAutosaves(for: workspace.id)
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.currentSession?.name, "Renamed after conflict")
            XCTAssertEqual(oracle.messages.map(\.id), winner.messages.map(\.id))
            XCTAssertEqual(oracle.messages.map(\.content), ["Winner"])
            let drafts = oracle.unmatchedEditors(in: chat.id, rows: oracle.messages)
            XCTAssertEqual(drafts.map(\.text), ["Rejected"])
            drafts.first?.cancel()
            XCTAssertTrue(oracle.unmatchedEditors(in: chat.id, rows: oracle.messages).isEmpty)
        }
    }

    func testSourceReservationExcludesSecondForkAndDeleteUntilReleased() async throws {
        try await withEditableChat { oracle, chat, url in
            let ids = oracle.sessions.map(\.id)
            var attempts = 0
            oracle.beforeEditPublicationForTesting = {
                attempts += 1
                guard attempts == 1 else { throw CancellationError() }
                let overlap = await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "Second", in: chat.id)
                XCTAssertFalse(overlap)
                await oracle.removeMessage(chat.messages[1].id, from: chat.id)
                XCTAssertEqual(oracle.messages.map(\.id), chat.messages.map(\.id))
                throw CancellationError()
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "First", in: chat.id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(oracle.sessions.map(\.id), ids)
            try await self.assertOriginalChat(oracle, chat, url)
            await oracle.removeMessage(chat.messages[1].id, from: chat.id)
            try await oracle.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            let disk = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(disk.messages.map(\.rawText), ["Original", "Follow-up", "Last answer"])
        }
    }

    func testTrailingEditProtectsPreparedHistoryUntilDispatch() async throws {
        try await withEditableChat { oracle, chat, url in
            await oracle.removeMessage(chat.messages[3].id, from: chat.id)
            try await oracle.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            let staged = self.expectation(description: "Trailing edit ready to rename")
            let release = DispatchSemaphore(value: 0)
            await oracle.chatData.setBeforeEditRenameForTesting {
                staged.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
            oracle.setOraclePostPackagingTransportOverrideForTesting { message, _ in
                XCTAssertTrue(message.conversationMessages.contains { $0.content.contains("First answer") })
                return (UUID(), AsyncThrowingStream { response in
                    response.yield(.init(text: "Reply", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                    response.finish()
                })
            }
            let submit = Task { await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "Replacement", in: chat.id) }
            await self.fulfillment(of: [staged], timeout: 5)
            await oracle.removeMessage(chat.messages[1].id, from: chat.id)
            XCTAssertEqual(oracle.messages.map(\.content), ["Original", "First answer", "Follow-up"])
            release.signal()
            let accepted = await submit.value
            await oracle.chatData.setBeforeEditRenameForTesting(nil)
            XCTAssertTrue(accepted)
            if let query = oracle.activeQueryId(for: chat.id) { try await oracle.waitForOracleTurnFinalization(query) }
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.map(\.content), ["Original", "First answer", "Replacement", "Reply"])
        }
    }

    func testDeferredAutosaveCannotOverwriteCompetingTranscript() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var winner = chat
            winner.messages = [StoredMessage(isUser: true, rawText: "Competing writer", sequenceIndex: 0)]
            var replay: Bool?
            oracle.beforeEditPublicationForTesting = {
                oracle.autosaveChatHistory(for: chat.id, force: true) { replay = $0 }
                _ = try await oracle.chatData.saveChatSession(winner, for: workspace)
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Rejected", in: chat.id)
            XCTAssertFalse(accepted)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(replay, false)
            let disk = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(disk.messages.map(\.rawText), ["Competing writer"])
            XCTAssertEqual(oracle.messages.map(\.content), ["Competing writer"])
        }
    }

    func testNoncurrentRenameSurvivesRejectedEdit() async throws {
        try await withEditableChat { oracle, chat, url in
            let other = ChatSession(workspaceID: chat.workspaceID, composeTabID: chat.composeTabID)
            oracle.sessions.append(other)
            let outgoingPrompt = UUID()
            let rowID = chat.messages[0].id
            oracle.beforeEditPublicationForTesting = {
                oracle.promptViewModel.selectedPromptIDsForChat = [outgoingPrompt]
                await oracle.switchToSession(other.id)
                oracle.promptViewModel.selectedPromptIDsForChat = [UUID()]
                oracle.renameSession(id: chat.id, newName: "Renamed in background")
            }
            let editor = oracle.editor(for: rowID, in: chat.id)
            editor.begin("Original")
            editor.text = "Rejected"
            editor.submit(oracle, messageID: rowID, sessionID: chat.id, policy: .standard)
            await editor.submission?.value
            XCTAssertTrue(editor.isEditing)
            XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id))
            XCTAssertNil(oracle.deferredEditSaves[chat.id])
            XCTAssertFalse(oracle.isSessionPinnedForTesting(chat.id))
            let disk = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(disk.name, "Renamed in background")
            XCTAssertEqual(disk.selectedPromptIDs, [outgoingPrompt])
            XCTAssertEqual(disk.messages.map(\.id), chat.messages.map(\.id))
            XCTAssertEqual(oracle.currentSessionID, other.id)
            XCTAssertFalse(oracle.editor(for: rowID, in: other.id).isEditing)
            await oracle.switchToSession(chat.id)
            let recovered = oracle.editor(for: rowID, in: chat.id)
            XCTAssertTrue(recovered.isEditing)
            XCTAssertEqual(recovered.text, "Rejected")
            recovered.cancel()
            XCTAssertFalse(oracle.editor(for: rowID, in: chat.id).isEditing)
        }
    }

    func testWorkspaceSwitchAfterEditCommitDoesNotDispatch() async throws {
        try await withEditableChat { oracle, chat, url in
            let source = oracle.workspaceManager.activeWorkspace
            let destination = WorkspaceModel(name: "Destination", repoPaths: [])
            oracle.workspaceManager.workspaces.append(destination)
            defer { oracle.workspaceManager.activeWorkspace = source }
            oracle.afterEditCommitForTesting = { oracle.workspaceManager.activeWorkspace = destination }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Committed", in: chat.id)
            XCTAssertTrue(accepted)
            XCTAssertEqual(oracle.workspaceManager.activeWorkspaceID, destination.id)
            XCTAssertNil(oracle.activeQueryId(for: chat.id))
            XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id))
            let disk = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(disk.messages.map(\.rawText), ["Committed"])
        }
    }

    func testMiddleEditRefusesUnavailableSavedModelBeforeFork() async throws {
        try await withEditableChat { oracle, chat, url in
            let index = try XCTUnwrap(oracle.sessions.firstIndex { $0.id == chat.id })
            let ids = oracle.sessions.map(\.id)
            oracle.sessions[index].preferredAIModel = AIModel.claude4Sonnet.rawValue
            XCTAssertFalse(oracle.promptViewModel.isModelAvailable(.claude4Sonnet))
            XCTAssertTrue(oracle.promptViewModel.isModelAvailable(oracle.promptViewModel.preferredAIModel))
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "Edited", in: chat.id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(oracle.sessions.map(\.id), ids)
            XCTAssertEqual(oracle.currentSessionID, chat.id)
            try await self.assertOriginalChat(oracle, chat, url)
        }
    }

    func testRenameDuringEditPreservesNameAndOriginalTranscript() async throws {
        try await withEditableChat { oracle, chat, url in
            oracle.beforeEditPublicationForTesting = { oracle.renameSession(id: chat.id, newName: "Renamed") }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Edited", in: chat.id)
            XCTAssertFalse(accepted)
            try await oracle.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            try await self.assertOriginalChat(oracle, chat, url)
            let persisted = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(persisted.name, "Renamed")
            XCTAssertEqual(oracle.currentSession?.name, "Renamed")
        }
    }

    func testWorkspaceSwitchAtPublicationRejectsEditBeforeTransport() async throws {
        try await withEditableChat { oracle, chat, url in
            let original = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var destination = WorkspaceModel(name: "Other", repoPaths: [])
            var otherTab = ComposeTabState(id: UUID())
            otherTab.selection = StoredSelection(selectedPaths: ["/other/Destination.swift"])
            destination.composeTabs = [otherTab]
            destination.activeComposeTabID = otherTab.id
            oracle.workspaceManager.workspaces.append(destination)
            let sourcePrompt = UUID()
            let destinationPrompt = UUID()
            try oracle.promptViewModel.updateComposeTabSelectionPresentation(StoredSelection(selectedPaths: [url.path]), forTabID: XCTUnwrap(chat.composeTabID))
            oracle.promptViewModel.selectedPromptIDsForChat = [sourcePrompt]
            oracle.beforeEditPublicationForTesting = {
                oracle.workspaceManager.activeWorkspace = destination
                oracle.promptViewModel.loadComposeTabsFromWorkspace(destination)
                oracle.promptViewModel.selectedPromptIDsForChat = [destinationPrompt]
            }
            defer { oracle.workspaceManager.activeWorkspace = original }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Edited", in: chat.id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(oracle.promptViewModel.selectedPromptIDsForChat, [destinationPrompt])
            let persisted = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(persisted.messages.map(\.id), chat.messages.map(\.id))
            XCTAssertFalse(persisted.selectedPromptIDs.contains(destinationPrompt))
            XCTAssertFalse(persisted.selectedFilePaths.contains("/other/Destination.swift"))
        }
    }

    func testPinnedEditCannotTargetFocusedChatWithSharedMessageIDs() async throws {
        try await withEditableChat { oracle, chat, url in
            oracle.pinSession(chat.id)
            defer { oracle.unpinSession(chat.id) }
            let other = ChatSession(workspaceID: chat.workspaceID, composeTabID: chat.composeTabID, messages: chat.messages)
            oracle.sessions.append(other)
            await oracle.switchToSession(other.id)
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "Edited", in: chat.id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(oracle.currentSessionID, other.id)
            XCTAssertEqual(oracle.messages.map(\.content), chat.messages.map(\.rawText))
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).map(\.id), chat.messages.map(\.id))
            let persisted = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(persisted.messages.map(\.id), chat.messages.map(\.id))
        }
    }

    func testDeletingUnsavedChatRejectsDeferredAndPreviouslyAdmittedSaves() async throws {
        try await withEditableChat { oracle, chat, _ in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let unsaved = ChatSession(
                workspaceID: workspace.id, composeTabID: chat.composeTabID, messages: chat.messages,
                preferredAIModel: chat.preferredAIModel, selectedChatPresetID: chat.selectedChatPresetID
            )
            oracle.sessions.append(unsaved)
            await oracle.switchToSession(unsaved.id)
            let ticket = try OracleHistoryAdmission.shared.captureWrite(workspaceID: workspace.id, sessionID: unsaved.id)
            let ordinary = try OracleHistoryAdmission.shared.captureWrite(workspaceID: workspace.id, sessionID: unsaved.id)
            let deletion = TestReleaseFence(name: "Deletion found no chat file")
            oracle.workspaceChatSessionDeletionBeforeCommitForTesting = { id in
                if id == unsaved.id { await deletion.enterAndWait() }
            }
            var replay: Bool?
            var removing: Task<Void, Never>?
            oracle.beforeEditPublicationForTesting = {
                oracle.autosaveChatHistory(for: unsaved.id, force: true) { replay = $0 }
                removing = Task { await oracle.deleteSession(unsaved) }
                await deletion.waitUntilEntered()
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Rejected", in: unsaved.id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(replay, false)
            XCTAssertNotNil(removing)
            XCTAssertThrowsError(try OracleHistoryAdmission.shared.captureWrite(workspaceID: workspace.id, sessionID: unsaved.id))
            deletion.release()
            await removing?.value
            oracle.workspaceChatSessionDeletionBeforeCommitForTesting = nil
            XCTAssertFalse(oracle.sessions.contains { $0.id == unsaved.id })
            let afterRemoval = try await oracle.chatData.oracleSession(id: unsaved.id, workspace: workspace)
            XCTAssertNil(afterRemoval)
            do {
                _ = try await oracle.chatData.saveChatSession(unsaved, for: workspace, writeTicket: ordinary)
                XCTFail("An ordinary save recreated the deleted chat")
            } catch is CancellationError {}
            do {
                _ = try await oracle.chatData.saveOracleSession(unsaved, for: workspace, writeTicket: ticket, requireCurrent: {})
                XCTFail("An invalidated write survived deletion and reopen")
            } catch is CancellationError {}
            let disk = try await oracle.chatData.oracleSession(id: unsaved.id, workspace: workspace)
            XCTAssertNil(disk)
        }
    }

    func testFailedEditDoesNotReplaceUnsavedReplyWithOlderDiskRows() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let reply = AIChatMessage(content: "Unsaved reply", isUser: false, isFinalized: true, sequenceIndex: 4)
            oracle.withSessionMessages(chat.id) { $0.append(reply) }
            let scope = OracleHistoryAdmission.Scope.session(workspace.id, chat.id)
            XCTAssertTrue(OracleHistoryAdmission.shared.close(scope))
            var saved: Bool?
            oracle.autosaveChatHistory(for: chat.id, force: true) { saved = $0 }
            oracle.renameSession(id: chat.id, newName: "Local name")
            OracleHistoryAdmission.shared.reopen(scope)
            XCTAssertEqual(saved, false)
            oracle.beforeEditPublicationForTesting = { throw CocoaError(.fileWriteOutOfSpace) }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Rejected", in: chat.id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(oracle.currentSession?.name, "Local name")
            XCTAssertEqual(oracle.messages.last?.id, reply.id)
            let prior = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(prior.messages, chat.messages)
            oracle.autosaveChatHistory(for: chat.id, force: true)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.currentSession?.name, "Local name")
            XCTAssertEqual(oracle.messages.map(\.content), chat.messages.map(\.rawText) + [reply.content])
        }
    }

    func testQueuedOrdinarySaveCannotUndoAcceptedEdit() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let base = try XCTUnwrap(oracle.currentSession)
            let held = TestReleaseFence(name: "Old snapshot waiting to write")
            let queued = Task { @MainActor in
                await held.enterAndWait()
                return try await oracle.autosaveSession(base)
            }
            defer { held.release() }
            await held.waitUntilEntered()
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                (UUID(), AsyncThrowingStream { stream in
                    stream.yield(.init(text: "New reply", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                    stream.finish()
                })
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Accepted", in: chat.id)
            XCTAssertTrue(accepted)
            if let query = oracle.activeQueryId(for: chat.id) { try await oracle.waitForOracleTurnFinalization(query) }
            await oracle.drainTrackedAutosaves(for: workspace.id)
            held.release()
            do {
                _ = try await queued.value
                XCTFail("The old snapshot overwrote a committed replacement")
            } catch ChatDataError.transcriptChanged {}
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.map(\.content), ["Accepted", "New reply"])
            let question = try XCTUnwrap(oracle.messages.first)
            await oracle.removeMessage(question.id, from: chat.id)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let deleted = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(deleted.messages.map(\.rawText), ["New reply"])
        }
    }

    func testStalePrefixCannotDropLaterQuestionAndRecoversLocalInput() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var winner = chat
            winner.messages.append(StoredMessage(isUser: true, rawText: "Newer question", sequenceIndex: 4))
            _ = try await oracle.chatData.saveChatSession(winner, for: workspace)
            let local = AIChatMessage(content: "Local input", isUser: true, sequenceIndex: 4)
            oracle.withSessionMessages(chat.id) { $0.append(local) }
            oracle.autosaveChatHistory(for: chat.id, force: true)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(oracle.messages.map(\.id), winner.messages.map(\.id))
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.last?.content, "Newer question")
            let drafts = oracle.unmatchedEditors(in: chat.id, rows: oracle.messages)
            XCTAssertEqual(drafts.map(\.text), ["Local input"])
        }
    }

    /// The Oracle button asks for a count for every chat it lists. The chat list of a long-lived
    /// workspace holds hundreds of chats, so the count must come from the chat the caller holds.
    func testLiveMessageCountUsesTheCallersChatWithoutSearchingTheChatList() async throws {
        try await withEditableChat { oracle, _, _ in
            let unlisted = ChatSession(messages: [
                StoredMessage(isUser: true, rawText: "Question", sequenceIndex: 0),
                StoredMessage(isUser: false, rawText: "Answer", sequenceIndex: 1)
            ])
            XCTAssertFalse(oracle.sessions.contains { $0.id == unlisted.id })
            XCTAssertEqual(oracle.liveMessageCount(for: unlisted), 2)
        }
    }

    func testLiveMessageCountFollowsLoadingNewMessagesAndUnloading() async throws {
        try await withEditableChat { oracle, chat, url in
            @MainActor func count() throws -> Int? {
                try oracle.liveMessageCount(for: XCTUnwrap(oracle.sessions.first { $0.id == chat.id }))
            }
            XCTAssertNotNil(oracle.messageStore[chat.id])
            XCTAssertEqual(try count(), 4)

            oracle.withSessionMessages(chat.id) {
                $0.append(AIChatMessage(content: "Unsaved question", isUser: true, sequenceIndex: 4))
            }
            XCTAssertEqual(try count(), 5, "A new message counts before it is saved")

            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            oracle.autosaveChatHistory(for: chat.id, force: true)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            await oracle.startNewChatSession(reuseBlankSession: false)
            await oracle.startNewChatSession(reuseBlankSession: false)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertNil(oracle.messageStore[chat.id])
            XCTAssertEqual(try count(), 5, "An unloaded chat keeps its count")

            await oracle.loadChatSession(from: url)
            XCTAssertEqual(try count(), 5)
        }
    }

    func testStaleSaveRecoversInputAfterTwoChatSwitchesWithoutOverwritingNewDraft() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var winner = chat
            winner.messages.append(StoredMessage(isUser: true, rawText: "Winner", sequenceIndex: 4))
            _ = try await oracle.chatData.saveChatSession(winner, for: workspace)
            let input = AIChatMessage(content: "Unsent", isUser: true, sequenceIndex: 4)
            let newer = AIChatMessage(content: "First draft", isUser: true, sequenceIndex: 5)
            oracle.withSessionMessages(chat.id) { $0 += [input, newer] }
            await oracle.startNewChatSession(reuseBlankSession: false)
            await oracle.startNewChatSession(reuseBlankSession: false)
            XCTAssertNil(oracle.messageStore[chat.id])
            oracle.editor(for: newer.id, in: chat.id).begin("Fresh draft")
            await oracle.drainTrackedAutosaves(for: workspace.id)
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.last?.content, "Winner")
            XCTAssertEqual(oracle.unmatchedEditors(in: chat.id, rows: oracle.messages).map(\.text).sorted(), ["Fresh draft", "Unsent"])
        }
    }

    func testDeleteQueuedBehindFirstSaveUsesCommittedTranscript() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let question = AIChatMessage(content: "Question", isUser: true, sequenceIndex: 4)
            let answer = AIChatMessage(content: "Answer", isUser: false, isFinalized: true, sequenceIndex: 5)
            oracle.withSessionMessages(chat.id) { $0 += [question, answer] }
            let written = TestReleaseFence(name: "Saved before catalog refresh")
            await oracle.chatData.setAfterChatWriteForTesting { await written.enterAndWait() }
            defer { written.release() }
            oracle.autosaveChatHistory(for: chat.id, force: true)
            await written.waitUntilEntered()
            await oracle.chatData.setAfterChatWriteForTesting(nil)
            XCTAssertEqual(oracle.currentSession?.messages, chat.messages)
            await oracle.removeMessage(question.id, from: chat.id)
            written.release()
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let expected = chat.messages.map(\.id) + [answer.id]
            XCTAssertEqual(oracle.messages.map(\.id), expected)
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.map(\.id), expected)
        }
    }

    func testSuccessorSavesQuestionBeforeOriginalFinishesAnswer() async throws {
        try await withPendingAnswerHandoff { closing, successor, chat, url, query, response in
            let question = try await ChatDataService().loadChatSession(from: url)
            await successor.startNewChatSession(reuseBlankSession: false)
            try await successor.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            let resaved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(resaved.messages, question.messages)
            XCTAssertNotEqual(resaved.savedAt, question.savedAt)
            response.yield(.init(text: "Answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Edited", "Answer"])
            XCTAssertEqual(saved.messages.first, question.messages.first)
        }
    }

    func testTimestampOnlyRewriteAllowsSaveButNewReplyMetadataWins() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let writer = ChatDataService()
            var disk = try await writer.loadChatSession(from: url)
            let last = try XCTUnwrap(disk.messages.last)
            func reply(model: String?) -> StoredMessage {
                StoredMessage(
                    id: last.id, isUser: false, rawText: last.rawText, timestamp: Date(timeIntervalSince1970: 42),
                    sequenceIndex: last.sequenceIndex, modelName: model
                )
            }
            disk.messages[disk.messages.count - 1] = reply(model: nil)
            _ = try await writer.saveChatSession(disk, for: workspace)
            var result: Bool?
            oracle.autosaveChatHistory(for: chat.id, force: true) { result = $0 }
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(result, true)
            disk.messages[disk.messages.count - 1] = reply(model: "Recorded model")
            _ = try await writer.saveChatSession(disk, for: workspace)
            oracle.autosaveChatHistory(for: chat.id, force: true) { result = $0 }
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(result, false)
            XCTAssertEqual(oracle.messages.last?.modelName, "Recorded model")
            let reopened = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(reopened.messages.last?.modelName, "Recorded model")
        }
    }

    func testAssignmentFirstWriteCarriesBaseToQueuedInput() async throws {
        try await withEditableChat { oracle, chat, _ in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let tabID = try XCTUnwrap(chat.composeTabID)
            let started = await oracle.startNewChatSession(reuseBlankSession: false)
            let id = try XCTUnwrap(started)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let written = TestReleaseFence(name: "Assigned file before catalog refresh")
            await oracle.chatData.setAfterChatWriteForTesting { await written.enterAndWait() }
            defer { written.release() }
            await oracle.assignSession(id, toTabID: UUID(), setActiveForTab: false)
            let entered = await written.waitUntilEntered()
            await oracle.chatData.setAfterChatWriteForTesting(nil)
            XCTAssertTrue(entered)
            XCTAssertNil(oracle.currentSession?.fileURL)
            let input = AIChatMessage(content: "Queued input", isUser: true)
            oracle.withSessionMessages(id) { $0.append(input) }
            var success: Bool?
            oracle.autosaveChatHistory(for: id, force: true) { success = $0 }
            // The next assignment must retain the input even though its captured catalog is still empty.
            await oracle.assignSession(id, toTabID: tabID, setActiveForTab: false)
            written.release()
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(success, true)
            XCTAssertEqual(oracle.currentSession?.composeTabID, tabID)
            let reopened = try await ChatDataService().oracleSession(id: id, workspace: workspace)
            XCTAssertEqual(reopened?.composeTabID, tabID)
            XCTAssertEqual(reopened?.messages.map(\.id), [input.id])
            XCTAssertEqual(reopened?.messages.map(\.rawText), [input.content])
        }
    }

    func testSuccessorWithOnlyQuestionCannotOverwriteFinalAnswer() async throws {
        try await withPendingAnswerHandoff { closing, successor, chat, url, query, response in
            response.yield(.init(text: "Answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Edited", "Answer"])
            await successor.startNewChatSession(reuseBlankSession: false)
            try await successor.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            await successor.loadChatSession(from: url)
            XCTAssertEqual(successor.messages.map(\.content), ["Edited", "Answer"])
        }
    }

    func testSuccessorDeletionSurvivesLateAnswerAndReleasesTurn() async throws {
        try await withPendingAnswerHandoff { closing, successor, chat, url, query, response in
            let workspace = try XCTUnwrap(successor.workspaceManager.activeWorkspace)
            let initial = try await ChatDataService().oracleSession(id: chat.id, workspace: workspace)
            XCTAssertEqual(initial?.messages.map(\.rawText), ["Edited"])
            try await successor.deleteSession(XCTUnwrap(successor.currentSession))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(successor.sessions.contains { $0.id == chat.id })
            XCTAssertEqual(OracleHistoryAdmission.shared.activeTurn(for: chat.id)?.queryID, query)
            XCTAssertThrowsError(try OracleHistoryAdmission.shared.captureWrite(workspaceID: workspace.id, sessionID: chat.id)) { error in
                XCTAssertTrue(error is CancellationError)
            }
            response.yield(.init(text: "Late", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id))
            XCTAssertNil(closing.physicalOracleWork[query])
            XCTAssertNil(closing.activeQueryId(for: chat.id))
            XCTAssertNil(closing.streamIDsByQueryId[query])
            XCTAssertTrue(closing.messages.contains { $0.id == query && $0.isFinalized && $0.content == "Late" })
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            var saved: Bool?
            closing.autosaveChatHistory(for: chat.id, force: true) { saved = $0 }
            await closing.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(saved, false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            let deleted = try await ChatDataService().oracleSession(id: chat.id, workspace: workspace)
            XCTAssertNil(deleted)
        }
    }

    func testForeignDeleteWaitsForTrailingAnswerAndSucceedsAfterReload() async throws {
        try await withPendingAnswerHandoff(trailing: true) { closing, successor, chat, url, query, response in
            let workspaceID = try XCTUnwrap(chat.workspaceID)
            let earlier = chat.messages[1].id
            await successor.removeMessage(earlier, from: chat.id)
            await successor.drainTrackedAutosaves(for: workspaceID)
            XCTAssertEqual(successor.sessionOperationErrorID, chat.id)
            XCTAssertTrue(successor.sessionOperationError?.contains("Another window") == true)
            XCTAssertEqual(successor.messages.map(\.content), ["Original", "First answer", "Edited"])
            let pending = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(pending.messages.map(\.rawText), ["Original", "First answer", "Edited"])
            response.yield(.init(text: "Answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let answered = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(answered.messages.map(\.rawText), ["Original", "First answer", "Edited", "Answer"])
            await successor.loadChatSession(from: url)
            await successor.removeMessage(earlier, from: chat.id)
            await successor.drainTrackedAutosaves(for: workspaceID)
            XCTAssertNil(successor.sessionOperationError)
            let deleted = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(deleted.messages.map(\.rawText), ["Original", "Edited", "Answer"])
        }
    }

    func testPhysicalOwnerCanDeleteEarlierRowDuringTrailingAnswer() async throws {
        try await withPendingAnswerHandoff(trailing: true) { closing, _, chat, url, query, response in
            await closing.removeMessage(chat.messages[1].id, from: chat.id)
            XCTAssertFalse(closing.messages.contains { $0.id == chat.messages[1].id })
            response.yield(.init(text: "Answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Original", "Edited", "Answer"])
        }
    }

    func testPhysicalOwnerCanCancelByDeletingItsPendingAnswer() async throws {
        try await withPendingAnswerHandoff(trailing: true) { closing, _, chat, url, query, _ in
            await closing.removeMessage(query, from: chat.id)
            try await closing.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id))
            XCTAssertFalse(closing.messages.contains { $0.id == query })
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Original", "First answer", "Edited"])
        }
    }

    func testLateAnswerPreservesSuccessorControlsAndTab() async throws {
        let secondTab = ComposeTabState(id: UUID())
        try await withPendingAnswerHandoff(trailing: true, secondTab: secondTab) { closing, successor, chat, url, query, response in
            let workspaceID = try XCTUnwrap(chat.workspaceID)
            let promptID = UUID()
            successor.promptViewModel.selectedPromptIDsForChat = [promptID]
            successor.renameSession(id: chat.id, newName: "Successor")
            await successor.assignSession(chat.id, toTabID: secondTab.id, setActiveForTab: false)
            await successor.drainTrackedAutosaves(for: workspaceID)
            let assigned = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(assigned.selectedPromptIDs, [promptID])
            XCTAssertEqual(assigned.composeTabID, secondTab.id)
            response.yield(.init(text: "Late answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Original", "First answer", "Edited", "Late answer"])
            XCTAssertEqual(saved.name, "Successor")
            XCTAssertEqual(saved.selectedPromptIDs, [promptID])
            XCTAssertEqual(saved.composeTabID, secondTab.id)
            XCTAssertEqual(closing.currentSession, saved)
        }
    }

    func testLateAnswerFollowsTabCreatedOnlyInSuccessor() async throws {
        try await withPendingAnswerHandoff { closing, successor, chat, url, query, response in
            let workspaceID = try XCTUnwrap(chat.workspaceID)
            let created = await successor.promptViewModel.createBackgroundComposeTab(strategy: .blank, name: "New destination", schedulesWorkspaceSave: false)
            let tab = try XCTUnwrap(created)
            XCTAssertNil(closing.workspaceManager.composeTab(with: tab.id))
            await successor.assignSession(chat.id, toTabID: tab.id, setActiveForTab: false)
            await successor.drainTrackedAutosaves(for: workspaceID)
            let assigned = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(assigned.composeTabID, tab.id)
            successor.workspaceManager.prepareForWindowClose()
            XCTAssertTrue(successor.workspaceManager.isPreparingForWindowClose)
            response.yield(.init(text: "Answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.composeTabID, tab.id)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Edited", "Answer"])
            XCTAssertEqual(closing.currentSession, saved)
        }
    }

    func testLateAnswerRejectsTabChangeWithoutCommittedAssignment() async throws {
        let second = ComposeTabState(id: UUID())
        try await withPendingAnswerHandoff(secondTab: second) { closing, _, _, url, query, response in
            let workspace = try XCTUnwrap(closing.workspaceManager.activeWorkspace)
            var reassigned = try await ChatDataService().loadChatSession(from: url)
            reassigned.composeTabID = second.id
            _ = try await ChatDataService().saveChatSession(reassigned, for: workspace)
            response.yield(.init(text: "Private answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.composeTabID, second.id)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Edited"])
            XCTAssertEqual(closing.messages.last?.content, "Private answer")
            XCTAssertNotNil(closing.sessionOperationError)
        }
    }

    func testQueuedLiveControlsCanReturnToTheirOriginalValues() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspaceID = try XCTUnwrap(chat.workspaceID)
            let prompt = oracle.promptViewModel
            let selection = UUID()
            let path = url.deletingLastPathComponent().appendingPathComponent("Selection.swift").path
            XCTAssertTrue(chat.selectedPromptIDs.isEmpty)
            XCTAssertTrue(chat.selectedFilePaths.isEmpty)
            prompt.fileManager.selectPath(path, kind: nil)
            prompt.selectedChatPresetID = ChatPreset.BuiltIn.chat.id
            prompt.restorePreferredModelForSession(AIModel.gpt54Mini.rawValue)
            prompt.selectedPromptIDsForChat = [selection]
            let written = TestReleaseFence(name: "Live controls written before catalog refresh")
            await oracle.chatData.setAfterChatWriteForTesting { await written.enterAndWait() }
            defer { written.release() }
            oracle.autosaveChatHistory(for: chat.id, force: true)
            let entered = await written.waitUntilEntered()
            await oracle.chatData.setAfterChatWriteForTesting(nil)
            XCTAssertTrue(entered)
            let first = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(first.selectedPromptIDs, [selection])
            XCTAssertEqual(first.selectedFilePaths, [(path as NSString).standardizingPath])
            XCTAssertEqual(first.preferredAIModel, AIModel.gpt54Mini.rawValue)
            XCTAssertEqual(first.selectedChatPresetID, ChatPreset.BuiltIn.chat.id)
            prompt.fileManager.deselectPath(path, kind: nil)
            prompt.selectedChatPresetID = chat.selectedChatPresetID
            prompt.restorePreferredModelForSession(chat.preferredAIModel)
            prompt.selectedPromptIDsForChat = []
            var saved: Bool?
            oracle.autosaveChatHistory(for: chat.id, force: true) { saved = $0 }
            written.release()
            await oracle.drainTrackedAutosaves(for: workspaceID)
            XCTAssertEqual(saved, true)
            let final = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(final.selectedPromptIDs, [])
            XCTAssertEqual(final.selectedFilePaths, [])
            XCTAssertEqual(final.preferredAIModel, chat.preferredAIModel)
            XCTAssertEqual(final.selectedChatPresetID, chat.selectedChatPresetID)
            XCTAssertEqual(oracle.currentSession, final)
            XCTAssertTrue(prompt.selectedPromptIDsForChat.isEmpty)
        }
    }

    func testExplicitRenameBackToOriginalWhileFirstSaveIsHeld() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspaceID = try XCTUnwrap(chat.workspaceID)
            let written = TestReleaseFence(name: "First rename before catalog refresh")
            await oracle.chatData.setAfterChatWriteForTesting { await written.enterAndWait() }
            defer { written.release() }
            oracle.renameSession(id: chat.id, newName: "Intermediate")
            let entered = await written.waitUntilEntered()
            await oracle.chatData.setAfterChatWriteForTesting(nil)
            XCTAssertTrue(entered)
            let first = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(first.name, "Intermediate")
            oracle.renameSession(id: chat.id, newName: chat.name)
            written.release()
            await oracle.drainTrackedAutosaves(for: workspaceID)
            let final = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(final.name, chat.name)
            XCTAssertEqual(oracle.currentSession, final)
        }
    }

    func testLocalRenameAfterOtherWriterResavesSameRows() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            let other = ChatDataService()
            let original = try await other.loadChatSession(from: url)
            _ = try await other.saveChatSession(original, for: workspace)
            let refreshed = try await ChatDataService().loadChatSession(from: url)
            XCTAssertNotEqual(refreshed.savedAt, original.savedAt)
            XCTAssertEqual(refreshed.messages, original.messages)
            oracle.renameSession(id: chat.id, newName: "My rename")
            let pending = try XCTUnwrap(oracle.currentSession)
            XCTAssertEqual(pending.originalControls?.name, original.name)
            let serializedControls = try await Task.detached {
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String: Any]
                return object?.keys.contains("originalControls")
            }.value
            XCTAssertEqual(serializedControls, false)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let renamed = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(renamed.name, "My rename")
            XCTAssertEqual(renamed.messages, original.messages)
            XCTAssertEqual(oracle.currentSession, renamed)
        }
    }

    func testQueuedSnapshotsPreserveMergedControlsAndApplyNewSelection() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var other = try await ChatDataService().loadChatSession(from: url)
            let prompt = UUID()
            let live = oracle.promptViewModel
            let originalSelection = live.fileManager.selectedFiles.map(\.fullPath)
            other.selectedPromptIDs = [prompt]
            other.selectedFilePaths = ["/Other/Selected.swift"]
            other.preferredAIModel = AIModel.gpt54Mini.rawValue
            other.selectedChatPresetID = ChatPreset.BuiltIn.chat.id
            other.name = "Other window"
            _ = try await ChatDataService().saveChatSession(other, for: workspace)
            let written = TestReleaseFence(name: "First merged write before catalog refresh")
            await oracle.chatData.setAfterChatWriteForTesting { await written.enterAndWait() }
            defer { written.release() }
            oracle.autosaveChatHistory(for: chat.id, force: true)
            let entered = await written.waitUntilEntered()
            await oracle.chatData.setAfterChatWriteForTesting(nil)
            XCTAssertTrue(entered)
            let first = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(first.selectedPromptIDs, [prompt])
            let input = AIChatMessage(content: "Queued", isUser: true, sequenceIndex: 4)
            oracle.withSessionMessages(chat.id) { $0.append(input) }
            oracle.autosaveChatHistory(for: chat.id, force: true)
            written.release()
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.selectedPromptIDs, [prompt])
            XCTAssertEqual(saved.selectedFilePaths, other.selectedFilePaths)
            XCTAssertEqual(saved.preferredAIModel, other.preferredAIModel)
            XCTAssertEqual(saved.selectedChatPresetID, other.selectedChatPresetID)
            XCTAssertEqual(saved.name, "Other window")
            XCTAssertEqual(saved.messages.last?.id, input.id)
            XCTAssertEqual(oracle.currentSession, saved)
            XCTAssertEqual(oracle.promptViewModel.selectedPromptIDsForChat, [prompt])
            var repeated: Bool?
            oracle.autosaveChatHistory(for: chat.id, force: true) { repeated = $0 }
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(repeated, true)
            let unchanged = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(unchanged.selectedPromptIDs, [prompt])
            XCTAssertEqual(unchanged.selectedFilePaths, other.selectedFilePaths)
            XCTAssertEqual(unchanged.preferredAIModel, other.preferredAIModel)
            XCTAssertEqual(unchanged.selectedChatPresetID, other.selectedChatPresetID)
            XCTAssertEqual(live.fileManager.selectedFiles.map(\.fullPath), originalSelection)
            let deliberate = UUID()
            let path = "/Local/Chosen.swift"
            live.fileManager.selectPath(path, kind: nil)
            live.selectedChatPresetID = ChatPreset.BuiltIn.plan.id
            live.restorePreferredModelForSession(AIModel.claude4Sonnet.rawValue)
            live.selectedPromptIDsForChat = [deliberate]
            oracle.autosaveChatHistory(for: chat.id, force: true)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let changed = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(changed.selectedPromptIDs, [deliberate])
            XCTAssertEqual(changed.selectedFilePaths, originalSelection + [path])
            XCTAssertEqual(changed.preferredAIModel, AIModel.claude4Sonnet.rawValue)
            XCTAssertEqual(changed.selectedChatPresetID, ChatPreset.BuiltIn.plan.id)
            XCTAssertEqual(changed.messages, saved.messages)
        }
    }

    func testMergedPromptsDoNotFollowFocusToAnotherTab() async throws {
        try await withEditableChat { oracle, chat, url in
            var workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var other = try await ChatDataService().loadChatSession(from: url)
            other.selectedPromptIDs = [UUID()]
            _ = try await ChatDataService().saveChatSession(other, for: workspace)
            let written = TestReleaseFence(name: "Switch tabs before merged prompt publication")
            await oracle.chatData.setAfterChatWriteForTesting { await written.enterAndWait() }
            defer { written.release() }
            let initial = oracle.promptViewModel.selectedPromptIDsForChat
            oracle.autosaveChatHistory(for: chat.id, force: true)
            let entered = await written.waitUntilEntered()
            await oracle.chatData.setAfterChatWriteForTesting(nil)
            XCTAssertTrue(entered)
            let tab = ComposeTabState(id: UUID())
            workspace.composeTabs.append(tab)
            workspace.activeComposeTabID = tab.id
            let index = try XCTUnwrap(oracle.workspaceManager.workspaces.firstIndex { $0.id == workspace.id })
            oracle.workspaceManager.workspaces[index] = workspace
            oracle.promptViewModel.loadComposeTabsFromWorkspace(workspace)
            oracle.promptViewModel.selectedPromptIDsForChat = initial
            XCTAssertEqual(oracle.promptViewModel.activeComposeTabID, tab.id)
            written.release()
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(oracle.promptViewModel.selectedPromptIDsForChat, initial)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.selectedPromptIDs, other.selectedPromptIDs)
        }
    }

    func testStubRenameOnlyUpdatesTheObservedOwnerEvenWithIdenticalSaveTime() async throws {
        for changedOwner in [false, true] {
            try await withEditableChat { oracle, chat, url in
                let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
                await oracle.startNewChatSession(reuseBlankSession: false)
                await oracle.drainTrackedAutosaves(for: workspace.id)
                let stub = try XCTUnwrap(oracle.sessions.first { $0.id == chat.id })
                XCTAssertTrue(stub.isListStub)
                var other = try await ChatDataService().loadChatSession(from: url)
                other.savedAt = stub.savedAt
                if changedOwner { other.agentModeSessionID = UUID() }
                other.selectedPromptIDs = [UUID()]
                other.messages.append(StoredMessage(isUser: false, rawText: "Later reply", sequenceIndex: 4))
                let competing = other
                try await Task.detached { try JSONEncoder().encode(competing).write(to: url, options: .atomic) }.value
                oracle.renameSession(id: chat.id, newName: "Local rename")
                await oracle.drainTrackedAutosaves(for: workspace.id)
                let saved = try await ChatDataService().loadChatSession(from: url)
                XCTAssertEqual(saved.agentModeSessionID, competing.agentModeSessionID)
                XCTAssertEqual(saved.messages, competing.messages)
                XCTAssertEqual(saved.selectedPromptIDs, competing.selectedPromptIDs)
                XCTAssertEqual(saved.name, changedOwner ? competing.name : "Local rename")
                XCTAssertEqual(oracle.sessionOperationError != nil, changedOwner)
            }
        }
    }

    func testLateAnswerCannotBePublishedToChangedAgentOwner() async throws {
        try await withPendingAnswerHandoff { closing, _, _, url, query, response in
            let workspace = try XCTUnwrap(closing.workspaceManager.activeWorkspace)
            var reassigned = try await ChatDataService().loadChatSession(from: url)
            reassigned.agentModeSessionID = UUID()
            _ = try await ChatDataService().saveChatSession(reassigned, for: workspace)
            response.yield(.init(text: "Private answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await closing.waitForOracleTurnFinalization(query)
            let saved = try await ChatDataService().loadChatSession(from: url)
            XCTAssertEqual(saved.agentModeSessionID, reassigned.agentModeSessionID)
            XCTAssertEqual(saved.messages.map(\.rawText), ["Edited"])
            XCTAssertNil(closing.currentSession?.agentModeSessionID)
            XCTAssertEqual(closing.messages.last?.content, "Private answer")
            XCTAssertNotNil(closing.sessionOperationError)
        }
    }

    private func withPendingAnswerHandoff(
        trailing: Bool = false, secondTab: ComposeTabState? = nil,
        _ body: (OracleViewModel, OracleViewModel, ChatSession, URL, UUID, AsyncThrowingStream<ChatStreamOutput, Error>.Continuation) async throws -> Void
    ) async throws {
        try await withEditableChat { closing, chat, url in
            if trailing {
                await closing.removeMessage(chat.messages[3].id, from: chat.id)
                try await closing.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            }
            if let secondTab {
                let index = try XCTUnwrap(closing.workspaceManager.workspaces.firstIndex { $0.id == chat.workspaceID })
                closing.workspaceManager.workspaces[index].composeTabs.append(secondTab)
            }
            let workspace = try XCTUnwrap(closing.workspaceManager.activeWorkspace)
            let next = WindowStateCompositionFactory.make(
                windowID: -9343, sharedMCPService: MCPService(), loadStoredAPISettingsDataOnInit: false,
                automaticProviderModelDiscoveryEnabled: false
            )
            let manager = next.workspaceManager
            let successor = next.oracleViewModel
            await manager.awaitInitialized()
            defer { manager.prepareForWindowClose() }
            successor.disableActiveComposeTabChangedListenerForTesting()
            manager.workspaces.append(workspace)
            closing.afterEditCommitForTesting = {
                closing.workspaceManager.prepareForWindowClose()
                guard let lease = manager.beginWindowActivation(workspace) else { return XCTFail("Window handoff refused") }
                defer { manager.workspaceActivityCoordinator.endActivation(lease) }
                manager.activeWorkspace = workspace
                next.promptManager.loadComposeTabsFromWorkspace(workspace)
                successor.prepareChatSessionCatalog(for: workspace)
                await successor.loadChatSession(from: url)
            }
            let (stream, response) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            defer { response.finish() }
            let streamID = UUID()
            closing.setOraclePostPackagingTransportOverrideForTesting { _, _ in (streamID, stream) }
            let accepted = await closing.editAndResendMessage(messageId: chat.messages[trailing ? 2 : 0].id, newContent: "Edited", in: chat.id)
            XCTAssertTrue(accepted)
            XCTAssertEqual(successor.messages.map(\.content), trailing ? ["Original", "First answer", "Edited"] : ["Edited"])
            let query = try XCTUnwrap(closing.activeQueryId(for: chat.id))
            // A query ID precedes the producer's admission check. Wait for actual consumption.
            let ready = self.expectation(description: "Edited turn received transport activity")
            closing.streamOutputObservedForTesting = { id, output in
                if id == query, output.isTransportActivity { ready.fulfill() }
            }
            response.yield(.init(text: "", reasoning: nil, tokens: .init(), isTransportActivity: true))
            await self.fulfillment(of: [ready], timeout: 10)
            closing.streamOutputObservedForTesting = nil
            XCTAssertEqual(closing.streamIDsByQueryId[query], streamID)
            try await body(closing, successor, chat, url, query, response)
        }
    }

    func testNewChatAfterWindowHandoffCannotRestorePreEditReplies() async throws {
        try await withEditableChat { closing, chat, url in
            let workspace = try XCTUnwrap(closing.workspaceManager.activeWorkspace)
            let next = WindowStateCompositionFactory.make(
                windowID: -9343, sharedMCPService: MCPService(), loadStoredAPISettingsDataOnInit: false,
                automaticProviderModelDiscoveryEnabled: false
            )
            let manager = next.workspaceManager
            let successor = next.oracleViewModel
            await manager.awaitInitialized()
            defer { manager.prepareForWindowClose() }
            successor.disableActiveComposeTabChangedListenerForTesting()
            manager.workspaces.append(workspace)
            XCTAssertTrue(manager.isWorkspaceOccupied(workspace))
            closing.beforeEditPublicationForTesting = {
                closing.workspaceManager.prepareForWindowClose()
                let lease = try XCTUnwrap(manager.beginWindowActivation(workspace))
                defer { manager.workspaceActivityCoordinator.endActivation(lease) }
                manager.activeWorkspace = workspace
                next.promptManager.loadComposeTabsFromWorkspace(workspace)
                successor.prepareChatSessionCatalog(for: workspace)
                await successor.loadChatSession(from: url)
                XCTAssertEqual(successor.messages.map(\.id), chat.messages.map(\.id))
                let draft = successor.editor(for: chat.messages[0].id, in: chat.id)
                draft.begin("Original")
                draft.text = "Keep my draft"
            }
            closing.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                (UUID(), AsyncThrowingStream { stream in
                    stream.yield(.init(text: "New reply", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                    stream.finish()
                })
            }
            let accepted = await closing.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Accepted", in: chat.id)
            XCTAssertTrue(accepted)
            if let query = closing.activeQueryId(for: chat.id) { try await closing.waitForOracleTurnFinalization(query) }
            await closing.drainTrackedAutosaves(for: workspace.id)
            let winner = try await closing.chatData.loadChatSession(from: url)
            XCTAssertEqual(winner.messages.map(\.rawText), ["Accepted", "New reply"])
            XCTAssertEqual(successor.messages.map(\.id), chat.messages.map(\.id))
            await successor.startNewChatSession(reuseBlankSession: false)
            await successor.drainTrackedAutosaves(for: workspace.id)
            XCTAssertNotEqual(successor.currentSessionID, chat.id)
            XCTAssertEqual(successor.messagesSnapshot(for: chat.id).map(\.id), winner.messages.map(\.id))
            await successor.loadChatSession(from: url)
            XCTAssertEqual(successor.messages.map(\.content), ["Accepted", "New reply"])
            XCTAssertEqual(successor.unmatchedEditors(in: chat.id, rows: successor.messages).map(\.text), ["Keep my draft"])
            successor.renameSession(id: chat.id, newName: "Current name")
            await successor.drainTrackedAutosaves(for: workspace.id)
            let renamed = try await successor.chatData.loadChatSession(from: url)
            XCTAssertEqual(renamed.name, "Current name")
            XCTAssertEqual(renamed.messages.map(\.id), winner.messages.map(\.id))
        }
    }

    func testForkOutgoingSelectionCannotOverwriteNewerSource() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var winner = chat
            winner.name = "Other window"
            winner.messages = [chat.messages[0], StoredMessage(isUser: false, rawText: "Newer original", sequenceIndex: 1)]
            oracle.beforeEditPublicationForTesting = {
                oracle.promptViewModel.selectedPromptIDsForChat = [UUID()]
                _ = try await oracle.chatData.saveChatSession(winner, for: workspace)
            }
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                (UUID(), AsyncThrowingStream { response in
                    response.yield(.init(text: "Fork reply", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                    response.finish()
                })
            }
            // The original is still actionable in another popover after the fork takes focus.
            oracle.pinSession(chat.id)
            let conflict = TestReleaseFence(name: "Outgoing source save lost the file revision")
            oracle.beforeDeferredEditReconciliationForTesting = { await conflict.enterAndWait() }
            var returned = false
            let submit = Task { @MainActor in
                defer { returned = true }
                return await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "Edited", in: chat.id)
            }
            await conflict.waitUntilEntered()
            XCTAssertFalse(returned)
            XCTAssertNotNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id)?.edit)
            XCTAssertNotEqual(oracle.currentSessionID, chat.id)
            await oracle.removeMessage(chat.messages[1].id, from: chat.id)
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).map(\.id), chat.messages.map(\.id))
            var competingSave: Bool?
            oracle.autosaveChatHistory(for: chat.id, force: true) { competingSave = $0 }
            oracle.renameSession(id: chat.id, newName: "Stale rename")
            let queued = oracle.scheduleTrackedAutosave(for: chat) { _ in
                XCTFail("Stale snapshot scheduled during reconciliation")
                return nil
            }
            XCTAssertFalse(queued)
            XCTAssertEqual(competingSave, false)
            XCTAssertEqual(oracle.sessions.first { $0.id == chat.id }?.name, chat.name)
            conflict.release()
            let accepted = await submit.value
            oracle.beforeDeferredEditReconciliationForTesting = nil
            XCTAssertTrue(accepted)
            XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id))
            XCTAssertNil(oracle.deferredEditSaves[chat.id])
            XCTAssertTrue(oracle.isSessionPinnedForTesting(chat.id))
            oracle.unpinSession(chat.id)
            XCTAssertFalse(oracle.isSessionPinnedForTesting(chat.id))
            let fork = try XCTUnwrap(oracle.currentSessionID)
            XCTAssertNotEqual(fork, chat.id)
            if let query = oracle.activeQueryId(for: fork) { try await oracle.waitForOracleTurnFinalization(query) }
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertEqual(oracle.messages.map(\.content), ["Original", "First answer", "Edited", "Fork reply"])
            XCTAssertEqual(oracle.sessionIDByMessageId[chat.messages[0].id], fork)
            XCTAssertEqual(oracle.sessionIDByMessageId[chat.messages[1].id], fork)
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).map(\.id), winner.messages.map(\.id))
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.currentSession?.name, winner.name)
            XCTAssertEqual(oracle.messages.map(\.content), ["Original", "Newer original"])
            XCTAssertEqual(oracle.currentSession?.selectedPromptIDs, winner.selectedPromptIDs)
            await oracle.removeMessage(winner.messages[1].id, from: chat.id)
            await oracle.drainTrackedAutosaves(for: workspace.id, sessionID: chat.id)
            let afterDelete = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(afterDelete.messages.map(\.id), [winner.messages[0].id])
        }
    }

    func testForkConflictReportsRejectedSourceRename() async throws {
        try await withEditableChat { oracle, chat, url in
            let workspace = try XCTUnwrap(oracle.workspaceManager.activeWorkspace)
            var winner = chat
            winner.name = "Other window"
            winner.messages = [StoredMessage(isUser: true, rawText: "Newer original")]
            oracle.beforeEditPublicationForTesting = {
                _ = try await oracle.chatData.saveChatSession(winner, for: workspace)
                oracle.renameSession(id: chat.id, newName: "Local name")
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[2].id, newContent: "Edited", in: chat.id)
            XCTAssertFalse(accepted)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            XCTAssertTrue(oracle.sessionOperationError?.contains("Local name") == true)
            XCTAssertEqual(oracle.currentSession?.name, winner.name)
            let persisted = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(persisted.name, winner.name)
            XCTAssertEqual(persisted.messages, winner.messages)
        }
    }

    func testGeneratedAnswerDoesNotExposeOrSubmitRetainedEdit() async throws {
        try await withEditableChat { oracle, chat, url in
            let row = chat.messages[0]
            let editor = oracle.editor(for: row.id, in: chat.id)
            editor.begin(row.rawText)
            editor.text = "Private draft"
            let reopened = oracle.editor(for: row.id, in: chat.id)
            let policy = AgentOraclePillLogic.transcriptActionPolicy(for: .generatedAnswerReadOnly)
            XCTAssertFalse(reopened.isVisible(in: policy))
            reopened.submit(oracle, messageID: row.id, sessionID: chat.id, policy: policy)
            XCTAssertNil(reopened.submission)
            XCTAssertTrue(editor.isVisible(in: .standard))
            XCTAssertEqual(editor.text, "Private draft")
            try await self.assertOriginalChat(oracle, chat, url)
        }
    }

    func testMiddleEditConfirmsForkAndPreservesPinnedSource() async throws {
        try await withEditableChat { oracle, chat, url in
            oracle.pinSession(chat.id)
            defer { oracle.unpinSession(chat.id) }
            let ids = oracle.sessions.map(\.id)
            let editor = oracle.editor(for: chat.messages[2].id, in: chat.id)
            editor.begin(chat.messages[2].rawText)
            editor.text = "Edited"
            let staged = self.expectation(description: "Fork ready for write")
            let fence = TestReleaseFence(name: "Hold fork before write failure")
            oracle.beforeEditPublicationForTesting = {
                staged.fulfill()
                await fence.enterAndWait()
                throw CocoaError(.fileWriteOutOfSpace)
            }
            editor.submit(oracle, messageID: chat.messages[2].id, sessionID: chat.id, policy: .standard)
            await self.fulfillment(of: [staged], timeout: 5)
            editor.begin("Do not reset draft")
            XCTAssertEqual(oracle.sessions.map(\.id), ids)
            fence.release()
            await editor.submission?.value
            XCTAssertTrue(editor.isEditing)
            XCTAssertEqual(editor.text, "Edited")
            XCTAssertEqual(oracle.sessions.map(\.id), ids)
            XCTAssertEqual(oracle.currentSessionID, chat.id)
            try await self.assertOriginalChat(oracle, chat, url)
            oracle.beforeEditPublicationForTesting = nil
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                (UUID(), AsyncThrowingStream { response in
                    response.yield(.init(text: "New answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
                    response.finish()
                })
            }
            editor.submit(oracle, messageID: chat.messages[2].id, sessionID: chat.id, policy: .standard)
            await editor.submission?.value
            XCTAssertFalse(editor.isEditing)
            XCTAssertEqual(oracle.sessions.count, ids.count + 1)
            let fork = try XCTUnwrap(oracle.currentSessionID)
            XCTAssertNotEqual(fork, chat.id)
            if let query = oracle.activeQueryId(for: fork) { try await oracle.waitForOracleTurnFinalization(query) }
            XCTAssertEqual(oracle.messages.map(\.content), ["Original", "First answer", "Edited", "New answer"])
            XCTAssertEqual(oracle.messagesSnapshot(for: chat.id).map(\.id), chat.messages.map(\.id))
            let persisted = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(persisted.messages.map(\.id), chat.messages.map(\.id))
        }
    }

    func testReturningToCurrentChatDuringTabAssignmentKeepsFocusAndDrafts() async throws {
        try await checkTabAssignmentFocus { oracle, current, _ in
            await oracle.switchToSession(current.id)
            XCTAssertNil(oracle.sessionSwitchInProgressID)
        }
    }

    func testNewBlankChatSupersedesPendingTabAssignment() async throws {
        let blankID = UUID()
        try await checkTabAssignmentFocus(expectedBlankID: blankID) { oracle, _, _ in
            let created = await oracle.startNewChatSession(id: blankID, reuseBlankSession: false)
            XCTAssertEqual(created, blankID)
            XCTAssertEqual(oracle.currentSessionID, blankID)
            XCTAssertNil(oracle.sessionSwitchInProgressID)
        }
    }

    func testUserTabSelectionSupersedesPendingAssignment() async throws {
        try await checkTabAssignmentFocus { oracle, current, _ in
            await oracle.handleActiveComposeTabChanged(tabID: current.composeTabID, userInitiated: true)
            XCTAssertNil(oracle.sessionSwitchInProgressID)
        }
    }

    func testAssignedTabClaimedByAnotherChatDoesNotTakeFocus() async throws {
        try await checkTabAssignmentFocus { oracle, _, tab in
            tab.activeChatSessionID = UUID()
            oracle.workspaceManager.updateComposeTabStoredOnly(tab)
        }
    }

    private func checkTabAssignmentFocus(
        expectedBlankID: UUID? = nil,
        whileHeld: (OracleViewModel, ChatSession, inout ComposeTabState) async -> Void
    ) async throws {
        try await withEditableChat { oracle, current, _ in
            let manager = oracle.workspaceManager
            let workspace = try XCTUnwrap(manager.activeWorkspace)
            let tabID = try XCTUnwrap(current.composeTabID)
            manager.setActiveChatSessionID(current.id, forTabID: tabID)
            let other = ChatSession(
                workspaceID: workspace.id, messages: [StoredMessage(isUser: true, rawText: "Other", sequenceIndex: 0)],
                selectedFilePaths: ["Original.swift"]
            )
            _ = try await oracle.chatData.saveChatSession(other, for: workspace)
            await oracle.loadSessionsFromWorkspace()
            oracle.autosaveChatHistory(for: current.id, force: true)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let row = current.messages[0]
            let editor = oracle.editor(for: row.id, in: current.id)
            editor.begin(row.rawText)
            editor.text = "Unsent edit"

            let turn = try oracle.beginPhysicalOracleTurn(sessionID: other.id, workspaceID: workspace.id)
            let fence = TestReleaseFence(name: "Replacement tab assigned before catalog refresh")
            await oracle.chatData.setAfterChatWriteForTesting { await fence.enterAndWait() }
            let pending = Task { await oracle.switchToSession(other.id) }
            try await AsyncScope.withCleanup({}, cleanup: {
                fence.release()
                await oracle.chatData.setAfterChatWriteForTesting(nil)
                await pending.value
                await oracle.finishPhysicalOracleTurn(turn)
            }) {
                let arrived = await fence.waitUntilEntered()
                XCTAssertTrue(arrived)
                await oracle.chatData.setAfterChatWriteForTesting(nil)
                let saved = try await ChatDataService().oracleSession(id: other.id, workspace: workspace)
                let destination = try XCTUnwrap(saved?.composeTabID)
                var tab = try XCTUnwrap(manager.composeTab(with: destination))
                tab.promptText = "New tab draft"
                tab.selection = StoredSelection(selectedPaths: ["New.swift"], slices: [:], codemapAutoEnabled: false)
                tab.activeSubView = .context
                manager.updateComposeTabStoredOnly(tab)

                await oracle.handleActiveComposeTabChanged(tabID: tabID)
                XCTAssertEqual(oracle.sessionSwitchInProgressID, other.id, "A redundant notification must not interrupt navigation")
                await whileHeld(oracle, current, &tab)
                fence.release()
                await pending.value
                let expectedID = expectedBlankID ?? current.id
                XCTAssertEqual(oracle.currentSessionID, expectedID)
                XCTAssertEqual(oracle.promptViewModel.activeComposeTabID, tabID)
                XCTAssertEqual(manager.activeChatSessionID(forTabID: tabID), expectedID)
                XCTAssertEqual(oracle.messages.map(\.id), expectedBlankID == nil ? current.messages.map(\.id) : [])
                XCTAssertEqual(oracle.editor(for: row.id, in: current.id).text, "Unsent edit")
                let retained = try XCTUnwrap(manager.composeTab(with: destination))
                XCTAssertEqual(retained.promptText, tab.promptText)
                XCTAssertEqual(retained.selection, tab.selection)
                XCTAssertEqual(retained.activeSubView, tab.activeSubView)
                XCTAssertEqual(retained.activeChatSessionID, tab.activeChatSessionID)
            }
        }
    }

    func testLoadedLegacyChatCanRetryTabSelectionAndEditAfterWriteFailure() async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            oracle.disableActiveComposeTabChangedListenerForTesting()
            composition.apiSettingsViewModel.openAIApiKey = "test-key"
            composition.apiSettingsViewModel.isOpenAIKeyValid = true
            let question = StoredMessage(isUser: true, rawText: "Original", sequenceIndex: 0)
            let chat = ChatSession(
                workspaceID: workspace.id, composeTabID: nil,
                messages: [question, StoredMessage(isUser: false, rawText: "First answer", sequenceIndex: 1)],
                preferredAIModel: AIModel.gpt54.rawValue, selectedChatPresetID: ChatPreset.BuiltIn.manual.id
            )
            let url = try await oracle.chatData.saveChatSession(chat, for: workspace)
            await oracle.loadSessionsFromWorkspace()
            let loaded = await oracle.ensureSessionMessagesLoaded(chat.id)
            XCTAssertTrue(loaded)
            // A restored tab still references a resident chat whose legacy header has no tab.
            composition.workspaceManager.setActiveChatSessionID(chat.id, forTabID: tab.id)
            let originalTabs = composition.workspaceManager.activeWorkspace?.composeTabs.map(\.id)
            let manager = FileManager.default
            try manager.setAttributes([.immutable: true], ofItemAtPath: url.path)
            do {
                defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: url.path) }
                await oracle.handleActiveComposeTabChanged(tabID: tab.id)
                await oracle.drainTrackedAutosaves(for: workspace.id)
                XCTAssertNotNil(oracle.sessionOperationError)
                XCTAssertNil(oracle.sessions.first { $0.id == chat.id }?.composeTabID)
                XCTAssertNotEqual(oracle.currentSessionID, chat.id)
                XCTAssertEqual(composition.workspaceManager.activeWorkspace?.composeTabs.map(\.id), originalTabs)
            }
            let original = try await ChatDataService().oracleSession(id: chat.id, workspace: workspace)
            XCTAssertNil(original?.composeTabID)
            XCTAssertEqual(original?.messages.map(\.id), chat.messages.map(\.id))

            await oracle.handleActiveComposeTabChanged(tabID: composition.promptManager.activeComposeTabID)
            await oracle.drainTrackedAutosaves(for: workspace.id)
            let activeTab = try XCTUnwrap(composition.promptManager.activeComposeTabID)
            let target = try XCTUnwrap(AgentOraclePillLogic.latestSession(
                in: oracle.sessions(forTabID: activeTab), streamingSessionIDs: oracle.streamingSessions
            ))
            XCTAssertEqual(target.id, chat.id)
            let (stream, response) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            defer {
                response.finish()
                oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
            }
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream) }
            let editor = oracle.editor(for: question.id, in: target.id)
            editor.begin(question.rawText)
            editor.text = "Revised"
            editor.submit(oracle, messageID: question.id, sessionID: target.id, policy: .standard)
            await editor.submission?.value
            let query = try XCTUnwrap(oracle.activeQueryId(for: chat.id))
            response.yield(.init(text: "New answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await oracle.waitForOracleTurnFinalization(query)
            let reopened = try await ChatDataService().oracleSession(id: chat.id, workspace: workspace)
            XCTAssertEqual(reopened?.composeTabID, activeTab)
            XCTAssertEqual(reopened?.messages.map(\.rawText), ["Revised", "New answer"])
        }
    }

    func testAcceptedEditPersistsReplacementBeforeAnswer() async throws {
        try await withEditableChat { oracle, chat, url in
            let (stream, response) = AsyncThrowingStream<ChatStreamOutput, Error>.makeStream()
            defer { response.finish() }
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in (UUID(), stream) }
            oracle.autosaveChatHistory(for: chat.id, force: true)
            var competingSave: Bool?
            oracle.beforeEditPublicationForTesting = {
                oracle.autosaveChatHistory(for: chat.id, force: true) { competingSave = $0 }
            }
            let accepted = await oracle.editAndResendMessage(messageId: chat.messages[0].id, newContent: "Edited", in: chat.id)
            XCTAssertTrue(accepted)
            let query = try XCTUnwrap(oracle.activeQueryId(for: chat.id))
            try await oracle.drainTrackedAutosaves(for: XCTUnwrap(chat.workspaceID))
            XCTAssertEqual(competingSave, true)
            let pending = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(pending.messages.map(\.rawText), ["Edited"])
            XCTAssertEqual(pending.messages.first?.allowedFilePaths, ["Source.swift"])
            XCTAssertEqual(pending.messages.first?.fileAttachments, chat.messages[0].fileAttachments)
            XCTAssertEqual(oracle.messages.first?.fileAttachments, chat.messages[0].fileAttachments)
            XCTAssertEqual(oracle.messages.map(\.content), ["Edited", ""])
            XCTAssertTrue(chat.messages.allSatisfy { oracle.sessionIDByMessageId[$0.id] == nil })
            response.yield(.init(text: "New answer", reasoning: nil, tokens: .init(), terminalOutcome: .completed))
            response.finish()
            try await oracle.waitForOracleTurnFinalization(query)
            let saved = try await oracle.chatData.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.map(\.content), ["Edited", "New answer"])
            XCTAssertEqual(saved.messages.map(\.rawText), ["Edited", "New answer"])
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.messages.map(\.content), ["Edited", "New answer"])
            XCTAssertEqual(oracle.messages.first?.allowedFilePaths, ["Source.swift"])
            XCTAssertEqual(oracle.messages.first?.fileAttachments, chat.messages[0].fileAttachments)
        }
    }

    private func assertOriginalChat(_ oracle: OracleViewModel, _ chat: ChatSession, _ url: URL) async throws {
        XCTAssertNil(OracleHistoryAdmission.shared.activeTurn(for: chat.id))
        XCTAssertEqual(oracle.messages.map(\.id), chat.messages.map(\.id))
        XCTAssertEqual(oracle.messages.map(\.content), chat.messages.map(\.rawText))
        XCTAssertTrue(chat.messages.allSatisfy { oracle.sessionIDByMessageId[$0.id] == chat.id })
        let saved = try await oracle.chatData.loadChatSession(from: url)
        XCTAssertEqual(saved.messages.map(\.id), chat.messages.map(\.id))
        XCTAssertEqual(saved.messages.map(\.rawText), chat.messages.map(\.rawText))
    }

    private func withEditableChat(_ body: (OracleViewModel, ChatSession, URL) async throws -> Void) async throws {
        try await withCatalogFixture { composition, workspace, tab in
            let oracle = composition.oracleViewModel
            oracle.disableActiveComposeTabChangedListenerForTesting()
            composition.apiSettingsViewModel.openAIApiKey = "test-key"
            composition.apiSettingsViewModel.isOpenAIKeyValid = true
            oracle.setOraclePostPackagingTransportOverrideForTesting { _, _ in
                XCTFail("Rejected edit reached transport")
                throw CancellationError()
            }
            defer {
                oracle.beforeEditPublicationForTesting = nil
                oracle.afterEditCommitForTesting = nil
                oracle.beforeDeferredEditReconciliationForTesting = nil
                oracle.setOraclePostPackagingTransportOverrideForTesting(nil)
            }
            let preview = AIChatFileAttachment(thumbnailData: Data([1, 2, 3]), fileName: "preview.jpg")
            let rows = ["Original", "First answer", "Follow-up", "Last answer"].enumerated().map { index, text in
                StoredMessage(
                    isUser: index.isMultiple(of: 2), rawText: text, sequenceIndex: index,
                    allowedFilePaths: index == 0 ? ["Source.swift"] : nil, fileAttachments: index == 0 ? [preview] : nil
                )
            }
            let chat = ChatSession(
                workspaceID: workspace.id, composeTabID: tab.id, messages: rows,
                preferredAIModel: AIModel.gpt54.rawValue, selectedChatPresetID: ChatPreset.BuiltIn.manual.id
            )
            let url = try await oracle.chatData.saveChatSession(chat, for: workspace)
            await oracle.loadChatSession(from: url)
            XCTAssertEqual(oracle.currentSessionID, chat.id)
            try await body(oracle, chat, url)
        }
    }

    private func withCatalogFixture(
        _ body: (WindowStateComposition, WorkspaceModel, ComposeTabState) async throws -> Void
    ) async throws {
        let composition = WindowStateCompositionFactory.make(
            windowID: -9342,
            sharedMCPService: MCPService(),
            loadStoredAPISettingsDataOnInit: false,
            automaticProviderModelDiscoveryEnabled: false
        )
        await composition.workspaceManager.awaitInitialized()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OracleCatalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let workspaceToConfigure = WorkspaceModel(name: "Oracle Catalog Test", repoPaths: [], customStoragePath: root)
        composition.workspaceManager.workspaces.append(workspaceToConfigure)
        try await AsyncScope.withCleanup({}, cleanup: {
            for workspace in composition.workspaceManager.workspaces {
                await composition.oracleViewModel.drainTrackedAutosaves(for: workspace.id)
            }
            composition.workspaceManager.prepareForWindowClose()
            composition.oracleViewModel.sessions = []
            try? FileManager.default.removeItem(at: root)
        }) {
            var workspace = workspaceToConfigure
            let tab = ComposeTabState(id: UUID())
            workspace.customStoragePath = root
            workspace.composeTabs = [tab]
            workspace.activeComposeTabID = tab.id
            if let index = composition.workspaceManager.workspaces.firstIndex(where: { $0.id == workspace.id }) {
                composition.workspaceManager.workspaces[index] = workspace
            }
            composition.workspaceManager.activeWorkspace = workspace
            composition.promptManager.loadComposeTabsFromWorkspace(workspace)
            await composition.oracleViewModel.loadSessionsFromWorkspace()
            try await body(composition, workspace, tab)
        }
    }

    private func withPausedCatalogReload(
        _ oracle: OracleViewModel,
        workspace: WorkspaceModel,
        _ body: () async throws -> Void
    ) async throws {
        let paused = expectation(description: "Identified catalog snapshot ready")
        let fence = TestReleaseFence(name: "Catalog control publication")
        var expectedGeneration: UInt64?
        var observedGeneration: UInt64?
        oracle.workspaceChatSessionLoadBeforePublicationForTesting = { workspaceID, generation in
            guard workspaceID == workspace.id, generation == expectedGeneration else { return }
            observedGeneration = generation
            paused.fulfill()
            await fence.enterAndWait()
        }
        let task = Task { @MainActor in
            expectedGeneration = oracle.workspaceChatSessionLoadGenerationForTesting + 1
            await oracle.loadSessionsFromWorkspace()
        }
        try await AsyncScope.withCleanup({}, cleanup: {
            oracle.workspaceChatSessionLoadBeforePublicationForTesting = nil
            fence.release()
            await task.value
        }) {
            await fulfillment(of: [paused], timeout: 5)
            XCTAssertEqual(try XCTUnwrap(observedGeneration), expectedGeneration)
            try await body()
        }
    }

    private func snapshot(
        profile: AgentModelsSettingsProfile,
        modelPresets: [ModelPreset],
        chatPreset: ChatPreset,
        exposed: Bool
    ) -> OracleSelectionSnapshot {
        OracleSelectionSnapshot(
            agentModelsProfile: profile,
            modelPresets: modelPresets,
            modelPresetsExposed: exposed,
            modelPresetsTemporarilyDisabled: false,
            chatPresets: ChatPreset.BuiltIn.all() + [chatPreset],
            defaultChatPresets: [
                .chat: ChatPreset.BuiltIn.chat,
                .plan: ChatPreset.BuiltIn.plan,
                .review: ChatPreset.BuiltIn.review
            ]
        )
    }

    private func makeTabContext(workspaceID: UUID, tabID: UUID) -> OracleSendTabContext {
        OracleSendTabContext(
            tabID: tabID,
            workspaceID: workspaceID,
            activationPolicy: .foregroundWhenActive,
            packaging: OracleSendPackagingContext(
                sourceTabID: tabID,
                sourceWorkspaceID: workspaceID,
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
}
