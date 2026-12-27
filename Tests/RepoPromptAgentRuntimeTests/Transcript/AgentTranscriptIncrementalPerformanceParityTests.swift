import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentTranscriptIncrementalPerformanceParityTests: XCTestCase {
    private func makeMultiTurnItems(turnCount: Int, longConclusions: Bool = false) -> [AgentChatItem] {
        var items: [AgentChatItem] = []
        var seq = 0
        for turn in 0 ..< turnCount {
            items.append(AgentChatItem.user("Prompt \(turn)", sequenceIndex: seq))
            seq += 1
            let invocationID = UUID()
            items.append(AgentChatItem.toolCall(
                name: "read_file",
                invocationID: invocationID,
                argsJSON: #"{"path":"Sources/File\#(turn).swift"}"#,
                sequenceIndex: seq
            ))
            seq += 1
            items.append(AgentChatItem.toolResult(
                name: "read_file",
                invocationID: invocationID,
                argsJSON: #"{"path":"Sources/File\#(turn).swift"}"#,
                resultJSON: #"{"content":"let x = \#(turn)","total_lines":1,"first_line":1,"last_line":1,"display_path":"Sources/File\#(turn).swift"}"#,
                isError: false,
                sequenceIndex: seq
            ))
            seq += 1
            let conclusionText = longConclusions
                ? "   \n" + String(repeating: "turn\(turn)-payload ", count: 40) + "\n   "
                : "Completed turn \(turn)."
            items.append(AgentChatItem.assistant(conclusionText, sequenceIndex: seq))
            seq += 1
        }
        return items
    }

    #if DEBUG
        func testSavingTranscriptSkipsDisplayProjectionAndPreservesStoredBytes() throws {
            let input = AgentTranscriptIO.importLegacyItems(makeMultiTurnItems(turnCount: 8), terminalState: .completed)
            let truncated = AgentTranscriptHistoricalTruncationPolicy.truncatedTranscript(AgentTranscriptCompactor.compact(input))
            let sanitized = AgentToolResultPersistencePolicy.sanitizeTranscriptForPersistence(truncated)
            let expected = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: sanitized)
            let thread = Thread.current
            var builds = 0
            AgentTranscriptDebugInstrumentation.configure(.init(projectionBuildHandler: { _ in
                if Thread.current === thread { builds += 1 }
            }))
            defer { AgentTranscriptDebugInstrumentation.reset() }
            let saved = AgentTranscriptIO.persistedTranscript(input)
            XCTAssertEqual(builds, 0)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(try encoder.encode(saved), try encoder.encode(expected))
            _ = AgentTranscriptProjectionBuilder.build(from: saved)
            XCTAssertEqual(builds, 1, "Explicit presentation must still build the projection")
        }

        @AgentSessionActor
        func testLiveSavesReuseOnlyUnchangedCompletedActivitiesAndPreserveBytes() async throws {
            let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
            let workspaceID = UUID(), sessionID = UUID()
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID))
            var items = makeMultiTurnItems(turnCount: 80)
            let image = AgentFileAttachment(source: .localFile(path: "/fixture/chart.png"))
            items[items.count - 4].attachments = [image]
            let longResult = #"{"content":"\#(String(repeating: "x", count: 81000))","display_path":"big.txt","total_lines":1,"first_line":1,"last_line":1}"#
            for offset in [2, 18] {
                let index = items.count - offset
                items[index].toolResultJSON = longResult
                items[index].text = longResult
            }
            var input = AgentTranscriptIO.importLegacyItems(items, terminalState: .completed)
            let counts = AgentTranscriptProjectionBuilder.projectionCounts(for: input)
            var payload = AgentSessionPayloadBuilder.makePayload(
                session: session, sessionID: sessionID, workspaceID: workspaceID, name: "Storage",
                snapshot: .init(transcript: input, projectionCounts: counts, canonicalVisibleRowCount: counts.canonicalVisibleRowCount, lastUserMessageAt: nil)
            )
            let service = AgentSessionDataService()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let initial = await service.sessionPreparedForStorage(payload, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: payload.itemCount)
            XCTAssertTrue(initial.transcript?.turns.contains { $0.retentionTier != .full } == true)
            XCTAssertEqual(initial.transcript?.turns.last?.request?.attachments, [image])
            let repeatSave = AgentTranscriptPolicyPipeline.persistedTranscript(from: input, cache: payload.storageCache)
            XCTAssertGreaterThan(repeatSave.reusedTurnCount, 1)
            XCTAssertEqual(repeatSave.sanitizedActivityCount, 0)

            // Same turn, activity IDs and item count. Only the last result changed.
            let last = input.turns.count - 1
            let index = try XCTUnwrap(input.turns[last].responseSpans[0].activities.firstIndex { $0.itemKind == .toolResult })
            let failedResult = #"{"status":"failed","exit_code":1}"#
            input.turns[last].responseSpans[0].activities[index].text = failedResult
            input.turns[last].responseSpans[0].activities[index].toolExecution?.resultJSON = failedResult
            input.turns[last].responseSpans[0].activities[index].toolExecution?.toolIsError = true
            input.turns[last].responseSpans[0].activities[index].toolExecution?.status = .failed
            payload.transcript = input
            let edited = AgentTranscriptPolicyPipeline.persistedTranscript(from: input, cache: payload.storageCache)
            XCTAssertEqual(edited.reusedTurnCount, repeatSave.reusedTurnCount - 1)
            XCTAssertGreaterThan(edited.sanitizedActivityCount, 0)
            XCTAssertLessThanOrEqual(edited.sanitizedActivityCount, 2)
            var uncached = payload
            uncached.storageCache = nil
            let expected = await service.sessionPreparedForStorage(uncached, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: payload.itemCount)
            let actual = await service.sessionPreparedForStorage(payload, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: payload.itemCount)
            XCTAssertNotEqual(try encoder.encode(initial), try encoder.encode(expected))
            XCTAssertEqual(try encoder.encode(actual), try encoder.encode(expected))
            XCTAssertEqual(try encoder.encode(edited.transcript), try encoder.encode(XCTUnwrap(expected.transcript)))
            session.installPersistentSessionBinding(nil)
            XCTAssertNil(payload.storageCache)
        }

        func testPersistenceParsesEachRepeatedPayloadOnceBeyondFirstCacheWindow() throws {
            let context = AgentToolResultProcessingContext(cachesToolExecutions: false)
            let count = AgentToolResultProcessingContext.maxCachedJSONEntryCount * 2 + 1
            for index in 0 ..< count {
                let payload = #"{"result":\#(index)}"#
                for _ in 0 ..< 3 {
                    XCTAssertEqual(context.jsonObject(from: payload)?["result"] as? Int, index)
                }
            }
            let metrics = context.snapshotMetrics()
            XCTAssertEqual(metrics.jsonParseCacheMissCount, count)
            XCTAssertEqual(metrics.jsonParseCacheHitCount, count * 2)

            for value in ["é", "e\u{301}"] {
                let decoded = try XCTUnwrap(context.jsonObject(from: #"{"path":"\#(value)"}"#)?["path"] as? String)
                XCTAssertEqual(Array(decoded.utf8), Array(value.utf8))
            }
        }
    #endif

    func testCompactConclusionTrimsAtUnicodeScalarBoundaries() {
        for text in [" \u{0301}answer", "answer\u{0600} ", " \u{0301}" + String(repeating: "a", count: 221)] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = trimmed.count > 220
                ? String(trimmed.prefix(220)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                : trimmed
            XCTAssertEqual(AgentTranscriptIO.compactConclusionText(from: text), expected)
        }
    }

    func testCompactionClearsStaleFrontierForSingleFullTurn() throws {
        var transcript = AgentTranscriptIO.importLegacyItems(makeMultiTurnItems(turnCount: 1), terminalState: .completed)
        let onlyTurn = try XCTUnwrap(transcript.turns.first)
        XCTAssertEqual(onlyTurn.retentionTier, .full)
        transcript.compactionFrontier = .init(frozenPrefixTurnCount: 1, lastFrozenTurnID: onlyTurn.id)

        XCTAssertNil(AgentTranscriptCompactor.compact(transcript).compactionFrontier)
    }

    func testBuildUpdatingFinalFullTurnMatchesFullBuildAcrossStreamingUpdates() throws {
        var items = makeMultiTurnItems(turnCount: 60)
        let streamingUserSeq = items.count
        items.append(AgentChatItem.user("Stream prompt", sequenceIndex: streamingUserSeq))
        var streamingAssistant = AgentChatItem.assistant("initial ", sequenceIndex: streamingUserSeq + 1)
        streamingAssistant.isStreaming = true
        items.append(streamingAssistant)

        var previousTranscript = AgentTranscriptIO.importLegacyItems(items, terminalState: .running)
        let initialBuild = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: previousTranscript,
            turnCaches: [:],
            excludingQuiet: true,
            replyPresentation: true
        )
        var previousBase = initialBuild.projection
        var previousWorking = AgentTranscriptProjectionBuilder.workingProjection(from: previousBase)
        var previousCaches = initialBuild.updatedTurnCaches
        var previousAnalytics = AgentTranscriptAnalyticsBuilder.build(from: previousTranscript, selectedAgent: .claudeCode)

        for step in 1 ... 5 {
            var updatedTranscript = previousTranscript
            let lastTurnIdx = updatedTranscript.turns.count - 1
            let lastSpanIdx = updatedTranscript.turns[lastTurnIdx].responseSpans.count - 1
            let lastActIdx = updatedTranscript.turns[lastTurnIdx].responseSpans[lastSpanIdx].activities.count - 1
            updatedTranscript.turns[lastTurnIdx].responseSpans[lastSpanIdx].activities[lastActIdx].text += "chunk-\(step)-payload "

            let fast = try XCTUnwrap(
                AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
                    from: updatedTranscript,
                    previousTranscript: previousTranscript,
                    previousBaseProjection: previousBase,
                    previousWorkingProjection: previousWorking,
                    turnCaches: previousCaches,
                    excludingQuiet: true,
                    replyPresentation: true
                ),
                "Expected buildUpdatingFinalFullTurn to succeed on streaming delta step \(step)"
            )
            let full = AgentTranscriptProjectionBuilder.buildWithCaches(
                from: updatedTranscript,
                turnCaches: previousCaches,
                excludingQuiet: true,
                replyPresentation: true
            )
            let fullWorking = AgentTranscriptProjectionBuilder.workingProjection(from: full.projection)

            XCTAssertEqual(fast.baseProjection, full.projection)
            XCTAssertEqual(fast.workingProjection, fullWorking)

            let fastAnalytics = try XCTUnwrap(
                AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
                    from: updatedTranscript,
                    previousTranscript: previousTranscript,
                    previousSnapshot: previousAnalytics,
                    selectedAgent: .claudeCode,
                    reusedTurnCount: lastTurnIdx
                )
            )
            let fullAnalytics = AgentTranscriptAnalyticsBuilder.build(from: updatedTranscript, selectedAgent: .claudeCode)
            XCTAssertEqual(fastAnalytics, fullAnalytics)

            previousTranscript = updatedTranscript
            previousBase = fast.baseProjection
            previousWorking = fast.workingProjection
            previousCaches = fast.updatedTurnCaches
            previousAnalytics = fastAnalytics
        }
    }

    func testFinalTurnFastProjectionKeepsInterleavedResponseRowsInSourceOrder() throws {
        let invocationID = UUID()
        let items = [
            AgentChatItem.user("Earlier request", sequenceIndex: 0),
            AgentChatItem.assistant("Earlier reply.", sequenceIndex: 1),
            AgentChatItem.user("Current request", sequenceIndex: 2),
            AgentChatItem.toolCall(name: "read_file", invocationID: invocationID, argsJSON: #"{"path":"File.swift"}"#, sequenceIndex: 3),
            AgentChatItem.system("Independent response span", sequenceIndex: 4),
            AgentChatItem.toolResult(
                name: "read_file", invocationID: invocationID, resultJSON: #"{"content":"result"}"#,
                isError: false, sequenceIndex: 5
            ),
            AgentChatItem.assistant("Current reply.", sequenceIndex: 6)
        ]
        var previousTranscript = AgentTranscriptIO.importLegacyItems(items, terminalState: .running)
        let finalIndex = try XCTUnwrap(previousTranscript.turns.indices.last)
        let finalActivities = previousTranscript.turns[finalIndex].allActivities
        let toolActivities = finalActivities.filter { $0.itemKind == .toolCall || $0.itemKind == .toolResult }
        let otherActivities = finalActivities.filter { $0.itemKind == .system || $0.itemKind == .assistant }
        let toolStart = try XCTUnwrap(toolActivities.first?.timestamp)
        let otherStart = try XCTUnwrap(otherActivities.first?.timestamp)
        let assistantIndex = try XCTUnwrap(otherActivities.firstIndex(where: { $0.itemKind == .assistant }))
        previousTranscript.turns[finalIndex].responseSpans = [
            AgentTranscriptProviderResponseSpan(startedAt: toolStart, activities: toolActivities),
            AgentTranscriptProviderResponseSpan(startedAt: otherStart, activities: otherActivities)
        ]
        let previousBase = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: previousTranscript, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection
        let oldToolBlock = try XCTUnwrap(previousBase.workingBlocks.first(where: { $0.kind == .standaloneTool }))
        XCTAssertEqual(oldToolBlock.rows.map(\.sequenceIndex), [3, 5], "The tool block spans the cross-span row at sequence 4")

        var updatedTranscript = previousTranscript
        updatedTranscript.turns[finalIndex].responseSpans[1].activities[assistantIndex].text += " Updated."
        let fast = try XCTUnwrap(AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
            from: updatedTranscript,
            previousTranscript: previousTranscript,
            previousBaseProjection: previousBase,
            previousWorkingProjection: AgentTranscriptProjectionBuilder.workingProjection(from: previousBase),
            turnCaches: [:]
        ))
        let full = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: updatedTranscript, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection
        XCTAssertEqual(full.workingRows.map(\.sequenceIndex), Array(0 ... 6))
        XCTAssertEqual(fast.baseProjection, full)
        XCTAssertEqual(fast.workingProjection, AgentTranscriptProjectionBuilder.workingProjection(from: full))
    }

    func testFinalTurnFastProjectionKeepsQuietAliasesInTheBaseIndex() throws {
        let items = [
            AgentChatItem.user("Earlier request", sequenceIndex: 0),
            AgentChatItem.assistant("Earlier reply", sequenceIndex: 1),
            AgentChatItem.user("Current request", sequenceIndex: 2),
            AgentChatItem.assistant("Visible reply", sequenceIndex: 3)
        ]
        var previous = AgentTranscriptIO.importLegacyItems(items, terminalState: .running)
        let finalIndex = try XCTUnwrap(previous.turns.indices.last)
        let spanIndex = try XCTUnwrap(previous.turns[finalIndex].responseSpans.indices.last)
        previous.turns[finalIndex].quietLocal = .init(completedAt: items[3].timestamp)
        let previousBase = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: previous, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection

        var current = previous
        let quietRow = AgentChatItem.assistant("Certified background output", sequenceIndex: 4)
        var quietActivity = AgentTranscriptActivity(from: quietRow)
        quietActivity.quietCheckInWakeID = UUID()
        current.turns[finalIndex].responseSpans[spanIndex].activities.append(quietActivity)
        current.nextSequenceIndex = 5

        let fast = try XCTUnwrap(AgentTranscriptProjectionBuilder.buildUpdatingFinalFullTurn(
            from: current,
            previousTranscript: previous,
            previousBaseProjection: previousBase,
            previousWorkingProjection: AgentTranscriptProjectionBuilder.workingProjection(from: previousBase),
            turnCaches: [:]
        ))
        let full = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: current, turnCaches: [:], excludingQuiet: true, replyPresentation: true
        ).projection
        XCTAssertTrue(full.archivedRows.isEmpty)
        XCTAssertNotNil(full.rowAnchorIndex[quietRow.id])
        XCTAssertFalse(full.workingRows.contains { $0.id == quietRow.id })
        let fullWorking = AgentTranscriptProjectionBuilder.workingProjection(from: full)
        XCTAssertNil(fullWorking.rowAnchorIndex[quietRow.id])
        XCTAssertEqual(fast.baseProjection, full)
        XCTAssertEqual(fast.workingProjection, fullWorking)
    }

    func testAnalyticsRevisitsOnlyEditedToolTurnAndForgetsItsRemovedRead() throws {
        let previous = AgentTranscriptIO.importLegacyItems(makeMultiTurnItems(turnCount: 60), terminalState: .running)
        var visits = 0
        let initial = AgentTranscriptAnalyticsBuilder.build(from: previous, selectedAgent: nil) { _ in visits += 1 }
        XCTAssertEqual(visits, 60)
        XCTAssertTrue(initial.observedReadFiles.contains("Sources/File59.swift"))
        var current = previous
        current.turns[59].responseSpans.removeAll()
        visits = 0
        let edited = try XCTUnwrap(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
            from: current, previousTranscript: previous, previousSnapshot: initial,
            selectedAgent: nil, reusedTurnCount: 59, visitRebuiltRequest: { _ in visits += 1 }
        ))
        XCTAssertEqual(visits, 1)
        XCTAssertEqual(edited, AgentTranscriptAnalyticsBuilder.build(from: current, selectedAgent: nil))
        XCTAssertFalse(edited.observedReadFiles.contains("Sources/File59.swift"))
        XCTAssertTrue(edited.observedReadFiles.contains("Sources/File58.swift"))
        visits = 0
        let unchanged = AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
            from: current, previousTranscript: current, previousSnapshot: edited,
            selectedAgent: nil, reusedTurnCount: 60, visitRebuiltRequest: { _ in visits += 1 }
        )
        XCTAssertEqual(unchanged, edited)
        XCTAssertEqual(visits, 0)
        var shorter = previous
        shorter.turns.removeLast()
        let appended = AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
            from: previous, previousTranscript: shorter,
            previousSnapshot: AgentTranscriptAnalyticsBuilder.build(from: shorter, selectedAgent: nil),
            selectedAgent: nil, reusedTurnCount: 59, visitRebuiltRequest: { _ in visits += 1 }
        )
        XCTAssertEqual(appended, initial)
        XCTAssertEqual(visits, 1)
        XCTAssertNil(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
            from: current, previousTranscript: previous, previousSnapshot: initial, selectedAgent: nil, reusedTurnCount: 58
        ))
    }

    func testIncrementalAnalyticsPreservesCharacterRemaindersOnShortAppends() throws {
        let initialItems = [
            AgentChatItem.user("x", sequenceIndex: 0),
            AgentChatItem.assistant("oo", sequenceIndex: 1)
        ]
        var previousTranscript = AgentTranscriptIO.importLegacyItems(initialItems, terminalState: .running)
        var previousAnalytics = AgentTranscriptAnalyticsBuilder.build(from: previousTranscript, selectedAgent: .claudeCode)
        XCTAssertEqual(previousAnalytics.estimatedTranscriptTokens, 0)

        for delta in ["a", "b", "é", "語", "z", "\u{0301}", "\r", "\n"] {
            var updatedTranscript = previousTranscript
            updatedTranscript.turns[0].responseSpans[0].activities[0].text += delta
            let fullAnalytics = AgentTranscriptAnalyticsBuilder.build(from: updatedTranscript, selectedAgent: .claudeCode)
            let incrementalAnalytics = try XCTUnwrap(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
                from: updatedTranscript,
                previousTranscript: previousTranscript,
                previousSnapshot: previousAnalytics,
                selectedAgent: .claudeCode,
                reusedTurnCount: 0
            ))
            XCTAssertEqual(incrementalAnalytics, fullAnalytics)
            let requestLength = initialItems[0].text.count
            let responseLength = updatedTranscript.turns[0].responseSpans[0].activities[0].text.count
            XCTAssertEqual(incrementalAnalytics.estimatedTranscriptTokens, (requestLength + responseLength) / 4)
            XCTAssertNil(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
                from: updatedTranscript,
                previousTranscript: previousTranscript,
                previousSnapshot: AgentTranscriptAnalyticsSnapshot(selectedAgent: .claudeCode),
                selectedAgent: .claudeCode,
                reusedTurnCount: 0
            ), "A reset snapshot does not have an exact character count")
            previousTranscript = updatedTranscript
            previousAnalytics = incrementalAnalytics
        }
        XCTAssertEqual(previousAnalytics.estimatedTranscriptTokens, 2)
    }

    func testIncrementalAnalyticsCountsSameByteTextReplacement() throws {
        let tail = String(repeating: "z", count: 40)
        let initialItems = [
            AgentChatItem.user("x", sequenceIndex: 0),
            AgentChatItem.assistant("é" + tail, sequenceIndex: 1)
        ]
        let previousTranscript = AgentTranscriptIO.importLegacyItems(initialItems, terminalState: .running)
        let previousAnalytics = AgentTranscriptAnalyticsBuilder.build(from: previousTranscript, selectedAgent: .claudeCode)
        var updatedTranscript = previousTranscript
        updatedTranscript.turns[0].responseSpans[0].activities[0].text = "ab" + tail

        let incrementalAnalytics = try XCTUnwrap(AgentTranscriptAnalyticsBuilder.buildUpdatingFinalTurn(
            from: updatedTranscript,
            previousTranscript: previousTranscript,
            previousSnapshot: previousAnalytics,
            selectedAgent: .claudeCode,
            reusedTurnCount: 0
        ))
        XCTAssertEqual(
            incrementalAnalytics,
            AgentTranscriptAnalyticsBuilder.build(from: updatedTranscript, selectedAgent: .claudeCode)
        )
    }

    func testLatestWorkspaceContextUsesTranscriptOrderAcrossSpans() {
        let start = Date(timeIntervalSince1970: 1000)

        func contextResult(sequenceIndex: Int, offset: TimeInterval) -> AgentTranscriptActivity {
            let id = UUID()
            return AgentTranscriptActivity(
                id: id,
                timestamp: start.addingTimeInterval(offset),
                sequenceIndex: sequenceIndex,
                role: .toolExecution,
                itemKind: .toolResult,
                text: "{}",
                toolExecution: AgentTranscriptToolExecution(
                    stableExecutionID: id.uuidString,
                    toolName: "workspace_context",
                    invocationID: id,
                    argsJSON: nil,
                    resultJSON: "{}",
                    toolIsError: false,
                    status: .success
                )
            )
        }

        let firstExactTie = contextResult(sequenceIndex: 2, offset: 2)
        let expected = contextResult(sequenceIndex: 2, offset: 2)
        let olderAtSameSequence = contextResult(sequenceIndex: 2, offset: 1)
        let olderSequence = contextResult(sequenceIndex: 1, offset: 3)
        let transcript = AgentTranscript(turns: [
            AgentTranscriptTurn(responseSpans: [
                AgentTranscriptProviderResponseSpan(startedAt: start, activities: [firstExactTie, expected]),
                AgentTranscriptProviderResponseSpan(startedAt: start, activities: [olderAtSameSequence, olderSequence])
            ], startedAt: start)
        ], nextSequenceIndex: 3)

        XCTAssertEqual(transcript.allActivities.last?.id, expected.id)
        XCTAssertEqual(
            AgentTranscriptAnalyticsBuilder.build(from: transcript, selectedAgent: .claudeCode).latestWorkspaceContextItem?.id,
            expected.id
        )
    }

    func testLinearCompactionAndConclusionTruncationPreserveExpectedTiersAndText() {
        let items = makeMultiTurnItems(turnCount: 150, longConclusions: true)
        let imported = AgentTranscriptIO.importLegacyItems(items, terminalState: .completed)
        let compacted = AgentTranscriptCompactor.compact(imported)

        XCTAssertEqual(compacted.turns.count, 150)
        let archivedCount = compacted.turns.count(where: { $0.retentionTier == .archived })
        let fullCount = compacted.turns.count(where: { $0.retentionTier == .full })
        XCTAssertGreaterThan(archivedCount, 100)
        XCTAssertGreaterThanOrEqual(fullCount, 1)

        let projection = AgentTranscriptProjectionBuilder.build(from: compacted)
        XCTAssertLessThanOrEqual(projection.workingUnitCount, AgentTranscriptCompactor.softMaxWorkingUnitCount)

        if let archivedSummary = compacted.turns.first?.summary?.compactConclusionText {
            XCTAssertEqual(archivedSummary.count, 221)
            XCTAssertTrue(archivedSummary.hasPrefix("turn0-payload"))
            XCTAssertTrue(archivedSummary.hasSuffix("…"))
        } else {
            XCTFail("Expected compacted summary on first archived turn")
        }
    }

    #if DEBUG
        func testBashMetadataWithOversizedCapturesIsNotRemembered() {
            let long = String(repeating: "x", count: 1000)
            for (status, processID, expectedParses) in [("completed", "7", 1), (long, "7", 2), ("completed", long, 2)] {
                let raw = #"{"id":"\#(UUID())","status":"\#(status)","processId":"\#(processID)"}"#
                let parses = BashToolResultParser.metadataParseCountForTesting
                for _ in 0 ..< 2 {
                    XCTAssertEqual(BashToolResultParser.parseMetadata(raw: raw).processID, processID)
                }
                XCTAssertEqual(BashToolResultParser.metadataParseCountForTesting - parses, expectedParses)
            }
        }

        @AgentSessionActor
        func testRefreshingLongTranscriptDoesNotParseFinishedBashResultsAgain() async {
            let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
            var items = [AgentChatItem.user("Run many commands", sequenceIndex: 0)]
            for index in 1 ... 400 {
                let result = BashToolResultParser.resultJSON(
                    statusWord: "completed", command: "run", processID: "\(index)", output: "Résultat \(index)", exitCode: 0
                )
                items.append(.toolResult(name: "bash", invocationID: UUID(), resultJSON: result, sequenceIndex: index))
            }
            session.setItemsSilently(items, reason: .testOverride)
            session.nextSequenceIndex = 401
            session.runState = .running
            // The first refresh may replace results with their summaries; the second parses those.
            for _ in 0 ..< 2 {
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
            }
            XCTAssertGreaterThan(Set(session.items.compactMap(\.toolResultJSON)).count, 256)
            let parses = BashToolResultParser.metadataParseCountForTesting
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
            XCTAssertEqual(BashToolResultParser.metadataParseCountForTesting, parses)
        }
    #endif

    @AgentSessionActor
    func testAppendAssistantTextFastPathMatchesMutateItemSemantics() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        var assistant = AgentChatItem.assistant("Hello", sequenceIndex: 0)
        assistant.isStreaming = true
        session.appendItem(assistant)
        session.isDirty = false
        let revisionBefore = session.sourceItemsRevision

        XCTAssertFalse(session.appendAssistantText("", at: 0))
        XCTAssertEqual(session.sourceItemsRevision, revisionBefore)

        XCTAssertTrue(session.appendAssistantText(", world!", at: 0))
        XCTAssertEqual(session.items[0].text, "Hello, world!")
        XCTAssertEqual(session.sourceItemsRevision, revisionBefore + 1)
        XCTAssertTrue(session.isDirty)

        session.mutateItem(at: 0) { $0.isStreaming = false }
        XCTAssertFalse(session.appendAssistantText(" ignored", at: 0))
        XCTAssertEqual(session.items[0].text, "Hello, world!")
    }
}
