import RepoPromptAgentRuntime
#if DEBUG
    import Foundation
    import MCP
    import RepoPromptDomainRuntime

    // MARK: - Stress Harness Helpers

    extension AgentModeViewModel {
        enum MockTranscriptRole: Sendable {
            case user
            case assistant
            case assistantInline
            case thinking
            case system
        }

        private func w25_enqueueStressAction(
            _ action: @escaping W25StressAction
        ) {
            let previous = w25_stressSerialTask
            w25_stressSerialTask = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                await action(self)
            }
        }

        func testBindSessionToActiveSessionProxies(tabID: UUID) async {
            let session = await ensureSessionReady(tabID: tabID)
            applySessionToBindings(session)
        }

        func testPrepareStressSession(tabID: UUID) async {
            await w25_stressSerialTask?.value
            _ = await ensureSessionReady(tabID: tabID)
            let snapshot = await runtimeHost.w25_stressPrepareSession(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw(for: .codexExec),
                perfRecorder: perfRecorder
            )
            w25_applyTabSessionSnapshot(snapshot)
            requestUIRefresh(tabID: tabID, urgent: true)
        }

        func testResetStressTranscript(tabID: UUID) async {
            await w25_stressSerialTask?.value
            _ = await ensureSessionReady(tabID: tabID)
            if let snapshot = await runtimeHost.w25_stressResetTranscript(tabID: tabID) {
                w25_applyTabSessionSnapshot(snapshot)
            }
            requestUIRefresh(tabID: tabID, urgent: true)
        }

        func w25_testAppendMockTranscriptMessage(
            tabID: UUID,
            role: MockTranscriptRole,
            text: String,
            urgentUIRefresh: Bool = true
        ) async {
            await w25_stressSerialTask?.value
            await runtimeHost.w25_stressAppendMockTranscriptMessage(
                tabID: tabID,
                role: role,
                text: text,
                defaultModelRaw: defaultModelRaw(for: .codexExec),
                perfRecorder: perfRecorder
            )
            requestUIRefresh(tabID: tabID, urgent: urgentUIRefresh)
        }

        func testAppendMockTranscriptMessage(
            tabID: UUID,
            role: MockTranscriptRole,
            text: String,
            urgentUIRefresh: Bool = true
        ) {
            w25_enqueueStressAction { vm in
                _ = await vm.session(for: tabID)
                await vm.runtimeHost.w25_stressAppendMockTranscriptMessage(
                    tabID: tabID,
                    role: role,
                    text: text,
                    defaultModelRaw: vm.defaultModelRaw(for: .codexExec),
                    perfRecorder: vm.perfRecorder
                )
                vm.requestUIRefresh(tabID: tabID, urgent: urgentUIRefresh)
            }
        }

        func w25_testAppendStreamingAssistantDelta(
            tabID: UUID,
            delta: String,
            urgentUIRefresh: Bool = true
        ) async {
            await w25_stressSerialTask?.value
            let session = await session(for: tabID)
            let fullBindingSyncCount = test_updateBindingsCallCount
            guard let metrics = await runtimeHost.w25_stressAppendStreamingAssistantDelta(
                tabID: tabID,
                delta: delta,
                defaultModelRaw: defaultModelRaw(for: .codexExec),
                perfRecorder: perfRecorder
            ) else { return }
            requestAssistantPresentationRefresh(
                session: session,
                sourceItemsRevision: metrics.sourceItemsRevision,
                flushGeneration: metrics.flushGeneration
            )
            if urgentUIRefresh {
                test_flushPendingUIRefresh()
                assert(test_updateBindingsCallCount == fullBindingSyncCount)
            }
        }

        func testAppendStreamingAssistantDelta(
            tabID: UUID,
            delta: String,
            urgentUIRefresh: Bool = true
        ) {
            w25_enqueueStressAction { vm in
                let session = await vm.session(for: tabID)
                let fullBindingSyncCount = vm.test_updateBindingsCallCount
                guard let metrics = await vm.runtimeHost.w25_stressAppendStreamingAssistantDelta(
                    tabID: tabID,
                    delta: delta,
                    defaultModelRaw: vm.defaultModelRaw(for: .codexExec),
                    perfRecorder: vm.perfRecorder
                ) else { return }
                vm.requestAssistantPresentationRefresh(
                    session: session,
                    sourceItemsRevision: metrics.sourceItemsRevision,
                    flushGeneration: metrics.flushGeneration
                )
                if urgentUIRefresh {
                    vm.test_flushPendingUIRefresh()
                    assert(vm.test_updateBindingsCallCount == fullBindingSyncCount)
                }
            }
        }

        func w25_testFinalizeStreamingAssistant(
            tabID: UUID,
            urgentUIRefresh: Bool = true
        ) async {
            await w25_stressSerialTask?.value
            let session = await session(for: tabID)
            let fullBindingSyncCount = test_updateBindingsCallCount
            guard let metrics = await runtimeHost.w25_stressFinalizeStreamingAssistant(tabID: tabID) else { return }
            requestAssistantPresentationRefresh(
                session: session,
                sourceItemsRevision: metrics.sourceItemsRevision,
                flushGeneration: metrics.flushGeneration
            )
            if urgentUIRefresh {
                test_flushPendingUIRefresh()
                assert(test_updateBindingsCallCount == fullBindingSyncCount)
            }
        }

        func testFinalizeStreamingAssistant(
            tabID: UUID,
            urgentUIRefresh: Bool = true
        ) {
            w25_enqueueStressAction { vm in
                let session = await vm.session(for: tabID)
                let fullBindingSyncCount = vm.test_updateBindingsCallCount
                guard let metrics = await vm.runtimeHost.w25_stressFinalizeStreamingAssistant(tabID: tabID) else { return }
                vm.requestAssistantPresentationRefresh(
                    session: session,
                    sourceItemsRevision: metrics.sourceItemsRevision,
                    flushGeneration: metrics.flushGeneration
                )
                if urgentUIRefresh {
                    vm.test_flushPendingUIRefresh()
                    assert(vm.test_updateBindingsCallCount == fullBindingSyncCount)
                }
            }
        }

        func w25_testSetStressRunState(
            tabID: UUID,
            state: AgentSessionRunState,
            statusText: String?,
            urgentUIRefresh: Bool = true
        ) async {
            await w25_stressSerialTask?.value
            await runtimeHost.w25_stressSetRunState(
                tabID: tabID,
                state: state,
                statusText: statusText,
                defaultModelRaw: defaultModelRaw(for: .codexExec),
                perfRecorder: perfRecorder
            )
            requestUIRefresh(tabID: tabID, urgent: urgentUIRefresh)
        }

        func testSetStressRunState(
            tabID: UUID,
            state: AgentSessionRunState,
            statusText: String?,
            urgentUIRefresh: Bool = true
        ) {
            let modelRaw = defaultModelRaw(for: .codexExec)
            w25_enqueueStressAction { vm in
                await vm.runtimeHost.w25_stressSetRunState(
                    tabID: tabID,
                    state: state,
                    statusText: statusText,
                    defaultModelRaw: modelRaw,
                    perfRecorder: vm.perfRecorder
                )
                vm.requestUIRefresh(tabID: tabID, urgent: urgentUIRefresh)
            }
        }

        @discardableResult
        func testSeedTextDerivationFixture(tabID: UUID, reset: Bool = true) async -> [String: Int] {
            if reset {
                await testResetStressTranscript(tabID: tabID)
            }
            await w25_stressSerialTask?.value
            _ = await ensureSessionReady(tabID: tabID)
            let appended = await runtimeHost.w25_stressSeedTextDerivationFixture(
                tabID: tabID,
                defaultModelRaw: defaultModelRaw(for: .codexExec),
                perfRecorder: perfRecorder
            ) { startSeq in
                var seq = startSeq
                func nextSeq() -> Int {
                    defer { seq += 1 }
                    return seq
                }
                let plainInvocationID = UUID()
                let diffInvocationID = UUID()
                let jsonInvocationID = UUID()
                return [
                    (.user("Seed DEBUG text-derivation fixture for transcript rendering measurement.", sequenceIndex: nextSeq()), "user"),
                    (.assistant(Self.testLongAssistantText(label: "old-collapsible-assistant", includeCodeFence: true), sequenceIndex: nextSeq()), "assistant"),
                    (.toolCall(
                        name: "debug_text_derivation_plain",
                        invocationID: plainInvocationID,
                        argsJSON: Self.testLargeToolArgsJSON(kind: "plain"),
                        sequenceIndex: nextSeq()
                    ), "toolCall"),
                    (.toolResult(
                        name: "debug_text_derivation_plain",
                        invocationID: plainInvocationID,
                        resultJSON: Self.testPlainToolOutput(),
                        sequenceIndex: nextSeq()
                    ), "toolResult"),
                    (.toolCall(
                        name: "debug_text_derivation_diff",
                        invocationID: diffInvocationID,
                        argsJSON: Self.testLargeToolArgsJSON(kind: "diff"),
                        sequenceIndex: nextSeq()
                    ), "toolCall"),
                    (.toolResult(
                        name: "debug_text_derivation_diff",
                        invocationID: diffInvocationID,
                        resultJSON: Self.testDiffToolOutput(),
                        sequenceIndex: nextSeq()
                    ), "toolResult"),
                    (.toolCall(
                        name: "debug_text_derivation_json",
                        invocationID: jsonInvocationID,
                        argsJSON: Self.testLargeToolArgsJSON(kind: "json"),
                        sequenceIndex: nextSeq()
                    ), "toolCall"),
                    (.toolResult(
                        name: "debug_text_derivation_json",
                        invocationID: jsonInvocationID,
                        resultJSON: Self.testJSONToolOutput(),
                        sequenceIndex: nextSeq()
                    ), "toolResult"),
                    (.assistant(Self.testLongAssistantText(label: "recent-assistant-one", includeCodeFence: false), sequenceIndex: nextSeq()), "assistant"),
                    (.assistant(Self.testLongAssistantText(label: "recent-assistant-two", includeCodeFence: true), sequenceIndex: nextSeq()), "assistant")
                ]
            }
            requestUIRefresh(tabID: tabID, urgent: true)
            return appended
        }

        private nonisolated static func testLongAssistantText(label: String, includeCodeFence: Bool) -> String {
            var lines = (1 ... 480).map { index in
                "\(label) line \(index): synthetic assistant transcript content for DEBUG measurement. This intentionally long line keeps the fixture measurable without changing release behavior."
            }
            if includeCodeFence {
                lines.append(contentsOf: [
                    "```swift",
                    "struct DebugFixture {",
                    "\tlet value: String",
                    "\tfunc render() -> String { value }",
                    "}",
                    "```"
                ])
            }
            return lines.joined(separator: "\n")
        }

        private nonisolated static func testLargeToolArgsJSON(kind: String) -> String {
            let payload = (1 ... 80).map { "arg-\(kind)-\($0)" }.joined(separator: "\\n")
            return "{\"kind\":\"\(kind)\",\"payload\":\"\(payload)\"}"
        }

        private nonisolated static func testPlainToolOutput() -> String {
            (1 ... 240).map { "plain output line \($0): fixture payload with enough text to require preview derivation." }
                .joined(separator: "\n")
        }

        private nonisolated static func testDiffToolOutput() -> String {
            let hunks = (1 ... 80).flatMap { index in
                [
                    "@@ -\(index),3 +\(index),4 @@",
                    " context line \(index)",
                    "-old value \(index)",
                    "+new value \(index)",
                    "+added detail \(index)"
                ]
            }
            return (["--- a/Fixture.swift", "+++ b/Fixture.swift"] + hunks).joined(separator: "\n")
        }

        private nonisolated static func testJSONToolOutput() -> String {
            let rows = (1 ... 120).map { index in
                "{\"index\":\(index),\"name\":\"fixture-\(index)\",\"status\":\"ok\"}"
            }.joined(separator: ",")
            return "{\"status\":\"ok\",\"rows\":[\(rows)],\"summary\":\"debug text derivation JSON fixture\"}"
        }
    }

    // MARK: - Stress Harness Persistence & Simulation

    #if DEBUG
        extension AgentModeViewModel {
            enum StressHarnessPersistenceError: Error {
                case noActiveWorkspace
                case missingComposeTab(UUID)
                case missingWorkspaceRoot
                case missingFixture(String)
                case invalidFixture(String, Error)
            }

            nonisolated static func persistedStressSessionFixtureURL(
                named fixtureName: String,
                workspaceRootPaths: [String]
            ) -> URL? {
                let candidateURLs = workspaceRootPaths
                    .filter { !$0.isEmpty }
                    .map {
                        URL(fileURLWithPath: $0, isDirectory: true)
                            .standardizedFileURL
                            .appendingPathComponent("RepoPromptTests", isDirectory: true)
                            .appendingPathComponent("Fixtures", isDirectory: true)
                            .appendingPathComponent("AgentSessions", isDirectory: true)
                            .appendingPathComponent(fixtureName, isDirectory: false)
                    }
                guard !candidateURLs.isEmpty else {
                    return nil
                }
                if let existingURL = candidateURLs.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                    return existingURL
                }
                return candidateURLs.first
            }

            nonisolated static func loadPersistedStressSessionFixture(
                named fixtureName: String,
                workspaceRootPaths: [String]
            ) throws -> AgentSession {
                guard let fixtureURL = persistedStressSessionFixtureURL(
                    named: fixtureName,
                    workspaceRootPaths: workspaceRootPaths
                ) else {
                    throw StressHarnessPersistenceError.missingWorkspaceRoot
                }
                guard FileManager.default.fileExists(atPath: fixtureURL.path) else {
                    throw StressHarnessPersistenceError.missingFixture(fixtureName)
                }
                do {
                    let data = try Data(contentsOf: fixtureURL)
                    let session = try JSONDecoder().decode(AgentSession.self, from: data)
                    return AgentSession(
                        serializationVersion: session.serializationVersion,
                        workspaceID: nil,
                        composeTabID: nil,
                        name: session.name,
                        savedAt: session.savedAt,
                        fileURL: nil,
                        items: session.items,
                        transcript: session.transcript,
                        itemCount: session.itemCount,
                        lastUserMessageAt: session.lastUserMessageAt,
                        agentKind: session.agentKind,
                        agentModel: session.agentModel,
                        agentReasoningEffort: session.agentReasoningEffort,
                        lastRunState: session.lastRunState,
                        originWorkflowID: session.originWorkflowID,
                        originWorkflowDisplayName: session.originWorkflowDisplayName,
                        lastRunStartedAt: session.lastRunStartedAt,
                        providerSessionID: session.providerSessionID,
                        autoEditEnabled: session.autoEditEnabled,
                        providerTokenUsageByTurn: session.providerTokenUsageByTurn,
                        codexConversationID: session.codexConversationID,
                        codexRolloutPath: session.codexRolloutPath,
                        codexModel: session.codexModel,
                        codexReasoningEffort: session.codexReasoningEffort,
                        codexContextWindow: session.codexContextWindow,
                        codexLastTotalTokens: session.codexLastTotalTokens,
                        codexTotalTotalTokens: session.codexTotalTotalTokens,
                        codexMcpSessionKey: session.codexMcpSessionKey,
                        contextWindowCapacity: session.contextWindowCapacity,
                        pendingHandoffProviderSwitchDelivery: session.pendingHandoffProviderSwitchDelivery,
                        pendingHandoffPayload: session.pendingHandoffPayload,
                        pendingHandoffCreatedAt: session.pendingHandoffCreatedAt,
                        pendingHandoffSourceItemID: session.pendingHandoffSourceItemID,
                        pendingHandoffDefersProviderLockUntilSend: session.pendingHandoffDefersProviderLockUntilSend
                    )
                } catch {
                    throw StressHarnessPersistenceError.invalidFixture(fixtureName, error)
                }
            }

            @discardableResult
            func testStagePersistedStressSession(
                tabID: UUID,
                fixtureNamed fixtureName: String,
                workspaceRootPaths: [String]
            ) async throws -> AgentSession {
                let session = try Self.loadPersistedStressSessionFixture(
                    named: fixtureName,
                    workspaceRootPaths: workspaceRootPaths
                )
                return try await testStagePersistedStressSession(tabID: tabID, agentSession: session)
            }

            @discardableResult
            func testStagePersistedStressSession(
                tabID: UUID,
                agentSession seedSession: AgentSession
            ) async throws -> AgentSession {
                guard let workspace = test_workspaceManager?.activeWorkspace else {
                    throw StressHarnessPersistenceError.noActiveWorkspace
                }
                guard test_workspaceManager?.composeTab(with: tabID) != nil else {
                    throw StressHarnessPersistenceError.missingComposeTab(tabID)
                }

                var agentSession = seedSession
                agentSession.workspaceID = workspace.id
                agentSession.composeTabID = tabID
                agentSession.savedAt = Date()
                let fileURL = try await test_dataService.saveAgentSession(agentSession, for: workspace)
                agentSession.fileURL = fileURL

                upsertSessionIndex(
                    sessionID: agentSession.id,
                    tabID: tabID,
                    name: agentSession.name,
                    lastUserMessageAt: agentSession.lastUserMessageAt,
                    savedAt: agentSession.savedAt,
                    lastRunStateRaw: agentSession.lastRunState,
                    itemCount: agentSession.effectiveItemCount,
                    agentKindRaw: agentSession.agentKind,
                    agentModelRaw: agentSession.agentModel,
                    agentReasoningEffortRaw: agentSession.agentReasoningEffort,
                    autoEditEnabled: agentSession.autoEditEnabled
                )

                await w25_stressSerialTask?.value
                let liveSession = await session(for: tabID)
                _ = await w25_installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: agentSession.id,
                    tabID: tabID,
                    invalidateAsyncWork: true
                )
                if let snapshot = await runtimeHost.w25_stressResetLiveSessionForPersistedStage(
                    tabID: tabID,
                    sessionID: agentSession.id,
                    agentKindRaw: agentSession.agentKind,
                    agentModelRaw: agentSession.agentModel,
                    agentReasoningEffortRaw: agentSession.agentReasoningEffort
                ) {
                    w25_applyTabSessionSnapshot(snapshot)
                    removePendingUIRefresh(for: tabID)
                    if tabID == currentTabID {
                        test_setActiveSessionBindingsAreHydrated(false)
                        applySessionToBindings(liveSession)
                    }
                }

                return agentSession
            }

            func testReplayCodexNativeEvent(
                tabID: UUID,
                event: CodexNativeSessionController.Event
            ) async {
                await w25_stressSerialTask?.value
                await runtimeHost.w25_stressReplayCodexNativeEvent(tabID: tabID, event: event)
            }

            func w25_testSimulateCodexRepoPromptToolCall(
                tabID: UUID,
                invocationID: UUID?,
                toolName: String,
                args: [String: Value]? = nil
            ) async {
                await w25_stressSerialTask?.value
                await runtimeHost.w25_stressSimulateCodexRepoPromptToolCall(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: toolName,
                    args: args
                )
            }

            func testSimulateCodexRepoPromptToolCall(
                tabID: UUID,
                invocationID: UUID?,
                toolName: String,
                args: [String: Value]? = nil
            ) {
                w25_enqueueStressAction { vm in
                    await vm.runtimeHost.w25_stressSimulateCodexRepoPromptToolCall(
                        tabID: tabID,
                        invocationID: invocationID,
                        toolName: toolName,
                        args: args
                    )
                }
            }

            func w25_testSimulateCodexRepoPromptToolResult(
                tabID: UUID,
                invocationID: UUID?,
                toolName: String,
                args: [String: Value]? = nil,
                resultJSON: String,
                isError: Bool
            ) async {
                await w25_stressSerialTask?.value
                await runtimeHost.w25_stressSimulateCodexRepoPromptToolResult(
                    tabID: tabID,
                    invocationID: invocationID,
                    toolName: toolName,
                    args: args,
                    resultJSON: resultJSON,
                    isError: isError
                )
            }

            func testSimulateCodexRepoPromptToolResult(
                tabID: UUID,
                invocationID: UUID?,
                toolName: String,
                args: [String: Value]? = nil,
                resultJSON: String,
                isError: Bool
            ) {
                w25_enqueueStressAction { vm in
                    await vm.runtimeHost.w25_stressSimulateCodexRepoPromptToolResult(
                        tabID: tabID,
                        invocationID: invocationID,
                        toolName: toolName,
                        args: args,
                        resultJSON: resultJSON,
                        isError: isError
                    )
                }
            }

            func testSimulateCodexBashRunningUpdate(
                tabID: UUID,
                invocationID: UUID?,
                processID: String,
                appendedOutput: String,
                sealsAssistantBoundary: Bool = false
            ) async {
                await w25_stressSerialTask?.value
                await runtimeHost.w25_stressSimulateCodexBashRunningUpdate(
                    tabID: tabID,
                    invocationID: invocationID,
                    processID: processID,
                    appendedOutput: appendedOutput,
                    sealsAssistantBoundary: sealsAssistantBoundary
                )
            }
        }
    #endif
#endif
