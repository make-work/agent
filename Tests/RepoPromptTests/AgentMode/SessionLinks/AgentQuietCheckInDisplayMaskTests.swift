import Combine
import CryptoKit
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

@MainActor
private final class MainActorFlagBox {
    var value = false
}

@MainActor
private final class MainActorValueBox<T> {
    var value: T
    init(_ value: T) {
        self.value = value
    }
}

@AgentSessionActor
private func publishSyncedTranscriptPresentation(
    vm: AgentModeViewModel,
    session: AgentTabSession,
    refreshDerived: Bool = true,
    reason: AgentDerivedTranscriptRefreshReason = .manualRefresh,
    forceRevision: Bool = false
) async {
    let (host, revision, restorationStore) = await MainActor.run {
        (vm.w25_currentRuntimeHost, vm.activeTranscriptPresentation.revision, vm.transcriptRestoration)
    }
    let snapshot: AgentW25SessionBindingsSnapshot = if refreshDerived {
        await host.w25RefreshDerivedTranscriptState(
            session: session,
            reason: reason,
            revision: revision,
            restorationStore: restorationStore
        )
    } else {
        host.w25BuildBindingsSnapshot(
            for: session,
            revision: revision,
            restorationStore: restorationStore
        )
    }
    await MainActor.run {
        vm.ui.statusPills.cacheBindingsSnapshot(snapshot)
        _ = vm.publishTranscriptPresentation(from: snapshot, forceRevision: forceRevision)
        vm.syncTranscriptUIState()
    }
}

@AgentSessionActor
final class AgentQuietCheckInDisplayMaskTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1)

    private func projection(
        _ rows: [AgentChatItem],
        tier: AgentTranscriptRetentionTier = .condensed,
        turnID: UUID = UUID(),
        spanID: UUID = UUID(),
        conclusionID: UUID? = nil,
        summary: AgentTranscriptTurnSummary? = nil
    ) -> AgentTranscriptProjection {
        let span = AgentTranscriptProviderResponseSpan(
            id: spanID,
            lifecycle: .completed,
            startedAt: date,
            completedAt: date,
            activities: rows.map { AgentTranscriptActivity(from: $0, toolExecution: AgentTranscriptToolNormalizer.toolExecution(for: $0)) }
        )
        let turn = AgentTranscriptTurn(
            id: turnID,
            responseSpans: [span],
            conclusionActivityID: conclusionID,
            retentionTier: tier,
            summary: summary,
            terminalState: .completed,
            startedAt: date,
            completedAt: date
        )
        return AgentTranscriptProjectionBuilder.build(from: AgentTranscript(turns: [turn]))
    }

    private func presentation(_ projection: AgentTranscriptProjection) -> AgentTranscriptPresentationSnapshot {
        .init(
            revision: 7,
            visibleBlocks: projection.workingBlocks,
            workingBlocks: projection.workingBlocks,
            visibleRows: projection.workingRows,
            workingRows: projection.workingRows,
            rowAnchorIndex: projection.rowAnchorIndex,
            anchorBlockIndex: projection.anchorBlockIndex
        )
    }

    func testCondensedSameMaskNowPreservesDistinctSourceKindsAndNarrationWithoutRawRows() async throws {
        let turnID = UUID(), spanID = UUID(), firstID = UUID(), quietID = UUID()
        let assignments: [(AgentChatItemKind, AgentChatItemKind)] = [(.system, .thinking), (.thinking, .system)]
        var originalNormalBlock: AgentTranscriptRenderBlock?
        for (firstKind, quietKind) in assignments {
            let rows = [
                AgentChatItem(id: firstID, timestamp: date, kind: firstKind, text: "[ack]", sequenceIndex: 0),
                AgentChatItem(id: quietID, timestamp: date, kind: quietKind, text: "[ack]", sequenceIndex: 1)
            ]
            let base = projection(rows, turnID: turnID, spanID: spanID)
            let before = try XCTUnwrap(base.workingBlocks.first)
            XCTAssertTrue(before.rows.isEmpty)
            XCTAssertTrue(before.groupedHistory?.sections.isEmpty == true)
            var normal = before
            normal.displaySummaryInputs = []
            if let originalNormalBlock { XCTAssertEqual(normal, originalNormalBlock, "Original same-input A/B counterexample") }
            originalNormalBlock = normal
            let masked = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation(base), archivedBlocks: base.workingBlocks, hiddenSourceIDs: [quietID])
            let block = try XCTUnwrap(masked.presentation.visibleBlocks.first)
            let summary = try XCTUnwrap(block.groupedHistory?.summary)
            XCTAssertEqual(summary.hiddenNoteCount, firstKind == .system ? 1 : 0)
            XCTAssertEqual(summary.hiddenProgressCount, firstKind == .thinking ? 1 : 0)
            XCTAssertEqual(summary.toolSummary?.shortNarration, firstKind == .thinking ? "[ack]" : nil)
            XCTAssertEqual(block.activityIDs, [firstID])
            XCTAssertEqual(block.anchorActivityID, firstID)
            XCTAssertNil(masked.presentation.rowAnchorIndex[quietID])
            XCTAssertEqual(masked.archivedBlocks, masked.presentation.visibleBlocks)
            XCTAssertEqual(base.workingBlocks.first?.activityIDs, [firstID, quietID], "Canonical/base projection was not changed")
            XCTAssertEqual(masked.presentation.revision, 7)
        }
    }

    func testCondensedRebuildPreservesLastBlankThinkingNarrationPolicy() async throws {
        let older = AgentChatItem.thinking("older ordinary thought", sequenceIndex: 0)
        let blank = AgentChatItem.thinking(" \n", sequenceIndex: 1)
        let quiet = AgentChatItem.assistant("[ack]", sequenceIndex: 2)
        let base = projection([older, blank, quiet])
        let surviving = projection([older, blank])
        XCTAssertNil(surviving.workingBlocks.first?.groupedHistory?.summary.toolSummary?.shortNarration)
        let result = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation(base), archivedBlocks: [], hiddenSourceIDs: [quiet.id])
        let summary = try XCTUnwrap(result.presentation.visibleBlocks.first?.groupedHistory?.summary)
        XCTAssertNil(summary.toolSummary?.shortNarration, "Rebuild uses the existing LAST thinking row, not an older nonblank thought")
        XCTAssertEqual(summary.hiddenProgressCount, 2)
    }

    func testHiddenAnchorCannotDropOrdinarySiblingAndEmptyGroupShellsDisappear() async {
        let first = AgentChatItem(kind: .thinking, text: "quiet", sequenceIndex: 0)
        let ordinary = AgentChatItem(kind: .thinking, text: "ordinary", sequenceIndex: 1)
        let base = projection([first, ordinary])
        let masked = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation(base), archivedBlocks: [], hiddenSourceIDs: [first.id])
        XCTAssertEqual(masked.presentation.visibleBlocks.count, 1)
        XCTAssertEqual(masked.presentation.visibleBlocks.first?.anchorActivityID, ordinary.id)
        XCTAssertEqual(masked.presentation.visibleBlocks.first?.groupedHistory?.summary.toolSummary?.shortNarration, "ordinary")
        let empty = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation(base), archivedBlocks: base.workingBlocks, hiddenSourceIDs: [first.id, ordinary.id])
        XCTAssertTrue(empty.presentation.visibleBlocks.isEmpty)
        XCTAssertTrue(empty.presentation.workingBlocks.isEmpty)
        XCTAssertTrue(empty.archivedBlocks.isEmpty)
        XCTAssertTrue(empty.presentation.rowAnchorIndex.isEmpty)
        XCTAssertTrue(empty.presentation.anchorBlockIndex.isEmpty)
        XCTAssertFalse(empty.presentation.archivedHistoryState.hasArchivedHistory)
    }

    func testSyntheticConclusionUsesOriginalSourceAnchorInBlocksFlatRowsAndBothIndexes() async throws {
        let sourceID = UUID(), turnID = UUID()
        let summary = AgentTranscriptTurnSummary(
            requestText: nil,
            conclusionText: "[ack]",
            compactConclusionText: "[ack]",
            middleSummaryText: nil,
            toolCount: 0,
            notableToolNames: [],
            keyPaths: [],
            compactedActivityCount: 0,
            hadWarning: false,
            hadError: false
        )
        let base = projection([], tier: .archived, turnID: turnID, conclusionID: sourceID, summary: summary)
        let row = try XCTUnwrap(base.archivedRows.first)
        XCTAssertNotEqual(row.id, sourceID)
        let snapshot = AgentTranscriptPresentationSnapshot(
            revision: 9,
            visibleBlocks: base.archivedBlocks,
            workingBlocks: base.archivedBlocks,
            visibleRows: base.archivedRows,
            workingRows: base.archivedRows,
            rowAnchorIndex: base.rowAnchorIndex,
            anchorBlockIndex: base.anchorBlockIndex
        )
        let masked = AgentTranscriptProjectionBuilder.maskForLocalDisplay(snapshot, archivedBlocks: base.archivedBlocks, hiddenSourceIDs: [sourceID])
        XCTAssertTrue(masked.presentation.visibleBlocks.isEmpty)
        XCTAssertTrue(masked.presentation.visibleRows.isEmpty)
        XCTAssertTrue(masked.presentation.workingRows.isEmpty)
        XCTAssertTrue(masked.presentation.rowAnchorIndex.isEmpty)
        XCTAssertTrue(masked.presentation.anchorBlockIndex.isEmpty)
        XCTAssertTrue(masked.archivedBlocks.isEmpty)
        XCTAssertEqual(base.archivedRows.first?.text, "[ack]", "Raw archived source remains visible to canonical readers")
    }

    func testNarrationOwnsBoundedSanitizedUnicodeCopyAndDoesNotPinSourceBody() async throws {
        let text = String(repeating: "👩🏽‍💻", count: 20000)
        let row = AgentChatItem(kind: .thinking, text: text, sequenceIndex: 0)
        let base = projection([row])
        let narration = try XCTUnwrap(base.workingBlocks.first?.displaySummaryInputs.first?.rows.first?.narration)
        XCTAssertEqual(narration.count, 121)
        XCTAssertGreaterThan(narration.utf8.count, 121, "The character policy is not a byte cap")
        XCTAssertEqual(narration, String(text.prefix(120)) + "…")
        var source = text
        var retained = narration
        source.withUTF8 { sourceBytes in
            retained.withUTF8 { retainedBytes in XCTAssertNotEqual(sourceBytes.baseAddress, retainedBytes.baseAddress) }
        }
        print("QUIET_C5_NARRATION bytes=\(narration.utf8.count) characters=\(narration.count) sourceBytes=\(text.utf8.count)")
        // Exact old sanitizer→120-character formatter, including NUL-induced grapheme joins.
        let boundaries = [
            "", "  ", String(repeating: "\0", count: 500),
            String(repeating: "a", count: 120), String(repeating: "a", count: 121),
            String(repeating: "a", count: 122) + "\0\u{0301}",
            String(repeating: "e\0\u{0301}", count: 180),
            String(repeating: "\0", count: 200) + String(repeating: "x", count: 200),
            " \n" + String(repeating: "👩🏽‍💻\0🇬🇧", count: 150) + " \n",
            String(repeating: "a", count: 119) + "e\0\u{0301}" + String(repeating: "z", count: 200)
        ]
        for body in boundaries {
            let sanitized = body.trimmingCharacters(in: .whitespacesAndNewlines).sanitizedForDisplay
            let expected: String? = sanitized.isEmpty ? nil : sanitized.count > 120 ? String(sanitized.prefix(120)) + "…" : sanitized
            let built = projection([AgentChatItem.thinking(body)])
            let actual = built.workingBlocks.flatMap(\.displaySummaryInputs).flatMap(\.rows).first?.narration
            XCTAssertEqual(actual, expected, "Prefix optimization must not invent a new truncation/sanitization policy")
        }
    }

    func testOldToolHeavyCondensedCacheRetainsOnlySummaryMetadataAfterRealCanonicalTrim() async throws {
        var source: AgentTranscript? = AgentTranscript(turns: (0 ..< 8).map { _ in AgentQuietCheckInReplay.toolHeavyTurn(date: date) })
        let old = try AgentTranscriptProjectionBuilder.buildWithCaches(from: XCTUnwrap(source), turnCaches: [:])
        let compacted = try AgentTranscriptCompactor.compact(XCTUnwrap(source))
        source = nil
        XCTAssertEqual(compacted.allActivities.map(\.itemKind), Array(repeating: .assistant, count: 8))
        let inputs = old.updatedTurnCaches.values.flatMap(\.workingBlocks).flatMap(\.displaySummaryInputs)
        let rows = inputs.flatMap(\.rows)
        XCTAssertEqual(rows.count, 392)
        let narrationBytes = rows.reduce(0) { $0 + ($1.narration?.utf8.count ?? 0) }
        XCTAssertEqual(narrationBytes, 8 * (120 + "…".utf8.count))
        XCTAssertTrue(rows.allSatisfy { ($0.narration?.count ?? 0) <= 121 })
        let masked = AgentTranscriptProjectionBuilder.maskForLocalDisplay(
            presentation(old.projection),
            archivedBlocks: [],
            hiddenSourceIDs: Set(rows.filter { $0.kind == .thinking }.map(\.id))
        )
        XCTAssertTrue(masked.presentation.visibleBlocks.allSatisfy { $0.groupedHistory?.summary.hiddenToolCardCount == 24 })
        XCTAssertTrue(masked.presentation.visibleBlocks.allSatisfy { $0.groupedHistory?.summary.toolSummary?.shortNarration == nil })
        let replacement = AgentTranscriptProjectionBuilder.buildWithCaches(from: compacted, turnCaches: old.updatedTurnCaches)
        XCTAssertTrue(replacement.projection.workingBlocks.flatMap(\.displaySummaryInputs).isEmpty)
        let blockIDBytes = inputs.reduce(0) { $0 + $1.blockID.utf8.count }
        let identityArrayBytes = inputs.reduce(0) { $0 + $1.activityIDs.count * MemoryLayout<UUID>.stride }
        let valueElementBytes = inputs.count * MemoryLayout<AgentTranscriptDisplaySummaryInput>.stride + rows.count * MemoryLayout<AgentTranscriptDisplaySummaryInput.Row>.stride
        print("QUIET_C5_SUMMARY_RETENTION turns=8 tools=192 inputBlocks=\(inputs.count) inputRows=\(rows.count) narrationUTF8Bytes=\(narrationBytes) blockIDUTF8Bytes=\(blockIDBytes) activityIDElementBytes=\(identityArrayBytes) valueElementBytes=\(valueElementBytes) retainedRawPayloadBytes=0 postTrimCanonicalActivities=0 replacementInputRows=0")
    }

    func testMixedFullFrozenSummaryRebuildPreservesToolsAndOrdinaryNarration() async throws {
        let turnID = UUID(), spanID = UUID()
        let ordinary = AgentChatItem.assistant("ordinary explanation", sequenceIndex: 0)
        let quiet = AgentChatItem.thinking("quiet private thought", sequenceIndex: 1)
        var rows = [ordinary, quiet]
        for index in 0 ..< 20 {
            rows.append(.init(kind: .toolResult, text: "source \(index)", toolName: "read_file", toolInvocationID: UUID(), toolResultJSON: "{}", sequenceIndex: rows.count))
        }
        let span = AgentTranscriptProviderResponseSpan(id: spanID, lifecycle: .completed, startedAt: date, completedAt: date, activities: rows.map { .init(from: $0, toolExecution: AgentTranscriptToolNormalizer.toolExecution(for: $0)) })
        let turn = AgentTranscriptTurn(id: turnID, responseSpans: [span], retentionTier: .full, terminalState: .completed, startedAt: date, completedAt: date)
        let frozen = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: .init(turns: [turn]))
        XCTAssertNotNil(frozen.turns.first?.responseSpans.first?.fullRenderGroupedHistoryCache)
        let base = AgentTranscriptProjectionBuilder.build(from: frozen)
        let normal = try XCTUnwrap(base.workingBlocks.first(where: { $0.kind == .groupedHistory }))
        XCTAssertFalse(try XCTUnwrap(normal.groupedHistory).sections.isEmpty)
        XCTAssertTrue(normal.displaySummaryInputs.isEmpty, "Full materialization reuses existing sections, not duplicate raw children")
        let result = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation(base), archivedBlocks: base.workingBlocks, hiddenSourceIDs: [quiet.id])
        let group = try XCTUnwrap(result.presentation.visibleBlocks.first(where: { $0.kind == .groupedHistory })?.groupedHistory)
        XCTAssertEqual(group.summary.hiddenProgressCount, 0)
        XCTAssertEqual(group.summary.hiddenAssistantCount, 1)
        XCTAssertEqual(group.summary.hiddenToolCardCount, normal.groupedHistory?.summary.hiddenToolCardCount)
        XCTAssertEqual(group.summary.toolSummary?.shortNarration, "ordinary explanation")
        XCTAssertFalse(group.sections.flatMap(\.childBlocks).flatMap(\.rows).contains(where: { $0.id == quiet.id }))
        XCTAssertEqual(base.workingBlocks.first(where: { $0.kind == .groupedHistory }), normal)
        XCTAssertEqual(result.archivedBlocks, result.presentation.visibleBlocks)
    }

    private func liveFixture() async throws -> (AgentSessionLinkRunnerHarness, WorkspaceManagerViewModel, AgentTabSession) {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let tabID = UUID()
        let manager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(on: harness.host, tabID: tabID, name: "Quiet display fixture")
        let session = await harness.host.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        let installedBinding = await harness.host.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true)
        _ = try XCTUnwrap(installedBinding)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.installRunID(UUID())
        return (harness, manager, session)
    }

    func testSameRevisionHydrationRefreshesMaskedAndEmptyDisplayAndRestoreSignalWithoutGetterWork() async throws {
        for hasMask in [false, true] {
            let f = try await AgentQuietReplyFixture()
            let vm = await MainActor.run { f.window.agentModeViewModel }
            let session = f.session
            let sessionTabID = session.tabID
            let ordinary = session.items[1]
            var quietRowID: UUID?
            if hasMask {
                try f.appendReply()
                quietRowID = session.items.last?.id
                XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
            }
            session.runState = .completed
            XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "W4.hydration"))
            session.clearCurrentBindingHydration()
            await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: false)
            let (before, warmBox, baseRevision) = await MainActor.run {
                (vm.ui.transcript.snapshot, vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID), vm.activeTranscriptPresentation.revision)
            }
            let warm = try XCTUnwrap(warmBox)
            XCTAssertFalse(before.isHydrated)
            XCTAssertFalse(warm.result.presentation.bindingsHydrated)
            XCTAssertNil(warm.result.presentation.hydratedPersistentBinding)
            XCTAssertNil(warm.result.presentation.hydratedBindingTransitionGeneration)
            let hidden = session.quietLedger.hiddenSourceIDs
            XCTAssertEqual(hidden.isEmpty, !hasMask)
            let maskRevision = session.quietLedger.displayMaskRevision

            // The only transition is the existing hydration setter: no presentation republish.
            let (after, hydratedBox) = await MainActor.run {
                vm.test_setActiveSessionBindingsAreHydrated(true)
                return (vm.ui.transcript.snapshot, vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID))
            }
            XCTAssertTrue(after.isHydrated)
            XCTAssertEqual(after.presentationRevision, baseRevision)
            XCTAssertEqual(after.displayMaskRevision, maskRevision)
            XCTAssertTrue(after.presentation.bindingsHydrated, "mask=\(hasMask): cache must expose hydration at the same revision")
            XCTAssertEqual(after.presentation.hydratedPersistentBinding, session.authoritativeHydratedBinding)
            XCTAssertEqual(after.presentation.hydratedBindingTransitionGeneration, session.authoritativeHydratedBindingTransitionGeneration)
            XCTAssertEqual(session.quietLedger.hiddenSourceIDs, hidden)
            XCTAssertTrue(after.presentation.visibleRows.contains(where: { $0.id == ordinary.id }))
            if let quietRowID {
                XCTAssertFalse(after.presentation.visibleRows.contains(where: { $0.id == quietRowID }))
                XCTAssertTrue(session.items.contains(where: { $0.id == quietRowID }))
            }
            func restoreSignal(_ snapshot: AgentTranscriptUISnapshot) -> AgentTranscriptRestoreSignal {
                .init(
                    tabID: snapshot.presentation.tabID,
                    bindingsHydrated: snapshot.presentation.bindingsHydrated,
                    presentationRevision: snapshot.presentation.revision
                )
            }
            XCTAssertEqual(AgentTranscriptActivationRepaintRemountPolicy.remountKey(
                oldSignal: restoreSignal(before), newSignal: restoreSignal(after), currentTabID: sessionTabID,
                rehydratePhase: .awaitingHydration(tabID: sessionTabID, target: .liveBottom),
                lastRemountKey: nil, remountCount: 0, layoutPassToken: 42
            ), .init(tabID: sessionTabID, presentationRevision: baseRevision, layoutPassToken: 42))
            let hydrated = try XCTUnwrap(hydratedBox)
            XCTAssertEqual(hydrated.key, warm.key, "no new key state/revision is needed")
            let publications = await MainActor.run {
                var publications = 0
                let updates = vm.ui.transcript.$snapshot.dropFirst().sink { _ in publications += 1 }
                for _ in 0 ..< 100 {
                    _ = vm.makeTranscriptUISnapshot()
                    vm.syncTranscriptUIState()
                    hydrated.result.presentation.visibleBlocks.withUnsafeBufferPointer { old in
                        vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID)?.result.presentation.visibleBlocks.withUnsafeBufferPointer { current in
                            XCTAssertEqual(old.baseAddress, current.baseAddress)
                        }
                    }
                }
                updates.cancel()
                return publications
            }
            XCTAssertEqual(publications, 0, "unchanged sync/getters reuse without publication")

            // Real binding application suppresses intermediate UI sync. Its performance-only
            // assignment keeps the same revision, but must invalidate BEFORE the suppression guard.
            let currentArming = await MainActor.run { vm.activeTranscriptFollowBindingState.armingState }
            session.transcriptPerformanceSnapshot.projectionPublishCount += 1
            session.transcriptAutoFollowArmingState = currentArming == .armed
                ? .disarmedAfterManualDetach : .armed
            let followObserved = expectation(description: "suppressed binding application observed")
            let (followSub, observedState) = await MainActor.run { () -> (AnyCancellable, MainActorFlagBox) in
                let box = MainActorFlagBox()
                let sub = vm.$activeTranscriptFollowBindingState.dropFirst().sink { _ in
                    box.value = true
                    XCTAssertTrue(vm.isRestoringState, "observation is inside real suppressed binding application")
                    XCTAssertNil(vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID), "presentation assignment invalidates even while UI sync is suppressed")
                    followObserved.fulfill()
                }
                vm.applySessionToBindings(session)
                return (sub, box)
            }
            await fulfillment(of: [followObserved], timeout: 3)
            let (observedSuppressedPublication, finalRevision, finalPerf, finalBox) = await MainActor.run {
                followSub.cancel()
                return (
                    observedState.value,
                    vm.activeTranscriptPresentation.revision,
                    vm.activeTranscriptPresentation.performanceSnapshot,
                    vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID)
                )
            }
            XCTAssertTrue(observedSuppressedPublication)
            XCTAssertEqual(finalRevision, baseRevision)
            XCTAssertEqual(session.quietLedger.displayMaskRevision, maskRevision)
            let final = try XCTUnwrap(finalBox)
            XCTAssertEqual(final.key, hydrated.key)
            XCTAssertEqual(final.result.presentation.performanceSnapshot, finalPerf)
            XCTAssertTrue(final.result.presentation.bindingsHydrated)
            XCTAssertEqual(session.quietLedger.hiddenSourceIDs, hidden)
            if let quietRowID { XCTAssertFalse(final.result.presentation.visibleRows.contains(where: { $0.id == quietRowID })) }
            await vm.test_retireAndCancelFixture()
            print("QUIET_A3_HYDRATION mask=\(hasMask) sameBaseRevision=true sameMaskRevision=true getterSyncIterations=100 unchangedPublications=\(publications) suppressedPublicationObserved=\(observedSuppressedPublication) blockVisits=\(final.result.blockVisits) rowVisits=\(final.result.rowVisits) anchorVisits=\(final.result.anchorVisits)")
        }
    }

    func testFullBufferedLeadingQuietNarrationDoesNotSurviveInFrozenToolsSummary() async throws {
        let quiet = AgentChatItem.assistant("[ack]", sequenceIndex: 0)
        var rows = [quiet]
        for index in 0 ..< 20 {
            rows.append(.init(kind: .toolResult, text: "source \(index)", toolName: "read_file", toolInvocationID: UUID(), toolResultJSON: "{}", sequenceIndex: rows.count))
        }
        let turn = AgentTranscriptTurn(responseSpans: [.init(lifecycle: .completed, startedAt: date, completedAt: date, activities: rows.map { .init(from: $0, toolExecution: AgentTranscriptToolNormalizer.toolExecution(for: $0)) })], retentionTier: .full, terminalState: .completed, startedAt: date, completedAt: date)
        let frozen = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(in: .init(turns: [turn]))
        let base = AgentTranscriptProjectionBuilder.build(from: frozen)
        let original = try XCTUnwrap(base.workingBlocks.first(where: { $0.kind == .groupedHistory }))
        XCTAssertEqual(base.workingBlocks.first?.rows.first?.id, quiet.id, "Real leading-assistant buffering, outside group sections")
        XCTAssertEqual(original.groupedHistory?.summary.toolSummary?.shortNarration, "[ack]")
        XCTAssertFalse(try XCTUnwrap(original.groupedHistory).sections.flatMap(\.childBlocks).flatMap(\.rows).contains(where: { $0.id == quiet.id }))
        let result = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation(base), archivedBlocks: base.workingBlocks, hiddenSourceIDs: [quiet.id])
        let masked = try XCTUnwrap(result.presentation.visibleBlocks.first(where: { $0.kind == .groupedHistory }))
        XCTAssertNil(masked.groupedHistory?.summary.toolSummary?.shortNarration, "Hidden buffered source cannot remain as narration in frozen summary")
        XCTAssertEqual(masked.groupedHistory?.summary.hiddenToolCardCount, original.groupedHistory?.summary.hiddenToolCardCount)
        XCTAssertEqual(result.archivedBlocks, result.presentation.visibleBlocks)
    }

    private func certifiedDisplayFixture() async throws -> AgentQuietReplyFixture {
        let f = try await AgentQuietReplyFixture.assembled()
        try f.appendReply()
        XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
        f.session.runState = .completed
        XCTAssertTrue(f.session.endRunAttempt(ifCurrent: f.owner, source: "W4.display-cache"))
        let vm = await MainActor.run { f.window.agentModeViewModel }
        vm.test_refreshDerivedTranscriptState(f.session, reason: .manualRefresh)
        return f
    }

    func testOrdinaryTerminalPhaseStillPublishesFinalTranscriptWithoutQuietHistory() async throws {
        let f = try await AgentQuietReplyFixture.assembled(agent: .antigravity, routine: false)
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        XCTAssertTrue(session.quietLedger.hiddenSourceIDs.isEmpty)
        XCTAssertNil(session.quietLedger.routineWakeID(owner: f.owner))
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: false, forceRevision: true)
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
        session.appendItem(.assistant("Final ordinary terminal output", sequenceIndex: session.nextSequenceIndex))
        XCTAssertEqual(f.seal()?.ordinaryThrough, 1)
        session.runState = .completed
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: true)
        let (prepared, visibleBeforeComplete) = await MainActor.run {
            let prepared = vm.prepareQuietTranscriptDisplay()
            vm.syncTranscriptUIState()
            return (prepared, vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.text == "Final ordinary terminal output" })
        }
        XCTAssertTrue(prepared, "An ordinary publication must not defer just because the terminal barrier owns the phase")
        XCTAssertTrue(visibleBeforeComplete)
        XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "ordinary.terminal.display"))
        session.runLifecycle.completeTerminalCommit()
        let visibleAfterComplete = await MainActor.run {
            vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.text == "Final ordinary terminal output" }
        }
        XCTAssertTrue(visibleAfterComplete)
        await vm.test_retireAndCancelFixture()
    }

    func testMarkerlessQuietTerminalDeferralRetriesAfterOwnerAndMarkerRetire() async throws {
        let f = try await AgentQuietReplyFixture.assembled(agent: .antigravity)
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        let sessionTabID = session.tabID
        session.quietLedger.retireUnmaterializedWake(f.wakeID)
        let reply = try f.appendACPReply()
        XCTAssertNotNil(session.quietDisplayCandidate)
        XCTAssertTrue(session.quietLedger.hiddenSourceIDs.isEmpty)
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: false, forceRevision: false)
        let preparedDuringCommit = await MainActor.run { vm.prepareQuietTranscriptDisplay() }
        XCTAssertFalse(preparedDuringCommit)
        XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
        session.runState = .completed
        XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "quiet.markerless.terminal.display"))
        XCTAssertNil(session.activeRunOwnership)
        XCTAssertTrue(session.quietLedger.hiddenSourceIDs.isEmpty)
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: true)
        let preparedAfterRetirement = await MainActor.run { vm.prepareQuietTranscriptDisplay() }
        XCTAssertFalse(preparedAfterRetirement, "An actual deferral survives retirement until phase end")
        let original = session.onQuietDisplayMaskChanged
        var phaseEndRefreshes = 0
        session.onQuietDisplayMaskChanged = { current in
            XCTAssertFalse(current.terminalCommitInProgress)
            phaseEndRefreshes += 1
            original?(current)
        }
        session.runLifecycle.completeTerminalCommit()
        XCTAssertEqual(phaseEndRefreshes, 1)
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: false, forceRevision: false)
        let (hasCache, containsReply) = await MainActor.run {
            (
                vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID) != nil,
                vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.id == reply }
            )
        }
        XCTAssertTrue(hasCache)
        XCTAssertFalse(containsReply)
        XCTAssertTrue(session.items.contains { $0.id == reply && $0.quietCheckInWakeID == f.wakeID })
        session.onQuietDisplayMaskChanged = original
        await vm.test_retireAndCancelFixture()
    }

    func testW4InactiveActivationAndSourceRevocationInvalidateExactDisplayCache() async throws {
        let f = try await certifiedDisplayFixture()
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        let sessionTabID = session.tabID
        let canonical = session.transcript
        await MainActor.run { vm.test_setCurrentTabIDOverride(UUID()) }
        AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(canonical, to: session)
        let inactiveCache = await MainActor.run { vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID) }
        XCTAssertNil(inactiveCache, "Inactive install prepares no display")
        await MainActor.run { vm.test_setCurrentTabIDOverride(sessionTabID) }
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: false, forceRevision: false)
        let (containsToken, beforeBox) = await MainActor.run {
            (
                vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.text == "[rp:noop]" },
                vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID)
            )
        }
        XCTAssertFalse(containsToken)
        let before = try XCTUnwrap(beforeBox)
        let index = try XCTUnwrap(session.items.lastIndex { $0.text == "[rp:noop]" })
        session.mutateItem(at: index) { $0.text = "Substantively changed ordinary work" }
        XCTAssertNil(session.items[index].quietCheckInWakeID)
        XCTAssertNil(session.quietTranscriptDisplayCache)
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: false)
        let (containsUpdated, afterKey) = await MainActor.run {
            (
                vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.text == "Substantively changed ordinary work" },
                vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID)?.key
            )
        }
        XCTAssertTrue(containsUpdated)
        XCTAssertNotEqual(afterKey, before.key)
        session.clearDerivedTranscriptCaches()
        XCTAssertNil(session.quietTranscriptDisplayCache)
        await vm.test_retireAndCancelFixture()
    }

    func testW4StableArchivedProofAndWindowedAliasesReusePreparedStorage() async throws {
        let f = try await certifiedDisplayFixture()
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        let sessionTabID = session.tabID
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w4-archive-replacement-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fWorkspace = f.workspace
        await fWorkspace.awaitInitialized()
        let workspace: WorkspaceModel = try await MainActor.run {
            var workspace = try XCTUnwrap(fWorkspace.activeWorkspace)
            workspace.customStoragePath = directory
            fWorkspace.activeWorkspace = workspace
            if let index = fWorkspace.workspaces.firstIndex(where: { $0.id == workspace.id }) { fWorkspace.workspaces[index] = workspace }
            return workspace
        }
        let history = (0 ..< 2000).map { index in
            AgentTranscriptTurn(conclusionActivityID: UUID(), retentionTier: .archived, summary: .init(requestText: nil, conclusionText: "ordinary history \(index)", compactConclusionText: "ordinary history \(index)", middleSummaryText: nil, toolCount: 0, notableToolNames: [], keyPaths: [], compactedActivityCount: 0, hadWarning: false, hadError: false), terminalState: .completed, startedAt: date, completedAt: date)
        }
        let request = AgentChatItem.user("ordinary live request", sequenceIndex: 10000)
        let stream = AgentChatItem.assistant("ordinary live stream", sequenceIndex: 10001)
        let live = AgentTranscriptIO.buildTranscript(from: [request, stream], terminalState: .running, compact: false)
        var certified = session.transcript.turns[0]
        certified.retentionTier = .archived
        let retained = AgentTranscriptCompactor.compact(AgentTranscript(turns: history + [certified] + live.turns, nextSequenceIndex: 10002))
        XCTAssertTrue(AgentTranscriptProjectionBuilder.build(from: retained).archivedRows.contains { $0.text == "[rp:noop]" }, "Canonical archived audit retains its synthetic quiet conclusion")
        session.runState = .running
        AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(retained, to: session)
        session.setItemsSilentlyForRetentionCompaction([request, stream])
        session.nextSequenceIndex = retained.nextSequenceIndex
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: false, forceRevision: true)
        let initialBox = await MainActor.run { vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID) }
        let initial = try XCTUnwrap(initialBox)
        let installed = session.archivedTranscriptSnapshot
        XCTAssertGreaterThanOrEqual(initial.result.archivedBlocks.count, 2000)
        XCTAssertEqual(initial.result.archivedBlocks.flatMap(\.rows).filter { $0.text.hasPrefix("ordinary history ") }.map(\.text), (0 ..< 2000).map { "ordinary history \($0)" })
        XCTAssertTrue(initial.result.archivedBlocks.flatMap(\.rows).contains { $0.text == "Existing ordinary conclusion" })
        XCTAssertFalse(initial.result.archivedBlocks.flatMap(\.rows).contains { $0.text == "[rp:noop]" })
        XCTAssertTrue(session.quietLedger.hiddenSourceIDs.contains(f.wakeID), "A still-admissible producer-owned unmaterialized wake is separate from saved proof")
        for index in 0 ..< 3 {
            session.mutateItem(at: 1) { $0.text = "ordinary streamed text \(index)"
                $0.isStreaming = true
            }
            await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, reason: .liveMutation, forceRevision: true)
            let cacheBox = await MainActor.run { vm.ui.statusPills.cachedQuietDisplay(for: sessionTabID) }
            let cache = try XCTUnwrap(cacheBox)
            XCTAssertTrue(cache.result.presentation.visibleRows.contains { $0.id == stream.id && $0.text == "ordinary streamed text \(index)" })
            XCTAssertEqual(cache.result.archiveBlockVisits, 0)
            XCTAssertEqual(cache.result.archiveRowVisits, 0)
            XCTAssertEqual(cache.result.archivedBlocks, initial.result.archivedBlocks)
            initial.result.archivedBlocks.withUnsafeBufferPointer { old in cache.result.archivedBlocks.withUnsafeBufferPointer { XCTAssertEqual(old.baseAddress, $0.baseAddress) } }
            installed.blocks.withUnsafeBufferPointer { old in session.archivedTranscriptSnapshot.blocks.withUnsafeBufferPointer { XCTAssertEqual(old.baseAddress, $0.baseAddress) } }
        }
        // Real reveal/window writers may overlap flattened archive rows but must not revive
        // the canonical quiet alias, nor drop the surviving ordinary synthetic conclusion.
        await vm.setCompressedHistoryVisibilityAsync(tabID: sessionTabID, isRevealed: true)
        await vm.setTranscriptWindowExpandedAsync(tabID: sessionTabID, isExpanded: true)
        let revealed = await MainActor.run {
            vm.syncTranscriptUIState()
            return vm.ui.transcript.snapshot
        }
        XCTAssertFalse((revealed.presentation.visibleRows + revealed.archivedBlocks.flatMap(\.rows)).contains { $0.text == "[rp:noop]" })
        XCTAssertTrue(revealed.presentation.visibleRows.contains { $0.text == "Existing ordinary conclusion" })
        session.runState = .completed
        await session.saveDebounceTask?.value
        let oldArchiveIdentity = session.transcript.turns[10].conclusionActivityID
        let oldToken = AgentTranscriptProjectionBuilder.validationToken(for: session.transcript.turns[10], excludingQuiet: true)
        let oldBinding = session.persistentSessionBindingIdentity
        var changed = session.transcript
        print("W4_ARCHIVE_INPUT tier=\(changed.turns[10].retentionTier) compactSummary=\(changed.turns[10].summary?.compactConclusionText ?? "nil") retainedTier=\(retained.turns[10].retentionTier) retainedCompactSummary=\(retained.turns[10].summary?.compactConclusionText ?? "nil")")
        _ = try XCTUnwrap(changed.turns[10].summary, "Archive replacement fixture must still have its canonical retained summary before mutation")
        changed.turns[10].summary?.conclusionText = "changed archived conclusion"
        changed.turns[10].summary?.compactConclusionText = "changed archived conclusion"
        XCTAssertEqual(changed.turns[10].conclusionActivityID, oldArchiveIdentity)
        XCTAssertEqual(AgentTranscriptProjectionBuilder.validationToken(for: changed.turns[10], excludingQuiet: true), oldToken, "Same-ID summary content can change without changing this deliberately bounded token")
        let payload = try AgentSession(id: XCTUnwrap(session.activeAgentSessionID), workspaceID: workspace.id, composeTabID: sessionTabID, name: "Same-ID archive replacement", transcript: changed)
        let savedURL = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
        let saved = try await AgentSessionDataService.shared.loadAgentSession(from: savedURL)
        XCTAssertEqual(saved.transcript?.turns[10].summary?.compactConclusionText, "changed archived conclusion", "Normal saved canonical payload must contain same-ID changed content")
        let revisionBeforeHydration = session.sourceItemsRevision
        var hydrationBuilds = 0
        AgentTranscriptDebugInstrumentation.configure(.init(projectionBuildHandler: { _ in hydrationBuilds += 1 }))
        defer { AgentTranscriptDebugInstrumentation.reset() }
        // Exercise the actual persisted replacement writer, without clearing caches or
        // inventing an ID/revision bump: preparePersistedHydration builds without prior
        // turn caches; applyPersistedHydration installs that prepared value at the same binding.
        session.hasLoadedPersistedState = false
        let reloaded = await vm.ensureSessionReady(tabID: sessionTabID, reconnectActiveProviders: false)
        let settlement = await MainActor.run { vm.selectedRestorationSettlement() }
        print("W4_ARCHIVE_WRITER saved=\(saved.transcript?.turns[10].summary?.compactConclusionText ?? "nil") restored=\(reloaded.transcript.turns[10].summary?.compactConclusionText ?? "nil") builds=\(hydrationBuilds) sourceRevision=\(revisionBeforeHydration)->\(reloaded.sourceItemsRevision) settlement=\(settlement)")
        XCTAssertTrue(reloaded === session)
        XCTAssertEqual(reloaded.transcript.turns[10].summary?.compactConclusionText, "changed archived conclusion", "Real loader must apply the changed canonical content before display checks")
        XCTAssertTrue(reloaded.qualifiedRestorationReadiness.isAuthoritative)
        XCTAssertEqual(reloaded.persistentSessionBindingIdentity, oldBinding)
        XCTAssertEqual(reloaded.transcript.turns[10].conclusionActivityID, oldArchiveIdentity)
        XCTAssertEqual(AgentTranscriptProjectionBuilder.validationToken(for: reloaded.transcript.turns[10], excludingQuiet: true), oldToken)
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: false, forceRevision: true)
        let afterReloadSnapshot = await MainActor.run { vm.ui.transcript.snapshot }
        XCTAssertTrue(afterReloadSnapshot.archivedBlocks.flatMap(\.rows).contains { $0.text == "changed archived conclusion" })
        XCTAssertFalse((afterReloadSnapshot.presentation.visibleRows + afterReloadSnapshot.archivedBlocks.flatMap(\.rows)).contains { $0.text == "[rp:noop]" })
        // Exact source/anchor retirement clears only materialized live membership. It cannot
        // reconstitute quiet proof from text after a later unstamped hydration.
        AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(.empty, to: session)
        session.setItemsSilently([.assistant("Unstamped ordinary reload")], reason: .persistedSessionHydration)
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: true)
        let unstampedVisible = await MainActor.run {
            vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.text == "Unstamped ordinary reload" }
        }
        XCTAssertTrue(unstampedVisible)
        await vm.test_retireAndCancelFixture()
    }

    func testW4FrozenSummaryInputsSharePreparedStorage() async throws {
        let transcript = AgentTranscript(turns: (0 ..< 8).map { _ in AgentQuietCheckInReplay.toolHeavyTurn(date: date) })
        let built = AgentTranscriptProjectionBuilder.buildWithCaches(from: transcript, turnCaches: [:])
        var sharedInputBuffers = 0
        for _ in 0 ..< 3 {
            let reused = AgentTranscriptProjectionBuilder.buildWithCaches(from: transcript, turnCaches: built.updatedTurnCaches)
            for (id, old) in built.updatedTurnCaches {
                let current = try XCTUnwrap(reused.updatedTurnCaches[id])
                let oldBlock = try XCTUnwrap(old.workingBlocks.first)
                let currentBlock = try XCTUnwrap(current.workingBlocks.first)
                oldBlock.displaySummaryInputs.withUnsafeBufferPointer { first in
                    currentBlock.displaySummaryInputs.withUnsafeBufferPointer { second in
                        XCTAssertEqual(first.baseAddress, second.baseAddress)
                        sharedInputBuffers += 1
                    }
                }
            }
        }
        XCTAssertEqual(sharedInputBuffers, 24)
    }

    func testEmptyLocalMaskRetiresOnlyDisplayMetadataNotHydrationOrCanonicalFollowScope() async {
        let row = AgentChatItem.assistant("[ack]", sequenceIndex: 0)
        let projected = projection([row], tier: .full)
        let turnID = projected.workingBlocks[0].turnID
        let base = AgentTranscriptPresentationSnapshot(
            tabID: UUID(), revision: 17, visibleBlocks: projected.workingBlocks, workingBlocks: projected.workingBlocks,
            visibleRows: projected.workingRows, workingRows: projected.workingRows,
            rowAnchorIndex: projected.rowAnchorIndex, anchorBlockIndex: projected.anchorBlockIndex,
            bindingsHydrated: true,
            metadata: .init(latestTurnID: turnID, dynamicSummaryLockTargetTurnID: turnID, recentAssistantItemIDs: [row.id])
        )
        let result = AgentTranscriptProjectionBuilder.maskForLocalDisplay(base, archivedBlocks: [], hiddenSourceIDs: [row.id]).presentation
        XCTAssertNil(result.metadata.latestTurnID)
        XCTAssertNil(result.metadata.dynamicSummaryLockTargetTurnID)
        XCTAssertTrue(result.metadata.recentAssistantItemIDs.isEmpty)
        XCTAssertEqual(result.tabID, base.tabID)
        XCTAssertEqual(result.revision, 17)
        XCTAssertTrue(result.bindingsHydrated)
        XCTAssertEqual(base.metadata.dynamicSummaryLockTargetTurnID, turnID)
    }

    func testNoRemovalPreservesExactWindowedMetadataAndPartialTurnSurvival() async {
        let quiet = AgentChatItem.assistant("[ack]", sequenceIndex: 0)
        let ordinary = AgentChatItem.assistant("ordinary", sequenceIndex: 1)
        let projected = projection([quiet, ordinary], tier: .full)
        let turnID = projected.workingBlocks[0].turnID
        let outsideWindow = UUID()
        for target in [turnID, outsideWindow] {
            let base = AgentTranscriptPresentationSnapshot(
                revision: 31, workingBlocks: projected.workingBlocks, workingRows: projected.workingRows,
                rowAnchorIndex: projected.rowAnchorIndex, anchorBlockIndex: projected.anchorBlockIndex,
                archivedHistoryState: .init(hasArchivedHistory: true, presentedRowCount: 71, blockCount: 19),
                metadata: .init(latestTurnID: target, dynamicSummaryLockTargetTurnID: target)
            )
            let unchanged = AgentTranscriptProjectionBuilder.maskForLocalDisplay(base, archivedBlocks: [], hiddenSourceIDs: [UUID()])
            XCTAssertEqual(unchanged.presentation, base, "No removal is exactly the caller's windowed presentation")
            XCTAssertEqual(unchanged.anchorVisits, 0, "No-op masking does not rebuild the anchor indexes")
            let partial = AgentTranscriptProjectionBuilder.maskForLocalDisplay(base, archivedBlocks: [], hiddenSourceIDs: [quiet.id])
            XCTAssertEqual(partial.presentation.metadata, base.metadata, "Partial loss or an out-of-window reference is not full turn loss")
            XCTAssertEqual(partial.presentation.archivedHistoryState, base.archivedHistoryState, "An untouched archive keeps its caller metadata")
            XCTAssertTrue(partial.presentation.workingRows.contains(where: { $0.id == ordinary.id }))
            let full = AgentTranscriptProjectionBuilder.maskForLocalDisplay(base, archivedBlocks: [], hiddenSourceIDs: [quiet.id, ordinary.id])
            XCTAssertEqual(full.presentation.metadata.latestTurnID, target == turnID ? nil : target)
            XCTAssertEqual(full.presentation.metadata.dynamicSummaryLockTargetTurnID, target == turnID ? nil : target)
        }
    }
}

/// The normal save owner may project on its persistence executor, not the main actor.
private final class QuietW0TraversalCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]

    func add(_ phase: String, _ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        values[phase, default: 0] += count
    }

    func snapshot() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

/// W0 feasibility only. Exact membership and an ordinary baseline are injected, not certified.
/// The owner, retention, codecs, storage writer, cold loader and projection builders are real.
@AgentSessionActor
final class AgentQuietRetainedViewFeasibilityTests: XCTestCase {
    func testFrozenRetainedTurnsComposeWithNewOrdinarySuffixThroughNormalSaveReload() async throws {
        for tier in [AgentTranscriptRetentionTier.full, .condensed, .summary, .archived] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w0-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let workspace = WorkspaceModel(name: "Quiet W0", repoPaths: [], customStoragePath: directory)
            let service = AgentSessionDataService()
            let firstOrdinary = ordinaryRows(base: 0, toolCount: 6) + ordinaryRows(base: 200, toolCount: 6).dropFirst()
            let firstBaseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(
                from: firstOrdinary, terminalState: .idle
            ).turns.first)
            let firstQuiet = quietRows(base: 100, wakeID: id(900)) + quietRows(base: 300, wakeID: id(902))
            let secondRequest = row(1000, kind: .user, text: "New ordinary request")
            let secondOrdinary = [secondRequest] + ordinaryRows(base: 1000, toolCount: 9).dropFirst()
            // Eight newer ordinary executions move the protected tool tail off the old turn.
            // Further ordinary work below is appended to this SAME still-full suffix after trim.
            let initialSecondRows = Array(secondOrdinary.prefix(17))
            var transcript = AgentTranscriptIO.buildTranscript(
                from: firstOrdinary + firstQuiet + initialSecondRows, terminalState: .idle
            )
            AgentTranscriptIO.test_installQuietLocalBaseline(firstBaseline, in: &transcript)
            // Set an eligible OLD turn's tier, as the existing retention tests do, to exercise
            // each real destructive trim without inventing a production pressure threshold.
            transcript.turns[0].retentionTier = tier
            transcript = AgentTranscriptCompactor.compact(transcript)
            let frozenFirst = transcript.turns[0]
            let working = AgentTranscriptIO.workingSourceItems(from: transcript)
            XCTAssertEqual(working.contains { $0.id == firstOrdinary[1].id }, tier == .full)
            if tier != .full {
                XCTAssertFalse(transcript.turns[0].allActivities.contains { $0.itemKind == .toolCall })
                XCTAssertEqual(transcript.turns[0].summary?.toolCount, 14)
                XCTAssertEqual(transcript.turns[0].quietLocal?.summary?.toolCount, 12)
            }

            let secondBaseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(
                from: secondOrdinary, terminalState: .idle
            ).turns.first)
            let secondQuiet = quietRows(base: 1100, wakeID: id(901))
            transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: transcript,
                workingItems: working + Array(secondOrdinary.dropFirst(initialSecondRows.count)) + secondQuiet,
                terminalState: .completed
            )
            AgentTranscriptIO.test_installQuietLocalBaseline(secondBaseline, in: &transcript)
            XCTAssertEqual(transcript.turns.map(\.id), [firstBaseline.id, secondBaseline.id], "No quiet turn boundary")
            if tier != .full {
                XCTAssertEqual(transcript.turns[0], frozenFirst, "New work must not reopen a source-discarded turn")
            }
            let canonicalBeforeSave = transcript
            let sessionID = id(999)
            let session = AgentSession(
                id: sessionID, workspaceID: workspace.id, composeTabID: id(998), name: "Quiet W0",
                transcript: transcript, lastRunState: AgentSessionRunState.completed.rawValue
            )
            let url = try await service.saveAgentSession(session, for: workspace)
            let loaded = try await service.loadAgentSession(from: url)
            let restored = try XCTUnwrap(loaded.transcript)
            XCTAssertEqual(restored.turns.map(\.id), canonicalBeforeSave.turns.map(\.id))
            XCTAssertEqual(restored.turns[0].retentionTier, tier)
            XCTAssertEqual(restored.turns[1].retentionTier, .full)
            XCTAssertTrue(restored.turns[1].allActivities.contains { $0.quietCheckInWakeID == id(901) })
            let disk = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertEqual((disk["items"] as? [Any])?.count, 0, "No second persisted source array")

            let local = restored
            try assertLocal(local.turns[0], baseline: firstBaseline, tools: 12, tier: tier)
            try assertLocal(local.turns[1], baseline: secondBaseline, tools: 9, tier: .full)
            let localProjection = AgentTranscriptProjectionBuilder.build(from: local, excludingQuiet: true)
            let localRows = localProjection.workingRows + localProjection.archivedRows
            XCTAssertFalse(localRows.contains { $0.text.contains("Quiet closing") || $0.toolName == "self_noop" })
            let canonicalRows = AgentTranscriptIO.flattenFullTranscript(restored)
            XCTAssertTrue(canonicalRows.contains { $0.text == "Quiet closing 1100" })
            let audit = AgentTranscriptProjectionBuilder.build(from: restored)
            XCTAssertTrue(audit.workingRows.contains { $0.text == "Quiet closing 1100" }, "Default projection stays canonical")
            let handoff = try AgentTranscriptIO.buildHandoffTranscriptItems(from: restored, upToRowID: XCTUnwrap(secondQuiet.last?.id))
            XCTAssertTrue(handoff.contains { $0.text == "Quiet closing 1100" }, "Canonical handoff must not consume the local mask")
            if tier != .full {
                XCTAssertEqual(restored.turns[0].summary?.toolCount, 14, "Canonical audit was not filtered")
                XCTAssertEqual(restored.turns[0].quietLocal?.summary?.toolCount, 12)
            }
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: restored, workingItems: loaded.workingSourceItems(), terminalState: .completed
            )
            if tier != .full { XCTAssertEqual(rebuilt.turns[0], restored.turns[0]) }
            try assertLocal(rebuilt.turns[0], baseline: firstBaseline, tools: 12, tier: tier)
        }
    }

    func testBoundedMetadataMutationFoldsIntoNormalTerminalAndSavePaths() async throws {
        for mode in ["immediate", "deferred", "inactive", "save"] {
            var control: [String: Int] = [:]
            var controlSave: [String: Int] = [:]
            for stamps in [false, true] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w0-mutation-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                let service = AgentSessionDataService()
                let tabID = UUID()
                let savedURLBox = await MainActor.run { MainActorValueBox<URL?>(nil) }
                let (vm, manager, workspace) = try await { @MainActor () async throws -> (AgentModeViewModel, WorkspaceManagerViewModel, WorkspaceModel) in
                    let vm = AgentModeViewModel(
                        testWindowID: 1,
                        testWorkspacePath: directory.path,
                        codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) },
                        headlessProviderFactory: { _, _ in XCTFail("No provider in W0")
                            return AgentSessionLinkCapturingHeadlessProvider()
                        },
                        mcpServerEnabler: { false }
                    )
                    let manager = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(on: vm, tabID: tabID, name: "W0 mutation")
                    var workspace = try XCTUnwrap(manager.activeWorkspace)
                    workspace.customStoragePath = directory
                    manager.activeWorkspace = workspace
                    await vm.test_syncWorkspaceInputsToRuntime()
                    vm.test_setAgentSessionSaver { payload, workspace, count in
                        let url = try await service.saveAgentSession(payload, for: workspace, preparation: .alreadyCanonicalTranscript, trustedCanonicalItemCount: count)
                        await MainActor.run { savedURLBox.value = url }
                        return url
                    }
                    return (vm, manager, workspace)
                }()
                _ = manager
                let session = await vm.session(for: tabID)
                session.hasLoadedPersistedState = true
                session.selectedAgent = .openCode
                let installedBinding = await vm.test_installPersistentSessionBinding(sessionID: UUID(), on: session, updateWorkspaceMetadata: true)
                _ = try XCTUnwrap(installedBinding)
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.installRunID(UUID())
                let ordinary = ordinaryRows(base: 0, toolCount: 9).map { $0.replacingID(UUID()) }
                let measuredTurnID = ordinary[0].id
                let ordinaryBaseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .idle).turns.first)
                session.setItemsSilently(ordinary, reason: .persistedSessionHydration)
                session.runState = .running
                _ = session.beginRunAttempt(source: "test.W0.metadata")
                await MainActor.run {
                    vm.test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(mode != "immediate")
                    if mode == "inactive" { vm.test_setCurrentTabIDOverride(UUID()) }
                }
                for var item in quietRows(base: 100, wakeID: id(900)) {
                    item.quietCheckInWakeID = nil
                    session.appendItem(item)
                }
                await vm.test_drainScheduledDerivedTranscriptRefresh(tabID: tabID)
                let range = (session.items.count - 4) ... (session.items.count - 1)
                let expectedIDs = range.map { session.items[$0].id }
                let metrics = QuietW0TraversalCounts()
                AgentTranscriptDebugInstrumentation.configure(.init(
                    summaryTraversalHandler: { value in
                        guard value.turnID == measuredTurnID else { return }
                        metrics.add(value.phase, value.activityCount)
                    },
                    refreshAttemptHandler: { value in
                        guard value.tabID == tabID else { return }
                        metrics.add("refreshes", 1)
                    }
                ))
                defer { AgentTranscriptDebugInstrumentation.reset()
                    session.saveDebounceTask?.cancel()
                }
                if stamps {
                    let wakeID = id(900)
                    session.test_beforeQuietMetadataSeal = {
                        XCTAssertTrue(session.terminalCommitInProgress)
                        AgentTranscriptIO.test_installQuietLocalBaseline(ordinaryBaseline, in: &session.transcript)
                        let revision = session.sourceItemsRevision
                        let oldSaveToken = try! XCTUnwrap(vm.test_persistence.makeSaveCommitToken(for: session, workspace: workspace))
                        XCTAssertTrue(vm.test_persistence.isSaveCommitTokenCurrent(oldSaveToken, requireWorkspaceMatch: false))
                        let activityAt = session.lastActivityAt
                        XCTAssertTrue(session.test_stampQuietMetadata(range: range, expectedIDs: expectedIDs, wakeID: wakeID))
                        XCTAssertEqual(session.sourceItemsRevision, revision + 1)
                        XCTAssertFalse(vm.test_persistence.isSaveCommitTokenCurrent(oldSaveToken, requireWorkspaceMatch: false), "Pre-stamp preparation cannot authorize the certified source revision")
                        XCTAssertEqual(session.lastActivityAt, activityAt)
                        XCTAssertEqual(session.test_quietMetadataVisitedItems, range.count * 2)
                    }
                }
                try await XCTUnwrap(vm.test_execution).test_publishNaturalCompletion(session)
                session.test_beforeQuietMetadataSeal = nil
                XCTAssertNotNil(session.runLifecycle.lastTerminalCommitRevision, "Real terminal owner must settle")
                let terminalMetrics = metrics.snapshot()
                if stamps {
                    for (phase, count) in terminalMetrics {
                        XCTAssertLessThanOrEqual(count, control[phase] ?? 0, "\(mode): no additional \(phase) traversal")
                    }
                    XCTAssertTrue(session.transcript.allActivities.contains { $0.quietCheckInWakeID == self.id(900) })
                    let rows = session.transcriptProjection.workingRows
                    XCTAssertFalse(rows.contains { $0.text.contains("Quiet closing") || $0.toolName == "self_noop" }, "Real terminal projection consumes the injected receipt")
                    XCTAssertTrue(rows.contains { $0.id == ordinaryBaseline.conclusionActivityID })
                } else { control = terminalMetrics }
                await vm.test_persistence.flushSave(for: tabID)
                let saveMetrics = metrics.snapshot().mapValues { $0 }.reduce(into: [String: Int]()) { result, entry in
                    result[entry.key] = entry.value - (terminalMetrics[entry.key] ?? 0)
                }
                if stamps {
                    for (phase, count) in saveMetrics {
                        XCTAssertLessThanOrEqual(count, controlSave[phase] ?? 0, "\(mode): no added save \(phase) traversal")
                    }
                } else { controlSave = saveMetrics }
                XCTAssertEqual(saveMetrics["refreshes", default: 0], 0, "Normal save reuses the current canonical snapshot")
                XCTAssertEqual(saveMetrics["turn-summary", default: 0], 0)
                XCTAssertEqual(saveMetrics["span-summary", default: 0], 0)
                let savedURL = await MainActor.run { savedURLBox.value }
                let loaded = try await service.loadAgentSession(from: XCTUnwrap(savedURL))
                if stamps { XCTAssertTrue(loaded.transcript?.allActivities.contains { $0.quietCheckInWakeID == self.id(900) } == true) }
                print("QUIET_W0_G mode=\(mode) stamped=\(stamps) sourceRows=\(session.items.count) metadataVisits=\(session.test_quietMetadataVisitedItems) terminal=\(terminalMetrics) save=\(saveMetrics)")
            }
        }
    }

    /// Same existing projection/summary source passes, with local exclusion folded in.
    /// Synthetic dimensions establish operation structure, not representative runtime.
    func testLocalExclusionUsesExistingProjectionAndSummaryPasses() async throws {
        for tools in [0, 12, 49, 98] {
            let ordinary = ordinaryRows(base: 0, toolCount: tools)
            let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .idle).turns.first)
            var transcript = AgentTranscriptIO.buildTranscript(from: ordinary + quietRows(base: 10000, wakeID: id(900)), terminalState: .completed)
            var visits: [String: Int] = [:]
            AgentTranscriptDebugInstrumentation.configure(.init(summaryTraversalHandler: { value in
                visits[value.phase, default: 0] += value.activityCount
            }))
            defer { AgentTranscriptDebugInstrumentation.reset() }
            _ = AgentTranscriptProjectionBuilder.build(from: transcript)
            let canonicalVisits = visits
            visits = [:]
            AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &transcript)
            let local = AgentTranscriptProjectionBuilder.build(from: transcript, excludingQuiet: true)
            for (phase, count) in visits {
                XCTAssertLessThanOrEqual(count, canonicalVisits[phase] ?? 0, "No extra source traversal for \(tools) tools: \(phase)")
            }
            XCTAssertFalse((local.workingRows + local.archivedRows).contains { $0.quietCheckInWakeID != nil })
            let localVisits = visits
            let expected = AgentTranscriptProjectionBuilder.build(from: .init(turns: [baseline]))
            XCTAssertEqual(local.workingBlocks.map(\.id), expected.workingBlocks.map(\.id))
            print("QUIET_W0_G_FOLDED tools=\(tools) sourceRows=\(transcript.allActivities.count) canonical=\(canonicalVisits) local=\(localVisits)")
        }
    }

    func testCompletedDisplayNeedsNoSeparateTerminalStateOrLastActivityBaseline() async throws {
        let ordinary = ordinaryRows(base: 0, toolCount: 12)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .idle).turns.first)
        for terminal in [AgentSessionRunState.completed, .failed, .idle] {
            var transcript = AgentTranscriptIO.buildTranscript(from: ordinary + quietRows(base: 1000, wakeID: id(900)), terminalState: terminal)
            AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &transcript)
            // Conflicting canonical dates and status remain audit data. Local rendering uses
            // the ordinary completion date; completedAt supplies the existing completion test.
            transcript.turns[0].lastActivityAt = Date(timeIntervalSince1970: 99999)
            try assertLocal(transcript.turns[0], baseline: baseline, tools: 12, tier: .full)
            XCTAssertEqual(transcript.turns[0].terminalState, terminal)
            XCTAssertEqual(transcript.turns[0].lastActivityAt, Date(timeIntervalSince1970: 99999))
        }
    }

    func testExistingTailOwnerNeedsNoDispatchTimeFrozenLimitOverride() async throws {
        for tools in [0, 1, 7, 8, 9, 12] {
            let ordinary = ordinaryRows(base: 0, toolCount: tools)
            let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .idle).turns.first)
            for wakes in [1, 3, 9] {
                let quiet = (0 ..< wakes).flatMap { quietRows(base: 1000 + $0 * 10, wakeID: id(900 + $0)) }
                var transcript = AgentTranscriptIO.buildTranscript(from: ordinary + quiet, terminalState: .completed)
                AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &transcript)
                let actual = AgentTranscriptProjectionBuilder.build(from: transcript, excludingQuiet: true)
                let expected = AgentTranscriptProjectionBuilder.build(from: .init(turns: [baseline]))
                XCTAssertEqual(actual.workingBlocks.map(\.id), expected.workingBlocks.map(\.id), "tools=\(tools) wakes=\(wakes)")
                XCTAssertEqual(actual.workingRows.map(\.id), expected.workingRows.map(\.id))
            }
        }
    }

    func testRetainedBaselineFieldsHaveObservableConsumers() async throws {
        let ordinary = ordinaryRows(base: 0, toolCount: 12)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .idle).turns.first)
        var transcript = AgentTranscriptIO.buildTranscript(from: ordinary + quietRows(base: 1000, wakeID: id(900)) + ordinaryRows(base: 2000, toolCount: 8), terminalState: .completed)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &transcript)
        transcript.turns[0].retentionTier = .condensed
        transcript = AgentTranscriptCompactor.compact(transcript)
        let retained = transcript.turns[0]
        try assertLocal(retained, baseline: baseline, tools: 12, tier: .condensed)
        let expected = AgentTranscriptProjectionBuilder.build(from: .init(turns: [retained]), excludingQuiet: true)
        let expectedConclusion = try XCTUnwrap(expected.workingBlocks.first { $0.kind == .conclusion })
        for field in ["conclusion", "completedAt", "summary", "span-summary"] {
            var omitted = retained
            switch field {
            case "conclusion": omitted.quietLocal?.conclusionActivityID = nil
            case "completedAt": omitted.quietLocal?.completedAt = nil
            case "summary": omitted.quietLocal?.summary = nil
            default: omitted.responseSpans[0].quietLocal = nil
            }
            let actual = AgentTranscriptProjectionBuilder.build(from: .init(turns: [omitted]), excludingQuiet: true)
            let conclusion = actual.workingBlocks.first { $0.kind == .conclusion }
            // Removing any remaining baseline component changes a user-observable anchor,
            // date, text or grouped count; no source-spelling/minimality oracle.
            XCTAssertTrue(
                conclusion?.primaryAnchor != expectedConclusion.primaryAnchor ||
                    conclusion?.rows.first?.timestamp != expectedConclusion.rows.first?.timestamp ||
                    conclusion?.rows.first?.text != expectedConclusion.rows.first?.text ||
                    actual.workingBlocks.first { $0.kind == .groupedHistory }?.groupedHistory?.summary != expected.workingBlocks.first { $0.kind == .groupedHistory }?.groupedHistory?.summary,
                field
            )
        }
    }

    /// Numeric-only workload diagnostics, not an owner-bounded worst case or a timing
    /// acceptance test. 3436 provider turns is the supplied session total, NOT the count
    /// of canonical user anchors. 98 = supplied max proxy 49 with an explicit 2x margin.
    func testActiveLocalViewCannotCachePreSealRowsAsCompleted() async throws {
        let ordinary = ordinaryRows(base: 0, toolCount: 12)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .idle).turns.first)
        let first = quietRows(base: 1000, wakeID: id(900))
        let second = quietRows(base: 2000, wakeID: id(901))
        let unsealed = second.map { item in
            var item = item
            item.quietCheckInWakeID = nil
            return item
        }
        var active = AgentTranscriptIO.buildTranscript(from: ordinary + first + unsealed, terminalState: .running)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &active)
        let before = AgentTranscriptProjectionBuilder.buildWithCaches(from: active, turnCaches: [:], excludingQuiet: true)
        XCTAssertNil(before.updatedTurnCaches[baseline.id], "A previous ordinary completion cannot certify current active rows/cache currency")
        XCTAssertTrue(before.projection.workingRows.contains { $0.text == "Quiet closing 2000" })
        var completed = AgentTranscriptIO.buildTranscript(from: ordinary + first + second, terminalState: .completed)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &completed)
        let after = AgentTranscriptProjectionBuilder.buildWithCaches(from: completed, turnCaches: before.updatedTurnCaches, excludingQuiet: true)
        XCTAssertFalse(after.projection.workingRows.contains { $0.quietCheckInWakeID != nil })
        XCTAssertTrue(after.projection.workingRows.contains { $0.id == baseline.conclusionActivityID })
        let audit = AgentTranscriptProjectionBuilder.buildWithCaches(from: completed, turnCaches: after.updatedTurnCaches)
        XCTAssertTrue(audit.projection.workingRows.contains { $0.text == "Quiet closing 2000" }, "A local cache cannot be reused for canonical audit/export")
    }

    func testW4CertifiedMembersNeverPublishAcrossSuccessorOriginsAndRestore() async throws {
        for origin in ["routine", "user", "manual", "steer", "restored-routine"] {
            let f = try await AgentQuietReplyFixture.assembled()
            let initialWindow = f.window
            var window = initialWindow
            let initialVM = await MainActor.run { initialWindow.agentModeViewModel }
            var vm = initialVM
            var session = f.session
            session.appendItem(.thinking("Certified private reasoning", sequenceIndex: session.nextSequenceIndex))
            try f.appendReply()
            XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
            session.runState = .completed
            XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "W4.successor-baseline"))
            vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
            let canonical = session.transcript
            let certifiedIDs = Set(canonical.allActivities.filter { $0.quietCheckInWakeID == f.wakeID }.map(\.id))
            XCTAssertEqual(certifiedIDs.count, 2)
            let wakeID = f.wakeID
            let publicationBox = await MainActor.run { MainActorValueBox(0) }
            let observe: @MainActor @Sendable (AgentModeViewModel) -> AnyCancellable = { model in
                model.ui.transcript.$snapshot.sink { snapshot in
                    publicationBox.value += 1
                    let publications = publicationBox.value
                    func allBlocks(_ blocks: [AgentTranscriptRenderBlock]) -> [AgentTranscriptRenderBlock] {
                        blocks.flatMap { [$0] + allBlocks($0.groupedHistory?.sections.flatMap(\.childBlocks) ?? []) }
                    }
                    let blocks = allBlocks(snapshot.presentation.visibleBlocks + snapshot.archivedBlocks)
                    let rows = snapshot.presentation.visibleRows + blocks.flatMap(\.rows)
                    XCTAssertFalse(rows.contains { certifiedIDs.contains($0.id) || $0.quietCheckInWakeID == wakeID || $0.text.contains("[rp:noop]") || $0.text.contains("Certified private reasoning") }, "\(origin) publication \(publications): saved stamps, regardless of candidate/ledger/run state")
                    XCTAssertTrue(certifiedIDs.isDisjoint(with: blocks.flatMap(\.activityIDs)), "\(origin) publication \(publications): nested membership")
                    for block in blocks {
                        let summary = block.groupedHistory?.summary.toolSummary ?? block.clusterSummary
                        XCTAssertFalse(summary?.shortNarration?.contains("Certified private reasoning") == true, "\(origin) publication \(publications): summary narration")
                    }
                }
            }
            let subscriptionsBox = await MainActor.run { MainActorValueBox([observe(initialVM)]) }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w4-successor-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            if origin == "restored-routine" {
                let (freshWindow, freshVM, restoredSession) = try await { @MainActor () async throws -> (WindowState, AgentModeViewModel, AgentTabSession) in
                    let freshWindow = WindowState()
                    let freshVM = freshWindow.agentModeViewModel
                    let manager = freshWindow.workspaceManager
                    await manager.awaitInitialized()
                    let tabID = UUID(), sessionID = UUID()
                    var workspace = WorkspaceModel(name: "W4 restored successor", repoPaths: [], ephemeralFlag: true, composeTabs: [ComposeTabState(id: tabID, name: "T1")], activeComposeTabID: tabID)
                    workspace.customStoragePath = directory
                    workspace.composeTabs[0].activeAgentSessionID = sessionID
                    _ = try await AgentSessionDataService.shared.saveAgentSession(AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "W4 stamped", transcript: canonical, lastRunState: AgentSessionRunState.completed.rawValue), for: workspace)
                    subscriptionsBox.value.append(observe(freshVM))
                    manager.workspaces = [workspace]
                    manager.activeWorkspace = workspace
                    freshVM.workspaceManager = manager
                    freshWindow.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                    let adoption = freshVM.test_receiveWorkspaceSwitchNotification(workspace)
                    await freshVM.test_handleWorkspaceSwitch(workspace, owner: adoption)
                    freshVM.test_setCurrentTabIDOverride(tabID)
                    let restoredSession = await freshVM.ensureSessionReady(tabID: tabID, reconnectActiveProviders: false)
                    return (freshWindow, freshVM, restoredSession)
                }()
                session = restoredSession
                XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
                XCTAssertEqual(session.quietLedger.facts, .zero)
                XCTAssertTrue(session.quietLedger.hiddenSourceIDs.isEmpty)
                XCTAssertEqual(Set(session.transcript.allActivities.filter { $0.quietCheckInWakeID == f.wakeID }.map(\.id)), certifiedIDs)
                vm = freshVM
                window = freshWindow
            }
            func publish() async {
                await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: false)
            }
            await publish()
            // Production Claude runner: begin -> running -> binding publication, BEFORE
            // physical acquisition qualifies the wake. User text precedes a new turn;
            // manual wakes/steers are ordinary and cannot supply a display candidate.
            if origin == "user" {
                session.appendItem(.user("Ordinary successor request", sequenceIndex: session.nextSequenceIndex))
                await publish()
            }
            session.selectedAgent = .claudeCode
            if session.runID == nil { session.installRunID(UUID()) }
            let owner = session.beginRunAttempt(source: "W4.successor.\(origin)")
            session.runState = .running
            await publish()
            XCTAssertNil(session.transcript.turns.last?.completedAt, "Active canonical turn must stay active")
            let wake = UUID()
            session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: wake, routineQuietCheckIn: origin == "routine" || origin == "restored-routine", alreadyAcquired: false, sourceRevision: session.sourceItemsRevision)
            await publish()
            if origin == "steer" {
                session.noteAcceptedTaskInput()
                session.appendItem(.user("Ordinary steering request", sequenceIndex: session.nextSequenceIndex))
                await publish()
            }
            session.noteAcceptedStream(.init(type: "content", text: "Ordinary successor output"), owner: owner)
            session.appendItem(.assistant("Ordinary successor output", sequenceIndex: session.nextSequenceIndex))
            await publish()
            let finalVM = vm
            let finalWindow = window
            let (hasOrdinaryOutput, publications) = await MainActor.run {
                subscriptionsBox.value.forEach { $0.cancel() }
                return (
                    finalVM.ui.transcript.snapshot.presentation.visibleRows.contains { $0.text == "Ordinary successor output" },
                    publicationBox.value
                )
            }
            XCTAssertTrue(hasOrdinaryOutput, "Ordinary work must remain visible")
            XCTAssertGreaterThan(publications, 1)
            XCTAssertTrue(certifiedIDs.isSubset(of: Set(session.transcript.allActivities.map(\.id))), "Local hiding never deletes canonical audit members")
            print("W4_STAMP_SUCCESSOR origin=\(origin) publications=\(publications) certified=\(certifiedIDs.count)")
            let currentVM = await MainActor.run { finalWindow.agentModeViewModel }
            await currentVM.test_retireAndCancelFixture()
            if finalWindow !== f.window {
                let originalVM = await MainActor.run { f.window.agentModeViewModel }
                await originalVM.test_retireAndCancelFixture()
            }
        }
    }

    func testW4FixedRetentionProjectionEqualsExactMemberRemovalAndFreshHydration() async throws {
        for tools in [0, 8, 9] {
            let source = tools == 0
                ? [row(0, kind: .user, text: "ordinary request")] + (1 ..< 1000).map { row($0, kind: .assistant, text: "ordinary \($0)") }
                : ordinaryRows(base: 0, toolCount: tools)
            let f = try await AgentQuietReplyFixture(ordinaryRows: source)
            let session = f.session
            // The source fixture has separate call and result rows. An ACP autosave
            // repairs pending calls and would change that input during the hydration awaits.
            // Only the fresh windows below persist and restore the retained transcripts.
            let sourceVM = await MainActor.run {
                let vm = f.window.agentModeViewModel
                vm.test_setSuppressesAgentSessionPersistence(true)
                return vm
            }
            addTeardownBlock { await MainActor.run { sourceVM.test_setSuppressesAgentSessionPersistence(nil) } }
            // Capture the same origin's ordinary formatter inputs before Q exists, not a
            // second imported/recompacted history or the candidate's local output.
            let ordinaryOrigin = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed, compact: false).turns.first)
            let memberStart = session.items.count
            session.appendItem(.thinking("Private reasoning", sequenceIndex: session.nextSequenceIndex))
            try f.appendReply()
            var members = Set(session.items.dropFirst(memberStart).map(\.id))
            sourceVM.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
            let firstWakeID = f.wakeID
            XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
            session.runState = .completed
            XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "W4.fixed-retention"))

            // Provider selection is part of the sync state captured at attempt entry.
            session.selectedAgent = .antigravity
            sourceVM.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
            let preparedRevision = session.sourceItemsRevision
            f.beginNextAttempt()
            XCTAssertEqual(session.sourceItemsRevision, preparedRevision, "A prior result must not be compacted during the ACP wake")
            XCTAssertNotNil(session.quietLedger.baseline(owner: f.owner))
            session.quietLedger.recordPhysicalDispatch(
                owner: f.owner, wakeID: f.wakeID, routineQuietMode: .exactToken,
                alreadyAcquired: false, sourceRevision: session.sourceItemsRevision
            )
            XCTAssertNotNil(session.quietLedger.candidateStartKey(owner: f.owner))
            let marker = AgentChatItem.laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
            XCTAssertTrue(session.appendAcceptedHostMarker(marker))
            members.insert(marker.id)
            try members.insert(f.appendACPReply())
            XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
            session.runState = .completed
            XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "acp.fixed-retention"))
            sourceVM.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
            let canonical = session.transcript
            let wakeIDs = Set([firstWakeID, f.wakeID])
            XCTAssertEqual(Set(canonical.allActivities.filter { $0.quietCheckInWakeID.map(wakeIDs.contains) == true }.map(\.id)), members)
            XCTAssertEqual(canonical.turns[0].allActivities.filter { !members.contains($0.id) }, ordinaryOrigin.allActivities)
            let expectedFull = fixedRetentionReference(canonical, origin: ordinaryOrigin, members: members)
            assertFixedProjection(canonical, expected: expectedFull, members: members, label: "incremental tools=\(tools)")
            let full = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: canonical, workingItems: session.items, terminalState: .completed)
            assertFixedProjection(full, expected: fixedRetentionReference(full, origin: ordinaryOrigin, members: members), members: members, label: "full fallback tools=\(tools)")
            let successor = AgentTranscriptIO.buildTranscript(from: ordinaryRows(base: 2000, toolCount: 9), terminalState: .completed, compact: false)
            // A saved token is a certified input to hydration, never a new check-in.
            var token = AgentChatItem.assistant("[rp:noop]", sequenceIndex: session.nextSequenceIndex)
            token.quietCheckInWakeID = UUID()
            members.insert(token.id)
            let legacy = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: canonical, workingItems: session.items + [token], terminalState: .completed
            )
            XCTAssertEqual(legacy.allActivities.last?.quietCheckInWakeID, token.quietCheckInWakeID)
            let immutable = AgentTranscript(turns: legacy.turns + successor.turns, nextSequenceIndex: 2073)
            for tier in [AgentTranscriptRetentionTier.full, .condensed, .summary, .archived] {
                var seed = immutable
                seed.turns[0].retentionTier = tier
                // Candidate ONLY chooses retention. The reference is never compacted.
                let retained = AgentTranscriptCompactor.compact(seed)
                let expected = fixedRetentionReference(retained, origin: ordinaryOrigin, members: members)
                assertFixedProjection(retained, expected: expected, members: members, label: "retained \(tier) tools=\(tools)")
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w4-hydration-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                let (vm, frames, fresh) = try await { @MainActor () async throws -> (AgentModeViewModel, QuietPublishedFrames, AgentTabSession) in
                    let window = WindowState()
                    let vm = window.agentModeViewModel
                    let manager = window.workspaceManager
                    await manager.awaitInitialized()
                    let tabID = UUID(), sessionID = UUID()
                    var workspace = WorkspaceModel(name: "W4 fresh hydration", repoPaths: [], ephemeralFlag: true, composeTabs: [ComposeTabState(id: tabID, name: "T1")], activeComposeTabID: tabID)
                    workspace.customStoragePath = directory
                    workspace.composeTabs[0].activeAgentSessionID = sessionID
                    manager.workspaces = [workspace]
                    manager.activeWorkspace = workspace
                    let frames = QuietPublishedFrames(vm)
                    let payload = AgentSession(id: sessionID, workspaceID: workspace.id, composeTabID: tabID, name: "W4 retained", transcript: retained)
                    _ = try await AgentSessionDataService.shared.saveAgentSession(payload, for: workspace)
                    window.promptManager.loadComposeTabsFromWorkspace(workspace, syncPromptText: false)
                    // Settle adoption on the same manager that owns this window's workspace callbacks.
                    let adoption = vm.test_receiveWorkspaceSwitchNotification(workspace)
                    await vm.test_handleWorkspaceSwitch(workspace, owner: adoption)
                    vm.test_setCurrentTabIDOverride(tabID)
                    let fresh = await vm.ensureSessionReady(tabID: tabID, reconnectActiveProviders: false)
                    return (vm, frames, fresh)
                }()
                guard fresh.qualifiedRestorationReadiness.isAuthoritative else {
                    XCTFail("Expected authoritative hydration for tier \(tier), tools=\(tools): \(fresh.qualifiedRestorationReadiness)")
                    await vm.test_retireAndCancelFixture()
                    await MainActor.run { sourceVM.test_setSuppressesAgentSessionPersistence(nil) }
                    await sourceVM.test_retireAndCancelFixture()
                    return
                }
                XCTAssertEqual(fresh.quietLedger.facts, .zero)
                XCTAssertTrue(fresh.quietLedger.hiddenSourceIDs.isEmpty)
                XCTAssertNil(fresh.quietDisplayCandidate)
                await publishSyncedTranscriptPresentation(vm: vm, session: fresh, refreshDerived: false, forceRevision: true)
                let finalMembers = members
                await MainActor.run {
                    frames.assertHidden(finalMembers)
                    XCTAssertTrue(frames.text.contains { $0.contains("Ordinary conclusion") })
                }
                assertFixedProjection(fresh.transcript, expected: fixedRetentionReference(fresh.transcript, origin: ordinaryOrigin, members: members), members: members, label: "fresh saved hydration \(tier) tools=\(tools)")
                await vm.test_retireAndCancelFixture()
            }
            XCTAssertEqual(session.transcript, canonical, "Local projection never rewrites canonical source")
            await MainActor.run { sourceVM.test_setSuppressesAgentSessionPersistence(nil) }
            await sourceVM.test_retireAndCancelFixture()
        }
    }

    /// The reference starts from the SAME retained canonical value, with its already-chosen
    /// tiers/caps/frontier/span identities. Remove exactly Q. Ordinary summary inputs were
    /// independently captured from that same origin before Q; no importer or compactor runs.
    private func fixedRetentionReference(_ canonical: AgentTranscript, origin: AgentTranscriptTurn, members: Set<UUID>) -> AgentTranscript {
        var reference = canonical
        let index = reference.turns.firstIndex { $0.id == origin.id }!
        reference.turns[index].quietLocal = AgentTranscriptQuietLocalTurn(summary: origin.summary, conclusionActivityID: origin.conclusionActivityID, completedAt: origin.completedAt)
        reference.turns[index].conclusionActivityID = origin.conclusionActivityID
        reference.turns[index].completedAt = origin.completedAt
        reference.turns[index].summary = origin.summary
        for span in reference.turns[index].responseSpans.indices {
            reference.turns[index].responseSpans[span].activities.removeAll { members.contains($0.id) }
            reference.turns[index].responseSpans[span].quietLocal = AgentTranscriptQuietLocalSpan(collapsedSummary: origin.responseSpans[span].collapsedSummary)
            reference.turns[index].responseSpans[span].fullRenderGroupedHistoryCache = nil
            reference.turns[index].responseSpans[span].collapsedSummary = origin.responseSpans[span].collapsedSummary
        }
        if reference.turns[index].retentionTier == .full {
            XCTAssertEqual(canonical.allActivities.filter { !members.contains($0.id) }, reference.allActivities)
        } else {
            let conclusionID = canonical.turns[index].conclusionActivityID
            for span in reference.turns[index].responseSpans.indices {
                reference.turns[index].responseSpans[span].activities.removeAll { $0.id != conclusionID }
            }
        }
        return reference
    }

    private func assertFixedProjection(_ canonical: AgentTranscript, expected reference: AgentTranscript, members: Set<UUID>, label: String, file: StaticString = #filePath, line: UInt = #line) {
        let actual = AgentTranscriptProjectionBuilder.build(from: canonical, excludingQuiet: true)
        var expected = AgentTranscriptProjectionBuilder.build(from: reference, excludingQuiet: true)
        // Sole approved carveout, explicitly checked in the named identity test below.
        // conclusionRow's synthetic sequence is anchored after the CANONICAL retained tail,
        // not after the reference's removed Q. No content/membership/group/count is normalized.
        for turn in canonical.turns where turn.retentionTier != .full && members.contains(turn.conclusionActivityID ?? UUID()) {
            let syntheticID = expectedSyntheticConclusionID(turn.id)
            let sequence = max(turn.request?.sequenceIndex ?? 0, (turn.allActivities.last?.sequenceIndex ?? 0) + 1)
            func adjust(_ rows: inout [AgentChatItem]) {
                for index in rows.indices where rows[index].id == syntheticID {
                    rows[index].sequenceIndex = sequence
                }
            }
            adjust(&expected.workingRows)
            adjust(&expected.archivedRows)
            func adjustBlock(_ block: AgentTranscriptRenderBlock) -> AgentTranscriptRenderBlock {
                guard block.rows.contains(where: { $0.id == syntheticID }) else { return block }
                var rows = block.rows
                adjust(&rows)
                var copy = AgentTranscriptRenderBlock(id: block.id, kind: block.kind, turnID: block.turnID, spanID: block.spanID, retentionTier: block.retentionTier, rows: rows, isArchived: block.isArchived, primaryAnchor: block.primaryAnchor, anchorActivityID: block.anchorActivityID, activityIDs: block.activityIDs, clusterSummary: block.clusterSummary, groupedHistory: block.groupedHistory, collapsedHistoryRange: block.collapsedHistoryRange, defaultPresentation: block.defaultPresentation)
                copy.displaySummaryInputs = block.displaySummaryInputs
                return copy
            }
            expected.workingBlocks = expected.workingBlocks.map(adjustBlock)
            expected.archivedBlocks = expected.archivedBlocks.map(adjustBlock)
        }
        XCTAssertEqual(actual.workingRows, expected.workingRows, label, file: file, line: line)
        XCTAssertEqual(actual.archivedRows, expected.archivedRows, label, file: file, line: line)
        XCTAssertEqual(actual.workingBlocks, expected.workingBlocks, label, file: file, line: line)
        XCTAssertEqual(actual.archivedBlocks, expected.archivedBlocks, label, file: file, line: line)
        let actualWorking = AgentTranscriptProjectionBuilder.workingProjection(from: actual)
        let expectedWorking = AgentTranscriptProjectionBuilder.workingProjection(from: expected)
        let actualArchive = AgentTranscriptProjectionBuilder.archivedSnapshot(from: actual)
        let expectedArchive = AgentTranscriptProjectionBuilder.archivedSnapshot(from: expected)
        XCTAssertEqual(actualWorking.rowAnchorIndex, expectedWorking.rowAnchorIndex, label, file: file, line: line)
        // Raw source-address aliases intentionally survive local omission for source retirement;
        // they are not rows or group membership. Compare EVERY ordinary anchor exactly,
        // and reject any additional address unless it is one of the exact removed Q members.
        assertOrdinaryAnchors(actualWorking.anchorBlockIndex, expectedWorking.anchorBlockIndex, members: members, label: label, file: file, line: line)
        XCTAssertEqual(actualArchive.rowAnchorIndex, expectedArchive.rowAnchorIndex, label, file: file, line: line)
        assertOrdinaryAnchors(actualArchive.anchorBlockIndex, expectedArchive.anchorBlockIndex, members: members, label: label, file: file, line: line)
        XCTAssertFalse((actual.workingRows + actual.archivedRows).contains { members.contains($0.id) || $0.text == "[rp:noop]" }, label, file: file, line: line)
    }

    private func assertOrdinaryAnchors(_ actual: [AgentTranscriptAnchor: String], _ expected: [AgentTranscriptAnchor: String], members: Set<UUID>, label: String, file: StaticString, line: UInt) {
        for (anchor, blockID) in expected {
            XCTAssertEqual(actual[anchor], blockID, label, file: file, line: line)
        }
        for anchor in actual.keys where expected[anchor] == nil {
            switch anchor {
            case let .activity(_, _, id), let .conclusion(_, id): XCTAssertTrue(members.contains(id), label, file: file, line: line)
            default: XCTFail("Unexpected ordinary source anchor: \(anchor) \(label)", file: file, line: line)
            }
        }
    }

    /// Exact production generator: SHA256(turn UUID + ":compact-conclusion"), first 16 bytes.
    private func expectedSyntheticConclusionID(_ turnID: UUID) -> UUID {
        let b = Array(SHA256.hash(data: Data((turnID.uuidString + ":compact-conclusion").utf8)).prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    func testW4RetainedQuietCanonicalConclusionUsesDocumentedSyntheticIdentityOnly() async throws {
        let source = ordinaryRows(base: 0, toolCount: 8)
        let origin = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: source, terminalState: .completed, compact: false).turns.first)
        let quiet = quietRows(base: 100, wakeID: id(900))
        var canonical = AgentTranscriptIO.buildTranscript(from: source + quiet + ordinaryRows(base: 2000, toolCount: 9), terminalState: .completed, compact: false)
        AgentTranscriptIO.test_installQuietLocalBaseline(origin, in: &canonical)
        canonical = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: canonical, workingItems: source + quiet + ordinaryRows(base: 2000, toolCount: 9), terminalState: .completed)
        let members = Set(quiet.map(\.id))
        for tier in [AgentTranscriptRetentionTier.condensed, .summary, .archived] {
            var seed = canonical
            seed.turns[0].retentionTier = tier
            let retained = AgentTranscriptCompactor.compact(seed)
            let turn = retained.turns[0]
            let projection = AgentTranscriptProjectionBuilder.build(from: retained, excludingQuiet: true)
            let syntheticID = expectedSyntheticConclusionID(turn.id)
            let row = try XCTUnwrap((projection.workingRows + projection.archivedRows).first { $0.id == syntheticID })
            XCTAssertEqual(row.sequenceIndex, max(turn.request?.sequenceIndex ?? 0, (turn.allActivities.last?.sequenceIndex ?? 0) + 1))
            XCTAssertEqual(row.timestamp, origin.completedAt)
            XCTAssertEqual(row.kind, .assistant)
            XCTAssertFalse(row.isStreaming)
            XCTAssertNil(row.toolInvocationID)
            XCTAssertNil(row.quietCheckInWakeID)
            assertFixedProjection(retained, expected: fixedRetentionReference(retained, origin: origin, members: members), members: members, label: "synthetic identity \(tier)")
        }
    }

    func testW4RichFixtureQualifiesBeforeAndAfterReply() async throws {
        for tools in [0, 8, 9, 12] {
            let f = try await AgentQuietReplyFixture(ordinaryRows: ordinaryRows(base: 0, toolCount: tools))
            XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: f.owner), "before reply tools=\(tools)")
            try f.appendReply()
            XCTAssertNotNil(f.session.quietLedger.candidateStartKey(owner: f.owner), "after reply tools=\(tools)")
            XCTAssertEqual(f.seal()?.ordinaryThrough, 0, "tools=\(tools)")
        }
    }

    func testW1AtomicMembershipAndPreStampCheckpointFailVisible() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w1-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = WorkspaceModel(name: "Quiet proof", repoPaths: [], customStoragePath: directory)
        let service = AgentSessionDataService()
        let session = AgentTabSession(tabID: id(999))
        let ordinary = ordinaryRows(base: 0, toolCount: 2)
        session.setItemsSilently(ordinary, reason: .persistedSessionHydration)
        session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
        let turn = try XCTUnwrap(session.transcript.turns.last)
        let baseline = AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: turn.conclusionActivityID, completedAt: turn.completedAt)
        let quiet = quietRows(base: 100, wakeID: id(900)).map { item in
            var item = item
            item.quietCheckInWakeID = nil
            return item
        }
        session.appendItem(quiet[0])
        session.appendItem(row(150, kind: .system, text: "Foreign host marker"))
        quiet.dropFirst().forEach(session.appendItem)
        session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: session.transcript, workingItems: session.items, terminalState: .completed
        )
        let checkpoint = AgentSession(id: id(990), workspaceID: workspace.id, composeTabID: session.tabID, name: "Checkpoint", transcript: session.transcript)
        let url = try await service.saveAgentSession(checkpoint, for: workspace)
        let loadedCheckpoint = try await service.loadAgentSession(from: url)
        let before = try XCTUnwrap(loadedCheckpoint.transcript)
        XCTAssertTrue(AgentTranscriptProjectionBuilder.build(from: before, excludingQuiet: true).workingRows.contains { $0.toolName == "self_noop" })
        XCTAssertTrue(before.allActivities.allSatisfy { $0.quietCheckInWakeID == nil })

        let members = session.items.enumerated().filter { quiet.map(\.id).contains($0.element.id) }.map { (index: $0.offset, id: $0.element.id) }
        let revision = session.sourceItemsRevision
        let activityAt = session.lastActivityAt
        let stampWakeID = id(900)
        var publishedStampCounts: [Int] = []
        let subscription = session.itemsDidChangeSignal.sink { [weak session] _ in
            guard let session else { return }
            publishedStampCounts.append(session.items.count { $0.quietCheckInWakeID == stampWakeID })
        }
        defer { subscription.cancel() }
        var callbacks = 0
        session.onSourceItemsChanged = { source, mutation in
            callbacks += 1
            XCTAssertEqual(mutation.changedIndexRange, members.first!.index ... members.last!.index)
            XCTAssertFalse(mutation.isStructural)
            XCTAssertEqual(source.sourceItemsRevision, revision + 1)
            XCTAssertEqual(source.transcript.turns.last?.quietLocal, baseline)
            XCTAssertEqual(source.items.filter { $0.quietCheckInWakeID == self.id(900) }.map(\.id), quiet.map(\.id))
            XCTAssertNil(source.derivedTranscriptSyncState)
        }
        for bad in [members + [members[0]], [(index: members[0].index, id: id(9999))], [(index: 0, id: ordinary[0].id)]] {
            XCTAssertFalse(session.stampQuietCheckInMembers(bad, wakeID: id(900), turnID: turn.id, baseline: baseline, expectedSourceRevision: revision))
            XCTAssertTrue(session.items.allSatisfy { $0.quietCheckInWakeID == nil })
            XCTAssertNil(session.transcript.turns.last?.quietLocal)
        }
        XCTAssertFalse(session.stampQuietCheckInMembers(members, wakeID: id(900), turnID: turn.id, baseline: baseline, expectedSourceRevision: revision - 1))
        var settlementChecks = 0
        XCTAssertFalse(session.stampQuietCheckInMembers(members, wakeID: id(900), turnID: turn.id, baseline: baseline, expectedSourceRevision: revision, beforeSourceChange: {
            settlementChecks += 1
            return false
        }))
        XCTAssertEqual(settlementChecks, 1)
        XCTAssertEqual(session.sourceItemsRevision, revision)
        XCTAssertTrue(session.items.allSatisfy { $0.quietCheckInWakeID == nil })
        XCTAssertNil(session.transcript.turns.last?.quietLocal)
        XCTAssertTrue(publishedStampCounts.isEmpty)
        XCTAssertEqual(callbacks, 0)
        XCTAssertTrue(session.stampQuietCheckInMembers(members, wakeID: id(900), turnID: turn.id, baseline: baseline, expectedSourceRevision: revision))
        XCTAssertEqual(callbacks, 1)
        XCTAssertEqual(publishedStampCounts, [members.count], "Subscribers must never receive a half-stamped source batch")
        XCTAssertEqual(session.lastActivityAt, activityAt)
        session.onSourceItemsChanged = nil
        session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, earliestChangedIndex: members[0].index, terminalState: .completed)
        var certified = checkpoint
        certified.transcript = session.transcript
        let certifiedURL = try await service.saveAgentSession(certified, for: workspace)
        let loadedCertified = try await service.loadAgentSession(from: certifiedURL)
        let restored = try XCTUnwrap(loadedCertified.transcript)
        XCTAssertEqual(restored.allActivities.filter { $0.quietCheckInWakeID == id(900) }.map(\.id), quiet.map(\.id))
        let local = AgentTranscriptProjectionBuilder.build(from: restored, excludingQuiet: true)
        XCTAssertFalse(local.workingRows.contains { $0.toolName == "self_noop" || $0.text == "Quiet closing 100" })
        XCTAssertTrue(local.workingRows.contains { $0.text == "Foreign host marker" }, "Noncontiguous membership never swallows a foreign marker")
        XCTAssertEqual(AgentTranscriptIO.latestAssistantPreviewText(from: restored), "Quiet closing 100")
        XCTAssertTrue(try AgentTranscriptIO.buildHandoffTranscriptItems(from: restored, upToRowID: XCTUnwrap(quiet.last?.id)).contains { $0.text == "Quiet closing 100" })
    }

    func testW1SummaryOnlyCompactionPreservesCertifiedResultAndLocalQuietness() async throws {
        for path in ["single-result", "current-source-alignment"] {
            let session = AgentTabSession(tabID: id(999))
            let ordinary = ordinaryRows(base: 0, toolCount: 2)
            var quiet = quietRows(base: 100, wakeID: id(900))
            let raw = #"{"status":"success","output":"Synthetic raw tool payload that must not reappear as an audit card","exit_code":0}"#
            quiet[0].toolName = "read_file"
            quiet[1].toolName = "read_file"
            quiet[1].text = raw
            quiet[1].toolResultJSON = raw
            session.setItemsSilently(ordinary + quiet, reason: .persistedSessionHydration)
            session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
            let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed).turns.first)
            AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &session.transcript)
            let resultIndex = ordinary.count + 1
            let resultID = quiet[1].id
            let payloadRevision = try XCTUnwrap(session.ephemeralToolResultPayloadRevisionByItemID[resultID])
            let sourceRevision = session.sourceItemsRevision
            let sanitized = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: session.items[resultIndex]))
            XCTAssertTrue(sanitized.shouldRetainEphemeralRawPayload, "Fixture must exercise real summary-only compaction")
            XCTAssertNotEqual(sanitized.resultJSON, raw)
            let before = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
            XCTAssertFalse(before.workingRows.contains { $0.id == resultID })

            if path == "single-result" {
                var compacted = session.items[resultIndex]
                compacted.text = sanitized.text
                compacted.toolResultJSON = sanitized.resultJSON
                compacted.toolIsError = sanitized.toolIsError
                XCTAssertTrue(session.replaceItemSilentlyForRetentionCompaction(at: resultIndex, with: compacted, retainedRawPayload: raw))
            } else {
                session.compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap()
            }

            XCTAssertEqual(session.sourceItemsRevision, sourceRevision + 1, path)
            XCTAssertEqual(session.items[resultIndex].toolResultJSON, sanitized.resultJSON, path)
            XCTAssertTrue(try AgentTranscriptToolNormalizer.isSummaryOnly(raw: XCTUnwrap(session.items[resultIndex].toolResultJSON)), path)
            XCTAssertEqual(session.items[resultIndex].quietCheckInWakeID, id(900), path)
            XCTAssertEqual(session.ephemeralToolResultPayloadByItemID[resultID], raw, path)
            XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[resultID], payloadRevision, path)
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: session.transcript, workingItems: session.items,
                earliestChangedIndex: resultIndex, terminalState: .completed
            )
            let canonicalResult = try XCTUnwrap(rebuilt.allActivities.first { $0.id == resultID })
            XCTAssertEqual(canonicalResult.quietCheckInWakeID, id(900), path)
            let local = AgentTranscriptProjectionBuilder.build(from: rebuilt, excludingQuiet: true)
            XCTAssertFalse(local.workingRows.contains { $0.id == resultID }, path)
            XCTAssertTrue(local.workingBlocks.allSatisfy { !Set($0.activityIDs).contains(resultID) }, "Certified audit card must not reappear: \(path)")
            XCTAssertEqual(local.workingRows.map(\.id), before.workingRows.map(\.id), path)
        }
    }

    func testW1ChangedSourceInvalidatesButRetentionCopiesPreserveMembership() async throws {
        for operation in ["replace", "mutate", "last", "batch", "direct", "repair"] {
            let session = AgentTabSession(tabID: id(999))
            let ordinary = ordinaryRows(base: 0, toolCount: 2)
            let quiet = quietRows(base: 100, wakeID: id(900))
            session.setItemsSilently(ordinary + quiet, reason: .persistedSessionHydration)
            session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
            let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed).turns.first)
            AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &session.transcript)
            let index = session.items.count - 1
            let original = session.items[index]
            session.setItemsSilentlyForRetentionCompaction(session.items)
            XCTAssertEqual(session.items[index].quietCheckInWakeID, id(900))
            var changed = original
            changed.text = String(repeating: "Later ordinary material. ", count: 12)
            switch operation {
            case "replace": session.replaceItem(at: index, with: changed)
            case "mutate": session.mutateItem(at: index) { $0.text = changed.text }
            case "last": session.updateLastItem { $0.text = changed.text }
            case "batch": session.mutateItemsBatch { $0[index] = changed }
            case "direct": session.items[index] = changed
            default: session.setItemsSilently(Array(session.items.dropLast()) + [changed], reason: .pendingToolFinalizationRepair)
            }
            XCTAssertNil(session.items[index].quietCheckInWakeID, operation)
            XCTAssertEqual(session.items[index - 1].quietCheckInWakeID, id(900), "Unchanged sibling remains certified")
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, earliestChangedIndex: index, terminalState: .completed)
            let local = AgentTranscriptProjectionBuilder.build(from: rebuilt, excludingQuiet: true)
            XCTAssertTrue(local.workingRows.contains { $0.id == original.id && $0.text == changed.text }, operation)
            XCTAssertFalse(local.workingRows.contains { $0.toolName == "self_noop" }, operation)
            XCTAssertEqual(rebuilt.turns.last?.quietLocal?.conclusionActivityID, original.id)
        }
        let stamped = quietRows(base: 100, wakeID: id(900))[0]
        XCTAssertEqual(stamped.replacingID(stamped.id).quietCheckInWakeID, id(900))
        XCTAssertNil(stamped.replacingID(id(9999)).quietCheckInWakeID)
        var reused = stamped
        reused.text = "Reused identity"
        let repaired = AgentSourceItemIDRepair.repairDuplicateIDs(in: [stamped, reused]).items
        XCTAssertEqual(repaired[0].quietCheckInWakeID, id(900))
        XCTAssertNil(repaired[1].quietCheckInWakeID)
    }

    func testW1ChangedHiddenRowEvictsExactTurnCacheEvenWhenValidationTokenIsUnchanged() async throws {
        for operation in ["mutate", "batch-rekey", "direct-rekey"] {
            let session = AgentTabSession(tabID: id(999))
            let ordinary = ordinaryRows(base: 0, toolCount: 2)
            let later = row(200, kind: .assistant, text: String(repeating: "Later ordinary conclusion. ", count: 12))
            let rows = ordinary + quietRows(base: 100, wakeID: id(900)) + [later]
            session.setItemsSilently(rows, reason: .persistedSessionHydration)
            session.transcript = AgentTranscriptIO.buildTranscript(from: rows, terminalState: .completed)
            let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary + [later], terminalState: .completed).turns.first)
            AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &session.transcript)
            let before = AgentTranscriptProjectionBuilder.buildWithCaches(from: session.transcript, turnCaches: [:], excludingQuiet: true)
            session.fullTranscriptProjection = before.projection
            session.baseTranscriptProjection = before.projection
            session.turnProjectionCaches = before.updatedTurnCaches
            let cached = try XCTUnwrap(session.turnProjectionCaches[baseline.id])
            let changedIndex = try XCTUnwrap(session.items.firstIndex { $0.id == id(102) })
            var changed = session.items[changedIndex]
            changed.text = "New ordinary reasoning"
            switch operation {
            case "mutate": session.mutateItem(at: changedIndex) { $0 = changed }
            case "batch-rekey": session.mutateItemsBatch { $0[changedIndex] = changed.replacingID(id(9999)) }
            default: session.items[changedIndex] = changed.replacingID(id(9999))
            }
            XCTAssertNil(session.items[changedIndex].quietCheckInWakeID, operation)
            XCTAssertNil(session.turnProjectionCaches[baseline.id], operation)
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, earliestChangedIndex: changedIndex, terminalState: .completed)
            XCTAssertEqual(cached.token, try AgentTranscriptProjectionBuilder.validationToken(for: XCTUnwrap(rebuilt.turns.first), excludingQuiet: true), "The ordinary cache token alone cannot detect changed hidden content")
            let after = AgentTranscriptProjectionBuilder.buildWithCaches(from: rebuilt, turnCaches: session.turnProjectionCaches, excludingQuiet: true)
            XCTAssertTrue(after.projection.workingRows.contains { $0.text == "New ordinary reasoning" }, operation)
            XCTAssertFalse(before.projection.workingRows.contains { $0.id == id(102) })
        }
    }

    func testW1OrdinaryWritesCannotRestoreRevokedCertificates() async throws {
        for operation in ["replace", "mutate", "last", "batch", "direct", "repair", "append", "batch-reinsert", "direct-reinsert"] {
            let session = AgentTabSession(tabID: id(999))
            let ordinary = ordinaryRows(base: 0, toolCount: 2)
            session.setItemsSilently(ordinary + quietRows(base: 100, wakeID: id(900)), reason: .persistedSessionHydration)
            session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
            let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed).turns.first)
            AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &session.transcript)
            let index = session.items.count - 1
            var captured = session.items[index]
            session.mutateItem(at: index) { $0.text = "First ordinary edit" }
            XCTAssertNil(session.items[index].quietCheckInWakeID)
            captured.text = String(repeating: "Changed captured ordinary content. ", count: 12)
            switch operation {
            case "replace": session.replaceItem(at: index, with: captured)
            case "mutate": session.mutateItem(at: index) { $0 = captured }
            case "last": session.updateLastItem { $0 = captured }
            case "batch": session.mutateItemsBatch { $0[index] = captured }
            case "direct": session.items[index] = captured
            case "repair": session.setItemsSilently(Array(session.items.dropLast()) + [captured], reason: .pendingToolFinalizationRepair)
            case "append":
                session.removeItem(at: index)
                session.appendItem(captured)
            case "batch-reinsert":
                session.removeItem(at: index)
                session.mutateItemsBatch { $0.append(captured) }
            default:
                session.removeItem(at: index)
                session.items.append(captured)
            }
            XCTAssertNil(session.items.last?.quietCheckInWakeID, operation)
            XCTAssertEqual(session.items[index - 1].quietCheckInWakeID, id(900), "Unchanged sibling stays certified")
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, terminalState: .completed)
            let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(rebuilt))
            for transcript in [rebuilt, restored] {
                let local = AgentTranscriptProjectionBuilder.build(from: transcript, excludingQuiet: true)
                XCTAssertTrue(local.workingRows.contains { $0.id == captured.id && $0.text == captured.text }, operation)
                XCTAssertFalse(local.workingRows.contains { $0.toolName == "self_noop" }, operation)
            }
        }
    }

    func testW1SuccessfulStampEvictsUnchangedTokenTurnCache() async throws {
        let session = AgentTabSession(tabID: id(999))
        let ordinary = ordinaryRows(base: 0, toolCount: 2)
        let later = row(300, kind: .assistant, text: String(repeating: "Later ordinary conclusion. ", count: 12))
        let unstamped = quietRows(base: 200, wakeID: id(901)).map { item in
            var item = item
            item.quietCheckInWakeID = nil
            return item
        }
        session.setItemsSilently(ordinary + quietRows(base: 100, wakeID: id(900)) + unstamped + [later], reason: .persistedSessionHydration)
        session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary + [later], terminalState: .completed).turns.first)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &session.transcript)
        let before = AgentTranscriptProjectionBuilder.buildWithCaches(from: session.transcript, turnCaches: [:], excludingQuiet: true)
        session.turnProjectionCaches = before.updatedTurnCaches
        let cached = try XCTUnwrap(session.turnProjectionCaches[baseline.id])
        let members = session.items.enumerated().filter { unstamped.map(\.id).contains($0.element.id) }.map { (index: $0.offset, id: $0.element.id) }
        XCTAssertTrue(before.projection.workingRows.contains { $0.id == id(203) })
        XCTAssertTrue(try session.stampQuietCheckInMembers(members, wakeID: id(901), turnID: baseline.id, baseline: XCTUnwrap(session.transcript.turns.last?.quietLocal), expectedSourceRevision: session.sourceItemsRevision))
        XCTAssertNil(session.turnProjectionCaches[baseline.id])
        let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, terminalState: .completed)
        XCTAssertEqual(cached.token, try AgentTranscriptProjectionBuilder.validationToken(for: XCTUnwrap(rebuilt.turns.last), excludingQuiet: true), "This schedule must not rely on formatter-token changes")
        let after = AgentTranscriptProjectionBuilder.buildWithCaches(from: rebuilt, turnCaches: session.turnProjectionCaches, excludingQuiet: true)
        XCTAssertFalse(after.projection.workingRows.contains { $0.text.contains("Quiet closing") || $0.toolName == "self_noop" })
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(rebuilt))
        XCTAssertEqual(after.projection, AgentTranscriptProjectionBuilder.build(from: restored, excludingQuiet: true))
        XCTAssertEqual(AgentTranscriptProjectionBuilder.build(from: rebuilt).workingRows.map(\.id), AgentTranscriptProjectionBuilder.build(from: session.transcript).workingRows.map(\.id))
    }

    func testW3QualificationStampSeamRequiresUnchangedExaminedRows() async throws {
        for changeBetweenExaminationAndStamp in [false, true] {
            let session = AgentTabSession(tabID: id(999))
            let ordinary = ordinaryRows(base: 0, toolCount: 2)
            session.setItemsSilently(ordinary, reason: .persistedSessionHydration)
            session.transcript = AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed)
            let turn = try XCTUnwrap(session.transcript.turns.last)
            let baseline = AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: turn.conclusionActivityID, completedAt: turn.completedAt)
            let members = quietRows(base: 100, wakeID: id(900)).map { item in
                var item = item
                item.quietCheckInWakeID = nil
                return item
            }
            members.forEach(session.appendItem)
            let examined = Array(session.items.suffix(members.count))
            let indices = Array((session.items.count - members.count) ..< session.items.count)
            if changeBetweenExaminationAndStamp {
                try session.mutateItem(at: XCTUnwrap(indices.last)) { $0.text = "Changed after qualification" }
            }
            // A fresh revision and unchanged IDs cannot authorize changed examined content.
            let stamped = session.stampQuietCheckInMembers(
                zip(indices, examined).map { (index: $0.0, id: $0.1.id) }, wakeID: id(900),
                turnID: turn.id, baseline: baseline, expectedSourceRevision: session.sourceItemsRevision,
                examinedRows: examined
            )
            XCTAssertEqual(stamped, !changeBetweenExaminationAndStamp)
            XCTAssertEqual(session.items.count { $0.quietCheckInWakeID != nil }, stamped ? members.count : 0)
        }
    }

    func testW2MaskChangeCallbackDoesNotSynchronouslyRebuildTurnCaches() async throws {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() })
        let host = harness.host
        let session = try await harness.makeBoundSession(agent: .claudeCode)
        let currentTabID = await MainActor.run { host.currentTabID }
        XCTAssertEqual(currentTabID, session.tabID)
        session.setItemsSilently(ordinaryRows(base: 0, toolCount: 2), reason: .persistedSessionHydration)
        host.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
        session.turnProjectionCaches.removeAll()
        var projectionBuilds = 0
        var rebuilds = 0
        AgentTranscriptDebugInstrumentation.configure(.init(
            rebuildHandler: { _ in rebuilds += 1 },
            projectionBuildHandler: { _ in projectionBuilds += 1 }
        ))
        defer { AgentTranscriptDebugInstrumentation.reset() }
        let revision = session.sourceItemsRevision
        session.onQuietDisplayMaskChanged?(session)
        XCTAssertEqual(projectionBuilds, 0)
        XCTAssertEqual(rebuilds, 0)
        XCTAssertEqual(session.sourceItemsRevision, revision)
    }

    func testW1StampRejectsUnprojectedNewUserTurn() async throws {
        let session = AgentTabSession(tabID: id(999))
        session.setItemsSilently(ordinaryRows(base: 0, toolCount: 2), reason: .persistedSessionHydration)
        session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
        let turn = try XCTUnwrap(session.transcript.turns.last)
        let baseline = AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: turn.conclusionActivityID, completedAt: turn.completedAt)
        session.appendItem(row(200, kind: .user, text: "New user turn before derived refresh"))
        let start = session.items.count
        for var item in quietRows(base: 300, wakeID: id(900)) {
            item.quietCheckInWakeID = nil
            session.appendItem(item)
        }
        let source = session.items
        let revision = session.sourceItemsRevision
        var callbacks = 0
        session.onSourceItemsChanged = { _, _ in callbacks += 1 }
        XCTAssertFalse(session.stampQuietCheckInMembers((start ..< session.items.count).map { (index: $0, id: session.items[$0].id) }, wakeID: id(900), turnID: turn.id, baseline: baseline, expectedSourceRevision: revision))
        XCTAssertEqual(session.items, source)
        XCTAssertEqual(session.sourceItemsRevision, revision)
        XCTAssertNil(session.transcript.turns.last?.quietLocal)
        XCTAssertEqual(callbacks, 0)
    }

    func testW1FullRebuildCapturesLocalSummariesBeforeNaturalDownshift() async throws {
        let session = AgentTabSession(tabID: id(999))
        let ordinary = ordinaryRows(base: 0, toolCount: 12)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed).turns.first)
        session.setItemsSilently(ordinary + quietRows(base: 100, wakeID: id(900)), reason: .persistedSessionHydration)
        session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &session.transcript)
        // Exceed the real compactor budget in one full-source rebuild, not by assigning tiers.
        for turn in 1 ... 40 {
            ordinaryRows(base: turn * 1000, toolCount: turn == 40 ? 9 : 0).forEach(session.appendItem)
        }
        let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, terminalState: .completed)
        let retained = try XCTUnwrap(rebuilt.turns.first)
        XCTAssertNotEqual(retained.retentionTier, .full)
        XCTAssertEqual(rebuilt.turns.last?.retentionTier, .full)
        XCTAssertNotNil(retained.quietLocal?.summary)
        try assertLocal(retained, baseline: baseline, tools: 12, tier: retained.retentionTier)
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(rebuilt))
        try assertLocal(XCTUnwrap(restored.turns.first), baseline: baseline, tools: 12, tier: retained.retentionTier)
        let audit = AgentTranscriptProjectionBuilder.build(from: restored)
        XCTAssertTrue((audit.workingRows + audit.archivedRows).contains { $0.text == "Quiet closing 100" })
    }

    func testW1NormalRebuildComposesOrdinarySuffixAndQuietAcrossEveryRetentionTier() async throws {
        for tier in [AgentTranscriptRetentionTier.full, .condensed, .summary, .archived] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-w1-tier-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let workspace = WorkspaceModel(name: "Retained proof", repoPaths: [], customStoragePath: directory)
            let service = AgentSessionDataService()
            let session = AgentTabSession(tabID: id(999))
            let firstOrdinary = ordinaryRows(base: 0, toolCount: 12)
            let firstBaseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: firstOrdinary, terminalState: .completed).turns.first)
            session.setItemsSilently(firstOrdinary, reason: .persistedSessionHydration)
            session.transcript = AgentTranscriptIO.buildTranscript(from: session.items, terminalState: .completed)
            func appendCertified(_ rows: [AgentChatItem], wakeID: UUID) throws {
                let turn = try XCTUnwrap(session.transcript.turns.last)
                let baseline = turn.quietLocal ?? AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: turn.conclusionActivityID, completedAt: turn.completedAt)
                let start = session.items.count
                for var row in rows {
                    row.quietCheckInWakeID = nil
                    session.appendItem(row)
                }
                XCTAssertTrue(session.stampQuietCheckInMembers((start ..< session.items.count).map { (index: $0, id: session.items[$0].id) }, wakeID: wakeID, turnID: turn.id, baseline: baseline, expectedSourceRevision: session.sourceItemsRevision))
                session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, earliestChangedIndex: start, terminalState: .completed)
            }
            try appendCertified(quietRows(base: 100, wakeID: id(900)), wakeID: id(900))
            // The actual newest turn stays full. Only old, tool-tail-eligible history trims.
            let secondOrdinary = ordinaryRows(base: 1000, toolCount: 9)
            secondOrdinary.forEach(session.appendItem)
            session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, terminalState: .completed)
            session.transcript.turns[0].retentionTier = tier
            session.transcript = AgentTranscriptCompactor.compact(session.transcript)
            let frozen = session.transcript.turns[0]
            session.setItemsSilentlyForRetentionCompaction(AgentTranscriptIO.workingSourceItems(from: session.transcript))
            session.appendItem(row(1100, kind: .assistant, text: String(repeating: "New ordinary suffix conclusion. ", count: 12)))
            session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, earliestChangedIndex: session.items.count - 1, terminalState: .completed)
            let secondBaseline = try XCTUnwrap(session.transcript.turns.last)
            try appendCertified(quietRows(base: 1200, wakeID: id(901)), wakeID: id(901))
            // Force the full fallback as well as the incremental path, then restore flatten/rebuild.
            session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: session.transcript, workingItems: session.items, terminalState: .completed)
            let saved = AgentSession(id: id(998), workspaceID: workspace.id, composeTabID: session.tabID, name: "Retained", transcript: session.transcript)
            let url = try await service.saveAgentSession(saved, for: workspace)
            let loaded = try await service.loadAgentSession(from: url)
            let restored = try XCTUnwrap(loaded.transcript)
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: restored, workingItems: loaded.workingSourceItems(), terminalState: .completed)
            XCTAssertEqual(rebuilt.turns.last?.retentionTier, .full)
            if tier != .full { XCTAssertEqual(rebuilt.turns[0], frozen) }
            try assertLocal(rebuilt.turns[0], baseline: firstBaseline, tools: 12, tier: tier)
            let local = AgentTranscriptProjectionBuilder.build(from: rebuilt, excludingQuiet: true)
            XCTAssertTrue(local.workingRows.contains { $0.id == secondBaseline.conclusionActivityID && $0.text == String(repeating: "New ordinary suffix conclusion. ", count: 12) })
            XCTAssertFalse((local.workingRows + local.archivedRows).contains { $0.toolName == "self_noop" || $0.text.contains("Quiet closing") })
            XCTAssertEqual(rebuilt.turns.last?.quietLocal?.completedAt, secondBaseline.completedAt)
            XCTAssertEqual(AgentTranscriptIO.latestAssistantPreviewText(from: rebuilt), "Quiet closing 1200")
            // Continued ordinary work on the SAME certified full suffix updates, not freezes,
            // its formatter inputs without a test-only baseline reset.
            session.transcript = rebuilt
            session.setItemsSilently(loaded.workingSourceItems(), reason: .persistedSessionHydration)
            session.appendItem(row(1300, kind: .assistant, text: String(repeating: "Still later ordinary conclusion. ", count: 12)))
            session.transcript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(existingTranscript: rebuilt, workingItems: session.items, earliestChangedIndex: session.items.count - 1, terminalState: .completed)
            try appendCertified(quietRows(base: 1400, wakeID: id(902)), wakeID: id(902))
            let finalLocal = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
            XCTAssertTrue(finalLocal.workingRows.contains { $0.text == String(repeating: "Still later ordinary conclusion. ", count: 12) })
            XCTAssertFalse(finalLocal.workingRows.contains { $0.text.contains("Quiet closing") })
        }
    }

    func testLateCertifiedHostMarkerAfterNewUserTurnStaysHiddenAfterSaveReload() async throws {
        let f = try await AgentQuietReplyFixture.assembled()
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        try f.appendReply()
        XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
        session.runState = .completed
        XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "late-marker-restoration"))
        vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
        var ordinary = ordinaryRows(base: session.nextSequenceIndex, toolCount: 9)
        ordinary[0].text = "Next ordinary request"
        ordinary.forEach(session.appendItem)
        vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
        let ordinaryRecipient = try XCTUnwrap(session.transcript.turns.last)
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
        // AcceptedAutoWake deliberately permits this physical acceptance after a local
        // user submission; append uses the old wake's settled verdict, never the new run.
        XCTAssertTrue(session.appendAcceptedHostMarker(marker))
        XCTAssertEqual(session.items.last?.quietCheckInWakeID, f.wakeID)
        await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: false)
        let markerVisible = await MainActor.run {
            vm.ui.transcript.snapshot.presentation.visibleRows.contains { $0.id == marker.id }
        }
        XCTAssertFalse(markerVisible)
        let recipient = try XCTUnwrap(session.transcript.turns.last)
        XCTAssertEqual(recipient.quietLocal?.conclusionActivityID, ordinaryRecipient.conclusionActivityID, "Capture this recipient's ordinary conclusion, not the older wake's baseline")
        XCTAssertEqual(recipient.quietLocal?.summary, ordinaryRecipient.summary)
        XCTAssertTrue(recipient.allActivities.contains { $0.id == marker.id && $0.quietCheckInWakeID == f.wakeID })
        let fWorkspace = f.workspace
        let activeWorkspace = await MainActor.run { fWorkspace.activeWorkspace }
        var workspace = try XCTUnwrap(activeWorkspace)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-late-marker-\(UUID())")
        workspace.customStoragePath = directory
        defer { try? FileManager.default.removeItem(at: directory) }
        let savedURL = try await AgentSessionDataService.shared.saveAgentSession(
            AgentSession(id: XCTUnwrap(session.activeAgentSessionID), workspaceID: workspace.id, composeTabID: session.tabID, name: "Late marker", transcript: session.transcript, lastRunState: AgentSessionRunState.completed.rawValue),
            for: workspace
        )
        let saved = try await AgentSessionDataService.shared.loadAgentSession(from: savedURL)
        let restored = AgentTabSession(tabID: UUID())
        restored.transcript = try XCTUnwrap(saved.transcript)
        XCTAssertTrue(restored.quietLedger.hiddenSourceIDs.isEmpty)
        let canonical = AgentTranscriptProjectionBuilder.build(from: restored.transcript)
        let local = AgentTranscriptProjectionBuilder.build(from: restored.transcript, excludingQuiet: true)
        XCTAssertTrue(canonical.workingRows.contains { $0.id == marker.id }, "Canonical audit retains accepted provenance")
        XCTAssertFalse(local.workingRows.contains { $0.id == marker.id }, "Saved self-stamp, not old process ledger membership, hides the late marker")
        XCTAssertTrue(local.workingRows.contains { $0.text == "Next ordinary request" })
        // Age the recipient under unchanged canonical retention decisions. Its local
        // counts and narration must exclude the marker as well as its visible row.
        var aged = restored.transcript
        let successorRows = ordinaryRows(base: session.nextSequenceIndex + 1000, toolCount: 9)
        let successor = AgentTranscriptIO.buildTranscript(from: successorRows, terminalState: .completed)
        aged.turns.append(contentsOf: successor.turns)
        for tier in [AgentTranscriptRetentionTier.condensed, .summary, .archived] {
            var retained = aged
            let index = try XCTUnwrap(retained.turns.firstIndex { $0.id == recipient.id })
            retained.turns[index].retentionTier = tier
            retained = AgentTranscriptCompactor.compact(retained)
            retained = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(retained))
            var reference = aged
            reference.turns[index].retentionTier = tier
            reference.turns[index].quietLocal = nil
            reference.turns[index].summary = nil
            reference.turns[index].conclusionActivityID = ordinaryRecipient.conclusionActivityID
            reference.turns[index].completedAt = ordinaryRecipient.completedAt
            for spanIndex in reference.turns[index].responseSpans.indices {
                reference.turns[index].responseSpans[spanIndex].activities.removeAll { $0.id == marker.id }
                reference.turns[index].responseSpans[spanIndex].quietLocal = nil
                reference.turns[index].responseSpans[spanIndex].collapsedSummary = nil
            }
            reference = AgentTranscriptCompactor.compact(reference)
            XCTAssertEqual(retained.turns[index].quietLocal?.summary, reference.turns[index].summary, "Retained narration and counts use exactly the ordinary recipient's canonical activities")
            let actual = AgentTranscriptProjectionBuilder.build(from: .init(turns: [retained.turns[index]]), excludingQuiet: true)
            let actualRows = actual.workingRows + actual.archivedRows
            let conclusion = try XCTUnwrap((actual.workingBlocks + actual.archivedBlocks).first { $0.kind == .conclusion }?.rows.first)
            let fullText = try XCTUnwrap(ordinaryRecipient.allActivities.first { $0.id == ordinaryRecipient.conclusionActivityID }?.text)
            let expectedText = tier == .condensed ? fullText.trimmingCharacters(in: .whitespacesAndNewlines) : String(fullText.prefix(220)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            XCTAssertEqual(conclusion.text, expectedText)
            XCTAssertEqual(conclusion.timestamp, ordinaryRecipient.completedAt)
            XCTAssertFalse(actualRows.contains { $0.id == marker.id })
        }
        await vm.test_retireAndCancelFixture()
    }

    func testCanonicalRetainedSummaryDoesNotDependOnQuietLocalMetadata() async throws {
        let ordinary = ordinaryRows(base: 0, toolCount: 12)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed).turns.first)
        var transcript = AgentTranscriptIO.buildTranscript(from: ordinary + quietRows(base: 100, wakeID: id(900)) + ordinaryRows(base: 1000, toolCount: 9), terminalState: .completed)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &transcript)
        transcript.turns[0].retentionTier = .condensed
        transcript = AgentTranscriptCompactor.compact(transcript)
        XCTAssertEqual(transcript.turns[0].responseSpans[0].activities.map(\.itemKind), [.assistant, .assistant, .assistant], "Messages remain in this retained span")
        XCTAssertNotNil(transcript.turns[0].responseSpans[0].collapsedSummary)
        XCTAssertNotNil(transcript.turns[0].responseSpans[0].quietLocal)
        var withoutLocalMetadata = transcript
        for index in withoutLocalMetadata.turns.indices {
            withoutLocalMetadata.turns[index].quietLocal = nil
            for spanIndex in withoutLocalMetadata.turns[index].responseSpans.indices {
                withoutLocalMetadata.turns[index].responseSpans[spanIndex].quietLocal = nil
            }
        }
        let expected = AgentTranscriptProjectionBuilder.build(from: withoutLocalMetadata)
        let actual = AgentTranscriptProjectionBuilder.build(from: transcript)
        XCTAssertEqual(actual.workingRows, expected.workingRows)
        XCTAssertEqual(actual.workingBlocks, expected.workingBlocks, "Local proof alone cannot add canonical grouped-history output")
        XCTAssertEqual(actual.archivedRows, expected.archivedRows)
        XCTAssertEqual(actual.archivedBlocks, expected.archivedBlocks)
    }

    func testW1MalformedOrMissingDisplayProofNeverReconstructsFromCallOrText() async throws {
        let ordinary = ordinaryRows(base: 0, toolCount: 12)
        let baseline = try XCTUnwrap(AgentTranscriptIO.buildTranscript(from: ordinary, terminalState: .completed).turns.first)
        var transcript = AgentTranscriptIO.buildTranscript(from: ordinary + quietRows(base: 100, wakeID: id(900)) + ordinaryRows(base: 1000, toolCount: 9), terminalState: .completed)
        AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &transcript)
        transcript.turns[0].retentionTier = .condensed
        transcript = AgentTranscriptCompactor.compact(transcript)
        let encoded = try JSONEncoder().encode(transcript)
        for damage in ["missing-turn", "malformed-turn", "missing-span", "malformed-stamp", "retained-stamp", "null-proof", "null-conclusion-text", "blank-conclusion-text"] {
            var payload = encoded
            if damage == "malformed-stamp" {
                var full = AgentTranscriptIO.buildTranscript(from: ordinary + quietRows(base: 100, wakeID: id(900)), terminalState: .completed)
                AgentTranscriptIO.test_installQuietLocalBaseline(baseline, in: &full)
                payload = try JSONEncoder().encode(full)
            }
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            var turns = try XCTUnwrap(object["turns"] as? [[String: Any]])
            if damage == "null-conclusion-text" || damage == "blank-conclusion-text" {
                var local = try XCTUnwrap(turns[0]["quietLocal"] as? [String: Any])
                var summary = try XCTUnwrap(local["summary"] as? [String: Any])
                let unusableText: Any = damage == "null-conclusion-text" ? NSNull() : " \n\t "
                summary["conclusionText"] = unusableText
                summary["compactConclusionText"] = unusableText
                local["summary"] = summary
                turns[0]["quietLocal"] = local
            }
            if damage == "missing-turn" { turns[0].removeValue(forKey: "quietLocal") }
            if damage == "malformed-turn" { turns[0]["quietLocal"] = ["completedAt": "not-a-date"] }
            if damage == "missing-span" {
                var spans = try XCTUnwrap(turns[0]["responseSpans"] as? [[String: Any]])
                spans[0]["quietLocal"] = [:] as [String: Any]
                turns[0]["responseSpans"] = spans
            }
            if damage == "null-proof" {
                turns[0]["quietLocal"] = NSNull()
                var spans = try XCTUnwrap(turns[0]["responseSpans"] as? [[String: Any]])
                spans[0]["quietLocal"] = NSNull()
                var activities = try XCTUnwrap(spans[0]["activities"] as? [[String: Any]])
                for index in activities.indices {
                    activities[index]["quietCheckInWakeID"] = NSNull()
                }
                spans[0]["activities"] = activities
                turns[0]["responseSpans"] = spans
            }
            if damage == "malformed-stamp" {
                var full = try XCTUnwrap(turns[0]["responseSpans"] as? [[String: Any]])
                var activities = try XCTUnwrap(full[0]["activities"] as? [[String: Any]])
                let callIndex = try XCTUnwrap(activities.firstIndex { $0["toolName"] as? String == "self_noop" || ($0["id"] as? String)?.lowercased() == id(100).uuidString.lowercased() })
                activities[callIndex]["quietCheckInWakeID"] = "not-a-uuid"
                full[0]["activities"] = activities
                turns[0]["responseSpans"] = full
            }
            if damage == "retained-stamp" {
                var spans = try XCTUnwrap(turns[0]["responseSpans"] as? [[String: Any]])
                var activities = try XCTUnwrap(spans[0]["activities"] as? [[String: Any]])
                XCTAssertEqual(activities.count, 3, "The normal retained canonical conclusion is the witness")
                activities[2]["quietCheckInWakeID"] = "not-a-uuid"
                spans[0]["activities"] = activities
                turns[0]["responseSpans"] = spans
            }
            object["turns"] = turns
            let decoded = try JSONDecoder().decode(AgentTranscript.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(decoded.turns.count, damage == "malformed-stamp" ? 1 : 2, "Optional damage must not discard canonical audit")
            if damage == "null-proof" {
                XCTAssertNil(decoded.turns[0].quietLocal)
                XCTAssertNil(decoded.turns[0].responseSpans[0].quietLocal)
                XCTAssertTrue(decoded.turns[0].allActivities.allSatisfy { $0.quietCheckInWakeID == nil })
            }
            if damage == "malformed-stamp" {
                XCTAssertNil(decoded.turns[0].allActivities.first { $0.id == id(100) }?.quietCheckInWakeID)
                XCTAssertTrue(AgentTranscriptProjectionBuilder.build(from: decoded, excludingQuiet: true).workingRows.contains { $0.id == id(100) })
            } else {
                let local = AgentTranscriptProjectionBuilder.build(from: decoded, excludingQuiet: true)
                let audit = AgentTranscriptProjectionBuilder.build(from: decoded)
                XCTAssertEqual(local.workingRows, audit.workingRows, damage)
            }
        }
        let legacy = AgentTranscriptIO.buildTranscript(from: [row(0, kind: .user, text: "Request"), row(1, kind: .assistant, text: "[ack]")], terminalState: .completed)
        XCTAssertTrue(AgentTranscriptProjectionBuilder.build(from: legacy, excludingQuiet: true).workingRows.contains { $0.text == "[ack]" })
    }

    private func assertLocal(
        _ turn: AgentTranscriptTurn, baseline: AgentTranscriptTurn, tools: Int, tier: AgentTranscriptRetentionTier,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let projection = AgentTranscriptProjectionBuilder.build(from: .init(turns: [turn]), excludingQuiet: true)
        let blocks = projection.workingBlocks + projection.archivedBlocks
        let conclusion = try XCTUnwrap(blocks.first { $0.kind == .conclusion }, file: file, line: line)
        XCTAssertEqual(conclusion.primaryAnchor, try .conclusion(turnID: turn.id, activityID: XCTUnwrap(baseline.conclusionActivityID)), file: file, line: line)
        let fullText = try XCTUnwrap(baseline.allActivities.first { $0.id == baseline.conclusionActivityID }?.text)
        let expectedText = tier == .summary || tier == .archived
            ? String(fullText.prefix(220)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            : (tier == .condensed ? fullText.trimmingCharacters(in: .whitespacesAndNewlines) : fullText)
        XCTAssertEqual(conclusion.rows.first?.text, expectedText, file: file, line: line)
        XCTAssertEqual(conclusion.rows.first?.timestamp, baseline.completedAt, file: file, line: line)
        if tier == .full {
            var ordinaryReference = baseline
            // Preserve the existing owner's later global-tail tightening, not an obsolete
            // dispatch-time raw cap. Exclusion must not expand an older full turn's tail.
            ordinaryReference.frozenDetailedToolTailLimit = turn.frozenDetailedToolTailLimit
            let expected = AgentTranscriptProjectionBuilder.build(from: .init(turns: [ordinaryReference]))
            let expectedTools = expected.workingBlocks.filter { $0.kind == .standaloneTool }.flatMap(\.activityIDs)
            let actualTools = blocks.filter { $0.kind == .standaloneTool }.flatMap(\.activityIDs)
            XCTAssertEqual(actualTools, expectedTools, file: file, line: line)
            if turn.frozenDetailedToolTailLimit != 0 {
                XCTAssertFalse(expectedTools.isEmpty, "Current suffix oracle exercises detailed tools", file: file, line: line)
            }
        } else {
            XCTAssertEqual(turn.quietLocal?.summary?.toolCount, tools, file: file, line: line)
            XCTAssertEqual(turn.quietLocal?.summary?.notableToolNames, ["read_file"], file: file, line: line)
            XCTAssertEqual(turn.quietLocal?.summary?.hadWarning, true, file: file, line: line)
            if tier != .archived {
                let group = try XCTUnwrap(blocks.first { $0.kind == .groupedHistory }?.groupedHistory, file: file, line: line)
                XCTAssertEqual(group.summary.hiddenToolCardCount, tools, file: file, line: line)
                XCTAssertEqual(group.summary.toolSummary?.shortNarration, "Ordinary narration", file: file, line: line)
            }
        }
    }

    private func ordinaryRows(base: Int, toolCount: Int) -> [AgentChatItem] {
        var result = [row(base, kind: .user, text: "Ordinary request")]
        for index in 0 ..< toolCount {
            var call = row(base + index * 2 + 1, kind: .toolCall, text: "")
            call.toolName = "read_file"
            call.toolInvocationID = id(base + 5000 + index)
            call.toolArgsJSON = #"{"path":"example.swift"}"#
            var response = row(base + index * 2 + 2, kind: .toolResult, text: "Ordinary result")
            response.toolName = "read_file"
            response.toolInvocationID = call.toolInvocationID
            response.toolResultJSON = index == 0 ? #"{"status":"warning","content":"ordinary"}"# : #"{"content":"ordinary"}"#
            result += [call, response]
        }
        let tail = max(70, toolCount * 2 + 1)
        result.append(row(base + tail, kind: .assistant, text: "Ordinary narration"))
        result.append(row(base + tail + 1, kind: .thinking, text: "Ordinary reasoning"))
        result.append(row(base + tail + 2, kind: .assistant, text: String(repeating: "Ordinary conclusion. ", count: 15)))
        return result
    }

    private func quietRows(base: Int, wakeID: UUID) -> [AgentChatItem] {
        var call = row(base, kind: .toolCall, text: "")
        call.toolName = "self_noop"
        call.toolInvocationID = id(base + 6000)
        call.toolArgsJSON = "{}"
        var response = row(base + 1, kind: .toolResult, text: "{}")
        response.toolName = "self_noop"
        response.toolInvocationID = call.toolInvocationID
        response.toolResultJSON = "{}"
        return [call, response, row(base + 2, kind: .thinking, text: "Quiet reasoning"), row(base + 3, kind: .assistant, text: "Quiet closing \(base)")].map {
            var stamped = $0
            stamped.quietCheckInWakeID = wakeID
            return stamped
        }
    }

    private func row(_ value: Int, kind: AgentChatItemKind, text: String) -> AgentChatItem {
        AgentChatItem(id: id(value), timestamp: Date(timeIntervalSince1970: Double(value + 1)), kind: kind, text: text, sequenceIndex: value)
    }

    private func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))!
    }
}

/// Accumulate only disclosure evidence, including children not present in the flat row window.
@MainActor
final class QuietPublishedFrames {
    private var subscription: AnyCancellable?
    private(set) var count = 0
    private(set) var ids = Set<UUID>()
    private(set) var text = Set<String>()

    init(_ vm: AgentModeViewModel) {
        subscription = vm.ui.transcript.$snapshot.sink { [weak self] snapshot in
            guard let self else { return }
            count += 1
            record(snapshot.presentation.visibleRows)
            record(snapshot.presentation.visibleBlocks + snapshot.archivedBlocks)
        }
    }

    private func record(_ rows: [AgentChatItem]) {
        for row in rows {
            ids.insert(row.id)
            text.insert(row.text)
            if let wake = row.quietCheckInWakeID { ids.insert(wake) }
        }
    }

    private func record(_ blocks: [AgentTranscriptRenderBlock]) {
        for block in blocks {
            ids.formUnion(block.activityIDs)
            record(block.rows)
            let sections = block.groupedHistory?.sections ?? []
            let summaries = [block.clusterSummary, block.groupedHistory?.summary.toolSummary] + sections.map(\.clusterSummary)
            for case let summary? in summaries {
                if let narration = summary.shortNarration { text.insert(narration) }
            }
            for section in sections {
                record(section.childBlocks)
            }
        }
    }

    func assertHidden(_ members: Set<UUID>, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(count, 1, file: file, line: line)
        XCTAssertTrue(ids.isDisjoint(with: members), file: file, line: line)
        XCTAssertFalse(text.contains { $0.contains("Private reasoning") || $0.contains("[rp:") }, file: file, line: line)
    }
}

@AgentSessionActor
final class AgentQuietPublishedFrameTests: XCTestCase {
    func testStagedMarkerAndReplyReleaseOnlyOnVetoWithoutSourceEdit() async throws {
        for veto in [false, true] {
            let f = try await AgentQuietReplyFixture.assembled(agent: .antigravity)
            let (vm, frames) = await MainActor.run {
                let vm = f.window.agentModeViewModel
                return (vm, QuietPublishedFrames(vm))
            }
            let session = f.session
            func publish() async {
                await publishSyncedTranscriptPresentation(vm: vm, session: session, refreshDerived: true, forceRevision: true)
            }
            let marker = AgentChatItem.laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
            XCTAssertTrue(session.appendAcceptedHostMarker(marker))
            await publish()
            let thought = AgentChatItem.thinking("Private reasoning", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(thought)
            await publish()
            var midwayTask: Task<Void, Never>?
            let reply = try f.appendACPReply(midway: {
                vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
                midwayTask = Task { await publish() }
            })
            await midwayTask?.value
            await publish()
            let members: Set<UUID> = [marker.id, thought.id, reply]
            let count = await MainActor.run {
                vm.test_flushPendingUIRefresh()
                frames.assertHidden(members)
                XCTAssertTrue(frames.text.contains("Existing ordinary conclusion"))
                return frames.count
            }
            XCTAssertTrue(members.isSubset(of: Set(session.transcript.allActivities.map(\.id))))
            let revision = session.sourceItemsRevision
            if veto {
                session.noteAcceptedStream(.init(type: "system", text: "Agent cancelled"), owner: f.owner)
                XCTAssertNil(session.quietDisplayCandidate)
                // Only the existing candidate-change callback may schedule this publication.
                await publish()
                await MainActor.run {
                    vm.test_flushPendingUIRefresh()
                    XCTAssertGreaterThan(frames.count, count)
                    XCTAssertTrue(members.subtracting([reply]).isSubset(of: frames.ids))
                    XCTAssertFalse(frames.ids.contains(reply))
                    XCTAssertFalse(frames.text.contains("[rp:noop]"))
                }
                XCTAssertEqual(session.sourceItemsRevision, revision)
                XCTAssertEqual(f.seal()?.ordinaryThrough, 1)
            } else {
                XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
                XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
                session.runState = .completed
                XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "display.sealed"))
                await publish()
                session.runLifecycle.completeTerminalCommit()
                await publish()
                await MainActor.run {
                    vm.test_flushPendingUIRefresh()
                    XCTAssertGreaterThan(frames.count, count)
                }
                let facts = session.quietLedger.facts
                session.noteAcceptedStream(.init(type: "content", text: "late"), owner: f.owner)
                XCTAssertFalse(session.appendAcceptedHostMarker(marker))
                await publish()
                XCTAssertEqual(session.quietLedger.facts, facts)
                XCTAssertEqual(Set(session.items.filter { $0.quietCheckInWakeID == f.wakeID }.map(\.id)), members)
                await MainActor.run { frames.assertHidden(members) }
            }
            await vm.test_retireAndCancelFixture()
        }
    }

    func testDetachedViewerHidesStagedCandidateAndRevealsImmediatelyOnVetoWithoutSourceEdit() async throws {
        for veto in [false, true] {
            let f = try await AgentQuietReplyFixture.assembled(agent: .antigravity)
            let vm = await MainActor.run {
                let vm = f.window.agentModeViewModel
                // Present a different tab so this session has no active presenter (detached/inactive viewer path).
                vm.test_setCurrentTabIDOverride(UUID())
                return vm
            }
            let session = f.session
            guard case let .unique(writer) = vm.test_runtimeScope.resolveWriter(
                workspaceID: f.endpoint.workspaceID, sessionID: f.endpoint.sessionID
            ) else {
                XCTFail("Expected unique runtime writer for assembled Antigravity fixture")
                await vm.test_retireAndCancelFixture()
                return
            }
            let writerIdentity = writer.identity
            let viewer = await MainActor.run { AgentRunningSessionTranscript(writerIdentity: writerIdentity, title: "Detached Antigravity") }
            let marker = AgentChatItem.laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
            XCTAssertTrue(session.appendAcceptedHostMarker(marker))
            let thought = AgentChatItem.thinking("Private reasoning", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(thought)
            let reply = try f.appendACPReply()
            vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
            let members: Set<UUID> = [marker.id, thought.id, reply]
            try await AsyncTestWait.waitUntil("detached viewer observes staged candidate without revealing quiet members") {
                await MainActor.run {
                    guard let rows = viewer.snapshot?.workingRows else { return false }
                    let rowIDs = Set(rows.map(\.id))
                    return rows.contains { $0.text == "Existing ordinary conclusion" } && rowIDs.isDisjoint(with: members)
                }
            }
            let revisionBefore = session.sourceItemsRevision
            if veto {
                session.noteAcceptedStream(.init(type: "system", text: "Agent cancelled"), owner: f.owner)
                XCTAssertNil(session.quietDisplayCandidate)
                XCTAssertEqual(session.sourceItemsRevision, revisionBefore)
                try await AsyncTestWait.waitUntil("detached viewer reveals staged rows on veto without source edit") {
                    await MainActor.run {
                        guard let rows = viewer.snapshot?.workingRows else { return false }
                        return members.intersection(rows.map(\.id)) == [marker.id, thought.id]
                    }
                }
                XCTAssertEqual(f.seal()?.ordinaryThrough, 1)
            } else {
                XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
                XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
                session.runState = .completed
                XCTAssertTrue(session.endRunAttempt(ifCurrent: f.owner, source: "detached.sealed"))
                vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
                session.runLifecycle.completeTerminalCommit()
                try await AsyncTestWait.waitUntil("detached viewer observes completed quiet seal") {
                    await MainActor.run { viewer.snapshot?.runState == .completed }
                }
                let finalRowsBox = await MainActor.run { viewer.snapshot?.workingRows }
                let finalRows = try XCTUnwrap(finalRowsBox)
                XCTAssertTrue(Set(finalRows.map(\.id)).isDisjoint(with: members))
                XCTAssertTrue(finalRows.contains { $0.text == "Existing ordinary conclusion" })
            }
            await vm.test_retireAndCancelFixture()
        }
    }

    func testUnobservedInactiveTabSkipsEagerMaskRebuildAndRefreshesWhenDetachedViewerAttaches() async throws {
        let f = try await AgentQuietReplyFixture.assembled(agent: .antigravity)
        let vm = await MainActor.run {
            let vm = f.window.agentModeViewModel
            vm.test_setCurrentTabIDOverride(UUID())
            return vm
        }
        let session = f.session
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: session.nextSequenceIndex)
        XCTAssertTrue(session.appendAcceptedHostMarker(marker))
        let thought = AgentChatItem.thinking("Private reasoning", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(thought)
        let reply = try f.appendACPReply()
        vm.test_refreshDerivedTranscriptState(session, reason: .manualRefresh)
        let members: Set<UUID> = [marker.id, thought.id, reply]
        XCTAssertTrue(Set(session.workingTranscriptProjection.workingRows.map(\.id)).isDisjoint(with: members))

        var rebuilds = 0
        AgentTranscriptDebugInstrumentation.configure(.init(rebuildHandler: { _ in rebuilds += 1 }))
        defer { AgentTranscriptDebugInstrumentation.reset() }
        // Vetoing an unobserved inactive tab clears sync state without triggering an eager rebuild.
        session.noteAcceptedStream(.init(type: "system", text: "Agent cancelled"), owner: f.owner)
        XCTAssertNil(session.quietDisplayCandidate)
        XCTAssertNil(session.derivedTranscriptSyncState)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(rebuilds, 0, "Unobserved inactive tabs must not rebuild eagerly on mask change")

        guard case let .unique(writer) = vm.test_runtimeScope.resolveWriter(
            workspaceID: f.endpoint.workspaceID, sessionID: f.endpoint.sessionID
        ) else {
            XCTFail("Expected unique runtime writer for assembled Antigravity fixture")
            await vm.test_retireAndCancelFixture()
            return
        }
        let writerIdentity = writer.identity
        let viewer = await MainActor.run { AgentRunningSessionTranscript(writerIdentity: writerIdentity, title: "Late Detached Antigravity") }
        try await AsyncTestWait.waitUntil("late-attaching detached viewer refreshes stale inactive mask") {
            await MainActor.run {
                guard let rows = viewer.snapshot?.workingRows else { return false }
                return members.intersection(rows.map(\.id)) == [marker.id, thought.id]
            }
        }
        XCTAssertGreaterThan(rebuilds, 0)
        await vm.test_retireAndCancelFixture()
    }
}

@AgentSessionActor
final class AgentQuietPeerPreviewTests: XCTestCase {
    func testPeerPreviewExcludesStagedCandidateAndCertifiedRowsAcrossLiveAndColdRestore() async throws {
        let f = try await AgentQuietReplyFixture.assembled(agent: .claudeCode)
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Existing ordinary conclusion")

        // While an unsealed quiet display candidate is active, a new finished assistant row
        // inside its range must not leak into peer previews, and must appear immediately on veto.
        let staged = AgentChatItem.assistant("Staged candidate reply", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(staged)
        XCTAssertNotNil(session.quietDisplayCandidate)
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Existing ordinary conclusion")
        let revisionBeforeVeto = session.sourceItemsRevision
        session.noteAcceptedTaskInput()
        XCTAssertNil(session.quietDisplayCandidate)
        XCTAssertEqual(session.sourceItemsRevision, revisionBeforeVeto)
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Staged candidate reply")
        await vm.test_retireAndCancelFixture()

        // A certified Claude reply is excluded live AND across cold restore in both install orders.
        let claude = try await AgentQuietReplyFixture.assembled(agent: .claudeCode)
        let claudeVM = await MainActor.run { claude.window.agentModeViewModel }
        let claudeSession = claude.session
        try claude.appendReply()
        XCTAssertEqual(claude.seal()?.ordinaryThrough, 0)
        claudeSession.runState = .completed
        XCTAssertTrue(claudeSession.endRunAttempt(ifCurrent: claude.owner, source: "preview.claude.sealed"))
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: claudeSession), "Existing ordinary conclusion")

        // A saved certified [rp:noop] row + valid quietLocal carrier, restored with an empty ledger.
        claudeVM.test_refreshDerivedTranscriptState(claudeSession, reason: .manualRefresh)
        var savedToken = AgentChatItem.assistant("[rp:noop]", sequenceIndex: claudeSession.nextSequenceIndex)
        savedToken.quietCheckInWakeID = UUID()
        let savedTranscript = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: claudeSession.transcript,
            workingItems: claudeSession.items + [savedToken],
            terminalState: .completed
        )
        let workingItems = AgentTranscriptIO.workingSourceItems(from: savedTranscript)
        XCTAssertEqual(workingItems.last?.text, "[rp:noop]")
        XCTAssertNotNil(workingItems.last?.quietCheckInWakeID)

        for itemsFirst in [true, false] {
            let restored = AgentTabSession(tabID: UUID())
            if itemsFirst {
                restored.setItemsSilently(workingItems, reason: .persistedSessionHydration)
                restored.transcript = savedTranscript
            } else {
                restored.transcript = savedTranscript
                restored.setItemsSilently(workingItems, reason: .persistedSessionHydration)
            }
            XCTAssertEqual(restored.quietLedger.facts, .zero)
            XCTAssertEqual(
                AgentModeViewModel.latestVisibleAssistantPreview(for: restored),
                "Existing ordinary conclusion",
                "Certified quiet rows must stay hidden regardless of hydration order (itemsFirst=\(itemsFirst))"
            )

            // Revoking the turn's quietLocal carrier exposes the certified row immediately.
            var revokedTranscript = savedTranscript
            revokedTranscript.turns[0].quietLocal = nil
            restored.transcript = revokedTranscript
            XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: restored), "[rp:noop]")

            // Malformed quietLocal (missing completedAt) also fails open and exposes the row.
            var malformedTranscript = savedTranscript
            malformedTranscript.turns[0].quietLocal = AgentTranscriptQuietLocalTurn(
                summary: nil, conclusionActivityID: nil, completedAt: nil
            )
            restored.transcript = malformedTranscript
            XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: restored), "[rp:noop]")

            // Restoring valid quietLocal hides it again; editing the row revokes its stamp and exposes it.
            restored.transcript = savedTranscript
            XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: restored), "Existing ordinary conclusion")
            let lastIndex = restored.items.count - 1
            var edited = restored.items[lastIndex]
            edited.text = "[rp:noop] edited"
            restored.replaceItem(at: lastIndex, with: edited)
            XCTAssertNil(restored.items[lastIndex].quietCheckInWakeID)
            XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: restored), "[rp:noop] edited")
        }
        await claudeVM.test_retireAndCancelFixture()
    }

    func testPeerPreviewPreservesUncertifiedWarningAndRedactsHomePath() async {
        let session = AgentTabSession(tabID: UUID())
        let home = NSHomeDirectory()
        session.appendItem(.user("Check the build", sequenceIndex: 0))
        session.appendItem(.assistant("Warning: saw [rp:noop] in \(home)/private/build.log", sequenceIndex: 1))
        let preview = AgentModeViewModel.latestVisibleAssistantPreview(for: session)
        XCTAssertNotNil(preview)
        XCTAssertTrue(preview?.contains("Warning: saw [rp:noop]") == true)
        XCTAssertFalse(preview?.contains(home) == true)
    }

    func testPeerPreviewRemainsO1WithoutGetterMutationAcrossManyCertifiedQuietCheckIns() async {
        let session = AgentTabSession(tabID: UUID())
        let user = AgentChatItem.user("Long running task", sequenceIndex: 0)
        let baseline = AgentChatItem.assistant("Ordinary baseline", sequenceIndex: 1)
        var items: [AgentChatItem] = [user, baseline]
        for offset in 0 ..< 120 {
            var quiet = AgentChatItem.assistant("[rp:noop]", sequenceIndex: offset + 2)
            quiet.quietCheckInWakeID = UUID()
            items.append(quiet)
        }
        var transcript = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        transcript.turns[0].quietLocal = AgentTranscriptQuietLocalTurn(
            summary: nil, conclusionActivityID: baseline.id, completedAt: baseline.timestamp
        )
        session.setItemsSilently(items, reason: .persistedSessionHydration)
        session.transcript = transcript
        let revisionBefore = session.sourceItemsRevision
        let syncStateBefore = session.derivedTranscriptSyncState
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Ordinary baseline")
        XCTAssertEqual(session.sourceItemsRevision, revisionBefore)
        XCTAssertEqual(session.derivedTranscriptSyncState, syncStateBefore)
        XCTAssertEqual(session.quietLedger.facts, .zero)

        // Stage a quiet wake after the 120 certified turns: staged predecessor stays cached at O(1) without getter mutation.
        session.selectedAgent = .antigravity
        session.derivedTranscriptSyncState = AgentSessionTranscriptRuntime.syncState(for: session)
        let owner = session.beginRunAttempt(source: "peer-preview-staged-o1")
        session.runState = .running
        let startKey = session.nextSequenceIndex
        session.quietLedger.recordPhysicalDispatch(
            owner: owner, wakeID: UUID(), routineQuietMode: .exactToken,
            alreadyAcquired: false, sourceRevision: session.sourceItemsRevision
        )
        session.appendItem(.assistant("Staged hidden draft", sequenceIndex: startKey))
        XCTAssertEqual(session.stagedPeerAssistantPosition?.startKey, startKey)
        XCTAssertEqual(session.stagedPeerAssistantPosition?.position, 1)
        let stagedRevisionBefore = session.sourceItemsRevision
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Ordinary baseline")
        XCTAssertEqual(session.sourceItemsRevision, stagedRevisionBefore)

        // Dropping the staged candidate immediately clears the cached predecessor and exposes the assistant text.
        session.quietLedger.noteOccurrence(owner: owner, reason: .stream)
        XCTAssertNil(session.stagedPeerAssistantPosition)
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Staged hidden draft")
    }

    func testW4LocalOmissionLeavesCanonicalReadLogHandoffExportAndPreviewUnchanged() async throws {
        let f = try await AgentQuietReplyFixture.assembled()
        try f.appendReply()
        XCTAssertEqual(f.seal()?.ordinaryThrough, 0)
        f.session.runState = .completed
        XCTAssertTrue(f.session.endRunAttempt(ifCurrent: f.owner, source: "W4.canonical-read"))
        let (vm, windowID) = await MainActor.run { (f.window.agentModeViewModel, f.window.windowID) }
        vm.test_refreshDerivedTranscriptState(f.session, reason: .manualRefresh)
        let source = f.session.transcript
        let connectionID = UUID()
        let successor = AgentTranscriptIO.buildTranscript(from: [.user("Ordinary successor", sequenceIndex: 100), .assistant("Ordinary successor conclusion", sequenceIndex: 101)], terminalState: .completed, compact: false)
        let service = await MainActor.run {
            AgentManageMCPToolService(
                toolName: MCPWindowToolName.agentManage,
                captureRequestMetadata: { .init(connectionID: connectionID, clientName: "external-client", windowID: windowID) },
                requireTargetWindow: { f.window }, resolveSpawnSourceTabID: { _ in nil },
                resolveSpawnParentSessionID: { _, _ in nil }, bindCurrentRequestToTab: { _, _ in }
            )
        }
        let sessionID = try XCTUnwrap(f.session.activeAgentSessionID)
        let sessionTabID = f.session.tabID
        func readers(_ transcript: AgentTranscript) throws -> [String] {
            let canonical = AgentSessionLinkCanonicalTranscript.make(from: transcript, sourceItemsRevision: 7)
            let page = AgentSessionLinkTranscriptSanitizer.page(rows: canonical.rows, summaryRowIDs: canonical.summaryRowIDs, anchor: nil, direction: .start, maxItems: 100, maxOutputBytes: 20000)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try [
                String(decoding: encoder.encode(transcript), as: UTF8.self),
                String(describing: page),
                AgentTranscriptIO.buildSpartanLogXML(from: transcript),
                AgentTranscriptIO.buildForkTranscriptXML(from: transcript, upToRowID: nil, maxTranscriptItems: 1000, maxToolArgsCharacters: 2000),
                AgentTranscriptIO.latestAssistantPreviewText(from: transcript) ?? ""
            ]
        }
        for tier in [AgentTranscriptRetentionTier.full, .condensed, .summary, .archived] {
            var seed = AgentTranscript(turns: source.turns + successor.turns, nextSequenceIndex: 102)
            seed.turns[0].retentionTier = tier
            let canonical = AgentTranscriptCompactor.compact(seed)
            f.session.setItemsSilentlyForRetentionCompaction(AgentTranscriptIO.workingSourceItems(from: canonical))
            f.session.nextSequenceIndex = canonical.nextSequenceIndex
            AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(canonical, to: f.session)
            // Settle the ordinary multi-turn source import before freezing the canonical
            // input. Separate per-turn seeds still carry a completed terminalState on the
            // old turn; the normal source owner finalizes prior turns with nil state.
            vm.test_refreshDerivedTranscriptState(f.session, reason: .manualRefresh)
            await vm.test_drainScheduledDerivedTranscriptRefresh(tabID: sessionTabID)
            let logBefore = try await service.execute(args: ["op": .string("get_log"), "session_id": .string(sessionID.uuidString)])
            let before = try readers(f.session.transcript)
            await publishSyncedTranscriptPresentation(vm: vm, session: f.session, refreshDerived: false, forceRevision: true)
            await vm.setCompressedHistoryVisibilityAsync(tabID: sessionTabID, isRevealed: true)
            await vm.setTranscriptWindowExpandedAsync(tabID: sessionTabID, isExpanded: true)
            let local = await MainActor.run {
                vm.syncTranscriptUIState()
                return vm.ui.transcript.snapshot
            }
            XCTAssertFalse((local.presentation.visibleRows + local.archivedBlocks.flatMap(\.rows)).contains { $0.text == AgentQuietCheckInMode.token }, "Local only, \(tier)")
            XCTAssertEqual(try readers(f.session.transcript), before, "Every canonical reader remains unchanged, \(tier)")
            let logAfter = try await service.execute(args: ["op": .string("get_log"), "session_id": .string(sessionID.uuidString)])
            XCTAssertEqual(logAfter, logBefore, "Actual MCP get_log output is unchanged")
            XCTAssertTrue(logAfter.objectValue?["transcript_xml"]?.stringValue?.contains(AgentQuietCheckInMode.token) == true)
            let handoff = try await service.execute(args: ["op": .string("extract_handoff"), "session_id": .string(sessionID.uuidString), "max_transcript_items": .int(1000)])
            // The existing envelope creates a fresh delivery UUID; compare its complete
            // canonical transcript body, not that unrelated transport identity.
            XCTAssertTrue(handoff.objectValue?["handoff_xml"]?.stringValue?.contains(before[3]) == true)
            XCTAssertTrue(before[2].contains(AgentQuietCheckInMode.token))
            XCTAssertTrue(before[3].contains(AgentQuietCheckInMode.token))
        }
        await vm.test_retireAndCancelFixture()
    }
}
