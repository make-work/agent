import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

/// Small source/lifecycle fixture for pure `AgentRunQuietLedger` tests.
@MainActor
private struct AgentQuietCheckInFixture {
    var ledger = AgentRunQuietLedger()
    let owner = AgentRunOwnership(binding: AgentRunBindingIdentity(tabID: UUID(), persistentSessionID: UUID(), persistentBindingGeneration: UUID()))
    let wakeID = UUID()
    let startKey = 10

    mutating func begin(provider: AgentSessionLinkPromptProviderContext = .codexExec, routine: Bool = true) {
        ledger.begin(owner: owner, startKey: startKey, provider: provider)
        if routine { ledger.markRoutineWake(owner: owner, wakeID: wakeID) }
    }

    /// Pure ledger tests explicitly enter/accept a body and provide its exact canonical
    /// invocation. This is not a replacement classifier or automatic silence eligibility.
    mutating func declarationRows(owner target: AgentRunOwnership? = nil, startKey: Int? = nil) throws -> [AgentChatItem] {
        let target = target ?? owner
        let endpoint = try DomainAgentSessionLinkEndpointIdentity(windowID: 1, workspaceID: UUID(), tabID: target.binding.tabID, sessionID: XCTUnwrap(target.binding.persistentSessionID), persistentBindingGeneration: XCTUnwrap(target.binding.persistentBindingGeneration), bindingTransitionGeneration: target.binding.bindingTransitionGeneration)
        let invocation = UUID(), runID = UUID()
        let eligible = ledger.candidateStartKey(owner: target) != nil
        XCTAssertTrue(ledger.enterDeclarationBody(owner: target, hostInvocationID: invocation))
        XCTAssertEqual(ledger.acceptDeclarationBody(owner: target, hostInvocationID: invocation, wakeID: ledger.routineWakeID(owner: target) ?? wakeID, origin: .init(endpoint: endpoint, runID: runID, runAttemptID: target.attemptID), currentEndpoint: endpoint, currentRunID: runID), eligible)
        let start = startKey ?? self.startKey
        return [.toolCall(name: "self_noop", invocationID: invocation, argsJSON: "{}", sequenceIndex: start), .toolResult(name: "self_noop", invocationID: invocation, resultJSON: "{\"result\":\"done\"}", isError: false, sequenceIndex: start + 1)]
    }

    mutating func sealDeclaration() throws -> AgentRunQuietLedger.Seal? {
        let rows = try declarationRows()
        return seal(rows)
    }

    func rows(_ texts: [String], kind: AgentChatItemKind = .assistant) -> [AgentChatItem] {
        texts.enumerated().map { offset, text in
            AgentChatItem(kind: kind, text: text, sequenceIndex: startKey + offset)
        }
    }

    @discardableResult
    mutating func seal(
        _ rows: [AgentChatItem] = [],
        state: AgentSessionRunState = .completed,
        normal: Bool = true,
        successor: Bool = false,
        complete: Bool = true
    ) -> AgentRunQuietLedger.Seal? {
        ledger.settle(
            owner: owner,
            terminalState: state,
            classifiesQuietCheckIn: normal,
            hasSuccessor: successor,
            endKey: rows.last?.sequenceIndex ?? startKey - 1,
            rangeIsComplete: complete,
            rows: rows
        )
    }
}

final class AgentRunQuietLedgerTests: XCTestCase {
    @MainActor
    private func declaration(
        _ fault: String = "",
        beforeBody: ((inout AgentQuietCheckInFixture) -> Void)? = nil,
        beforeNative: ((inout AgentQuietCheckInFixture) -> Void)? = nil,
        beforeStop: ((inout AgentQuietCheckInFixture) -> Void)? = nil
    ) throws -> (AgentQuietCheckInFixture, AgentChatItem) {
        var f = AgentQuietCheckInFixture()
        let owner = f.owner, run = UUID(), host = UUID(), native = UUID(), connection = UUID()
        let endpoint = try DomainAgentSessionLinkEndpointIdentity(
            windowID: 1, workspaceID: UUID(), tabID: owner.binding.tabID,
            sessionID: XCTUnwrap(owner.binding.persistentSessionID), persistentBindingGeneration: owner.binding.persistentBindingGeneration,
            bindingTransitionGeneration: owner.binding.bindingTransitionGeneration
        )
        let baseline = AgentRunQuietLedger.Baseline(turnID: UUID(), local: .init(completedAt: Date()), sourceRevision: 3)
        f.ledger.begin(owner: owner, startKey: f.startKey, provider: .antigravity, baseline: baseline)
        f.ledger.recordPhysicalDispatch(
            owner: owner, wakeID: f.wakeID, routineQuietMode: .selfNoopTool,
            alreadyAcquired: false, sourceRevision: fault == "revision" ? 4 : 3
        )
        if fault != "no-route" {
            f.ledger.bindACPCatalogRoute(owner: owner, wakeID: f.wakeID, runID: run, endpoint: endpoint, connectionID: connection)
        }
        let identity = ObjectIdentifier(self)
        func input() {
            f.ledger.noteACPProviderInputHandoff(owner: owner, runID: run, tracker: identity, controller: identity, drainGeneration: 0)
        }
        input()
        if fault == "repeat" { input() }
        let output = #"{"result":"done"}"#
        func tracker(_ result: String?) {
            f.ledger.observeACPHost(
                owner: owner, invocationID: result != nil && fault == "other-host" ? UUID() : host,
                windowID: fault == "route" ? 2 : 1, connectionID: fault == "connection" ? run : connection,
                exact: result == nil || result == output, result: result
            )
        }
        if fault != "missing-request", fault != "lag" { f.ledger.observeACPRequest(owner: owner, kind: .provisionalEmptySelfNoop) }
        if fault == "duplicate-request" { f.ledger.observeACPRequest(owner: owner, kind: .provisionalEmptySelfNoop) }
        if fault != "orphan", fault != "lag" { tracker(nil) }
        if fault != "missing-body" {
            beforeBody?(&f)
            let body = fault == "other-body" ? UUID() : host
            f.ledger.enterDeclarationBody(owner: owner, hostInvocationID: body)
            f.ledger.acceptDeclarationBody(
                owner: owner, hostInvocationID: body, wakeID: f.wakeID,
                origin: .init(endpoint: endpoint, runID: run, runAttemptID: owner.attemptID), currentEndpoint: endpoint, currentRunID: run
            )
            if fault == "duplicate-body" { f.ledger.enterDeclarationBody(owner: owner, hostInvocationID: body) }
        }
        if fault == "lag" {
            XCTAssertEqual(f.ledger.acceptedDeclarationInvocationID(owner: owner), host)
            f.ledger.observeACPRequest(owner: owner, kind: .provisionalEmptySelfNoop)
            tracker(nil)
        }
        if fault != "missing-result" { tracker(fault == "conflict" ? "{}" : output) }
        if fault == "duplicate-result" { tracker(output) }
        beforeNative?(&f)
        func send(_ phase: AIStreamResult.AntigravityToolEvidence.Phase, start: Bool = false, raw: String = "\u{e9}") {
            var result = AIStreamResult(
                type: start ? "tool_call" : "tool_result", text: nil,
                toolName: start ? "mcp__RepoPromptCE__self_noop" : "tool", toolInvocationID: native
            )
            result.antigravityToolEvidence = .selfNoop(rawID: Data(raw.utf8), invocationID: native, phase: phase, hasQualifiedName: start)
            f.ledger.noteAcceptedStream(result, owner: owner)
        }
        if fault != "orphan-native" { send(.start(.pending), start: true) }
        if fault == "duplicate-start" { send(.start(.pending), start: true) }
        var row = AgentChatItem.toolCall(name: "self_noop", invocationID: native, argsJSON: nil, sequenceIndex: f.startKey)
        if fault != "unbound", fault != "orphan-native" { f.ledger.bindACPRow(owner: owner, item: row) }
        send(.update(.inProgress))
        if fault == "regression" { send(.update(.pending)) }
        if fault != "no-finish" { send(.completed(hasAcknowledgement: false), raw: fault == "bytes" ? "e\u{301}" : "\u{e9}") }
        if fault == "duplicate-finish" { send(.completed(hasAcknowledgement: false)) }
        beforeStop?(&f)
        var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: fault == "bad-stop" ? "cancelled" : "end_turn")
        stop.antigravityQuietEvidence = .idleStartEndTurn
        if fault != "no-stop" { f.ledger.noteAcceptedStream(stop, owner: owner) }
        row.kind = .toolResult
        row.toolIsError = false
        row.text = output
        row.toolResultJSON = output
        return (f, row)
    }

    @MainActor
    func testAntigravityRequiresBothClosedStreamsOnOneInput() throws {
        let cases: [(String, AgentRunQuietLedger.Veto?)] = [
            ("", nil), ("lag", nil), ("no-route", .dispatch), ("connection", .hostTool), ("revision", .dispatch), ("repeat", .repeatedInput), ("duplicate-request", .hostRequest),
            ("missing-request", .hostTool), ("missing-body", .hostTool), ("other-body", .declaration), ("route", .hostTool),
            ("duplicate-body", .declaration), ("other-host", .hostTool), ("orphan", .hostTool), ("duplicate-result", .hostTool),
            ("conflict", .hostTool), ("bad-stop", .nativeSequence), ("missing-result", nil), ("no-stop", nil), ("unbound", nil),
            ("orphan-native", .nativeSequence), ("duplicate-start", .nativeSequence), ("bytes", .nativeSequence),
            ("regression", .nativeSequence), ("no-finish", .nativeSequence), ("duplicate-finish", .tool)
        ]
        for (fault, veto) in cases {
            let (proved, row) = try declaration(fault)
            var f = proved
            XCTAssertEqual(f.ledger.firstVeto(owner: f.owner), veto, fault)
            XCTAssertEqual(f.seal([row])?.isQuiet, fault.isEmpty || fault == "lag", fault)
            XCTAssertEqual(f.ledger.facts, .init(settledThrough: 1, ordinaryThrough: fault.isEmpty || fault == "lag" ? 0 : 1), fault)
        }
    }

    @MainActor
    func testAntigravityEvenDiscardedOrReplacedContentVetoes() throws {
        let (proved, row) = try declaration()
        for type in ["content", "final_content"] {
            for text in ["", " ", "\u{200B}", "[rp:noop]", "[rp:", "noop]", "\"[rp:noop]\"", "[rp:noop][rp:noop]", "[rp:noop] Warning", "Noted."] {
                // Leading content before host self_noop acceptance vetoes immediately, even if later replaced by empty text.
                let (provedLeading, leadingRow) = try declaration(beforeBody: { fixture in
                    fixture.ledger.noteAcceptedStream(.init(type: type, text: text), owner: fixture.owner)
                    fixture.ledger.noteAcceptedStream(.init(type: "final_content", text: ""), owner: fixture.owner)
                })
                var leading = provedLeading
                XCTAssertEqual(leading.ledger.firstVeto(owner: leading.owner), text.isEmpty ? nil : .assistantText, type)
                XCTAssertEqual(leading.seal([leadingRow])?.isQuiet, text.isEmpty, type)

                // Host-first acceptance followed by ACP leading content/whitespace before native tool completion still vetoes.
                let (provedHostFirst, hostFirstRow) = try declaration(beforeNative: { fixture in
                    fixture.ledger.noteAcceptedStream(.init(type: type, text: text), owner: fixture.owner)
                    fixture.ledger.noteAcceptedStream(.init(type: "final_content", text: ""), owner: fixture.owner)
                })
                var hostFirst = provedHostFirst
                XCTAssertEqual(hostFirst.ledger.firstVeto(owner: hostFirst.owner), text.isEmpty ? nil : .assistantText, type)
                XCTAssertEqual(hostFirst.seal([hostFirstRow])?.isQuiet, text.isEmpty, type)

                // Realistic pre-stop closing content after both host acceptance and native tool completion certifies quietly.
                let (provedClosing, closingRow) = try declaration(beforeStop: { fixture in
                    fixture.ledger.noteAcceptedStream(.init(type: type, text: text), owner: fixture.owner)
                    fixture.ledger.noteAcceptedStream(.init(type: "final_content", text: ""), owner: fixture.owner)
                })
                var closing = provedClosing
                XCTAssertNil(closing.ledger.firstVeto(owner: closing.owner), type)
                XCTAssertEqual(closing.seal([closingRow, AgentChatItem(kind: .assistant, text: text, sequenceIndex: 11)])?.isQuiet, true, type)

                // Post-stop content arriving after end_turn still vetoes.
                var postStop = proved
                postStop.ledger.noteAcceptedStream(.init(type: type, text: text), owner: postStop.owner)
                XCTAssertEqual(postStop.ledger.firstVeto(owner: postStop.owner), text.isEmpty ? nil : .assistantText, type)
                XCTAssertEqual(postStop.seal([row])?.isQuiet, text.isEmpty, type)
            }
        }
        for type in ["tool_call", "tool_result", "tool_progress", "event", "error", "system"] {
            var f = proved
            f.ledger.noteAcceptedStream(.init(type: type, text: "Agent cancelled"), owner: f.owner)
            XCTAssertEqual(f.seal([row])?.isQuiet, false, type)
        }
    }

    @MainActor
    func testAntigravityRangeRejectsCorruptionAndHandlesLargeSuffix() throws {
        let (proved, row) = try declaration()
        for variant in [
            "large",
            "valid",
            "assistant",
            "inline",
            "leading-assistant",
            "leading-inline",
            "streaming",
            "gap",
            "duplicate",
            "marker",
            "tool",
            "metadata",
            "stamp",
            "args",
            "result",
            "error",
            "stray",
            "wrong-id",
            "successor"
        ] {
            var f = proved
            var rows = [row, AgentChatItem(kind: .thinking, text: "thought", sequenceIndex: 11)]
            switch variant {
            case "large":
                rows += (12 ... 10012).map { AgentChatItem(kind: .thinking, text: "thought", sequenceIndex: $0) }
            case "streaming": rows[0].isStreaming = true
            case "gap": rows[1].sequenceIndex += 1
            case "duplicate": rows[1] = .init(id: row.id, kind: .thinking, text: "", sequenceIndex: 11)
            case "marker":
                let marker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: 12)
                XCTAssertTrue(f.ledger.registerHostMarker(marker))
                rows.append(marker)
            case "tool": rows.append(.toolCall(name: "self_noop", invocationID: row.toolInvocationID, argsJSON: "{}", sequenceIndex: 12))
            case "metadata": rows[0].dispatchedProviderText = "foreign"
            case "stamp": rows[0].quietCheckInWakeID = UUID()
            case "args": rows[0].toolArgsJSON = #"{"extra":1}"#
            case "result": rows[0].toolResultJSON = "{}"
            case "error": rows[0].toolIsError = true
            case "stray": rows[1].toolInvocationID = UUID()
            case "assistant": rows[1].kind = .assistant
            case "inline": rows[1].kind = .assistantInline
            case "leading-assistant":
                var shifted = row
                shifted.sequenceIndex = 11
                rows = [AgentChatItem(kind: .assistant, text: "Before", sequenceIndex: 10), shifted]
            case "leading-inline":
                var shifted = row
                shifted.sequenceIndex = 11
                rows = [AgentChatItem(kind: .assistantInline, text: "Before", sequenceIndex: 10), shifted]
            case "wrong-id": rows[0].toolInvocationID = UUID()
            default: break
            }
            XCTAssertEqual(f.seal(rows, successor: variant == "successor")?.isQuiet, ["large", "valid", "assistant", "inline"].contains(variant), variant)
        }
    }

    @MainActor
    func testQuietAndOrdinaryClosuresAdvanceCheckedAggregateFactsOnce() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = try fixture.declarationRows()
        let seal = fixture.seal(rows)
        XCTAssertEqual(seal?.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 0))
        XCTAssertEqual(fixture.seal(fixture.rows(["later prose"])), seal)
        XCTAssertTrue(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: fixture.owner))
        XCTAssertFalse(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: fixture.owner))
        XCTAssertNil(fixture.seal(rows))
        XCTAssertEqual(fixture.ledger.facts, seal?.facts)

        let successor = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: successor, startKey: 20, provider: .codexExec)
        XCTAssertTrue(fixture.ledger.end(owner: successor, authoritativeOwner: successor))
        XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
        let third = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: third, startKey: 30, provider: .codexExec)
        fixture.ledger.markRoutineWake(owner: third, wakeID: UUID())
        _ = fixture.ledger.settle(
            owner: third, terminalState: .completed, classifiesQuietCheckIn: true,
            endKey: 29, rangeIsComplete: true, rows: [AgentChatItem]()
        )
        XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 3, ordinaryThrough: 3), "An undeclared silent third close remains ordinary")
    }

    @MainActor
    func testDeclarationRangeRequiresCompleteOrderedUniqueAllocatedRows() throws {
        for corruption in ["none", "lost-prefix", "lost-tail", "reordered", "duplicate-identity", "streaming"] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            var rows = try fixture.declarationRows()
            switch corruption {
            case "lost-prefix": rows.removeFirst()
            case "lost-tail": rows.removeLast()
            case "reordered": rows.reverse()
            case "duplicate-identity":
                rows[1] = AgentChatItem(id: rows[0].id, timestamp: rows[1].timestamp, kind: .toolResult, text: rows[1].text, toolName: rows[1].toolName, toolInvocationID: rows[1].toolInvocationID, toolResultJSON: rows[1].toolResultJSON, toolIsError: false, sequenceIndex: 11)
            case "streaming": rows[1].isStreaming = true
            default: break
            }
            let seal = fixture.ledger.settle(owner: fixture.owner, terminalState: .completed, classifiesQuietCheckIn: true, endKey: 11, rangeIsComplete: true, rows: rows)
            XCTAssertEqual(seal?.isQuiet, corruption == "none", corruption)
        }
    }

    @MainActor
    func testDeclarationMarkerRequiresPositiveRegistrationAndCanonicalSource() throws {
        for variant in ["valid", "unregistered", "changed-text", "changed-kind", "forged-identity"] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let declared = try fixture.declarationRows()
            var marker = AgentChatItem.laneUpdateAutoWake(wakeID: fixture.wakeID, acceptedAt: Date(timeIntervalSince1970: 1), sequenceIndex: 12)
            if variant != "unregistered" { XCTAssertTrue(fixture.ledger.registerHostMarker(marker)) }
            switch variant {
            case "changed-text": marker.text += " changed"
            case "changed-kind": marker.kind = .user
            case "forged-identity": marker = AgentChatItem(kind: .system, text: marker.text, sequenceIndex: 12)
            default: break
            }
            XCTAssertEqual(fixture.seal(declared + [marker])?.isQuiet, variant == "valid", variant)
        }
    }

    @MainActor
    func testMissingBeginNeedsAuthoritativeEndAndCannotProveQuiet() {
        var fixture = AgentQuietCheckInFixture()
        XCTAssertNil(fixture.seal())
        fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: fixture.wakeID)
        XCTAssertFalse(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: nil))
        XCTAssertEqual(fixture.ledger.facts, .zero)
        XCTAssertTrue(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: fixture.owner))
        XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertFalse(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: fixture.owner))
        XCTAssertTrue(fixture.ledger.hiddenSourceIDs.isEmpty)
    }

    @MainActor
    func testStaleOwnerAndBindingMarksEndsAndSealsCannotMutateSuccessor() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let stale = AgentRunOwnership(
            attemptID: fixture.owner.attemptID,
            binding: AgentRunBindingIdentity(tabID: fixture.owner.binding.tabID, persistentSessionID: fixture.owner.binding.persistentSessionID)
        )
        fixture.ledger.noteOccurrence(owner: stale)
        fixture.ledger.invalidateRange(owner: stale)
        fixture.ledger.markRoutineWake(owner: stale, wakeID: UUID())
        XCTAssertFalse(fixture.ledger.end(owner: stale, authoritativeOwner: fixture.owner))
        XCTAssertNil(fixture.ledger.settle(
            owner: stale, terminalState: .completed, classifiesQuietCheckIn: true,
            endKey: 9, rangeIsComplete: true, rows: [AgentChatItem]()
        ))
        XCTAssertEqual(try fixture.sealDeclaration()?.isQuiet, true)
        let successor = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: successor, startKey: 10, provider: .claudeCode)
        fixture.ledger.markRoutineWake(owner: successor, wakeID: UUID())
        fixture.ledger.noteOccurrence(owner: fixture.owner)
        XCTAssertFalse(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: successor))
        XCTAssertNil(fixture.seal())
        let successorRows = try fixture.declarationRows(owner: successor)
        let result = try fixture.ledger.settle(
            owner: successor, terminalState: .completed, classifiesQuietCheckIn: true,
            endKey: XCTUnwrap(successorRows.last?.sequenceIndex), rangeIsComplete: true, rows: successorRows
        )
        XCTAssertEqual(result?.isQuiet, true)
        XCTAssertEqual(result?.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 0))
    }

    @MainActor
    func testAbandonedPredecessorIsOrdinaryButSealedPredecessorIsNotRecounted() throws {
        for sealed in [false, true] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            if sealed { XCTAssertEqual(try fixture.sealDeclaration()?.isQuiet, true) }
            let successor = AgentRunOwnership(binding: fixture.owner.binding)
            fixture.ledger.begin(owner: successor, startKey: 10, provider: .claudeCode)
            XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: sealed ? 0 : 1))
            XCTAssertTrue(fixture.ledger.end(owner: successor, authoritativeOwner: successor))
            XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
        }
    }

    @MainActor
    func testAcceptedOccurrenceIsInsertOnlyAcrossRepeatedBeginAndPhysicalMarks() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin(routine: false)
        fixture.ledger.noteOccurrence(owner: fixture.owner)
        fixture.begin()
        fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: fixture.wakeID)
        XCTAssertEqual(try fixture.sealDeclaration()?.isQuiet, false)
        XCTAssertTrue(fixture.ledger.hiddenSourceIDs.isEmpty)
    }

    @MainActor
    func testPhysicalMarkAbsentConflictingAndSameWakeReentry() throws {
        for variant in 0 ..< 3 {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin(routine: variant != 0)
            if variant == 1 { fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: UUID()) }
            if variant == 2 { fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: fixture.wakeID) }
            XCTAssertEqual(try fixture.sealDeclaration()?.isQuiet, variant == 2)
        }
    }

    @MainActor
    func testDefaultFalseNormalProofTerminalStateSuccessorAndRangeVetoes() throws {
        for state in [AgentSessionRunState.cancelled, .failed, .running, .waitingForUser, .idle] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let rows = try fixture.declarationRows()
            XCTAssertEqual(fixture.seal(rows, state: state)?.isQuiet, false, state.rawValue)
        }
        for variant in 0 ..< 4 {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let rows = try fixture.declarationRows()
            if variant == 3 { fixture.ledger.invalidateRange(owner: fixture.owner) }
            XCTAssertEqual(fixture.seal(rows, normal: variant != 0, successor: variant == 1, complete: variant != 2)?.isQuiet, false)
        }
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let declared = try fixture.declarationRows()
        let defaulted = try fixture.ledger.settle(
            owner: fixture.owner, terminalState: .completed, endKey: XCTUnwrap(declared.last?.sequenceIndex),
            rangeIsComplete: true, rows: declared
        )
        XCTAssertEqual(defaulted?.isQuiet, false)
    }

    @MainActor
    func testSealIsImmutableAgainstLateInputMarksRangeLossAndDuplicateBarrier() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = try fixture.declarationRows()
        let original = fixture.seal(rows)
        let hidden = fixture.ledger.hiddenSourceIDs
        XCTAssertFalse(fixture.ledger.isOpen(owner: fixture.owner))
        fixture.ledger.noteOccurrence(owner: fixture.owner)
        fixture.ledger.invalidateRange(owner: fixture.owner)
        fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: UUID())
        XCTAssertEqual(fixture.seal(state: .failed, normal: false, successor: true, complete: false), original)
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, hidden)
    }

    @MainActor
    func testCapturedActiveStatusUsesOpeningFactsAndTerminalStatusUsesSealBeforeEnd() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let opening = fixture.ledger.facts
        let sealed = try fixture.sealDeclaration()
        for state in [AgentSessionRunState.running, .waitingForUser, .waitingForApproval, .waitingForQuestion] {
            XCTAssertEqual(fixture.ledger.sourceFacts(owner: fixture.owner, capturedState: state), opening)
        }
        for state in [AgentSessionRunState.completed, .idle, .cancelled, .failed] {
            XCTAssertEqual(fixture.ledger.sourceFacts(owner: fixture.owner, capturedState: state), sealed?.facts)
        }
        XCTAssertNil(fixture.ledger.sourceFacts(owner: nil, capturedState: .running))
        let successor = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: successor, startKey: 10, provider: .codexExec)
        XCTAssertEqual(fixture.ledger.sourceFacts(owner: successor, capturedState: .running), sealed?.facts)
    }

    @MainActor
    func testExhaustionStaysUnknownWithoutWrappingResetOrQuietProjection() throws {
        XCTAssertNil(AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 3))
        var fixture = AgentQuietCheckInFixture()
        fixture.ledger = try AgentRunQuietLedger(initialFacts: XCTUnwrap(AgentRunQuietFacts(settledThrough: UInt64.max - 1, ordinaryThrough: 7)))
        fixture.begin()
        XCTAssertEqual(try fixture.sealDeclaration()?.facts, AgentRunQuietFacts(settledThrough: UInt64.max, ordinaryThrough: 7))
        let priorHidden = fixture.ledger.hiddenSourceIDs
        let successor = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: successor, startKey: 20, provider: .claudeCode)
        fixture.ledger.markRoutineWake(owner: successor, wakeID: UUID())
        XCTAssertNil(fixture.ledger.facts)
        let result = fixture.ledger.settle(
            owner: successor, terminalState: .completed, classifiesQuietCheckIn: true,
            endKey: 19, rangeIsComplete: true, rows: [AgentChatItem]()
        )
        XCTAssertEqual(result?.isQuiet, false)
        XCTAssertNil(result?.facts)
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, priorHidden)
        XCTAssertTrue(fixture.ledger.end(owner: successor, authoritativeOwner: successor))
        let untracked = AgentRunOwnership(binding: fixture.owner.binding)
        XCTAssertTrue(fixture.ledger.end(owner: untracked, authoritativeOwner: untracked))
        fixture.ledger.discardSourceProof(isMaterialized: { _ in false })
        XCTAssertNil(fixture.ledger.facts)
    }

    @MainActor
    func testPendingMarkerSurvivesEndAndUnrelatedRetirementUntilProducerNoCallOrMaterialization() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = try fixture.declarationRows()
        XCTAssertEqual(fixture.seal(rows)?.isQuiet, true)
        XCTAssertTrue(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: fixture.owner))
        // Actual row retirement is not a census of IDs missing from the working suffix.
        fixture.ledger.retireSourceIDs([rows[0].id])
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, [fixture.wakeID])
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: fixture.wakeID, acceptedAt: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(fixture.ledger.registerHostMarker(marker))
        XCTAssertFalse(fixture.ledger.registerHostMarker(marker))
        fixture.ledger.retireUnmaterializedWake(fixture.wakeID)
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, [fixture.wakeID])
        fixture.ledger.retireSourceIDs([fixture.wakeID])
        XCTAssertTrue(fixture.ledger.hiddenSourceIDs.isEmpty)
        XCTAssertTrue(fixture.ledger.hostMarkerIDs.isEmpty)

        var neverAccepted = AgentQuietCheckInFixture()
        neverAccepted.begin()
        _ = neverAccepted.seal()
        neverAccepted.ledger.retireUnmaterializedWake(neverAccepted.wakeID)
        XCTAssertTrue(neverAccepted.ledger.hiddenSourceIDs.isEmpty)
    }

    @MainActor
    func testDiscardingMaterializedLiveProofKeepsFactsAndInvalidatesOpenRange() throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = try fixture.declarationRows()
        _ = fixture.seal(rows)
        let settled = fixture.ledger.facts
        let materializedIDs = Set(rows.map(\.id))
        fixture.ledger.discardSourceProof(isMaterialized: materializedIDs.contains)
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, [fixture.wakeID])
        XCTAssertEqual(fixture.ledger.facts, settled)
        XCTAssertEqual(fixture.seal()?.facts, settled)
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, [fixture.wakeID])
        let successor = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: successor, startKey: 20, provider: .codexExec)
        fixture.ledger.markRoutineWake(owner: successor, wakeID: UUID())
        fixture.ledger.discardSourceProof(isMaterialized: { _ in false })
        let result = fixture.ledger.settle(
            owner: successor, terminalState: .completed, classifiesQuietCheckIn: true,
            endKey: 19, rangeIsComplete: true, rows: [AgentChatItem]()
        )
        XCTAssertEqual(result?.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
        XCTAssertEqual(result?.isQuiet, false)
    }
}

extension AgentRunQuietLedgerTests {
    @MainActor
    func testProducerCompletionBeforeAndAfterSealRetiresOnlyUnmaterializedMarker() throws {
        for beforeSeal in [false, true] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let rows = try fixture.declarationRows()
            if beforeSeal { fixture.ledger.retireUnmaterializedWake(fixture.wakeID) }
            XCTAssertTrue(fixture.seal(rows)?.isQuiet == true)
            if !beforeSeal { fixture.ledger.retireUnmaterializedWake(fixture.wakeID) }
            XCTAssertTrue(fixture.ledger.hiddenSourceIDs.isEmpty, "Only the session stamp owner owns materialized row omission; the ledger owns the pending marker")
        }
        var materialized = AgentQuietCheckInFixture()
        materialized.begin()
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: materialized.wakeID, acceptedAt: Date(), sequenceIndex: 10)
        XCTAssertTrue(materialized.ledger.registerHostMarker(marker))
        let declared = try materialized.declarationRows(startKey: 11)
        XCTAssertTrue(materialized.seal([marker] + declared)?.isQuiet == true)
        materialized.ledger.retireUnmaterializedWake(materialized.wakeID)
        XCTAssertTrue(materialized.ledger.hiddenSourceIDs.contains(marker.id))
    }

    @MainActor
    func testPriorOrdinaryPhysicalDispatchAndDistinctWakeCannotGainRoutineOrigin() throws {
        for ordinary in [true, false] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin(routine: false)
            fixture.ledger.recordPhysicalDispatch(owner: fixture.owner, wakeID: UUID(), routineQuietMode: ordinary ? nil : .selfNoopTool, alreadyAcquired: false)
            fixture.ledger.recordPhysicalDispatch(owner: fixture.owner, wakeID: fixture.wakeID, routineQuietMode: .selfNoopTool, alreadyAcquired: false)
            XCTAssertFalse(try fixture.sealDeclaration()?.isQuiet == true)
        }
    }
}
