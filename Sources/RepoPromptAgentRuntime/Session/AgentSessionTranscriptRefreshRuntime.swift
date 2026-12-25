import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentDerivedTranscriptRefreshReason: String {
    case liveMutation
    case saveSession
    case coldLoad
    case manualRefresh
}

/// Runtime transcript refresh and save snapshots. Optional publication is composed by the
/// caller after this synchronous state transition; no selected tab controls owned state.
@MainActor
package enum AgentSessionTranscriptRefreshRuntime {
    package nonisolated static let pendingToolFinalizationNonToolBoundary = 200

    package struct SavePreparation {
        package let snapshot: AgentPersistableTranscriptSnapshot
        package let shouldRefreshPresentation: Bool
    }

    package static func prepareSave(
        for session: AgentTabSession,
        isActiveOwnedForSave: Bool,
        leavesNewerOutput: Bool = false,
        perfRecorder: any AgentModePerfRecording,
        diagnosticPresentationID: @autoclosure () -> String,
        didRefreshDerivedState: (AgentTabSession) -> Void = { _ in }
    ) -> SavePreparation {
        if leavesNewerOutput {
            return SavePreparation(snapshot: appliedTranscriptSnapshot(for: session), shouldRefreshPresentation: false)
        }
        let tabID = session.tabID
        var workingItemsSnapshot = session.items
        var shouldRefreshAfterPreparation = false
        let existingTranscript = session.transcript
        let previousBaseProjection = session.baseTranscriptProjection
        let previousProjection = session.transcriptProjection
        let previousProjectionProtection = session.transcriptProjectionProtection
        if !session.runState.isActive {
            let repairedCount = AgentTranscriptIO.finalizePendingToolCalls(
                in: &workingItemsSnapshot,
                terminalState: session.runState,
                includeExplicitRepoPromptToolCalls: session.selectedAgent == .codexExec || session.selectedAgent.acpProviderID != nil,
                nonToolBoundary: Self.pendingToolFinalizationNonToolBoundary
            )
            if repairedCount > 0 {
                session.setItemsSilentlyForPendingToolFinalizationRepair(workingItemsSnapshot)
                session.isDirty = true
                refreshDerivedTranscriptState(for: session, reason: .saveSession)
                didRefreshDerivedState(session)
                #if DEBUG
                    perfRecorder.increment("save.session.localPendingToolRepair", tabID: tabID)
                    perfRecorder.event(
                        "save.session.localPendingToolRepair",
                        tabID: tabID,
                        fields: [
                            "activeOwned": String(isActiveOwnedForSave),
                            "repairedCount": String(repairedCount)
                        ]
                    )
                #endif
            }
        }
        var projectionProtection = transcriptProjectionProtection(
            for: session,
            transcript: session.transcript
        )
        let importPolicy = AgentTranscriptImportPolicy.liveSession(
            hidePendingQuestionToolCall: session.hasPendingQuestionUI
        )
        if !isActiveOwnedForSave,
           session.derivedTranscriptRefreshTask != nil || session.pendingDerivedTranscriptRefreshReason != nil
        {
            let scheduledReason = session.pendingDerivedTranscriptRefreshReason ?? .liveMutation
            refreshDerivedTranscriptState(for: session, reason: scheduledReason)
            didRefreshDerivedState(session)
            projectionProtection = transcriptProjectionProtection(
                for: session,
                transcript: session.transcript
            )
        }
        let canReusePresentation = !shouldRefreshAfterPreparation
            && canReuseDerivedTranscriptForSave(
                for: session,
                projectionProtection: projectionProtection
            )
        let builtPresentation: AgentBuiltTranscriptPresentation?
        let persistableSnapshot: AgentPersistableTranscriptSnapshot
        if canReusePresentation {
            builtPresentation = builtTranscriptPresentationSnapshot(for: session)
            persistableSnapshot = appliedTranscriptSnapshot(for: session)
        } else if isActiveOwnedForSave {
            let transcriptSnapshot = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
                existingTranscript: existingTranscript,
                workingItems: workingItemsSnapshot,
                terminalState: session.runState,
                nextSequenceIndex: session.nextSequenceIndex,
                policy: importPolicy,
                protection: projectionProtection
            )
            let appliedPresentation = applyTranscriptPresentation(
                transcriptSnapshot,
                sourceItems: workingItemsSnapshot,
                to: session
            )
            // This build covers what a scheduled or running refresh would, so publish it in its place.
            let replacesRefresh = session.derivedTranscriptRefreshTask != nil
            retireScheduledRefresh(for: session)
            session.pendingSourceItemsMutationSummary = nil
            session.pendingDerivedTranscriptRefreshReason = nil
            if replacesRefresh { didRefreshDerivedState(session) }
            builtPresentation = appliedPresentation
            persistableSnapshot = AgentPersistableTranscriptSnapshot(
                transcript: appliedPresentation.transcript,
                projectionCounts: appliedPresentation.projectionCounts,
                canonicalVisibleRowCount: appliedPresentation.canonicalVisibleRowCount,
                lastUserMessageAt: AgentTranscriptIO.lastUserInteractionDate(in: appliedPresentation.transcript)
                    ?? AgentTranscriptIO.lastUserInteractionDate(in: workingItemsSnapshot)
            )
        } else {
            builtPresentation = nil
            persistableSnapshot = persistableTranscriptSnapshot(
                for: session,
                workingItems: workingItemsSnapshot,
                existingTranscript: existingTranscript,
                importPolicy: importPolicy,
                projectionProtection: projectionProtection
            )
            // The file now holds more than the applied transcript. Until a full rebuild is applied,
            // no periodic save may write that older transcript over it.
            session.pendingSourceItemsMutationSummary = .adding(.structural, to: session.pendingSourceItemsMutationSummary)
            #if DEBUG
                perfRecorder.increment("save.session.persistenceOnlySnapshot", tabID: tabID)
                perfRecorder.event(
                    "save.session.persistenceOnlySnapshot",
                    tabID: tabID,
                    fields: [
                        "currentTabID": diagnosticPresentationID(),
                        "sourceItemsRevision": String(session.sourceItemsRevision)
                    ]
                )
            #endif
        }
        let presentationChanged = isActiveOwnedForSave && !canReusePresentation && builtPresentation != nil && (
            session.transcript != existingTranscript
                || session.baseTranscriptProjection != previousBaseProjection
                || session.transcriptProjection != previousProjection
                || session.transcriptProjectionProtection != previousProjectionProtection
        )
        if isActiveOwnedForSave, let builtPresentation {
            let shouldReconcileWorkingItems = session.items == workingItemsSnapshot
                && (
                    AgentTranscriptIO.containsExcludedLegacyItems(workingItemsSnapshot, policy: importPolicy)
                        || AgentTranscriptIO.fullDetailTurnEnvelopeChanged(
                            from: existingTranscript,
                            to: builtPresentation.transcript
                        )
                        || (!canReusePresentation && builtPresentation.sanitizedActivityCount > 0)
                )
            if shouldReconcileWorkingItems {
                let trimmedWorkingItems = AgentTranscriptIO.workingSourceItems(
                    from: builtPresentation.transcript, preservingLiveInputFrom: workingItemsSnapshot
                )
                if trimmedWorkingItems != session.items {
                    session.setItemsSilentlyForRetentionCompaction(trimmedWorkingItems)
                    markDerivedTranscriptSynchronized(
                        for: session,
                        projectionProtection: builtPresentation.projectionProtection
                    )
                    workingItemsSnapshot = trimmedWorkingItems
                    shouldRefreshAfterPreparation = true
                }
            } else if session.items != workingItemsSnapshot {
                workingItemsSnapshot = session.items
            }
        } else if session.items != workingItemsSnapshot {
            workingItemsSnapshot = session.items
        }
        if presentationChanged {
            shouldRefreshAfterPreparation = true
        }
        return SavePreparation(snapshot: persistableSnapshot, shouldRefreshPresentation: shouldRefreshAfterPreparation)
    }

    private nonisolated static func logCodexDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
            guard UserDefaults.standard.bool(forKey: "enableCodexDebugLogging") else { return }
            print(message())
        #endif
    }

    private static func markDerivedTranscriptSynchronized(for session: AgentTabSession, projectionProtection: AgentTranscriptProjectionProtection) {
        session.derivedTranscriptSyncState = AgentSessionTranscriptRuntime.syncState(for: session, projectionProtection: projectionProtection)
    }

    private static func retireScheduledRefresh(for session: AgentTabSession) {
        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
    }

    /// Everything one rebuild reads, copied on the main actor.
    struct RebuildInput: Sendable {
        let tabID: UUID
        let reason: AgentDerivedTranscriptRefreshReason
        let items: [AgentChatItem]
        let mutationSummary: AgentPendingSourceItemsMutationSummary?
        let syncState: AgentDerivedTranscriptSyncState
        let hasPendingAskUser: Bool
        let payloadByItemID: [UUID: String]
        let payloadRevisionByItemID: [UUID: Int]
        let trackedLocalInputIDs: Set<UUID>
        let transcript: AgentTranscript
        let transcriptMutationRevision: UInt64
        let baseProjection: AgentTranscriptProjection
        let workingProjection: AgentTranscriptProjection
        let archivedSnapshot: AgentArchivedTranscriptSnapshot
        let analyticsSnapshot: AgentTranscriptAnalyticsSnapshot
        let turnProjectionCaches: [UUID: AgentTranscriptTurnProjectionCache]
        let previousProjectionProtection: AgentTranscriptProjectionProtection
        let performanceSnapshot: AgentTranscriptPerformanceSnapshot
        let isCompressedHistoryRevealed: Bool
        let quietDisplayCandidate: AgentRunQuietDisplayCandidate?
        let binding: AgentSessionRestorationBindingToken?
        let startedAt: CFAbsoluteTime
        /// Ends when the result is applied. A dropped rebuild records no interval.
        let signpost: EditFlowPerf.IntervalState?
    }

    struct RebuildOutput: Sendable {
        let presentation: AgentBuiltTranscriptPresentation
        let fullDetailTurnEnvelopeChanged: Bool
        let containsExcludedLegacyItems: Bool
        /// A turn left full detail, so its rows must leave `session.items` in the same step.
        /// Kept rows would return as a repeated turn at the next full rebuild. When newer output
        /// has arrived since the copy, `itemsWithoutMovedTurns` finds the rows to keep.
        let movesTurnsOutOfFullDetail: Bool
    }

    /// The direct path: copy, build and apply in one main-actor step. It replaces any scheduled
    /// or running refresh, whose changes are still in the pending summary that it reads.
    package static func refreshDerivedTranscriptState(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason = .manualRefresh
    ) {
        retireScheduledRefresh(for: session)
        let input = copyRebuildInput(for: session, reason: reason)
        applyRebuild(buildTranscript(from: input), from: input, newerOutput: nil, trimmedItems: nil, to: session)
    }

    /// Leaves the pending change summary in place: until a result is applied, the summary must
    /// cover everything that the installed transcript lacks.
    static func copyRebuildInput(
        for session: AgentTabSession,
        reason: AgentDerivedTranscriptRefreshReason
    ) -> RebuildInput {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let signpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.refreshTotal,
            EditFlowPerf.Dimensions(
                status: reason.rawValue,
                sourceItemCount: session.items.count
            )
        )
        logCodexDebug(
            "[AgentModeVM][TranscriptOrder] refreshDerived tab=\(session.tabID) selectedAgent=\(session.selectedAgent.rawValue) sourceTail=\(Self.transcriptRowDebugWindow(session.items))"
        )
        return RebuildInput(
            tabID: session.tabID,
            reason: reason,
            items: session.items,
            mutationSummary: reason == .liveMutation ? session.pendingSourceItemsMutationSummary : nil,
            syncState: AgentSessionTranscriptRuntime.syncState(
                for: session,
                projectionProtection: transcriptProjectionProtection(for: session)
            ),
            hasPendingAskUser: session.pendingAskUser != nil,
            payloadByItemID: session.ephemeralToolResultPayloadByItemID,
            payloadRevisionByItemID: session.ephemeralToolResultPayloadRevisionByItemID,
            trackedLocalInputIDs: Set(session.localInputIndex.records.map(\.itemID)),
            transcript: session.transcript,
            transcriptMutationRevision: session.remoteTranscriptMutationRevision,
            baseProjection: session.baseTranscriptProjection,
            workingProjection: session.workingTranscriptProjection,
            archivedSnapshot: session.archivedTranscriptSnapshot,
            analyticsSnapshot: session.transcriptAnalyticsSnapshot,
            turnProjectionCaches: session.turnProjectionCaches,
            previousProjectionProtection: session.transcriptProjectionProtection,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            quietDisplayCandidate: session.quietDisplayCandidate,
            binding: session.currentRestorationBindingToken,
            startedAt: startedAt,
            signpost: signpost
        )
    }

    nonisolated static func buildTranscript(from input: RebuildInput) -> RebuildOutput {
        let reason = input.reason
        let workingItemsSnapshot = input.items
        let existingTranscript = input.transcript
        let pendingMutationSummary = input.mutationSummary
        let projectionProtection = input.syncState.projectionProtection
        #if DEBUG
            let debugMetricsEnabled = AgentTranscriptDebugInstrumentation.isEnabled
            let debugPendingMutationSummary: String?
            var debugIncrementalPath: String?
            let debugRefreshInputSignature: String?
            if debugMetricsEnabled {
                debugPendingMutationSummary = pendingMutationSummary.map {
                    [
                        "earliest=\($0.earliestChangedIndex)",
                        "latest=\($0.latestChangedIndex)",
                        "removal=\($0.containsRemoval)",
                        "replaceAll=\($0.containsReplaceAll)",
                        "user=\($0.containsUserMutation)",
                        "structural=\($0.containsStructuralMutation)",
                        "allowsIncremental=\($0.allowsIncrementalFinalTurnRebuild)"
                    ].joined(separator: ",")
                } ?? "nil"
                debugIncrementalPath = {
                    guard reason == .liveMutation else { return "full-rebuild:reason-\(reason.rawValue)" }
                    guard !input.hasPendingAskUser else { return "full-rebuild:pending-question" }
                    guard let pendingMutationSummary else { return "full-rebuild:missing-mutation-summary" }
                    guard pendingMutationSummary.allowsIncrementalFinalTurnRebuild else {
                        return "full-rebuild:mutation-disallows-incremental"
                    }
                    return "incremental-attempt"
                }()
                debugRefreshInputSignature = AgentTranscriptDebugInstrumentation.stableDigest([
                    AgentTranscriptDebugInstrumentation.itemIdentitySignature(workingItemsSnapshot),
                    "sourceRevision=\(input.syncState.sourceItemsRevision)",
                    "nextSequence=\(input.syncState.nextSequenceIndex)",
                    "runState=\(input.syncState.runState.rawValue)",
                    "agent=\(input.syncState.selectedAgent.rawValue)",
                    "hidePendingQuestion=\(input.syncState.hidePendingQuestionToolCall)",
                    "projectionProtection=\(String(describing: projectionProtection))",
                    "compressedRevealed=\(input.isCompressedHistoryRevealed)"
                ])
            } else {
                debugPendingMutationSummary = nil
                debugIncrementalPath = nil
                debugRefreshInputSignature = nil
            }
        #endif
        #if DEBUG || EDIT_FLOW_PERF
            var performanceSnapshot = input.performanceSnapshot
            performanceSnapshot.lastSourceItemCount = workingItemsSnapshot.count
        #endif
        let importPolicy = AgentTranscriptImportPolicy.liveSession(
            hidePendingQuestionToolCall: input.syncState.hidePendingQuestionToolCall
        )
        #if DEBUG || EDIT_FLOW_PERF
            let importStartedAt = CFAbsoluteTimeGetCurrent()
        #endif
        let importSignpost = EditFlowPerf.begin(
            EditFlowPerf.Stage.Transcript.importTranscript,
            EditFlowPerf.Dimensions(status: reason.rawValue, sourceItemCount: workingItemsSnapshot.count)
        )
        let importedTranscript: AgentTranscript
        var trustedIncrementalFinalTurnStartSequenceIndex: Int?
        var trustedEqualPrefixTurnCount: Int?
        if reason == .liveMutation,
           !input.hasPendingAskUser,
           let mutationSummary = pendingMutationSummary,
           mutationSummary.allowsIncrementalFinalTurnRebuild
        {
            #if DEBUG || EDIT_FLOW_PERF
                let incrementalImportStartedAt = CFAbsoluteTimeGetCurrent()
                var incrementalImportOutcome = "fallback"
            #endif
            let incrementalImportSignpost = EditFlowPerf.begin(
                EditFlowPerf.Stage.Transcript.incrementalImport,
                EditFlowPerf.Dimensions(sourceItemCount: workingItemsSnapshot.count)
            )
            let usesDurableFrontier = (existingTranscript.compactionFrontier?.frozenPrefixTurnCount ?? 0) > 0
            #if DEBUG || EDIT_FLOW_PERF
                performanceSnapshot.incrementalImportAttemptCount += 1
                if usesDurableFrontier {
                    performanceSnapshot.frontierReuseAttemptCount += 1
                }
            #endif
            if let incrementalUpdate = AgentTranscriptIO.incrementallyUpdatedTranscriptForFinalTurnWithStatus(
                existingTranscript: existingTranscript,
                items: workingItemsSnapshot,
                earliestChangedIndex: mutationSummary.earliestChangedIndex,
                terminalState: input.syncState.runState,
                nextSequenceIndex: input.syncState.nextSequenceIndex,
                policy: importPolicy,
                protection: projectionProtection
            ) {
                importedTranscript = incrementalUpdate.transcript
                if incrementalUpdate.preservedAllPrecedingTurns,
                   importedTranscript.turns.count == existingTranscript.turns.count,
                   existingTranscript.turns.count > 1
                {
                    trustedEqualPrefixTurnCount = existingTranscript.turns.count - 1
                }
                if workingItemsSnapshot.indices.contains(mutationSummary.earliestChangedIndex) {
                    trustedIncrementalFinalTurnStartSequenceIndex =
                        workingItemsSnapshot[mutationSummary.earliestChangedIndex].sequenceIndex
                }
                #if DEBUG
                    debugIncrementalPath = usesDurableFrontier ? "incremental-success:frontier" : "incremental-success:no-frontier"
                #endif
                #if DEBUG || EDIT_FLOW_PERF
                    incrementalImportOutcome = "success"
                    performanceSnapshot.incrementalImportSuccessCount += 1
                    if usesDurableFrontier {
                        performanceSnapshot.frontierReuseSuccessCount += 1
                    }
                #endif
            } else {
                let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefixWithStatus(
                    existingTranscript: existingTranscript,
                    workingItems: workingItemsSnapshot,
                    terminalState: input.syncState.runState,
                    nextSequenceIndex: input.syncState.nextSequenceIndex,
                    policy: importPolicy,
                    protection: projectionProtection
                )
                importedTranscript = rebuilt.transcript
                if rebuilt.preservedFrozenPrefixTurnCount > 0 {
                    trustedEqualPrefixTurnCount = rebuilt.preservedFrozenPrefixTurnCount
                }
                #if DEBUG
                    debugIncrementalPath = usesDurableFrontier ? "incremental-fallback:frontier-rejected" : "incremental-fallback:no-frontier-rejected"
                #endif
                #if DEBUG || EDIT_FLOW_PERF
                    performanceSnapshot.incrementalImportFallbackCount += 1
                    if usesDurableFrontier {
                        performanceSnapshot.frontierReuseFallbackCount += 1
                    }
                #endif
            }
            #if DEBUG || EDIT_FLOW_PERF
                EditFlowPerf.end(
                    EditFlowPerf.Stage.Transcript.incrementalImport,
                    incrementalImportSignpost,
                    EditFlowPerf.Dimensions(
                        outcome: incrementalImportOutcome,
                        sourceItemCount: workingItemsSnapshot.count
                    )
                )
                let incrementalImportDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - incrementalImportStartedAt) * 1000)
                performanceSnapshot.lastIncrementalImportDurationMS = incrementalImportDurationMS
                performanceSnapshot.maxIncrementalImportDurationMS = max(
                    performanceSnapshot.maxIncrementalImportDurationMS ?? 0,
                    incrementalImportDurationMS
                )
            #else
                EditFlowPerf.end(EditFlowPerf.Stage.Transcript.incrementalImport, incrementalImportSignpost)
            #endif
        } else {
            #if DEBUG || EDIT_FLOW_PERF
                performanceSnapshot.lastIncrementalImportDurationMS = nil
            #endif
            let rebuilt = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefixWithStatus(
                existingTranscript: existingTranscript,
                workingItems: workingItemsSnapshot,
                terminalState: input.syncState.runState,
                nextSequenceIndex: input.syncState.nextSequenceIndex,
                policy: importPolicy,
                protection: projectionProtection
            )
            importedTranscript = rebuilt.transcript
            if reason != .coldLoad, rebuilt.preservedFrozenPrefixTurnCount > 0 {
                trustedEqualPrefixTurnCount = rebuilt.preservedFrozenPrefixTurnCount
            }
        }
        #if DEBUG
            if let debugPendingMutationSummary,
               let debugIncrementalPath,
               let debugRefreshInputSignature
            {
                AgentTranscriptDebugInstrumentation.emitRefreshAttempt(
                    tabID: input.tabID,
                    reason: reason.rawValue,
                    sourceItemsRevision: input.syncState.sourceItemsRevision,
                    itemCount: workingItemsSnapshot.count,
                    nextSequenceIndex: input.syncState.nextSequenceIndex,
                    runState: input.syncState.runState.rawValue,
                    selectedAgent: input.syncState.selectedAgent.rawValue,
                    projectionProtection: String(describing: projectionProtection),
                    pendingMutationSummary: debugPendingMutationSummary,
                    incrementalPath: debugIncrementalPath,
                    inputSignature: debugRefreshInputSignature
                )
            }
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.importTranscript,
            importSignpost,
            EditFlowPerf.Dimensions(status: reason.rawValue, sourceItemCount: workingItemsSnapshot.count)
        )
        #if DEBUG || EDIT_FLOW_PERF
            let importDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - importStartedAt) * 1000)
            performanceSnapshot.lastImportDurationMS = importDurationMS
            performanceSnapshot.maxImportDurationMS = max(
                performanceSnapshot.maxImportDurationMS ?? 0,
                importDurationMS
            )
        #endif
        #if DEBUG || EDIT_FLOW_PERF
            let previousPerformanceSnapshotForBuild = performanceSnapshot
        #else
            let previousPerformanceSnapshotForBuild = AgentTranscriptPerformanceSnapshot.empty
        #endif
        let builtPresentation = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: importedTranscript,
            sourceItems: workingItemsSnapshot,
            precomputedEphemeralPayloadByItemID: input.payloadByItemID,
            precomputedEphemeralPayloadRevisionByItemID: input.payloadRevisionByItemID,
            selectedAgent: input.syncState.selectedAgent,
            previousPerformanceSnapshot: previousPerformanceSnapshotForBuild,
            trackedLocalInputIDs: input.trackedLocalInputIDs,
            previousSanitizedTranscript: existingTranscript,
            previousBaseProjection: input.baseProjection,
            previousWorkingProjection: input.workingProjection,
            previousArchivedSnapshot: input.archivedSnapshot,
            previousAnalyticsSnapshot: input.analyticsSnapshot,
            previousTurnProjectionCaches: input.turnProjectionCaches,
            previousProjectionProtection: input.previousProjectionProtection,
            projectionProtection: projectionProtection,
            isCompressedHistoryRevealed: input.isCompressedHistoryRevealed,
            isColdLoad: reason == .coldLoad,
            trustedIncrementalFinalTurnStartSequenceIndex: trustedIncrementalFinalTurnStartSequenceIndex,
            trustedEqualPrefixTurnCount: trustedEqualPrefixTurnCount,
            quietDisplayCandidate: input.quietDisplayCandidate
        )
        let fullDetailTurnEnvelopeChanged: Bool = {
            if let trustedEqualPrefixTurnCount,
               trustedEqualPrefixTurnCount == existingTranscript.turns.count - 1,
               existingTranscript.turns.count == builtPresentation.transcript.turns.count,
               let oldLast = existingTranscript.turns.last,
               let newLast = builtPresentation.transcript.turns.last,
               oldLast.id == newLast.id,
               oldLast.retentionTier == newLast.retentionTier
            {
                return false
            }
            return AgentTranscriptIO.fullDetailTurnEnvelopeChanged(
                from: existingTranscript,
                to: builtPresentation.transcript
            )
        }()
        let previouslyCompactedTurnIDs = Set(
            existingTranscript.turns.lazy.filter { $0.retentionTier != .full }.map(\.id)
        )
        return RebuildOutput(
            presentation: builtPresentation,
            fullDetailTurnEnvelopeChanged: fullDetailTurnEnvelopeChanged,
            containsExcludedLegacyItems: AgentTranscriptIO.containsExcludedLegacyItems(
                workingItemsSnapshot,
                policy: importPolicy
            ),
            movesTurnsOutOfFullDetail: builtPresentation.transcript.turns.contains {
                $0.retentionTier != .full && !previouslyCompactedTurnIDs.contains($0.id)
            }
        )
    }

    /// Whether a background result still belongs on the session. `newerOutput` holds what changed
    /// since the copy; added or updated output is fine, because the next rebuild covers it.
    /// A retry also accepts messages and inserted or removed rows, which a running agent can cause
    /// faster than a long chat is built. The next rebuild is then a full one.
    /// Scrolling may have moved projection protection to another turn; the caller then rebuilds once more.
    static func canApplyRebuild(
        from input: RebuildInput,
        newerOutput: AgentPendingSourceItemsMutationSummary?,
        isRetry: Bool,
        to session: AgentTabSession
    ) -> Bool {
        let copied = input.syncState
        let rowChangesAllowResult = newerOutput.map {
            $0.allowsIncrementalFinalTurnRebuild || (isRetry && !$0.containsReplaceAll)
        } ?? (session.sourceItemsRevision == copied.sourceItemsRevision)
        guard rowChangesAllowResult,
              session.remoteTranscriptMutationRevision == input.transcriptMutationRevision,
              session.currentRestorationBindingToken == input.binding,
              session.selectedAgent == copied.selectedAgent,
              session.runState == copied.runState,
              session.hasPendingQuestionUI == copied.hidePendingQuestionToolCall,
              session.isCompressedHistoryRevealed == input.isCompressedHistoryRevealed,
              session.quietDisplayCandidate == input.quietDisplayCandidate
        else { return false }
        guard let newerOutput else { return true }
        // Turn caches do not record quiet certificates, so an old result could keep hiding a row
        // that has since lost its certificate.
        let firstChanged = newerOutput.earliestChangedIndex
        let certificates = Dictionary(
            session.items.dropFirst(firstChanged).compactMap { item in item.quietCheckInWakeID.map { (item.id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return input.items.dropFirst(firstChanged).allSatisfy { $0.quietCheckInWakeID == certificates[$0.id] }
    }

    /// The session's rows once the turns that left full detail are trimmed, for a result that is older
    /// than its newest rows. The turns after the last trimmed one keep their rows as they are now; the
    /// turns before them take their rebuilt rows. Nil if one of those earlier rows has changed since the copy.
    static func itemsWithoutMovedTurns(
        _ output: RebuildOutput,
        from input: RebuildInput,
        in session: AgentTabSession
    ) -> [AgentChatItem]? {
        var earlier = output.presentation.transcript
        let kept = earlier.turns.reversed().prefix { $0.retentionTier == .full }
        guard let firstKept = kept.last,
              let start = firstKept.request?.sequenceIndex ?? firstKept.allActivities.first?.sequenceIndex,
              input.items.lazy.filter({ $0.sequenceIndex < start })
              .elementsEqual(session.items.lazy.filter { $0.sequenceIndex < start })
        else { return nil }
        earlier.turns.removeLast(kept.count)
        return AgentTranscriptIO.workingSourceItems(from: earlier, preservingLiveInputFrom: input.items)
            + session.items.filter { $0.sequenceIndex >= start }
    }

    static func applyRebuild(
        _ output: RebuildOutput,
        from input: RebuildInput,
        newerOutput: AgentPendingSourceItemsMutationSummary?,
        trimmedItems: [AgentChatItem]?,
        to session: AgentTabSession
    ) {
        let workingItemsSnapshot = input.items
        let pendingMutationSummary = input.mutationSummary
        let builtPresentation = output.presentation
        let fullDetailTurnEnvelopeChanged = output.fullDetailTurnEnvelopeChanged
        let containsExcludedLegacyItems = output.containsExcludedLegacyItems
        var remainingChanges = newerOutput
        if builtPresentation.sanitizedActivityCount > 0 {
            // Newer output postpones trimming these tool results, so the next rebuild visits them again.
            let visited: ClosedRange<Int> = if let covered = pendingMutationSummary, covered.allowsIncrementalFinalTurnRebuild {
                covered.earliestChangedIndex ... covered.latestChangedIndex
            } else {
                0 ... max(0, workingItemsSnapshot.count - 1)
            }
            remainingChanges?.merge(.metadataRange(visited))
        }
        session.pendingSourceItemsMutationSummary = remainingChanges
        session.pendingDerivedTranscriptRefreshReason = remainingChanges == nil ? nil : .liveMutation
        #if DEBUG || EDIT_FLOW_PERF
            let livePerformanceSnapshot = session.transcriptPerformanceSnapshot
        #endif
        let localInputs = (index: session.localInputIndex, isPending: session.localInputCanonicalCommitPending)
        applyBuiltTranscriptPresentation(
            builtPresentation,
            reconcilesQuietSourceRetirement: pendingMutationSummary?.containsStructuralMutation != false
                || fullDetailTurnEnvelopeChanged || builtPresentation.sanitizedActivityCount > 0,
            isLiveRefresh: input.reason == .liveMutation,
            syncState: input.syncState,
            to: session
        )
        if newerOutput?.allowsIncrementalFinalTurnRebuild == false {
            // This result does not know the newest messages, so it must not mark them as deleted.
            session.localInputIndex = localInputs.index
            session.localInputCanonicalCommitPending = localInputs.isPending
        }
        if let trimmedItems {
            let removedCount = session.items.count - trimmedItems.count
            session.setItemsSilentlyForRetentionCompaction(trimmedItems)
            // Trimming clears the pending changes, but the next rebuild still needs them.
            remainingChanges?.shiftTowardsStart(by: removedCount)
            session.pendingSourceItemsMutationSummary = remainingChanges
            session.pendingDerivedTranscriptRefreshReason = .liveMutation
        }
        let hasCompactedTranscriptPrefix = builtPresentation.transcript.compactionFrontier != nil
            || builtPresentation.transcript.turns.contains { $0.retentionTier != .full }
        let canReconcileForStandardRetention = (!session.runState.isActive || hasCompactedTranscriptPrefix)
            && (session.runState != .completed || hasCompactedTranscriptPrefix)
        // Old items are trimmed only when nothing changed since the copy.
        let sourceItemsUnchanged = session.sourceItemsRevision == input.syncState.sourceItemsRevision
        let shouldReconcileWorkingItems: Bool = {
            guard sourceItemsUnchanged,
                  canReconcileForStandardRetention
            else {
                return false
            }
            return containsExcludedLegacyItems
                || fullDetailTurnEnvelopeChanged
                || builtPresentation.sanitizedActivityCount > 0
        }()
        let mayCompactActiveSummaryOnlyToolResults = !shouldReconcileWorkingItems
            && sourceItemsUnchanged
            && session.runState.isActive
            && !hasCompactedTranscriptPrefix
            && builtPresentation.sanitizedActivityCount > 0
        let didApplyIncrementalSummaryOnlyCompaction: Bool = {
            guard sourceItemsUnchanged,
                  builtPresentation.sanitizedActivityCount > 0,
                  !containsExcludedLegacyItems,
                  !fullDetailTurnEnvelopeChanged,
                  let mutationSummary = pendingMutationSummary,
                  mutationSummary.earliestChangedIndex == mutationSummary.latestChangedIndex,
                  workingItemsSnapshot.indices.contains(mutationSummary.earliestChangedIndex)
            else {
                return false
            }
            let changedIndex = mutationSummary.earliestChangedIndex
            let sourceItem = workingItemsSnapshot[changedIndex]
            guard let compactedItem = Self.transcriptItem(
                in: builtPresentation.transcript,
                matching: sourceItem
            ),
                let retainedRawPayload = session.ephemeralToolResultPayloadByItemID[sourceItem.id],
                Self.canApplyActiveSummaryOnlyToolResultCompaction(
                    from: sourceItem,
                    to: compactedItem,
                    retainedPayload: retainedRawPayload
                ),
                session.replaceItemSilentlyForRetentionCompaction(
                    at: changedIndex,
                    with: compactedItem,
                    retainedRawPayload: retainedRawPayload
                )
            else {
                return false
            }
            markDerivedTranscriptSynchronized(
                for: session,
                projectionProtection: builtPresentation.projectionProtection
            )
            return true
        }()
        if !didApplyIncrementalSummaryOnlyCompaction,
           shouldReconcileWorkingItems || mayCompactActiveSummaryOnlyToolResults
        {
            let trimmedWorkingItems = AgentTranscriptIO.workingSourceItems(
                from: builtPresentation.transcript, preservingLiveInputFrom: workingItemsSnapshot
            )
            let canApplyWorkingItems = shouldReconcileWorkingItems
                || Self.canApplyActiveSummaryOnlyToolResultCompaction(
                    from: workingItemsSnapshot,
                    to: trimmedWorkingItems,
                    retainedPayloadByItemID: session.ephemeralToolResultPayloadByItemID
                )
            if canApplyWorkingItems, trimmedWorkingItems != session.items {
                session.setItemsSilentlyForRetentionCompaction(trimmedWorkingItems)
                markDerivedTranscriptSynchronized(
                    for: session,
                    projectionProtection: builtPresentation.projectionProtection
                )
            }
        }
        #if DEBUG || EDIT_FLOW_PERF
            var finalPerformanceSnapshot = session.transcriptPerformanceSnapshot
            // These counters also advance while a background rebuild runs.
            finalPerformanceSnapshot.projectionPublishCount = livePerformanceSnapshot.projectionPublishCount
            finalPerformanceSnapshot.refreshRequestCount = livePerformanceSnapshot.refreshRequestCount
            finalPerformanceSnapshot.refreshCoalescedCount = livePerformanceSnapshot.refreshCoalescedCount
            finalPerformanceSnapshot.refreshImmediateCount = livePerformanceSnapshot.refreshImmediateCount
            let refreshDurationMS = max(0, (CFAbsoluteTimeGetCurrent() - input.startedAt) * 1000)
            finalPerformanceSnapshot.lastRefreshTotalDurationMS = refreshDurationMS
            finalPerformanceSnapshot.maxRefreshTotalDurationMS = max(
                finalPerformanceSnapshot.maxRefreshTotalDurationMS ?? 0,
                refreshDurationMS
            )
            finalPerformanceSnapshot.lastSourceItemCount = session.items.count
            session.transcriptPerformanceSnapshot = finalPerformanceSnapshot
        #endif
        EditFlowPerf.end(
            EditFlowPerf.Stage.Transcript.refreshTotal,
            input.signpost,
            EditFlowPerf.Dimensions(
                status: input.reason.rawValue,
                lineCount: session.transcriptCanonicalVisibleRowCount,
                sourceItemCount: session.items.count
            )
        )
    }

    private nonisolated static func canApplyActiveSummaryOnlyToolResultCompaction(
        from sourceItems: [AgentChatItem],
        to compactedItems: [AgentChatItem],
        retainedPayloadByItemID: [UUID: String]
    ) -> Bool {
        guard sourceItems.count == compactedItems.count else { return false }
        var foundSummaryOnlyToolResultCompaction = false
        for (sourceItem, compactedItem) in zip(sourceItems, compactedItems) {
            guard sourceItem != compactedItem else { continue }
            let retainedPayload = retainedPayloadByItemID[sourceItem.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard canApplyActiveSummaryOnlyToolResultCompaction(
                from: sourceItem,
                to: compactedItem,
                retainedPayload: retainedPayload
            ) else { return false }
            foundSummaryOnlyToolResultCompaction = true
        }
        return foundSummaryOnlyToolResultCompaction
    }

    private nonisolated static func canApplyActiveSummaryOnlyToolResultCompaction(
        from sourceItem: AgentChatItem,
        to compactedItem: AgentChatItem,
        retainedPayload: String
    ) -> Bool {
        guard sourceItem.id == compactedItem.id,
              sourceItem.timestamp == compactedItem.timestamp,
              sourceItem.kind == compactedItem.kind,
              sourceItem.attachments == compactedItem.attachments,
              sourceItem.taggedFileAttachments == compactedItem.taggedFileAttachments,
              sourceItem.toolName == compactedItem.toolName,
              sourceItem.toolInvocationID == compactedItem.toolInvocationID,
              sourceItem.toolArgsJSON == compactedItem.toolArgsJSON,
              sourceItem.reasoning == compactedItem.reasoning,
              sourceItem.sequenceIndex == compactedItem.sequenceIndex,
              sourceItem.isStreaming == compactedItem.isStreaming,
              sourceItem.workflow == compactedItem.workflow,
              sourceItem.codexGoalMode == compactedItem.codexGoalMode,
              sourceItem.isLocalControlPlaneEcho == compactedItem.isLocalControlPlaneEcho,
              sourceItem.kind == .toolResult,
              !sourceItem.isStreaming
        else {
            return false
        }
        let sourceResultJSON = sourceItem.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let compactedResultJSON = compactedItem.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sourceResultJSON.isEmpty,
              sourceResultJSON != compactedResultJSON,
              retainedPayload.trimmingCharacters(in: .whitespacesAndNewlines) == sourceResultJSON,
              AgentTranscriptToolNormalizer.isSummaryOnly(raw: compactedResultJSON)
        else {
            return false
        }
        var expectedCompactedItem = sourceItem
        expectedCompactedItem.text = compactedItem.text
        expectedCompactedItem.toolResultJSON = compactedItem.toolResultJSON
        expectedCompactedItem.toolIsError = compactedItem.toolIsError
        return expectedCompactedItem == compactedItem
    }

    private nonisolated static func transcriptItem(
        in transcript: AgentTranscript,
        matching sourceItem: AgentChatItem
    ) -> AgentChatItem? {
        guard let finalTurn = transcript.turns.last else { return nil }
        for span in finalTurn.responseSpans.reversed() {
            guard let firstSequenceIndex = span.activities.first?.sequenceIndex,
                  let lastSequenceIndex = span.activities.last?.sequenceIndex,
                  sourceItem.sequenceIndex >= firstSequenceIndex,
                  sourceItem.sequenceIndex <= lastSequenceIndex
            else {
                continue
            }
            var lowerBound = span.activities.startIndex
            var upperBound = span.activities.endIndex
            while lowerBound < upperBound {
                let midpoint = lowerBound + (upperBound - lowerBound) / 2
                if span.activities[midpoint].sequenceIndex < sourceItem.sequenceIndex {
                    lowerBound = midpoint + 1
                } else {
                    upperBound = midpoint
                }
            }
            guard lowerBound < span.activities.endIndex,
                  span.activities[lowerBound].sequenceIndex == sourceItem.sequenceIndex,
                  span.activities[lowerBound].id == sourceItem.id
            else {
                continue
            }
            return span.activities[lowerBound].toItem()
        }
        return nil
    }

    package nonisolated static func transcriptProjectionProtection(
        for transcript: AgentTranscript,
        viewportState: AgentTranscriptViewportState
    ) -> AgentTranscriptProjectionProtection {
        guard !transcript.turns.isEmpty else { return .none }
        return AgentTranscriptProjectionBuilder.projectionProtection(
            for: transcript,
            viewportState: viewportState
        )
    }

    package static func transcriptProjectionProtection(
        for session: AgentTabSession,
        transcript: AgentTranscript? = nil
    ) -> AgentTranscriptProjectionProtection {
        transcriptProjectionProtection(
            for: transcript ?? session.transcript,
            viewportState: session.transcriptViewportState
        )
    }

    private nonisolated static func persistableSnapshot(
        from transcript: AgentTranscript,
        previousSanitizedTranscript: AgentTranscript?,
        workingItems: [AgentChatItem]
    ) -> AgentPersistableTranscriptSnapshot {
        let sanitizeReusableTurnCount = AgentSessionTranscriptBuilder.commonEqualTurnPrefixCount(
            in: transcript,
            previousTranscript: previousSanitizedTranscript
        )
        let sanitizeMetrics = AgentToolResultPersistencePolicy.sanitizeTranscriptWithMetrics(
            transcript,
            previousSanitizedTranscript: previousSanitizedTranscript,
            reusablePrefixTurnCount: sanitizeReusableTurnCount > 0 ? sanitizeReusableTurnCount : nil,
            context: AgentToolResultProcessingContext(),
            purpose: .runtimePresentation
        )
        let sanitizedTranscript = AgentTranscriptProjectionBuilder.refreshCompletedFullTurnGroupedHistoryCaches(
            in: sanitizeMetrics.transcript
        )
        let projectionCounts = AgentTranscriptProjectionBuilder.projectionCounts(for: sanitizedTranscript)
        return AgentPersistableTranscriptSnapshot(
            transcript: sanitizedTranscript,
            projectionCounts: projectionCounts,
            canonicalVisibleRowCount: projectionCounts.canonicalVisibleRowCount,
            lastUserMessageAt: AgentTranscriptIO.lastUserInteractionDate(in: sanitizedTranscript)
                ?? AgentTranscriptIO.lastUserInteractionDate(in: workingItems)
        )
    }

    package static func persistableTranscriptSnapshot(
        for session: AgentTabSession,
        workingItems: [AgentChatItem],
        existingTranscript: AgentTranscript,
        importPolicy: AgentTranscriptImportPolicy,
        projectionProtection: AgentTranscriptProjectionProtection
    ) -> AgentPersistableTranscriptSnapshot {
        let transcriptSnapshot = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: existingTranscript,
            workingItems: workingItems,
            terminalState: session.runState,
            nextSequenceIndex: session.nextSequenceIndex,
            policy: importPolicy,
            protection: projectionProtection
        )
        return Self.persistableSnapshot(
            from: transcriptSnapshot,
            previousSanitizedTranscript: existingTranscript,
            workingItems: workingItems
        )
    }

    package static func canReuseDerivedTranscriptForSave(
        for session: AgentTabSession,
        projectionProtection: AgentTranscriptProjectionProtection
    ) -> Bool {
        session.derivedTranscriptSyncState == AgentSessionTranscriptRuntime.syncState(
            for: session,
            projectionProtection: projectionProtection
        )
    }

    static func isDerivedTranscriptCurrent(for session: AgentTabSession) -> Bool {
        canReuseDerivedTranscriptForSave(for: session, projectionProtection: transcriptProjectionProtection(for: session))
    }

    private static func appliedTranscriptSnapshot(for session: AgentTabSession) -> AgentPersistableTranscriptSnapshot {
        AgentPersistableTranscriptSnapshot(
            transcript: session.transcript,
            projectionCounts: session.transcriptProjectionCounts,
            canonicalVisibleRowCount: session.transcriptCanonicalVisibleRowCount,
            lastUserMessageAt: AgentTranscriptIO.lastUserInteractionDate(in: session.transcript)
                ?? AgentTranscriptIO.lastUserInteractionDate(in: session.items)
        )
    }

    package static func builtTranscriptPresentationSnapshot(for session: AgentTabSession) -> AgentBuiltTranscriptPresentation {
        AgentBuiltTranscriptPresentation(
            transcript: session.transcript,
            baseProjection: session.baseTranscriptProjection,
            fullProjection: session.fullTranscriptProjection,
            workingProjection: session.workingTranscriptProjection,
            projection: session.transcriptProjection,
            turnProjectionCaches: session.turnProjectionCaches,
            archivedSnapshot: session.archivedTranscriptSnapshot,
            reusesPreviousArchive: false,
            projectionProtection: session.transcriptProjectionProtection,
            canonicalVisibleRowCount: session.transcriptCanonicalVisibleRowCount,
            projectionCounts: session.transcriptProjectionCounts,
            analyticsSnapshot: session.transcriptAnalyticsSnapshot,
            sanitizedActivityCount: 0,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            rawToolResultPayloadRenderRevisionByItemID: session.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    package static func applyBuiltTranscriptPresentation(
        _ presentation: AgentBuiltTranscriptPresentation,
        sourceItems: [AgentChatItem]? = nil,
        reconcilesQuietSourceRetirement: Bool = true,
        isLiveRefresh: Bool = false,
        syncState: AgentDerivedTranscriptSyncState? = nil,
        to session: AgentTabSession
    ) {
        guard AgentSessionTranscriptRuntime.apply(
            presentation, sourceItems: sourceItems,
            reconcilesQuietSourceRetirement: reconcilesQuietSourceRetirement,
            isLiveRefresh: isLiveRefresh,
            preparedHydrationSyncState: syncState, to: session
        ) else {
            logCodexDebug(
                "[AgentModeVM][Transcript] skip applying stale built presentation tab=\(session.tabID) sourceItems=\(sourceItems?.count ?? 0) liveItems=\(session.items.count)"
            )
            return
        }
        logCodexDebug(
            "[AgentModeVM][TranscriptOrder] applyStructured tab=\(session.tabID) turns=\(presentation.transcript.turns.count) workingRowTail=\(transcriptRowDebugWindow(presentation.workingProjection.workingRows)) workingBlockTail=\(transcriptBlockDebugWindow(presentation.workingProjection.workingBlocks))"
        )
    }

    @discardableResult
    package static func applyTranscriptPresentation(
        _ transcript: AgentTranscript,
        sourceItems: [AgentChatItem]? = nil,
        to session: AgentTabSession,
        isColdLoad: Bool = false
    ) -> AgentBuiltTranscriptPresentation {
        let canonicalSourceItems = sourceItems ?? session.items
        let projectionProtection = transcriptProjectionProtection(
            for: session,
            transcript: transcript
        )
        let builtPresentation = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: transcript,
            sourceItems: canonicalSourceItems,
            precomputedEphemeralPayloadByItemID: canonicalSourceItems == session.items ? session.ephemeralToolResultPayloadByItemID : nil,
            precomputedEphemeralPayloadRevisionByItemID: canonicalSourceItems == session.items ? session.ephemeralToolResultPayloadRevisionByItemID : nil,
            selectedAgent: session.selectedAgent,
            previousPerformanceSnapshot: session.transcriptPerformanceSnapshot,
            trackedLocalInputIDs: Set(session.localInputIndex.records.map(\.itemID)),
            previousSanitizedTranscript: session.transcript,
            previousBaseProjection: session.baseTranscriptProjection,
            previousTurnProjectionCaches: session.turnProjectionCaches,
            previousProjectionProtection: session.transcriptProjectionProtection,
            projectionProtection: projectionProtection,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            isColdLoad: isColdLoad,
            quietDisplayCandidate: session.quietDisplayCandidate
        )
        applyBuiltTranscriptPresentation(
            builtPresentation,
            sourceItems: canonicalSourceItems,
            to: session
        )
        return builtPresentation
    }

    private static func transcriptRowDebugSummary(_ item: AgentChatItem) -> String {
        let label = item.toolName ?? item.kind.rawValue
        return "\(item.sequenceIndex):\(item.kind.rawValue):\(label):stream=\(item.isStreaming)"
    }

    package static func transcriptRowDebugWindow(_ items: [AgentChatItem], limit: Int = 8) -> String {
        guard !items.isEmpty else { return "[]" }
        let rows = Array(items.suffix(limit)).map(transcriptRowDebugSummary)
        return "[\(rows.joined(separator: ", "))]"
    }

    private static func transcriptBlockDebugSummary(_ block: AgentTranscriptRenderBlock) -> String {
        let rowSummary = block.rows.map { "\($0.sequenceIndex):\($0.kind.rawValue)" }.joined(separator: ",")
        return "\(block.kind.rawValue){\(rowSummary)}"
    }

    package static func transcriptBlockDebugWindow(_ blocks: [AgentTranscriptRenderBlock], limit: Int = 8) -> String {
        guard !blocks.isEmpty else { return "[]" }
        let tail = Array(blocks.suffix(limit)).map(transcriptBlockDebugSummary)
        return "[\(tail.joined(separator: " | "))]"
    }
}
