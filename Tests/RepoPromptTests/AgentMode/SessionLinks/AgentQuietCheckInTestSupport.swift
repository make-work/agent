import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@_spi(TestSupport) @testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

extension AgentSessionLinkOutboundPromptClaim {
    var routineQuietCheckIn: Bool {
        routineQuietMode != nil
    }
}

extension AgentRunQuietLedger {
    mutating func recordPhysicalDispatch(owner: AgentRunOwnership, wakeID: UUID, routineQuietCheckIn: Bool, alreadyAcquired: Bool, sourceRevision: Int? = nil) {
        recordPhysicalDispatch(owner: owner, wakeID: wakeID, routineQuietMode: routineQuietCheckIn ? quietMode(owner: owner) : nil, alreadyAcquired: alreadyAcquired, sourceRevision: sourceRevision)
    }
}

/// The same real source/barrier replay used by the model and scale fixtures. No provider process,
/// replacement classifier, or final-row insertion: input passes the accepted stream seam.
@AgentSessionActor
enum AgentQuietCheckInReplay {
    static func settle(
        _ session: AgentTabSession,
        harness: AgentSessionLinkRunnerHarness,
        form: Int,
        wakeID: UUID
    ) async -> AgentRunOwnership {
        session.runState = .running
        if session.runID == nil { session.installRunID(UUID()) }
        let owner = session.beginRunAttempt(source: "quiet-model-replay")
        let routine = form != 4
        session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: wakeID, routineQuietCheckIn: routine, alreadyAcquired: false)
        if form == 3 { session.noteAcceptedTaskInput() }
        if form == 5 {
            _ = session.recordRunProgress(ownership: owner, kind: .toolActivity, stage: .running)
        }
        if form != 0 {
            await harness.host.test_handleStreamResult(
                .init(type: "content", text: form == 2 ? "ordinary work" : "[ack]"),
                session: session, runID: session.runID!, runAttemptID: owner.attemptID
            )
        }
        _ = await AgentRunTerminalCommitBarrier().commit(.init(
            binding: harness.hooks.bindTerminalSession(session), ownership: owner, expectedRunID: session.runID,
            terminalState: .completed, source: "quiet-model-replay", attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: false, supportsFollowUp: false, notifyTurnComplete: true, classifiesQuietCheckIn: true
        ))
        return owner
    }

    nonisolated static func toolHeavyTurn(date: Date) -> AgentTranscriptTurn {
        var rows: [AgentChatItem] = []
        for index in 0 ..< 24 {
            let invocation = UUID()
            rows.append(.init(
                timestamp: date,
                kind: .toolCall,
                text: "Read source",
                toolName: "read_file",
                toolInvocationID: invocation,
                toolArgsJSON: "{\"path\":\"Source.swift\"}",
                sequenceIndex: rows.count
            ))
            let body = "result-\(index):" + String(repeating: "generic source line\n", count: 3500)
            let json = "{\"content\":\"" + body.replacingOccurrences(of: "\n", with: "\\n") + "\"}"
            rows.append(.init(
                timestamp: date,
                kind: .toolResult,
                text: body,
                toolName: "read_file",
                toolInvocationID: invocation,
                toolResultJSON: json,
                toolIsError: false,
                sequenceIndex: rows.count
            ))
        }
        rows.append(.init(timestamp: date, kind: .assistant, text: String(repeating: "ordinary explanation ", count: 800), sequenceIndex: rows.count))
        rows.append(.init(timestamp: date, kind: .thinking, text: String(repeating: "retired reasoning ", count: 14000), sequenceIndex: rows.count))
        return .init(
            responseSpans: [.init(
                lifecycle: .completed,
                startedAt: date,
                completedAt: date,
                activities: rows.map { .init(from: $0, toolExecution: AgentTranscriptToolNormalizer.toolExecution(for: $0)) }
            )],
            retentionTier: .condensed,
            terminalState: .completed,
            startedAt: date,
            completedAt: date
        )
    }
}

/// A real window, session and attempt that has received one routine wake. Replies enter through the
/// accepted stream and the ordinary source rows, as a provider's do.
@AgentSessionActor
final class AgentQuietReplyFixture {
    let window: WindowState
    var workspace: WorkspaceManagerViewModel
    let session: AgentTabSession
    private(set) var owner: AgentRunOwnership
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    private(set) var wakeID = UUID()

    init(
        routine: Bool = true,
        ordinaryRows: [AgentChatItem]? = nil,
        preparedWindow: WindowState? = nil,
        preparedTabID: UUID? = nil,
        agent: AgentProviderKind = .claudeCode
    ) async throws {
        let tabID = preparedTabID ?? UUID()
        let (window, workspace, viewModel): (WindowState, WorkspaceManagerViewModel, AgentModeViewModel) = await MainActor.run {
            let window = preparedWindow ?? WindowState()
            let workspace = preparedWindow != nil
                ? window.workspaceManager
                : AgentSessionLinkEndpointTestSupport.installWorkspace(
                    on: window.agentModeViewModel, tabID: tabID, name: "Quiet reply"
                )
            return (window, workspace, window.agentModeViewModel)
        }
        await viewModel.test_ensureRuntimeBootstrapped()
        let session = await viewModel.session(for: tabID)
        self.window = window
        self.workspace = workspace
        self.session = session
        session.selectedAgent = agent
        session.hasLoadedPersistedState = true
        let binding = await viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(binding)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        for row in ordinaryRows ?? [.user("Existing ordinary request", sequenceIndex: 0), .assistant("Existing ordinary conclusion", sequenceIndex: 1)] {
            session.appendItem(row)
        }
        // Imported test tool payloads must first pass the normal active retention
        // writer, before a physical attempt owns the source range. Otherwise
        // the first running publication structurally reconciles that raw fixture.
        if ordinaryRows != nil {
            session.runState = .running
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
        }
        session.runState = .completed
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
        owner = session.beginRunAttempt(source: "quiet-reply-test")
        let preparedRevision = session.sourceItemsRevision
        session.runState = .running
        if ordinaryRows != nil { XCTAssertEqual(session.sourceItemsRevision, preparedRevision, "Imported fixture must be normalized before opening an attempt") }
        endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        if routine { session.quietLedger.markRoutineWake(owner: owner, wakeID: wakeID) }
    }

    /// Use the actual window manager and existing workspace-adoption owner BEFORE
    /// creating/binding/beginning the session. A VM-only endpoint manager does not
    /// establish the pane owner needed by window readers and published hydration.
    static func assembled(agent: AgentProviderKind = .claudeCode, routine: Bool = true) async throws -> AgentQuietReplyFixture {
        let tabID = UUID()
        let window: WindowState = await MainActor.run { WindowState() }
        await { @MainActor in
            let manager = window.workspaceManager
            let vm = window.agentModeViewModel
            await manager.awaitInitialized()
            let model = WorkspaceModel(name: "W4 assembled fake", repoPaths: [], ephemeralFlag: true, composeTabs: [ComposeTabState(id: tabID, name: "T1")], activeComposeTabID: tabID)
            manager.workspaces = [model]
            manager.activeWorkspace = model
            vm.workspaceManager = manager
            window.promptManager.loadComposeTabsFromWorkspace(model, syncPromptText: false)
            let adoption = vm.test_receiveWorkspaceSwitchNotification(model)
            await vm.test_handleWorkspaceSwitch(model, owner: adoption)
            await vm.test_waitForSessionListCacheRefresh()
            vm.test_setCurrentTabIDOverride(tabID)
            XCTAssertEqual(vm.currentPaneOwner?.workspaceID, model.id)
        }()
        return try await AgentQuietReplyFixture(routine: routine, preparedWindow: window, preparedTabID: tabID, agent: agent)
    }

    func beginNextAttempt() {
        XCTAssertFalse(session.runState.isActive)
        session.installRunID(UUID())
        owner = session.beginRunAttempt(source: "quiet-reply-test")
        session.runState = .running
        wakeID = UUID()
    }

    /// Streams the reply into one row in two pieces.
    @discardableResult
    func appendReply(_ text: String = AgentQuietCheckInMode.token, midway: () -> Void = {}) throws -> UUID {
        let head = String(text.prefix(text.count / 2))
        session.noteAcceptedStream(.init(type: "content", text: head), owner: owner)
        var row = AgentChatItem.assistant(head, sequenceIndex: session.nextSequenceIndex)
        row.isStreaming = true
        session.appendItem(row)
        midway()
        session.noteAcceptedStream(.init(type: "content", text: String(text.dropFirst(head.count))), owner: owner)
        let index = try XCTUnwrap(session.items.lastIndex { $0.id == row.id })
        session.mutateItem(at: index) {
            $0.text = text
            $0.isStreaming = false
        }
        return row.id
    }

    /// Display tests start at the ordered session ingress. The runner suite owns the terminal drains.
    @discardableResult
    func appendACPReply(midway: () -> Void = {}) throws -> UUID {
        try session.quietLedger.noteACPProviderInputHandoff(
            owner: owner, runID: XCTUnwrap(session.runID), tracker: ObjectIdentifier(self), controller: ObjectIdentifier(session), drainGeneration: 0
        )
        let id = try appendReply(midway: midway)
        endAntigravityTurn()
        XCTAssertNotNil(session.quietDisplayCandidate)
        return id
    }

    func endAntigravityTurn() {
        var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: "end_turn")
        stop.antigravityQuietEvidence = .idleStartEndTurn
        session.noteAcceptedStream(stop, owner: owner)
    }

    func seal() -> AgentRunQuietFacts? {
        session.sealQuietCheckIn(owner: owner, terminalState: .completed, normal: true, hasSuccessor: false)
        return session.quietLedger.facts
    }
}
