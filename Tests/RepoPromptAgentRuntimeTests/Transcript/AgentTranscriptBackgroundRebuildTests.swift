#if DEBUG
    import Foundation
    import RepoPromptAgentProviderContracts
    @testable import RepoPromptAgentRuntime
    import RepoPromptAIContracts
    import RepoPromptDomainRuntime
    import RepoPromptInstrumentation
    import XCTest

    /// Scheduled rebuilds run off the main thread. Every case compares the chat with a twin that
    /// received the same items and was rebuilt directly.
    @AgentSessionActor
    final class AgentTranscriptBackgroundRebuildTests: XCTestCase {
        func testRebuildFinishesWhileMainThreadIsBlocked() async {
            let f = makeFixture()
            let started = f.gate.holdNextBuild()
            let request = AgentChatItem.user("Question")
            f.session.appendItem(request)
            await fulfillment(of: [started], timeout: 10)

            XCTAssertTrue(f.session.transcript.turns.isEmpty, "Nothing is applied while the build runs")
            let finishedWhileMainBlocked = await MainActor.run { f.gate.releaseAndBlockUntilBuildFinishes() }
            XCTAssertTrue(finishedWhileMainBlocked)
            XCTAssertEqual(f.gate.mainThreadBuilds, 0)

            await settle(f.session)
            XCTAssertEqual(f.session.transcript.turns.compactMap(\.request?.id), [request.id])
        }

        func testOutputArrivingDuringRebuildGetsOneMoreRebuild() async {
            let f = makeFixture()
            let opening = [AgentChatItem.user("Question"), .assistant("Looking", isStreaming: true)]
            for chat in [f.session, f.twin] {
                startRun(chat)
                append(opening, to: chat)
            }
            await settle(f.session)
            rebuildDirectly(f.twin)
            let buildsBefore = f.gate.backgroundBuilds

            let tool = toolItems(0)
            let firstStarted = f.gate.holdNextBuild()
            append(tool, to: f.session)
            await fulfillment(of: [firstStarted], timeout: 10)
            let newer = [AgentChatItem.assistant("Found it"), .assistant("Done")]
            XCTAssertTrue(f.session.appendAssistantText(" closer", at: 1))
            append(newer, to: f.session)
            let secondStarted = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [secondStarted], timeout: 10)

            append(tool, to: f.twin)
            rebuildDirectly(f.twin)
            XCTAssertEqual(f.session.transcript, f.twin.transcript, "The first result is shown although newer output arrived")
            XCTAssertNotEqual(
                f.session.derivedTranscriptSyncState?.sourceItemsRevision, f.session.sourceItemsRevision,
                "The transcript is current only up to the copy"
            )

            f.gate.release()
            await settle(f.session)
            XCTAssertTrue(f.twin.appendAssistantText(" closer", at: 1))
            append(newer, to: f.twin)
            rebuildDirectly(f.twin)
            assertMatchesTwin(f)
            XCTAssertEqual(f.gate.backgroundBuilds, buildsBefore + 2, "Three changes lead to one more rebuild")
            XCTAssertEqual(f.gate.mainThreadBuilds, 0)
        }

        func testOtherChangesDuringRebuildDropItsResult() async {
            let nextRequest = AgentChatItem.user("Another question")
            let changes: [(name: String, apply: (AgentTabSession) -> Void)] = [
                ("user message", { $0.appendItem(nextRequest) }),
                ("removal", { $0.removeItem(at: 1) }),
                ("stop", { $0.runState = .cancelled }),
                ("binding", {
                    $0.installPersistentSessionBinding(.init(tabID: $0.tabID, sessionID: UUID(), workspaceID: UUID()))
                })
            ]
            for change in changes {
                let f = makeFixture()
                let opening = [AgentChatItem.user("Question"), .assistant("First answer")]
                let output = AgentChatItem.assistant("Second answer")
                for chat in [f.session, f.twin] {
                    startRun(chat)
                    append(opening, to: chat)
                }
                await settle(f.session)
                rebuildDirectly(f.twin)

                let shown = f.session.transcript
                await assertRebuildIsDropped(f, shown: shown, change.name) {
                    $0.appendItem(output)
                } during: {
                    change.apply($0)
                }
                assertMatchesTwin(f, change.name)
            }
        }

        /// A saved quiet check-in row becomes ordinary text while its hidden state is being rebuilt.
        func testRowLosingItsQuietCertificateDuringRebuildDropsItsResult() async throws {
            let f = makeFixture()
            var quiet = AgentChatItem.assistant("Quiet reply", sequenceIndex: 1, isStreaming: true)
            quiet.quietCheckInWakeID = UUID()
            let saved = [AgentChatItem.user("Question", sequenceIndex: 0), quiet]
            for chat in [f.session, f.twin] {
                chat.setItemsSilently(saved, reason: .persistedSessionHydration)
                chat.nextSequenceIndex = 2
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: chat, reason: .coldLoad)
            }
            XCTAssertNotNil(try XCTUnwrap(f.session.items.last).quietCheckInWakeID, "precondition: the saved row is certified")

            let output = AgentChatItem.assistant("Visible reply")
            await assertRebuildIsDropped(f, shown: f.session.transcript, "quiet certificate") {
                $0.appendItem(output)
            } during: {
                XCTAssertTrue($0.appendAssistantText(" now visible", at: 1))
            }
            XCTAssertNil(f.session.items[1].quietCheckInWakeID)
            assertMatchesTwin(f)
        }

        /// A running check-in stops being quiet while its rows are being rebuilt as hidden. No row
        /// changes at that moment, so nothing else would drop the result.
        func testCheckInThatStopsBeingQuietDuringRebuildDropsItsResult() async {
            let f = makeFixture()
            let opening = [AgentChatItem.user("Question"), .assistant("Answer")]
            let wakeID = UUID()
            for chat in [f.session, f.twin] {
                append(opening, to: chat)
                chat.runState = .completed
                rebuildDirectly(chat)
                let owner = chat.beginRunAttempt(source: "test-quiet-check-in")
                chat.runState = .running
                chat.quietLedger.recordPhysicalDispatch(
                    owner: owner, wakeID: wakeID, routineQuietMode: .exactToken,
                    alreadyAcquired: false, sourceRevision: chat.sourceItemsRevision
                )
            }

            let output = AgentChatItem.assistant("Something needs attention")
            await assertRebuildIsDropped(f, shown: f.session.transcript, "quiet candidate") {
                $0.appendItem(output)
            } during: { chat in
                XCTAssertNotNil(chat.quietDisplayCandidate, "precondition: the rebuild hides the check-in")
                guard let owner = chat.activeRunOwnership else { return XCTFail("Expected a running check-in") }
                chat.quietLedger.noteOccurrence(owner: owner, reason: .stream)
                XCTAssertNil(chat.quietDisplayCandidate)
            }
            assertMatchesTwin(f)
            XCTAssertTrue(
                f.session.workingTranscriptProjection.workingRows.contains { $0.id == output.id },
                "The check-in's output is visible"
            )
        }

        func testBindingIntegrityReusesProjectionWithHiddenQuietReply() async {
            let f = makeFixture()
            let session = f.session
            session.hasLoadedPersistedState = true
            session.runState = .completed
            session.setItemsSilently([.user("Check"), .assistant("[rp:noop]", sequenceIndex: 1)], reason: .persistedSessionHydration)
            session.nextSequenceIndex = 2
            func applyBindings() -> Bool {
                f.scope.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation, validateProjectionIntegrity: true)
            }

            XCTAssertTrue(applyBindings())
            XCTAssertEqual(session.workingTranscriptProjection.workingRows.map(\.text), ["Check"])
            XCTAssertEqual(AgentTranscriptProjectionBuilder.projectionCounts(for: session.transcript).defaultPresentedRowCount, 2)
            for _ in 0 ..< 3 {
                XCTAssertFalse(applyBindings(), "A hidden reply must not trigger a repair")
            }
            session.workingTranscriptProjection = .empty
            session.transcriptProjection = .empty
            XCTAssertTrue(applyBindings(), "A missing request still needs repair")
            XCTAssertEqual(session.workingTranscriptProjection.workingRows.map(\.text), ["Check"])
        }

        func testScreenUpdateDuringRebuildKeepsTheAppliedTranscript() async {
            let f = makeFixture()
            f.session.hasLoadedPersistedState = true
            f.session.appendItem(.user("Question"))
            await settle(f.session)
            let shown = f.session.transcript
            func updateScreen() {
                XCTAssertFalse(f.scope.observation.catchUpDerivedTranscriptIfNeeded(
                    for: f.session, reason: .liveMutation, keepsAppliedWhileRebuilding: true
                ))
                XCTAssertEqual(f.gate.mainThreadBuilds, 0, "A screen update must not build")
                XCTAssertEqual(f.session.transcript, shown)
            }

            let started = f.gate.holdNextBuild()
            f.session.appendItem(.assistant("Answer"))
            updateScreen() // The rebuild is scheduled, but has not taken its first step.
            await fulfillment(of: [started], timeout: 10)
            updateScreen()
            f.gate.release()
            await settle(f.session)
            XCTAssertNotEqual(f.session.transcript, shown)
        }

        /// Handing over a chat and starting a routine check-in both need its finished last turn.
        func testOtherReadersDuringRebuildGetTheCurrentTranscript() async throws {
            let f = makeFixture()
            f.session.hasLoadedPersistedState = true
            f.session.appendItem(.user("Question"))
            await settle(f.session)

            let started = f.gate.holdNextBuild()
            let answer = AgentChatItem.assistant("Answer")
            f.session.appendItem(answer)
            f.session.runState = .completed
            await fulfillment(of: [started], timeout: 10)
            let rebuild = try XCTUnwrap(f.session.derivedTranscriptRefreshTask)
            XCTAssertFalse(AgentTranscriptIO.isValidHandoffExportCutoffRowID(answer.id, in: f.session.transcript))

            XCTAssertTrue(f.scope.observation.catchUpDerivedTranscriptIfNeeded(for: f.session, reason: .liveMutation))
            XCTAssertTrue(AgentTranscriptIO.isValidHandoffExportCutoffRowID(answer.id, in: f.session.transcript))
            let owner = f.session.beginRunAttempt(source: "test-check-in")
            XCTAssertNotNil(f.session.quietLedger.baseline(owner: owner), "The check-in can be hidden")

            let current = f.session.transcript
            f.gate.release()
            await rebuild.value
            XCTAssertEqual(f.session.transcript, current, "The late result is ignored")
        }

        func testSavingTheVisibleChatDuringRebuildReplacesIt() async throws {
            let f = makeFixture()
            let request = AgentChatItem.user("Question")
            let answer = AgentChatItem.assistant("Answer")
            f.session.appendItem(request)
            await settle(f.session)
            let buildsBefore = f.gate.backgroundBuilds

            let started = f.gate.holdNextBuild()
            f.session.appendItem(answer)
            await fulfillment(of: [started], timeout: 10)
            let rebuild = try XCTUnwrap(f.session.derivedTranscriptRefreshTask)
            var publications = 0
            let save = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: f.session, isActiveOwnedForSave: true,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "none",
                didRefreshDerivedState: { _ in publications += 1 }
            )
            XCTAssertNil(f.session.derivedTranscriptRefreshTask)
            XCTAssertEqual(publications, 1, "The save publishes in place of the rebuild")

            f.gate.release()
            await rebuild.value
            XCTAssertNil(f.session.derivedTranscriptRefreshTask, "The late result must not start another rebuild")
            XCTAssertEqual(f.gate.backgroundBuilds, buildsBefore + 1)
            append([request, answer], to: f.twin)
            rebuildDirectly(f.twin)
            XCTAssertEqual(save.snapshot.transcript, f.twin.transcript)
            assertMatchesTwin(f)
        }

        /// A running agent can insert and remove rows faster than a long chat is built.
        func testSecondLateResultInARowIsShownInsteadOfBuiltDirectly() async {
            let f = makeFixture()
            let opening = [AgentChatItem.user("Question"), .assistant("First")]
            let output = [AgentChatItem.assistant("Second"), .assistant("Third")]
            var message = AgentChatItem.user("Follow-up")
            message.userInputOrigin = .localComposer
            for chat in [f.session, f.twin] {
                startRun(chat)
                append(opening, to: chat)
            }
            await settle(f.session)
            rebuildDirectly(f.twin)
            let shown = f.session.transcript

            let started = f.gate.holdNextBuild()
            f.session.appendItem(output[0])
            await fulfillment(of: [started], timeout: 10)
            f.session.removeItem(at: 1)
            let retried = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [retried], timeout: 10)
            XCTAssertEqual(f.session.transcript, shown, "The first late result is dropped")

            f.session.removeItem(at: 1)
            f.session.appendItem(output[1])
            f.session.appendItem(message)
            f.session.localInputIndex.settle(message, at: 2)
            let last = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [last], timeout: 10)
            XCTAssertEqual(
                f.session.transcript.turns.last?.allActivities.map(\.id), [output[0].id],
                "The second late result is shown until the next one replaces it"
            )
            XCTAssertEqual(
                AgentSessionTranscriptRuntime.unbuiltRequestTurns(for: f.session).map(\.id), [message.id],
                "The newest message stays visible"
            )
            XCTAssertEqual(
                f.session.localInputIndex.records.map { $0.content?.text }, ["Follow-up"],
                "A result without the newest message does not delete it for linked chats"
            )
            f.gate.release()
            await settle(f.session)
            XCTAssertEqual(f.gate.mainThreadBuilds, 0)

            f.twin.removeItem(at: 1)
            append([output[1], message], to: f.twin)
            rebuildDirectly(f.twin)
            // The twin never had the row that was added and removed again, so its numbering differs.
            XCTAssertEqual(f.session.items.map(\.id), f.twin.items.map(\.id))
            XCTAssertEqual(f.session.transcript.turns.map(\.id), f.twin.transcript.turns.map(\.id))
            XCTAssertEqual(
                f.session.workingTranscriptProjection.workingRows.map(\.id),
                f.twin.workingTranscriptProjection.workingRows.map(\.id)
            )
            XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: f.session))
        }

        func testWithdrawingAnAlreadyProjectedRequestRemovesItFromTheNextSave() async {
            let fixture = makeFixture()
            let chat = fixture.twin
            let question = AgentChatItem.user("Earlier")
            let waiting = AgentChatItem.user("Never delivered", sequenceIndex: 2)
            append([question, .assistant("Answer", sequenceIndex: 1), waiting], to: chat)
            rebuildDirectly(chat)
            XCTAssertTrue(chat.transcript.hasRequest(waiting.id))
            XCTAssertTrue(chat.withdrawUnsentRows([waiting.id]))
            XCTAssertEqual(chat.items.map(\.text), ["Earlier", "Answer"])

            let snapshot = AgentSessionTranscriptRefreshRuntime.persistableTranscriptSnapshot(
                for: chat, workingItems: chat.items, existingTranscript: chat.transcript, importPolicy: .canonical
            )
            XCTAssertEqual(snapshot.transcript.turns.compactMap { $0.request?.id }, [question.id])
            rebuildDirectly(chat)
            XCTAssertEqual(chat.transcript.turns.compactMap { $0.request?.id }, [question.id])
        }

        func testOutputBelowAWithdrawnRequestMovesToTheEarlierTurnOnce() async {
            let waiting = AgentChatItem.user("Never delivered")
            assertWithdrawing(
                waiting, from: [.user("Earlier"), .assistant("First"), waiting, .assistant("Second")],
                leaves: [["Earlier", "First", "Second"]]
            )
        }

        func testOutputBelowAWithdrawnFirstRequestStaysAboveTheNextMessage() async {
            let waiting = AgentChatItem.user("Never delivered")
            assertWithdrawing(
                waiting, from: [waiting, .assistant("Output"), .user("Later")],
                leaves: [["Output"], ["Later"]]
            )
        }

        func testOutputBelowAWithdrawnRequestIsShownOnceAfterAFinishedTurn() async {
            let waiting = AgentChatItem.user("Never delivered")
            assertWithdrawing(
                waiting, from: [
                    .user("Finished"), .assistant("Done"),
                    .user("Earlier"), .assistant("First"), waiting, .assistant("Second")
                ],
                leaves: [["Finished", "Done"], ["Earlier", "First", "Second"]]
            )
        }

        func testWithdrawnRequestLeavesTheScreenOfACompactedChat() async {
            let chat = makeFixture().twin
            let waiting = AgentChatItem.user("Never delivered")
            append(finishedTurns(60) + [waiting], to: chat)
            rebuildDirectly(chat)
            func shownMessages() -> [AgentChatItem] {
                chat.workingTranscriptProjection.workingRows.filter { $0.kind == .user || $0.kind == .assistant }
            }
            XCTAssertTrue(Self.hasCompactedTurn(chat.transcript), "precondition: old turns are compacted")
            XCTAssertEqual(shownMessages().last?.id, waiting.id)

            XCTAssertTrue(chat.withdrawUnsentRows([waiting.id]))
            rebuildDirectly(chat)
            XCTAssertEqual(shownMessages().last?.text, "Completed turn 59.")
            chat.appendItem(.assistant("New output"))
            rebuildDirectly(chat)
            XCTAssertEqual(shownMessages().last?.text, "New output")
            XCTAssertFalse(shownMessages().contains { $0.id == waiting.id })
            XCTAssertEqual(Set(shownMessages().map(\.id)).count, shownMessages().count, "Nothing is shown twice")
        }

        func testWithdrawingAnOlderRequestPreservesItsCompactedAnswerInTheNextSave() async throws {
            let chat = makeFixture().twin
            let waiting = AgentChatItem.user("Second waiting", sequenceIndex: 240)
            append(finishedTurns(60) + [waiting], to: chat)
            rebuildDirectly(chat)
            var older = try XCTUnwrap(chat.transcript.turns.first { $0.retentionTier != .full && $0.request != nil })
            let id = try XCTUnwrap(older.request?.id)
            XCTAssertFalse(chat.items.contains { $0.id == id })
            older.request = nil

            XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: chat))
            XCTAssertTrue(chat.withdrawUnsentRows([id]))
            XCTAssertFalse(AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: chat))
            XCTAssertTrue(chat.withdrawUnsentRows([waiting.id]))
            let saved = AgentSessionTranscriptRefreshRuntime.persistableTranscriptSnapshot(
                for: chat, workingItems: chat.items, existingTranscript: chat.transcript, importPolicy: .canonical
            )
            XCTAssertFalse(saved.transcript.hasRequest(id))
            XCTAssertFalse(saved.transcript.hasRequest(waiting.id))
            XCTAssertEqual(saved.transcript.turns.first { $0.id == older.id }, older)
        }

        func testWithdrawingTwoRequestsSurvivesARebuildThatTrimsOlderRows() async {
            let chat = makeFixture().twin
            let waiting = [AgentChatItem.user("First waiting"), .user("Second waiting")]
            append(finishedTurns(60) + waiting, to: chat)
            let rowsBefore = chat.items.count
            var rowsAfterEachRemoval: [Int] = []
            chat.onSourceItemsChanged = { [unowned self] chat, _ in
                rebuildDirectly(chat)
                rowsAfterEachRemoval.append(chat.items.count)
            }

            XCTAssertTrue(chat.withdrawUnsentRows(Set(waiting.map(\.id))))
            XCTAssertEqual(rowsAfterEachRemoval.count, 2)
            XCTAssertLessThan(rowsAfterEachRemoval.first ?? rowsBefore, rowsBefore - 1, "precondition: older rows are trimmed")
            XCTAssertEqual(chat.items.last?.text, "Completed turn 59.")
            XCTAssertFalse(waiting.contains { chat.transcript.hasRequest($0.id) })
        }

        /// Compares the message and output texts of each turn, in the next save and after the next rebuild,
        /// and the visible rows with a chat that never had the request.
        private func assertWithdrawing(
            _ request: AgentChatItem, from items: [AgentChatItem], leaves expected: [[String]],
            file: StaticString = #filePath, line: UInt = #line
        ) {
            func texts(_ transcript: AgentTranscript) -> [[String]] {
                transcript.turns.map { turn in
                    (turn.request.map { [$0.text] } ?? []) + turn.allActivities.map(\.text)
                }
            }
            let fixture = makeFixture()
            let chat = fixture.twin
            append(items, to: chat)
            rebuildDirectly(chat)
            append(items.filter { $0.id != request.id }, to: fixture.session)
            rebuildDirectly(fixture.session)
            XCTAssertTrue(chat.transcript.hasRequest(request.id), file: file, line: line)
            XCTAssertTrue(chat.transcript.turns.allSatisfy { $0.retentionTier == .full }, file: file, line: line)

            XCTAssertTrue(chat.withdrawUnsentRows([request.id]), file: file, line: line)
            let saved = AgentSessionTranscriptRefreshRuntime.persistableTranscriptSnapshot(
                for: chat, workingItems: chat.items, existingTranscript: chat.transcript, importPolicy: .canonical
            )
            XCTAssertEqual(texts(saved.transcript), expected, file: file, line: line)
            rebuildDirectly(chat)
            XCTAssertEqual(texts(chat.transcript), expected, file: file, line: line)
            XCTAssertEqual(
                chat.workingTranscriptProjection.workingRows.map(\.id),
                fixture.session.workingTranscriptProjection.workingRows.map(\.id), file: file, line: line
            )
            XCTAssertEqual(
                chat.transcriptAnalyticsSnapshot.transcriptCharacterCount,
                fixture.session.transcriptAnalyticsSnapshot.transcriptCharacterCount, file: file, line: line
            )
        }

        func testRefusedMessageDoesNotReturnWithALateResult() async {
            let f = makeFixture()
            let output = AgentChatItem.assistant("Second")
            let message = AgentChatItem.user("Refused")
            for chat in [f.session, f.twin] {
                startRun(chat)
                append([.user("Question"), .assistant("First")], to: chat)
            }
            await settle(f.session)

            let started = f.gate.holdNextBuild()
            f.session.appendItem(output)
            await fulfillment(of: [started], timeout: 10)
            f.session.appendItem(message)
            let retried = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [retried], timeout: 10)

            f.session.removeItem(at: 3)
            let last = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [last], timeout: 10)
            XCTAssertFalse(f.session.transcript.turns.contains { $0.request?.id == message.id })
            XCTAssertFalse(f.session.workingTranscriptProjection.workingRows.contains { $0.id == message.id })
            f.gate.release()
            await settle(f.session)
            XCTAssertEqual(f.gate.mainThreadBuilds, 0)

            f.twin.appendItem(output)
            rebuildDirectly(f.twin)
            XCTAssertEqual(f.session.items.map(\.text), f.twin.items.map(\.text))
            XCTAssertEqual(
                f.session.workingTranscriptProjection.workingRows.map(\.text),
                f.twin.workingTranscriptProjection.workingRows.map(\.text)
            )
        }

        func testStateChangeDuringEveryRebuildNeverBuildsDirectly() async {
            let f = makeFixture()
            let request = AgentChatItem.user("Question")
            let output = AgentChatItem.assistant("Answer")
            for chat in [f.session, f.twin] {
                startRun(chat)
                chat.appendItem(request)
            }
            await settle(f.session)
            let buildsBefore = f.gate.backgroundBuilds

            var started = f.gate.holdNextBuild()
            f.session.appendItem(output)
            for state in [AgentSessionRunState.waitingForUser, .running, .waitingForUser, .running] {
                await fulfillment(of: [started], timeout: 10)
                f.session.runState = state
                started = f.gate.holdNextBuild()
                f.gate.release()
            }
            await fulfillment(of: [started], timeout: 10)
            f.gate.release()
            await settle(f.session)
            XCTAssertEqual(f.gate.backgroundBuilds, buildsBefore + 5)
            XCTAssertEqual(f.gate.mainThreadBuilds, 0)

            f.twin.appendItem(output)
            rebuildDirectly(f.twin)
            assertMatchesTwin(f)
        }

        func testMessageInALongChatIsAppendedBeforeItsRebuildEnds() async throws {
            let f = makeFixture()
            let history = finishedTurns(60)
            for chat in [f.session, f.twin] {
                append(history, to: chat)
                rebuildDirectly(chat)
            }
            func shown() -> AgentTranscriptProjection {
                AgentTranscriptProjectionBuilder.appendingRequests(
                    of: AgentSessionTranscriptRuntime.unbuiltRequestTurns(for: f.session), to: f.session.workingTranscriptProjection
                )
            }
            let applied = f.session.workingTranscriptProjection
            XCTAssertEqual(shown(), applied, "Built messages are not added again")
            let buildsBefore = f.gate.mainThreadBuilds

            let request = AgentChatItem.user("My message")
            let started = f.gate.holdNextBuild()
            f.session.appendItem(request)
            await fulfillment(of: [started], timeout: 10)

            XCTAssertEqual(f.session.workingTranscriptProjection, applied, "precondition: the rebuild has not ended")
            XCTAssertEqual(shown().workingRows.map(\.id), applied.workingRows.map(\.id) + [request.id])
            let early = try XCTUnwrap(shown().workingBlocks.last)
            f.gate.release()
            await settle(f.session)

            f.twin.appendItem(request)
            rebuildDirectly(f.twin)
            assertMatchesTwin(f)
            XCTAssertEqual(shown(), f.session.workingTranscriptProjection, "The rebuilt row replaces the added one")
            XCTAssertEqual(shown().workingBlocks.filter { $0.id == early.id }, [early], "The row does not change when it is rebuilt")
            XCTAssertEqual(shown().workingRows.last?.id, request.id)
            XCTAssertEqual(f.gate.mainThreadBuilds, buildsBefore, "Showing the message does not build")
        }

        /// The copied change covers two turns, but the newer output only the last one. The first
        /// turn's tool result must still be trimmed.
        func testNewerOutputAfterAUserMessageOnlyPostponesTrimming() async {
            let f = makeFixture()
            let items = [AgentChatItem.user("Question")] + toolItems(0) + [.assistant("Answer"), .user("Next question")]
            let newer = AgentChatItem.assistant("Next answer")
            startRun(f.session)
            startRun(f.twin)

            let started = f.gate.holdNextBuild()
            append(items, to: f.session)
            func toolResult(_ chat: AgentTabSession) -> String? {
                chat.items.first { $0.kind == .toolResult }?.toolResultJSON
            }
            let resultBefore = toolResult(f.session)
            await fulfillment(of: [started], timeout: 10)
            f.session.appendItem(newer)
            f.gate.release()
            await settle(f.session)

            append(items + [newer], to: f.twin)
            rebuildDirectly(f.twin)
            XCTAssertNotEqual(toolResult(f.twin), resultBefore, "precondition: the direct rebuild trims the result")
            assertMatchesTwin(f)
        }

        func testTurnEndingDuringRebuildSavesEverythingAndIgnoresTheLateResult() async throws {
            let f = makeFixture()
            f.session.installPersistentSessionBinding(.init(tabID: f.session.tabID, sessionID: UUID(), workspaceID: UUID()))
            f.session.hasLoadedPersistedState = true
            f.session.recordRestorationAuthoritative(.persistedPayloadApplied)
            let items = [AgentChatItem.user("Question"), .assistant("Answer"), .assistant("Last words")]
            for chat in [f.session, f.twin] {
                startRun(chat)
            }

            let started = f.gate.holdNextBuild()
            append(Array(items.prefix(2)), to: f.session)
            await fulfillment(of: [started], timeout: 10)
            let rebuild = try XCTUnwrap(f.session.derivedTranscriptRefreshTask)
            f.session.appendItem(items[2])
            f.session.runState = .completed
            f.scope.observation.prepareTerminalPublication(for: f.session)
            XCTAssertNil(f.session.derivedTranscriptRefreshTask)
            let save = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: f.session, isActiveOwnedForSave: false,
                perfRecorder: NoopAgentModePerfRecorder(), diagnosticPresentationID: "none"
            )

            append(items, to: f.twin)
            f.twin.runState = .completed
            rebuildDirectly(f.twin)
            XCTAssertEqual(save.snapshot.transcript, f.twin.transcript)

            f.gate.release()
            await rebuild.value
            assertMatchesTwin(f)
            XCTAssertNil(f.session.derivedTranscriptRefreshTask, "The late result must not start another rebuild")
        }

        /// Gives the chat and its twin a history and running output, up to the step before `output[step]`
        /// moves the turn of `movedMessageID` out of full detail.
        private func prepareChatsBeforeCompaction(
            _ f: Fixture
        ) async throws -> (messages: [AgentChatItem], output: [[AgentChatItem]], step: Int, movedMessageID: UUID) {
            let history = finishedTurns(60)
            let longestUncompacted = (1 ... 60).last { count in
                let transcript = AgentTranscriptIO.importLegacyItems(Array(history.prefix(count * 4)), terminalState: .completed)
                return !Self.hasCompactedTurn(AgentTranscriptCompactor.compact(transcript))
            }
            let uncompactedTurns = try XCTUnwrap(longestUncompacted)
            XCTAssertLessThan(uncompactedTurns, 60, "precondition: a long history is compacted")
            // One turn less leaves room for the next request, but not for much output.
            let seed = Array(history.prefix((uncompactedTurns - 1) * 4))
            let request = AgentChatItem.user("Next request")
            let output = (0 ..< 20).map { [AgentChatItem.assistant("Progress \($0)")] + toolItems($0) }

            let scout = f.scope.makeSession(tabID: UUID())
            for chat in [f.session, f.twin, scout] {
                append(seed, to: chat)
                rebuildDirectly(chat)
                startRun(chat)
                chat.appendItem(request)
                rebuildDirectly(chat)
                XCTAssertFalse(Self.hasCompactedTurn(chat.transcript), "precondition: nothing is compacted yet")
            }
            let firstCompacting = output.indices.dropLast().first { step in
                append(output[step], to: scout)
                rebuildDirectly(scout)
                return Self.hasCompactedTurn(scout.transcript)
            }
            let compactingStep = try XCTUnwrap(firstCompacting, "precondition: live output compacts an old turn")

            for step in 0 ..< compactingStep {
                append(output[step], to: f.session)
                await settle(f.session)
                append(output[step], to: f.twin)
                rebuildDirectly(f.twin)
            }
            let movedTurn = scout.transcript.turns.last { $0.retentionTier != .full }
            let movedMessageID = try XCTUnwrap(movedTurn?.request?.id)
            return (seed.filter { $0.kind == .user } + [request], output, compactingStep, movedMessageID)
        }

        /// The late result compacts old turns while newer rows have arrived. A row of those turns that
        /// stayed in the chat would repeat its turn after the next user message.
        func testNewerOutputWhileOldTurnsAreCompactedKeepsOnlyTheRowsStillNeeded() async throws {
            let f = makeFixture()
            let (messages, output, compactingStep, _) = try await prepareChatsBeforeCompaction(f)
            let directBuildsBefore = f.gate.mainThreadBuilds
            let started = f.gate.holdNextBuild()
            append(output[compactingStep], to: f.session)
            await fulfillment(of: [started], timeout: 10)
            append(output[compactingStep + 1], to: f.session)
            f.gate.release()
            await settle(f.session)
            for step in [compactingStep, compactingStep + 1] {
                append(output[step], to: f.twin)
                rebuildDirectly(f.twin)
            }
            XCTAssertEqual(f.gate.mainThreadBuilds, directBuildsBefore)
            XCTAssertTrue(Self.hasCompactedTurn(f.session.transcript))
            assertMatchesTwin(f)

            let followUp = AgentChatItem.user("Follow-up")
            f.session.appendItem(followUp)
            await settle(f.session)
            f.twin.appendItem(followUp)
            rebuildDirectly(f.twin)
            assertMatchesTwin(f)
            XCTAssertEqual(
                f.session.transcript.turns.compactMap(\.request?.id),
                (messages + [followUp]).map(\.id),
                "No turn is repeated or out of order"
            )
        }

        /// A tool of an older turn can keep printing while later turns run. No late result can then trim
        /// that turn, so the retry must end with a direct rebuild instead of another retry.
        func testSteadyOutputOfATurnThatLeavesFullDetailEndsWithOneDirectRebuild() async throws {
            let f = makeFixture()
            let (_, output, step, movedMessageID) = try await prepareChatsBeforeCompaction(f)
            let movedMessage = try XCTUnwrap(f.session.items.firstIndex { $0.id == movedMessageID })
            let printing = movedMessage + 2
            let printingID = f.session.items[printing].id
            XCTAssertEqual(f.session.items[printing].kind, .toolResult, "precondition: an old tool result")
            func printMore(_ text: String, in chat: AgentTabSession) {
                chat.mutateItem(at: printing) { item in
                    let result = #"{"content":"\#(text)","total_lines":1,"first_line":1,"last_line":1}"#
                    item.toolResultJSON = result
                    item.text = result
                }
            }
            let directBuildsBefore = f.gate.mainThreadBuilds
            let backgroundBuildsBefore = f.gate.backgroundBuilds

            let started = f.gate.holdNextBuild()
            append(output[step], to: f.session)
            await fulfillment(of: [started], timeout: 10)
            printMore("more", in: f.session)
            let retried = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [retried], timeout: 10)
            printMore("even more", in: f.session)
            append(output[step + 1], to: f.session)
            f.gate.release()
            await settle(f.session)

            XCTAssertEqual(f.gate.backgroundBuilds, backgroundBuildsBefore + 2, "No second retry")
            XCTAssertEqual(f.gate.mainThreadBuilds, directBuildsBefore + 1)
            XCTAssertFalse(f.session.items.contains { $0.id == printingID }, "The old turn is trimmed")
            XCTAssertEqual(f.session.items.suffix(3).map(\.id), output[step + 1].map(\.id), "The newest rows are shown")

            append(output[step], to: f.twin)
            printMore("even more", in: f.twin)
            append(output[step + 1], to: f.twin)
            rebuildDirectly(f.twin)
            assertMatchesTwin(f)
        }

        /// In a long chat the newest tool calls keep taking the detail of old turns, so nearly every
        /// result compacts something while the next output is already there.
        func testSteadyOutputInA500TurnChatNeverBuildsDirectly() async {
            let f = makeFixture()
            let history = finishedTurns(500)
            let request = AgentChatItem.user("Next request")
            for chat in [f.session, f.twin] {
                chat.setItemsSilently(history, reason: .persistedSessionHydration)
                chat.nextSequenceIndex = history.count
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: chat, reason: .coldLoad)
                startRun(chat)
                chat.appendItem(request)
                rebuildDirectly(chat)
            }
            func fullTurnIDs() -> [UUID] {
                f.session.transcript.turns.filter { $0.retentionTier == .full }.map(\.id)
            }
            let directBuildsBefore = f.gate.mainThreadBuilds
            let output = (0 ..< 20).map { [AgentChatItem.assistant("Progress \($0)")] + toolItems($0) }
            var resultsThatCompacted = 0

            var started = f.gate.holdNextBuild()
            append(output[0], to: f.session)
            await fulfillment(of: [started], timeout: 10)
            for step in 1 ..< output.count {
                let copiedSequenceIndex = f.session.nextSequenceIndex
                let fullBefore = fullTurnIDs()
                append(output[step], to: f.session)
                started = f.gate.holdNextBuild()
                f.gate.release()
                await fulfillment(of: [started], timeout: 10)
                XCTAssertEqual(f.session.transcript.nextSequenceIndex, copiedSequenceIndex, "Step \(step): the late result is shown")
                resultsThatCompacted += fullTurnIDs() == fullBefore ? 0 : 1
                XCTAssertEqual(Set(f.session.items.map(\.id)).count, f.session.items.count, "Step \(step): no row twice")
                XCTAssertEqual(f.session.items.suffix(3).map(\.id), output[step].map(\.id), "Step \(step): the newest rows stay")
            }
            f.gate.release()
            await settle(f.session)
            XCTAssertGreaterThan(resultsThatCompacted, 0, "precondition: output compacts old turns")
            for rows in output {
                append(rows, to: f.twin)
                rebuildDirectly(f.twin)
            }
            assertMatchesTwin(f)

            let followUp = AgentChatItem.user("Follow-up")
            f.session.appendItem(followUp)
            await settle(f.session)
            f.twin.appendItem(followUp)
            rebuildDirectly(f.twin)
            assertMatchesTwin(f)
            XCTAssertEqual(
                f.session.transcript.turns.map(\.id),
                (history.filter { $0.kind == .user } + [request, followUp]).map(\.id),
                "No turn is repeated, missing or out of order"
            )
            XCTAssertEqual(f.gate.mainThreadBuilds, directBuildsBefore)
        }

        // MARK: - Fixture

        private struct Fixture {
            let store: AgentSessionRuntimeStore
            let scope: AgentSessionRuntimeStore.Scope
            let session: AgentTabSession
            let twin: AgentTabSession
            let gate: BuildGate
        }

        private func makeFixture() -> Fixture {
            let store = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in })
            let scope = store.makeScope()
            let session = scope.makeSession(tabID: UUID())
            let twin = scope.makeSession(tabID: UUID())
            scope.replaceSessions([session.tabID: session, twin.tabID: twin])
            let gate = BuildGate(tabID: session.tabID)
            AgentTranscriptDebugInstrumentation.configure(.init(
                refreshAttemptHandler: { gate.buildStarted(tabID: $0.tabID) },
                projectionIdentityHandler: { _ in gate.buildFinished() }
            ))
            addTeardownBlock {
                AgentTranscriptDebugInstrumentation.reset()
                gate.release()
            }
            return Fixture(store: store, scope: scope, session: session, twin: twin, gate: gate)
        }

        /// Holds one background build after it has read its inputs. It never holds the main thread.
        private final class BuildGate: @unchecked Sendable {
            private let tabID: UUID
            private let lock = NSLock()
            private let released = DispatchSemaphore(value: 0)
            private let finished = DispatchSemaphore(value: 0)
            private var pendingHold: XCTestExpectation?
            private var mainThreadCount = 0
            private var backgroundCount = 0

            init(tabID: UUID) {
                self.tabID = tabID
            }

            var mainThreadBuilds: Int {
                lock.withLock { mainThreadCount }
            }

            var backgroundBuilds: Int {
                lock.withLock { backgroundCount }
            }

            /// The expectation is fulfilled when the next build of the chat has started.
            func holdNextBuild() -> XCTestExpectation {
                let started = XCTestExpectation(description: "Build started")
                lock.withLock { pendingHold = started }
                return started
            }

            func release() {
                released.signal()
            }

            func releaseAndBlockUntilBuildFinishes() -> Bool {
                released.signal()
                return finished.wait(timeout: .now() + 10) == .success
            }

            func buildStarted(tabID: UUID) {
                guard tabID == self.tabID else { return }
                let isDirectBuild = Thread.isMainThread || AgentSessionActor.shared.isCurrentExecutionContextOnActor()
                let hold: XCTestExpectation? = lock.withLock {
                    if isDirectBuild { mainThreadCount += 1 } else { backgroundCount += 1 }
                    defer { pendingHold = nil }
                    return pendingHold
                }
                guard let hold else { return }
                hold.fulfill()
                if !isDirectBuild { _ = released.wait(timeout: .now() + 30) }
            }

            func buildFinished() {
                finished.signal()
            }
        }

        /// Runs `before` and holds its rebuild, applies `during`, then checks that the result is not
        /// installed before the next rebuild. The twin receives the same changes directly.
        private func assertRebuildIsDropped(
            _ f: Fixture,
            shown: AgentTranscript,
            _ label: String,
            before: (AgentTabSession) -> Void,
            during: (AgentTabSession) -> Void
        ) async {
            let directBuildsBefore = f.gate.mainThreadBuilds
            let started = f.gate.holdNextBuild()
            before(f.session)
            await fulfillment(of: [started], timeout: 10)
            during(f.session)
            let restarted = f.gate.holdNextBuild()
            f.gate.release()
            await fulfillment(of: [restarted], timeout: 10)
            XCTAssertEqual(f.session.transcript, shown, "\(label): the late result must be dropped")
            f.gate.release()
            await settle(f.session)
            XCTAssertEqual(f.gate.mainThreadBuilds, directBuildsBefore, "\(label): the next rebuild also runs in the background")

            before(f.twin)
            during(f.twin)
            rebuildDirectly(f.twin)
        }

        private func assertMatchesTwin(_ f: Fixture, _ label: String = "", line: UInt = #line) {
            XCTAssertEqual(f.session.transcript, f.twin.transcript, label, line: line)
            XCTAssertEqual(f.session.items, f.twin.items, label, line: line)
            XCTAssertEqual(
                f.session.workingTranscriptProjection.workingRows, f.twin.workingTranscriptProjection.workingRows,
                label, line: line
            )
            XCTAssertNil(f.session.pendingSourceItemsMutationSummary, label, line: line)
            XCTAssertTrue(AgentSessionTranscriptRefreshRuntime.isDerivedTranscriptCurrent(for: f.session), label, line: line)
        }

        /// Waits for the scheduled refresh and for every refresh that it starts.
        private func settle(_ session: AgentTabSession) async {
            while let refresh = session.derivedTranscriptRefreshTask {
                await refresh.value
            }
        }

        private func rebuildDirectly(_ session: AgentTabSession) {
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
        }

        private func startRun(_ session: AgentTabSession) {
            session.beginRunAttempt(source: "test-background-rebuild")
            session.runState = .running
        }

        private func append(_ items: [AgentChatItem], to session: AgentTabSession) {
            for item in items {
                session.appendItem(item)
            }
        }

        private func toolItems(_ index: Int) -> [AgentChatItem] {
            let invocationID = UUID()
            let arguments = #"{"path":"Sources/File\#(index).swift"}"#
            return [
                .toolCall(name: "read_file", invocationID: invocationID, argsJSON: arguments),
                .toolResult(
                    name: "read_file", invocationID: invocationID, argsJSON: arguments,
                    resultJSON: #"{"content":"let x = \#(index)","total_lines":1,"first_line":1,"last_line":1,"display_path":"Sources/File\#(index).swift"}"#,
                    isError: false
                )
            ]
        }

        /// Four items per turn: request, tool call, tool result and answer.
        private func finishedTurns(_ count: Int) -> [AgentChatItem] {
            var items: [AgentChatItem] = []
            for turn in 0 ..< count {
                items.append(.user("Prompt \(turn)"))
                items.append(contentsOf: toolItems(turn))
                items.append(.assistant("Completed turn \(turn)."))
            }
            for index in items.indices {
                items[index].sequenceIndex = index
            }
            return items
        }

        private static func hasCompactedTurn(_ transcript: AgentTranscript) -> Bool {
            transcript.turns.contains { $0.retentionTier != .full }
        }
    }
#endif
