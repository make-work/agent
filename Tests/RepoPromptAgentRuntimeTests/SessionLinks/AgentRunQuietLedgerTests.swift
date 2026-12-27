import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

/// Small source/lifecycle fixture for pure `AgentRunQuietLedger` tests.
@AgentSessionActor
private struct AgentQuietCheckInFixture {
    var ledger = AgentRunQuietLedger()
    let owner = AgentRunOwnership(binding: AgentRunBindingIdentity(tabID: UUID(), persistentSessionID: UUID(), persistentBindingGeneration: UUID()))
    let wakeID = UUID()
    let startKey = 10

    mutating func begin(provider: AgentSessionLinkPromptProviderContext = .codexExec, routine: Bool = true) {
        ledger.begin(
            owner: owner, startKey: startKey, provider: provider,
            baseline: .init(turnID: UUID(), local: .init(completedAt: Date()), sourceRevision: 3)
        )
        guard routine else { return }
        ledger.markRoutineWake(owner: owner, wakeID: wakeID)
        if provider == .antigravity { handOffACPInput() }
    }

    mutating func handOffACPInput() {
        let identity = ObjectIdentifier(AgentRunQuietLedgerTests.self)
        ledger.noteACPProviderInputHandoff(owner: owner, runID: wakeID, tracker: identity, controller: identity, drainGeneration: 0)
    }

    mutating func stream(_ texts: [String], type: String = "content") {
        for text in texts {
            ledger.noteAcceptedStream(.init(type: type, text: text), owner: owner)
        }
    }

    mutating func endTurn(_ reason: String = "end_turn") {
        var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: reason)
        stop.antigravityQuietEvidence = .idleStartEndTurn
        ledger.noteAcceptedStream(stop, owner: owner)
    }

    /// The finished rows of a reply that spells only the closing token.
    func tokenRows(startKey: Int? = nil) -> [AgentChatItem] {
        let start = startKey ?? self.startKey
        return [
            AgentChatItem(kind: .thinking, text: "Nothing changed.", sequenceIndex: start),
            AgentChatItem(kind: .assistant, text: "[rp:noop]", sequenceIndex: start + 1)
        ]
    }

    mutating func sealToken() -> AgentRunQuietLedger.Seal? {
        seal(tokenRows())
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
    private static let providers: [AgentSessionLinkPromptProviderContext] = [.antigravity, .claudeCode, .codexExec]

    @AgentSessionActor
    func testExactTokenAloneCertifiesForEveryProvider() async {
        let replies = [["[rp:noop]"], ["[", "rp:no", "op]"], [" \t", "[rp:noop]", "\r\n"], [" \t[rp:", "noop]\r\n"]]
        for provider in Self.providers {
            for (index, chunks) in replies.enumerated() {
                for hasFinalMessage in [false, true] {
                    var fixture = AgentQuietCheckInFixture()
                    fixture.begin(provider: provider)
                    fixture.stream(["", ""])
                    fixture.stream(chunks)
                    if hasFinalMessage { fixture.stream([chunks.joined()], type: "final_content") }
                    XCTAssertNotNil(fixture.ledger.displayCandidate)
                    if provider == .antigravity { fixture.endTurn() }
                    let seal = fixture.seal(fixture.rows(chunks))
                    XCTAssertEqual(seal?.isQuiet, true, "\(provider) reply \(index)")
                    XCTAssertEqual(seal?.facts, .init(settledThrough: 1, ordinaryThrough: 0))
                }
            }
        }
    }

    @AgentSessionActor
    func testAnyOtherReplyStaysOrdinaryInBothStreamAndFinishedRows() async {
        let replies = [
            ["[rp:noop]Dropping the closing token."], ["Done. [rp:noop]"], ["[rp:noop] Done"], ["[rp:noop]."], ["`[rp:noop]`"],
            ["[rp:noop][rp:noop]"], ["[rp:noop]", "[rp:noop]"], ["[RP:NOOP]"], ["[rp: noop]"], ["[rp:", " ", "noop]"],
            ["\u{00A0}[rp:noop]"], ["[rp:noop]\u{200B}"], ["［rp:noop］"]
        ]
        for provider in Self.providers {
            for chunks in replies {
                var streamed = AgentQuietCheckInFixture()
                streamed.begin(provider: provider)
                streamed.stream(chunks)
                XCTAssertEqual(streamed.ledger.firstVeto(owner: streamed.owner), .assistantText, "\(provider) \(chunks)")
                XCTAssertNil(streamed.ledger.displayCandidate, "The live row appears at the first byte that does not match")
                if provider == .antigravity { streamed.endTurn() }
                // The transcript may later drop or replace the text, so correct rows cannot repair it.
                XCTAssertEqual(streamed.sealToken()?.isQuiet, false, "\(provider) \(chunks)")

                var finished = AgentQuietCheckInFixture()
                finished.begin(provider: provider)
                if provider == .antigravity { finished.endTurn() }
                XCTAssertEqual(finished.seal(finished.rows(chunks))?.isQuiet, false, "\(provider) \(chunks)")
            }
            for incomplete in [[], [""], ["[rp:"], [" \n"]] {
                var fixture = AgentQuietCheckInFixture()
                fixture.begin(provider: provider)
                fixture.stream(incomplete)
                XCTAssertNil(fixture.ledger.firstVeto(owner: fixture.owner))
                if provider == .antigravity { fixture.endTurn() }
                XCTAssertEqual(fixture.seal(fixture.rows(incomplete))?.isQuiet, false, "\(provider) \(incomplete)")
            }
        }
    }

    @AgentSessionActor
    func testAuthoritativeMessageCannotHideDifferentStreamedText() async {
        for (streamed, complete) in [("no", "[rp:noop]"), ("[rp:noop]", ""), ("[rp:noop]", "[rp:noop] Done"), ("", "[rp:")] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            fixture.stream([streamed])
            fixture.stream([complete], type: "final_content")
            XCTAssertEqual(fixture.ledger.firstVeto(owner: fixture.owner), .assistantText, "\(streamed) then \(complete)")
            XCTAssertEqual(fixture.sealToken()?.isQuiet, false, "\(streamed) then \(complete)")
        }
    }

    @AgentSessionActor
    func testToolsAndUnrecognisedEventsStayOrdinaryAndNeutralEventsDoNot() async {
        for provider in Self.providers {
            for type in ["tool_call", "tool_result", "tool_progress", "event", "error", "system", "invented"] {
                var fixture = AgentQuietCheckInFixture()
                fixture.begin(provider: provider)
                fixture.ledger.noteAcceptedStream(.init(type: type, text: "Working"), owner: fixture.owner)
                fixture.stream(["[rp:noop]"])
                if provider == .antigravity { fixture.endTurn() }
                XCTAssertEqual(fixture.sealToken()?.isQuiet, false, "\(provider) \(type)")
            }
            // A tool field counts whatever event type carries it.
            for result in [
                AIStreamResult(type: "usage", text: nil, toolName: "read_file"),
                AIStreamResult(type: "content", text: nil, toolInvocationID: UUID()),
                AIStreamResult(type: "reasoning", text: nil, toolArgsJSON: "{}"),
                AIStreamResult(type: "usage", text: nil, toolIsError: false)
            ] {
                var fixture = AgentQuietCheckInFixture()
                fixture.begin(provider: provider)
                fixture.ledger.noteAcceptedStream(result, owner: fixture.owner)
                XCTAssertEqual(fixture.ledger.firstVeto(owner: fixture.owner), .tool, "\(provider) \(result.type)")
            }
            var neutral = AgentQuietCheckInFixture()
            neutral.begin(provider: provider)
            for type in ["reasoning", "usage", "transport_activity"] {
                neutral.ledger.noteAcceptedStream(.init(type: type, text: nil, promptTokens: 7), owner: neutral.owner)
            }
            if provider == .claudeCode {
                var reset = AIStreamResult(type: AIStreamResult.transportActivityType, text: nil)
                reset.providerMessageKind = "system/status"
                neutral.ledger.noteAcceptedStream(reset, owner: neutral.owner)
            }
            XCTAssertNil(neutral.ledger.firstVeto(owner: neutral.owner), provider.rawValue)
        }
    }

    @AgentSessionActor
    func testSealSummaryNamesTheRefusingMessageTypeButNotItsText() async throws {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin(provider: .claudeCode)
        var unknown = AIStreamResult(type: "event", text: "private words")
        unknown.providerMessageKind = "system/future_metadata"
        fixture.ledger.noteAcceptedStream(unknown, owner: fixture.owner)
        fixture.stream(["later"], type: "status")
        XCTAssertEqual(fixture.sealToken()?.isQuiet, false)
        let summary = try XCTUnwrap(fixture.ledger.sealSummary(owner: fixture.owner, normal: false, successor: false, stampAttempted: false))
        XCTAssertTrue(summary.contains("reason=event"), summary)
        XCTAssertTrue(summary.hasSuffix(" kind=system/future_metadata"), summary)
        XCTAssertFalse(summary.contains("private"), summary)
    }

    @AgentSessionActor
    func testAntigravityAlsoNeedsOneOwnedInputAndAnIdleEndTurn() async {
        let cases: [(String, AgentRunQuietLedger.Veto?)] = [
            ("valid", nil), ("no-input", nil), ("no-stop", nil), ("bad-stop", .nativeSequence), ("second-stop", .nativeSequence),
            ("busy-start", .inventory), ("second-input", .repeatedInput), ("owner-lost", .provider),
            ("late-text", .assistantText), ("rejected-tool", .tool), ("rejected-update", .rejectedUpdate)
        ]
        for (variant, veto) in cases {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin(provider: .antigravity, routine: false)
            fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: fixture.wakeID)
            if variant != "no-input" { fixture.handOffACPInput() }
            fixture.stream(["[rp:noop]"])
            switch variant {
            case "bad-stop": fixture.endTurn("cancelled")
            case "busy-start": fixture.stream([""], type: "message_stop")
            case "second-input": fixture.handOffACPInput()
            case "owner-lost": fixture.ledger.invalidateACPInput(owner: fixture.owner)
            case "rejected-tool", "rejected-update":
                var event = AIStreamResult(type: "event", text: nil)
                event.antigravityQuietEvidence = variant == "rejected-tool" ? .rejectedTool : .rejectedUpdate
                fixture.ledger.noteAcceptedStream(event, owner: fixture.owner)
            default: break
            }
            if variant != "no-stop" { fixture.endTurn() }
            if variant == "second-stop" { fixture.endTurn() }
            if variant == "late-text" { fixture.stream([" "]) }
            XCTAssertEqual(fixture.ledger.firstVeto(owner: fixture.owner), veto, variant)
            XCTAssertEqual(fixture.sealToken()?.isQuiet, variant == "valid", variant)
        }
    }

    @AgentSessionActor
    func testFinishedRangeRejectsEverythingExceptThinkingOwnMarkerAndToken() async {
        for variant in [
            "valid", "inline", "large", "streaming", "gap", "duplicate", "foreign-marker", "tool-call", "tool-result", "user", "error",
            "metadata", "stamp", "tool-field", "attachment", "tagged-file", "successor"
        ] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            var rows = fixture.tokenRows()
            switch variant {
            case "inline": rows[1].kind = .assistantInline
            case "large":
                rows = fixture.rows(Array(repeating: "thought", count: 10000), kind: .thinking)
                rows.append(.init(kind: .assistant, text: String(repeating: " ", count: 1_000_000) + "[rp:noop]", sequenceIndex: 10010))
            case "streaming": rows[1].isStreaming = true
            case "gap": rows[1].sequenceIndex += 1
            case "duplicate": rows[1] = .init(id: rows[0].id, kind: .assistant, text: "[rp:noop]", sequenceIndex: 11)
            case "foreign-marker":
                let marker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: 12)
                XCTAssertTrue(fixture.ledger.registerHostMarker(marker))
                rows.append(marker)
            case "tool-call": rows.append(.toolCall(name: "read_file", invocationID: UUID(), argsJSON: "{}", sequenceIndex: 12))
            case "tool-result": rows.append(.toolResult(name: "read_file", invocationID: UUID(), resultJSON: "{}", isError: false, sequenceIndex: 12))
            case "user": rows.append(.user("Wait", sequenceIndex: 12))
            case "error": rows.append(.error("Failed", sequenceIndex: 12))
            case "metadata": rows[1].dispatchedProviderText = "foreign"
            case "stamp": rows[1].quietCheckInWakeID = UUID()
            case "tool-field": rows[0].toolInvocationID = UUID()
            case "attachment": rows[1].attachments = [.init(source: .localFile(path: "/tmp/image.png"))]
            case "tagged-file": rows[1].taggedFileAttachments = [.init(relativePath: "a.swift", displayName: "a.swift")]
            default: break
            }
            XCTAssertEqual(
                fixture.seal(rows, successor: variant == "successor")?.isQuiet, ["valid", "inline", "large"].contains(variant), variant
            )
        }
    }

    @AgentSessionActor
    func testQuietAndOrdinaryClosuresAdvanceCheckedAggregateFactsOnce() async {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = fixture.tokenRows()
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
        XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 3, ordinaryThrough: 3), "A silent close without the token remains ordinary")
    }

    @AgentSessionActor
    func testTokenRangeRequiresCompleteOrderedUniqueAllocatedRows() async {
        for corruption in ["none", "lost-prefix", "lost-tail", "reordered", "duplicate-identity", "streaming"] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            var rows = fixture.tokenRows()
            switch corruption {
            case "lost-prefix": rows.removeFirst()
            case "lost-tail": rows.removeLast()
            case "reordered": rows.reverse()
            case "duplicate-identity":
                rows[1] = AgentChatItem(id: rows[0].id, kind: .assistant, text: rows[1].text, sequenceIndex: 11)
            case "streaming": rows[1].isStreaming = true
            default: break
            }
            let seal = fixture.ledger.settle(owner: fixture.owner, terminalState: .completed, classifiesQuietCheckIn: true, endKey: 11, rangeIsComplete: true, rows: rows)
            XCTAssertEqual(seal?.isQuiet, corruption == "none", corruption)
        }
    }

    @AgentSessionActor
    func testTokenMarkerRequiresPositiveRegistrationAndCanonicalSource() async {
        for variant in ["valid", "unregistered", "changed-text", "changed-kind", "forged-identity"] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let reply = fixture.tokenRows()
            var marker = AgentChatItem.laneUpdateAutoWake(wakeID: fixture.wakeID, acceptedAt: Date(timeIntervalSince1970: 1), sequenceIndex: 12)
            if variant != "unregistered" { XCTAssertTrue(fixture.ledger.registerHostMarker(marker)) }
            switch variant {
            case "changed-text": marker.text += " changed"
            case "changed-kind": marker.kind = .user
            case "forged-identity": marker = AgentChatItem(kind: .system, text: marker.text, sequenceIndex: 12)
            default: break
            }
            XCTAssertEqual(fixture.seal(reply + [marker])?.isQuiet, variant == "valid", variant)
        }
    }

    @AgentSessionActor
    func testMissingBeginNeedsAuthoritativeEndAndCannotProveQuiet() async {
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

    @AgentSessionActor
    func testStaleOwnerAndBindingMarksEndsAndSealsCannotMutateSuccessor() async throws {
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
        XCTAssertEqual(fixture.sealToken()?.isQuiet, true)
        let successor = AgentRunOwnership(binding: fixture.owner.binding)
        fixture.ledger.begin(owner: successor, startKey: 10, provider: .claudeCode)
        fixture.ledger.markRoutineWake(owner: successor, wakeID: UUID())
        fixture.ledger.noteOccurrence(owner: fixture.owner)
        XCTAssertFalse(fixture.ledger.end(owner: fixture.owner, authoritativeOwner: successor))
        XCTAssertNil(fixture.seal())
        let successorRows = fixture.tokenRows()
        let result = try fixture.ledger.settle(
            owner: successor, terminalState: .completed, classifiesQuietCheckIn: true,
            endKey: XCTUnwrap(successorRows.last?.sequenceIndex), rangeIsComplete: true, rows: successorRows
        )
        XCTAssertEqual(result?.isQuiet, true)
        XCTAssertEqual(result?.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 0))
    }

    @AgentSessionActor
    func testAbandonedPredecessorIsOrdinaryButSealedPredecessorIsNotRecounted() async {
        for sealed in [false, true] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            if sealed { XCTAssertEqual(fixture.sealToken()?.isQuiet, true) }
            let successor = AgentRunOwnership(binding: fixture.owner.binding)
            fixture.ledger.begin(owner: successor, startKey: 10, provider: .claudeCode)
            XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: sealed ? 0 : 1))
            XCTAssertTrue(fixture.ledger.end(owner: successor, authoritativeOwner: successor))
            XCTAssertEqual(fixture.ledger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
        }
    }

    @AgentSessionActor
    func testAcceptedOccurrenceIsInsertOnlyAcrossRepeatedBeginAndPhysicalMarks() async {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin(routine: false)
        fixture.ledger.noteOccurrence(owner: fixture.owner)
        fixture.begin()
        fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: fixture.wakeID)
        XCTAssertEqual(fixture.sealToken()?.isQuiet, false)
        XCTAssertTrue(fixture.ledger.hiddenSourceIDs.isEmpty)
    }

    @AgentSessionActor
    func testPhysicalMarkAbsentConflictingAndSameWakeReentry() async {
        for variant in 0 ..< 3 {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin(routine: variant != 0)
            if variant == 1 { fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: UUID()) }
            if variant == 2 { fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: fixture.wakeID) }
            XCTAssertEqual(fixture.sealToken()?.isQuiet, variant == 2)
        }
    }

    @AgentSessionActor
    func testDefaultFalseNormalProofTerminalStateSuccessorAndRangeVetoes() async throws {
        for state in [AgentSessionRunState.cancelled, .failed, .running, .waitingForUser, .idle] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let rows = fixture.tokenRows()
            XCTAssertEqual(fixture.seal(rows, state: state)?.isQuiet, false, state.rawValue)
        }
        for variant in 0 ..< 4 {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let rows = fixture.tokenRows()
            if variant == 3 { fixture.ledger.invalidateRange(owner: fixture.owner) }
            XCTAssertEqual(fixture.seal(rows, normal: variant != 0, successor: variant == 1, complete: variant != 2)?.isQuiet, false)
        }
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let reply = fixture.tokenRows()
        let defaulted = try fixture.ledger.settle(
            owner: fixture.owner, terminalState: .completed, endKey: XCTUnwrap(reply.last?.sequenceIndex),
            rangeIsComplete: true, rows: reply
        )
        XCTAssertEqual(defaulted?.isQuiet, false)
    }

    @AgentSessionActor
    func testSealIsImmutableAgainstLateInputMarksRangeLossAndDuplicateBarrier() async {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = fixture.tokenRows()
        let original = fixture.seal(rows)
        let hidden = fixture.ledger.hiddenSourceIDs
        XCTAssertFalse(fixture.ledger.isOpen(owner: fixture.owner))
        fixture.ledger.noteOccurrence(owner: fixture.owner)
        fixture.ledger.invalidateRange(owner: fixture.owner)
        fixture.ledger.markRoutineWake(owner: fixture.owner, wakeID: UUID())
        XCTAssertEqual(fixture.seal(state: .failed, normal: false, successor: true, complete: false), original)
        XCTAssertEqual(fixture.ledger.hiddenSourceIDs, hidden)
    }

    @AgentSessionActor
    func testCapturedActiveStatusUsesOpeningFactsAndTerminalStatusUsesSealBeforeEnd() async {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let opening = fixture.ledger.facts
        let sealed = fixture.sealToken()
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

    @AgentSessionActor
    func testExhaustionStaysUnknownWithoutWrappingResetOrQuietProjection() async throws {
        XCTAssertNil(AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 3))
        var fixture = AgentQuietCheckInFixture()
        fixture.ledger = try AgentRunQuietLedger(initialFacts: XCTUnwrap(AgentRunQuietFacts(settledThrough: UInt64.max - 1, ordinaryThrough: 7)))
        fixture.begin()
        XCTAssertEqual(fixture.sealToken()?.facts, AgentRunQuietFacts(settledThrough: UInt64.max, ordinaryThrough: 7))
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

    @AgentSessionActor
    func testPendingMarkerSurvivesEndAndUnrelatedRetirementUntilProducerNoCallOrMaterialization() async {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = fixture.tokenRows()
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

    @AgentSessionActor
    func testDiscardingMaterializedLiveProofKeepsFactsAndInvalidatesOpenRange() async {
        var fixture = AgentQuietCheckInFixture()
        fixture.begin()
        let rows = fixture.tokenRows()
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
    @AgentSessionActor
    func testProducerCompletionBeforeAndAfterSealRetiresOnlyUnmaterializedMarker() async {
        for beforeSeal in [false, true] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin()
            let rows = fixture.tokenRows()
            if beforeSeal { fixture.ledger.retireUnmaterializedWake(fixture.wakeID) }
            XCTAssertTrue(fixture.seal(rows)?.isQuiet == true)
            if !beforeSeal { fixture.ledger.retireUnmaterializedWake(fixture.wakeID) }
            XCTAssertTrue(fixture.ledger.hiddenSourceIDs.isEmpty, "Only the session stamp owner owns materialized row omission; the ledger owns the pending marker")
        }
        var materialized = AgentQuietCheckInFixture()
        materialized.begin()
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: materialized.wakeID, acceptedAt: Date(), sequenceIndex: 10)
        XCTAssertTrue(materialized.ledger.registerHostMarker(marker))
        let reply = materialized.tokenRows(startKey: 11)
        XCTAssertTrue(materialized.seal([marker] + reply)?.isQuiet == true)
        materialized.ledger.retireUnmaterializedWake(materialized.wakeID)
        XCTAssertTrue(materialized.ledger.hiddenSourceIDs.contains(marker.id))
    }

    @AgentSessionActor
    func testPriorOrdinaryPhysicalDispatchAndDistinctWakeCannotGainRoutineOrigin() async {
        for ordinary in [true, false] {
            var fixture = AgentQuietCheckInFixture()
            fixture.begin(routine: false)
            fixture.ledger.recordPhysicalDispatch(owner: fixture.owner, wakeID: UUID(), routineQuietMode: ordinary ? nil : .exactToken, alreadyAcquired: false)
            fixture.ledger.recordPhysicalDispatch(owner: fixture.owner, wakeID: fixture.wakeID, routineQuietMode: .exactToken, alreadyAcquired: false)
            XCTAssertFalse(fixture.sealToken()?.isQuiet == true)
        }
    }

    @AgentSessionActor
    func testTwoHundredTokenSealsAfterLongUnrelatedHistoryStayBounded() async {
        let binding = AgentRunBindingIdentity(tabID: UUID(), persistentSessionID: UUID(), persistentBindingGeneration: UUID())
        var ledger = AgentRunQuietLedger()
        var history = (0 ..< 10000).map { AgentChatItem.assistant("Ordinary retained history", sequenceIndex: $0) }
        let start = ContinuousClock.now
        for _ in 0 ..< 200 {
            let owner = AgentRunOwnership(binding: binding)
            let key = history.count
            ledger.begin(owner: owner, startKey: key, provider: .claudeCode, baseline: .init(turnID: UUID(), local: .init(completedAt: Date()), sourceRevision: 3))
            ledger.markRoutineWake(owner: owner, wakeID: UUID())
            ledger.noteAcceptedStream(.init(type: "content", text: AgentQuietCheckInMode.token), owner: owner)
            history.append(.assistant(AgentQuietCheckInMode.token, sequenceIndex: key))
            XCTAssertEqual(ledger.settle(
                owner: owner, terminalState: .completed, classifiesQuietCheckIn: true,
                endKey: key, rangeIsComplete: true, rows: history.suffix(1)
            )?.isQuiet, true)
            XCTAssertTrue(ledger.end(owner: owner, authoritativeOwner: owner))
        }
        XCTAssertEqual(ledger.facts, .init(settledThrough: 200, ordinaryThrough: 0))
        XCTAssertLessThan(start.duration(to: .now), .seconds(30))
    }
}
