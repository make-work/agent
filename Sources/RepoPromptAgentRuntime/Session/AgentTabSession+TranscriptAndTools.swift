import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

@AgentSessionActor
package extension AgentTabSession {
    typealias ToolCorrelationScanResult = AgentToolCorrelationScanResult
    typealias ToolCorrelationBoundary = AgentToolCorrelationBoundary
    typealias ToolCorrelationIndexes = AgentToolCorrelationIndexes

    static func normalizedToolCorrelationName(_ toolName: String?) -> String {
        AgentToolCorrelationIndexes.normalizedToolName(toolName)
    }

    static func canonicalToolInvocationSignature(toolName: String?, argsJSON: String?) -> String {
        AgentToolCorrelationIndexes.canonicalInvocationSignature(toolName: toolName, argsJSON: argsJSON)
    }

    func indexedToolItemIndices(invocationID: UUID) -> [Int] {
        toolCorrelationIndexes.indexedItemIndices(invocationID: invocationID, in: items)
    }

    func indexedToolItemIndices(signature: String, pendingCallsOnly: Bool = false) -> [Int] {
        toolCorrelationIndexes.indexedItemIndices(signature: signature, pendingCallsOnly: pendingCallsOnly, in: items)
    }

    func indexedNilInvocationToolItemIndices(normalizedToolName: String) -> [Int] {
        toolCorrelationIndexes.indexedNilInvocationItemIndices(normalizedToolName: normalizedToolName, in: items)
    }

    func activeTurnToolItemIndices(
        where predicate: (AgentChatItem) -> Bool
    ) -> ToolCorrelationScanResult {
        toolCorrelationIndexes.activeTurnToolItemIndices(in: items, where: predicate)
    }

    private func syncNextSequenceIndexFromItems() {
        let maxSequenceIndex = items.map(\.sequenceIndex).max() ?? -1
        nextSequenceIndex = max(nextSequenceIndex, maxSequenceIndex + 1)
    }

    private enum SourceItemsDispatch {
        case silent
        case notify(AgentSourceItemsMutation)
    }

    typealias SourceItemPayloadUpdate = AgentSourceItemPayloadUpdate

    /// How a committed source-items change treats the retained local-input index's identity.
    private enum LocalInputIdentityDisposition {
        /// A genuine structural replacement: rotate the epoch; the canonical reseed owns all
        /// reconciliation and observers re-baseline rather than re-disclose history.
        case invalidate
        /// Working-suffix pruning is not canonical deletion: tracked identities survive and only
        /// their positions reconcile.
        case positionsOnly
        /// A bounded working-list batch, diffed against the current `items` (the pre-commit
        /// array): tracked items the batch removed mark their record deleted and retire any
        /// unsettled candidate, still-present tracked items reconcile content and position.
        /// Both reconciling dispositions invalidate instead when source-ID repair rekeys.
        case batchDiff
    }

    /// Ordinary edits cannot carry a certificate across changed content or identity.
    /// Only explicit hydration/route-activation/retention copies bypass this comparison.
    private func invalidatingQuietCertificate(in item: AgentChatItem, previous: AgentChatItem) -> AgentChatItem {
        guard item != previous else { return item }
        var changed = item
        changed.quietCheckInWakeID = nil
        if previous.quietCheckInWakeID != nil { invalidateQuietSourceCaches(for: previous.id) }
        return changed
    }

    private func invalidateQuietSourceCaches(for sourceID: UUID) {
        let revision = quietLedger.displayMaskRevision
        quietLedger.retireSourceIDs([sourceID])
        quietDisplayMaskDidChange(since: revision)
        uiState.quietTranscriptDisplayCacheStorage = nil
        uiState.quietTranscriptArchiveDisplayCacheStorage = nil
        // The normal turn cache token intentionally omits source payloads. A changed
        // formerly hidden row can leave conclusion/date/count unchanged, so evict its
        // exact turn through the existing source-anchor index as well.
        if let anchor = fullTranscriptProjection.rowAnchorIndex[sourceID] ?? baseTranscriptProjection.rowAnchorIndex[sourceID] {
            let turnID: UUID = switch anchor {
            case let .request(id), let .activity(id, _, _), let .conclusion(id, _), let .summary(id), let .groupedHistory(id, _): id
            }
            turnProjectionCaches.removeValue(forKey: turnID)
        }
    }

    func reconcilingQuietCertificates(in newItems: [AgentChatItem], previousItems: [AgentChatItem]) -> [AgentChatItem] {
        var previousByID = Dictionary(previousItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let reconciled = newItems.map { item in
            guard let previous = previousByID.removeValue(forKey: item.id) else {
                var unstamped = item
                unstamped.quietCheckInWakeID = nil
                return unstamped
            }
            return invalidatingQuietCertificate(in: item, previous: previous)
        }
        // Rekey/replacement can keep the row count and all formatter inputs unchanged.
        // A removed certified identity still invalidates its old turn's prepared cache.
        for previous in previousByID.values where previous.quietCheckInWakeID != nil {
            invalidateQuietSourceCaches(for: previous.id)
        }
        return reconciled
    }

    private func commitSourceItems(
        _ newItems: [AgentChatItem],
        dispatch: SourceItemsDispatch,
        payloadUpdate: SourceItemPayloadUpdate = .rebuildFromSource,
        localInputIdentity: LocalInputIdentityDisposition = .invalidate,
        diagnosticContext: String,
        preservesQuietRange: Bool = false,
        preservesQuietCertificates: Bool = false
    ) {
        if !preservesQuietRange, let owner = activeRunOwnership { quietLedger.invalidateRange(owner: owner) }
        let previousIDs = liveItemIDs
        let candidateItems = preservesQuietCertificates ? newItems : reconcilingQuietCertificates(in: newItems, previousItems: items)
        let repair = repairedSourceItems(candidateItems, diagnosticContext: diagnosticContext)
        let repairedItems = repair.items
        let previousItemsByID: [UUID: AgentChatItem]? = if case .rebuildFromSource = payloadUpdate {
            nil
        } else {
            Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        switch localInputIdentity {
        case .invalidate:
            invalidateLocalInputStructure()
        case .positionsOnly:
            if repair.didRepair {
                // Rekeyed item IDs are a genuine identity change; positions cannot be trusted.
                invalidateLocalInputStructure()
            } else {
                reconcileLocalInputWorkingPositions(repairedItems)
            }
        case .batchDiff:
            if repair.didRepair {
                // Rekeyed item IDs are a genuine identity change, not an in-place batch edit.
                invalidateLocalInputStructure()
            } else {
                reconcileLocalInputBatchDiff(from: items, to: repairedItems)
            }
        }
        suppressSourceItemsChanged = true
        items = repairedItems
        suppressSourceItemsChanged = false
        rebuildSourceItemDerivedState(payloadUpdate: payloadUpdate)
        for removedID in previousIDs.subtracting(liveItemIDs) {
            commandFactsByItemID.removeValue(forKey: removedID)
            if payloadUpdate == .preserveSurvivingPayloads, let key = uiState.bashLiveExecutionKeyByTranscriptItemID[removedID] {
                uiState.bashLiveExecutionByKey[key]?.rowWasTrimmed = true
            }
        }
        if !preservesQuietRange || !previousIDs.isSubset(of: liveItemIDs) {
            reconcileQuietSourceIDs(previousLiveIDs: previousIDs)
        }
        if let previousItemsByID {
            // Unchanged summary rows cannot reconstruct their retained raw result. Re-inspect
            // only changed/new rows, after ID repair and live-ID pruning, before notifying.
            for item in items where previousItemsByID[item.id] != item {
                commandFactsByItemID.removeValue(forKey: item.id)
                if payloadUpdate == .preserveUnchangedRows { refreshEphemeralPayload(for: item) }
            }
        }
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        if case let .notify(mutation) = dispatch {
            onSourceItemsChanged?(self, mutation)
        }
    }

    private func repairedSourceItems(
        _ candidateItems: [AgentChatItem],
        diagnosticContext: String
    ) -> AgentSourceItemIDRepair.Result {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: candidateItems)
        assert(repair.didRepair == (repair.items != candidateItems))
        if repair.didRepair {
            if let owner = activeRunOwnership { quietLedger.invalidateRange(owner: owner) }
            AgentSourceItemIDRepair.logDiagnostics(
                repair.diagnostics,
                context: "tab_session tab_id=\(tabID.uuidString) \(diagnosticContext)"
            )
        }
        return repair
    }

    @discardableResult
    func repairStoredSourceItemsIfNeeded(diagnosticContext: String) -> Bool {
        let repair = repairedSourceItems(items, diagnosticContext: diagnosticContext)
        guard repair.didRepair else { return false }
        suppressSourceItemsChanged = true
        items = repair.items
        suppressSourceItemsChanged = false
        return true
    }

    @discardableResult
    private func commitRepairedSourceItemsIfNeeded(
        _ candidateItems: [AgentChatItem],
        diagnosticContext: String
    ) -> Bool {
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: candidateItems)
        guard repair.didRepair else { return false }
        if let owner = activeRunOwnership { quietLedger.invalidateRange(owner: owner) }
        AgentSourceItemIDRepair.logDiagnostics(
            repair.diagnostics,
            context: "tab_session tab_id=\(tabID.uuidString) \(diagnosticContext)"
        )
        commitSourceItems(
            repair.items,
            dispatch: .notify(.structural),
            payloadUpdate: .preserveUnchangedRows,
            diagnosticContext: "\(diagnosticContext).commit"
        )
        return true
    }

    /// Peer disclosure uses only live full-detail source, never the UI window or canonical preview.
    /// The staged suffix stays indexed: losing a candidate needs no edit or second invalidation.
    var latestPeerAssistantText: String? {
        let position: Int?
        if let candidate = quietDisplayCandidate {
            if let cached = stagedPeerAssistantPosition, cached.startKey == candidate.startKey {
                position = cached.position
            } else {
                let end = quietSourceSuffix(in: items, startKey: candidate.startKey).startIndex
                position = peerAssistantPositions.integerLessThan(end)
            }
        } else {
            position = peerAssistantPositions.last
        }
        guard let position else { return nil }
        return items[position].text
    }

    func refreshStagedPeerAssistantPosition() {
        guard let candidate = quietDisplayCandidate else {
            stagedPeerAssistantPosition = nil
            return
        }
        let end = quietSourceSuffix(in: items, startKey: candidate.startKey).startIndex
        stagedPeerAssistantPosition = (candidate.startKey, peerAssistantPositions.integerLessThan(end))
    }

    nonisolated static func isFinishedPeerAssistant(_ item: AgentChatItem) -> Bool {
        (item.kind == .assistant || item.kind == .assistantInline) && !item.isStreaming && !item.isQuietReply
            && item.text.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil
    }

    private func updatePeerAssistantPosition(_ item: AgentChatItem, at index: Int) {
        if Self.isFinishedPeerAssistant(item) { peerAssistantPositions.insert(index) }
        else { peerAssistantPositions.remove(index) }
        if let cached = stagedPeerAssistantPosition {
            if item.sequenceIndex < cached.startKey { refreshStagedPeerAssistantPosition() }
        } else if quietDisplayCandidate != nil {
            refreshStagedPeerAssistantPosition()
        }
    }

    /// Only structural source replacements and stamping carry quiet certificates. Group
    /// stamped positions by the turn's request (or leading requestless row) without storing bodies.
    private func rebuildMessagePositions() {
        indexedUserItemID = nil
        peerAssistantPositions.removeAll()
        stampedPeerAssistantPositions.removeAll()
        guard var turnID = items.first?.id else {
            refreshStagedPeerAssistantPosition()
            return
        }
        for (index, item) in items.enumerated() {
            if item.kind == .user {
                indexedUserItemID = item.id
                turnID = item.id
            }
            guard Self.isFinishedPeerAssistant(item) else { continue }
            peerAssistantPositions.insert(index)
            if item.quietCheckInWakeID != nil { stampedPeerAssistantPositions[turnID, default: []].insert(index) }
        }
        reconcileStampedPeerAssistantPositions()
        refreshStagedPeerAssistantPosition()
    }

    func reconcileStampedPeerAssistantPositions() {
        guard !stampedPeerAssistantPositions.isEmpty else { return }
        // The full-tier projection checks the completed local carrier without visiting activities.
        // A stamp alone (missing, revoked, or malformed carrier) must stay visible.
        var remaining = stampedPeerAssistantPositions
        for turn in transcript.turns.reversed() where turn.retentionTier == .full {
            guard let positions = remaining.removeValue(forKey: turn.id) else { continue }
            if AgentTranscriptIO.quietLocalProjectionTurn(turn).quietLocal != nil {
                peerAssistantPositions.subtract(positions)
            } else {
                peerAssistantPositions.formUnion(positions)
            }
            if remaining.isEmpty { break }
        }
        for positions in remaining.values {
            peerAssistantPositions.formUnion(positions)
        }
        refreshStagedPeerAssistantPosition()
    }

    func rebuildSourceItemDerivedState(payloadUpdate: SourceItemPayloadUpdate = .rebuildFromSource) {
        // Direct items.didSet rebuilds without advancing sourceItemsRevision.
        uiState.codexAssistantCache = nil
        repairStoredSourceItemsIfNeeded(diagnosticContext: "rebuildSourceItemDerivedState")
        syncNextSequenceIndexFromItems()
        rebuildMessagePositions()
        liveItemIDs = Set(items.map(\.id))
        switch payloadUpdate {
        case .rebuildFromSource:
            #if DEBUG
                test_fullRetentionPayloadMapScannedItemCount += items.count
            #endif
            replaceEphemeralToolResultPayloadMap(
                AgentSessionTranscriptBuilder.rebuildEphemeralToolResultPayloadMap(
                    from: items,
                    diagnosticContext: "tab_session tab_id=\(tabID.uuidString) rebuildSourceItemDerivedState"
                ),
                liveItemIDs: liveItemIDs
            )
        case .preserveSurvivingPayloads, .preserveUnchangedRows:
            replaceEphemeralToolResultPayloadMap(ephemeralToolResultPayloadByItemID, liveItemIDs: liveItemIDs)
        }
        // For the other updates, `commitSourceItems` drops the facts of only the rows that changed.
        rebuildToolCorrelationIndexes(keepsCommandFacts: payloadUpdate != .rebuildFromSource)
        assertSourceItemDerivedStateIsConsistent()
    }

    private func rebuildToolCorrelationIndexes(keepsCommandFacts: Bool = false) {
        if !keepsCommandFacts { commandFactsByItemID.removeAll() }
        toolCorrelationIndexes.rebuild(for: items, isRunActive: runState.isActive)
    }

    private func updateToolCorrelationIndexes(
        previousItem: AgentChatItem,
        updatedItem: AgentChatItem,
        at index: Int
    ) {
        commandFactsByItemID.removeValue(forKey: previousItem.id)
        commandFactsByItemID.removeValue(forKey: updatedItem.id)
        toolCorrelationIndexes.update(
            previousItem: previousItem,
            updatedItem: updatedItem,
            at: index,
            items: items,
            isRunActive: runState.isActive
        )
    }

    private func appendToolCorrelationIndexes(for item: AgentChatItem, at index: Int) {
        commandFactsByItemID.removeValue(forKey: item.id)
        toolCorrelationIndexes.append(item, at: index, isRunActive: runState.isActive)
    }

    private func reconcileIncrementalEphemeralPayload(
        previousItem: AgentChatItem?,
        updatedItem: AgentChatItem?
    ) {
        if let previousItem, previousItem.id != updatedItem?.id {
            liveItemIDs.remove(previousItem.id)
            if fullTranscriptProjection.rowAnchorIndex[previousItem.id] == nil {
                let maskRevision = quietLedger.displayMaskRevision
                quietLedger.retireSourceIDs([previousItem.id])
                quietDisplayMaskDidChange(since: maskRevision)
            }
            ephemeralToolResultPayloads.setPayload(nil, for: previousItem.id)
        }
        guard let updatedItem else { return }
        liveItemIDs.insert(updatedItem.id)
        ephemeralToolResultPayloads.refresh(for: updatedItem)
    }

    private func refreshEphemeralPayload(for item: AgentChatItem) {
        ephemeralToolResultPayloads.refresh(for: item)
    }

    func replaceEphemeralToolResultPayloadMap(_ payloadByItemID: [UUID: String], liveItemIDs: Set<UUID>) {
        ephemeralToolResultPayloads.replaceMap(payloadByItemID, liveItemIDs: liveItemIDs)
    }

    func finishIncrementalSourceItemsMutation(
        _ mutation: AgentSourceItemsMutation
    ) {
        switch mutation {
        case let .replace(index, _, _), let .mutate(index, _):
            if items.indices.contains(index) { localInputIndex.replace(items[index], at: index) }
        default: break
        }
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        onSourceItemsChanged?(self, mutation)
    }

    /// Commit a caller-certified exact membership batch. This is a proof *mutation* seam,
    /// not declaration qualification: the terminal owner supplies complete membership and the
    /// current ownership/observer cut.
    /// Validate everything before either row stamps or the matching local inputs change.
    /// The supplied baseline is provisional until the normal rebuild recomputes it from
    /// complete source. The committed source callback, not @Published's willSet event,
    /// pairs the complete row batch with the updated baseline and source revision.
    @discardableResult
    func stampQuietCheckInMembers(
        _ members: [(index: Int, id: UUID)], wakeID: UUID,
        turnID: UUID, baseline: AgentTranscriptQuietLocalTurn, expectedSourceRevision: Int,
        examinedRows: [AgentChatItem]? = nil,
        beforeSourceChange: (() -> Bool)? = nil
    ) -> Bool {
        guard sourceItemsRevision == expectedSourceRevision, !members.isEmpty,
              let turnIndex = transcript.turns.indices.last,
              transcript.turns[turnIndex].id == turnID,
              transcript.turns[turnIndex].retentionTier == .full,
              baseline.completedAt != nil else { return false }
        // Inspect only the current user-anchored source unit: an unprojected new request
        // must not acquire the previous turn's proof, even with a fresh source revision.
        let requestIndex = items.lastIndex { $0.kind == .user }
        guard requestIndex.map({ items[$0].id }) == transcript.turns[turnIndex].request?.id else { return false }
        guard examinedRows == nil || examinedRows?.count == members.count else { return false }
        var indices = Set<Int>()
        for (offset, member) in members.enumerated() {
            #if DEBUG
                test_quietMetadataVisitedItems += 1
            #endif
            guard items.indices.contains(member.index), member.index > (requestIndex ?? -1), indices.insert(member.index).inserted,
                  items[member.index].id == member.id, items[member.index].kind != .user,
                  items[member.index].sequenceIndex > (transcript.turns[turnIndex].request?.sequenceIndex ?? Int.min),
                  items[member.index].quietCheckInWakeID == nil,
                  examinedRows == nil || items[member.index] == examinedRows?[offset] else { return false }
        }
        /// Main-actor synchronous transaction: callbacks and save preparation see all or none.
        func applyStamps(to source: inout [AgentChatItem]) {
            for member in members {
                #if DEBUG
                    test_quietMetadataVisitedItems += 1
                #endif
                source[member.index].quietCheckInWakeID = wakeID
            }
        }
        guard beforeSourceChange?() != false else { return false }
        suppressSourceItemsChanged = true
        // One inout access publishes one complete array, not per-member @Published updates.
        applyStamps(to: &items)
        suppressSourceItemsChanged = false
        for index in indices {
            peerAssistantPositions.remove(index)
            if Self.isFinishedPeerAssistant(items[index]) {
                stampedPeerAssistantPositions[turnID, default: []].insert(index)
            }
        }
        refreshStagedPeerAssistantPosition()
        transcript.turns[turnIndex].quietLocal = AgentTranscriptQuietLocalTurn(
            summary: nil, conclusionActivityID: baseline.conclusionActivityID, completedAt: baseline.completedAt
        )
        uiState.quietTranscriptDisplayCacheStorage = nil
        uiState.quietTranscriptArchiveDisplayCacheStorage = nil
        turnProjectionCaches.removeValue(forKey: turnID)
        isDirty = true
        finishIncrementalSourceItemsMutation(.metadataRange(indices.min()! ... indices.max()!))
        return true
    }

    #if DEBUG
        /// W0 injects already-qualified exact membership; no production caller can certify a wake.
        @discardableResult
        func test_stampQuietMetadata(range: ClosedRange<Int>, expectedIDs: [UUID], wakeID: UUID) -> Bool {
            guard range.lowerBound >= 0, range.upperBound < items.count,
                  range.count == expectedIDs.count else { return false }
            guard let turn = transcript.turns.last, let baseline = turn.quietLocal else { return false }
            return stampQuietCheckInMembers(
                zip(range, expectedIDs).map { (index: $0.0, id: $0.1) }, wakeID: wakeID,
                turnID: turn.id, baseline: baseline, expectedSourceRevision: sourceItemsRevision
            )
        }

        func testAssertSourceItemDerivedStateIsConsistent() {
            assertSourceItemDerivedStateIsConsistent()
        }
    #endif

    private func assertSourceItemDerivedStateIsConsistent(
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if DEBUG
            assert(liveItemIDs == Set(items.map(\.id)), "live item ID index desynchronized", file: file, line: line)
            assert(items.count == liveItemIDs.count, "duplicate live item IDs detected", file: file, line: line)
            assert(
                ephemeralToolResultPayloadByItemID.keys.allSatisfy { liveItemIDs.contains($0) },
                "ephemeral payload map contains non-live item IDs",
                file: file,
                line: line
            )
            assert(
                toolCorrelationIndexes == AgentToolCorrelationIndexes.make(
                    for: items,
                    activeTurnBoundaryOverride: runState.isActive ? toolCorrelationIndexes.activeTurnBoundary : nil
                ),
                "tool correlation index desynchronized",
                file: file,
                line: line
            )
        #endif
    }

    @discardableResult
    func mutateItemsBatch(
        mutation: AgentSourceItemsMutation = .structural,
        touchActivity: Bool = true,
        preservesQuietRange: Bool = false,
        _ body: (inout [AgentChatItem]) -> Void
    ) -> Bool {
        let previousItems = items
        var updatedItems = previousItems
        body(&updatedItems)
        guard updatedItems != previousItems else { return false }
        commitSourceItems(
            updatedItems,
            dispatch: .notify(mutation),
            payloadUpdate: .preserveUnchangedRows,
            localInputIdentity: .batchDiff,
            diagnosticContext: "mutateItemsBatch",
            preservesQuietRange: preservesQuietRange
        )
        if touchActivity {
            lastActivityAt = Date()
        }
        isDirty = true
        return true
    }

    /// Only the streaming flag changes, never membership, order or text. Reporting just those
    /// rows lets the running turn update in place instead of importing every row again.
    @discardableResult
    func finishStreamingItems(
        preservesQuietRange: Bool = false,
        where matches: (AgentChatItem) -> Bool = { _ in true }
    ) -> Bool {
        let finished = items.indices.filter { items[$0].isStreaming && matches(items[$0]) }
        guard let first = finished.first, let last = finished.last else { return false }
        return mutateItemsBatch(
            mutation: .metadataRange(first ... last), touchActivity: false, preservesQuietRange: preservesQuietRange
        ) { items in
            for index in finished {
                items[index].isStreaming = false
            }
        }
    }

    typealias SilentItemReplacementReason = AgentSilentItemReplacementReason

    func setItemsSilently(_ items: [AgentChatItem], reason: SilentItemReplacementReason) {
        let payloadUpdate: SourceItemPayloadUpdate = switch reason {
        case .retentionCompaction:
            .preserveSurvivingPayloads
        case .pendingToolFinalizationRepair, .codexCommandStatusReconciliation:
            .preserveUnchangedRows
        case .persistedSessionHydration, .routeActivation, .clearedChat, .stressHarnessReset, .testOverride:
            .rebuildFromSource
        }
        setItemsSilently(items, reason: reason, payloadUpdate: payloadUpdate)
    }

    /// Reconcile compacted source items without re-inspecting payloads that the session already owns.
    /// Unlike hydration or ordinary replacement, surviving payloads and their revisions stay intact.
    /// Pruning uses repaired live IDs; a rekeyed duplicate never inherits another item's raw payload.
    func setItemsSilentlyForRetentionCompaction(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .retentionCompaction)
    }

    /// Repair pending rows without discarding payloads owned by unchanged completed cards.
    /// Changed results are re-inspected so a terminal fallback cannot retain stale running output.
    func setItemsSilentlyForPendingToolFinalizationRepair(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .pendingToolFinalizationRepair)
    }

    private func setItemsSilently(
        _ items: [AgentChatItem],
        reason: SilentItemReplacementReason,
        payloadUpdate: SourceItemPayloadUpdate
    ) {
        if reason == .persistedSessionHydration || reason == .routeActivation || reason == .clearedChat || reason == .stressHarnessReset {
            hostMarkerSequenceGeneration &+= 1
            discardMaterializedQuietSourceProof()
        }
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitSessionItemsReplacement(.init(
                    reason: reason.rawValue,
                    previousItemCount: self.items.count,
                    newItemCount: items.count,
                    isEqual: self.items == items,
                    previousSignature: AgentTranscriptDebugInstrumentation.itemIdentitySignature(self.items),
                    newSignature: AgentTranscriptDebugInstrumentation.itemIdentitySignature(items)
                ))
            }
        #endif
        // `pendingToolFinalizationRepair` and `codexCommandStatusReconciliation` commit a mutated
        // copy of the working list — in-place repairs that must not cost tracked inputs their
        // epoch. Hydration, activation, clears and test overrides stay structural.
        let localInputIdentity: LocalInputIdentityDisposition = switch reason {
        case .retentionCompaction:
            .positionsOnly
        case .pendingToolFinalizationRepair, .codexCommandStatusReconciliation:
            .batchDiff
        case .persistedSessionHydration, .routeActivation, .clearedChat, .stressHarnessReset, .testOverride:
            .invalidate
        }
        commitSourceItems(
            items,
            dispatch: .silent,
            payloadUpdate: payloadUpdate,
            localInputIdentity: localInputIdentity,
            diagnosticContext: "setItemsSilently reason=\(reason.rawValue)",
            preservesQuietRange: reason == .retentionCompaction && retentionPreservesQuietRange(in: items),
            preservesQuietCertificates: reason == .persistedSessionHydration || reason == .routeActivation || reason == .retentionCompaction
        )
        pendingSourceItemsMutationSummary = nil
        pendingDerivedTranscriptRefreshReason = nil
        derivedTranscriptRefreshGeneration &+= 1
        derivedTranscriptRefreshTask?.cancel()
        derivedTranscriptRefreshTask = nil
    }

    /// Retention may trim older rows, but the current attempt's rows must come through unchanged.
    private func retentionPreservesQuietRange(in replacement: [AgentChatItem]) -> Bool {
        guard let owner = activeRunOwnership, let start = quietLedger.candidateStartKey(owner: owner) else { return false }
        return quietSourceSuffix(in: items, startKey: start).elementsEqual(quietSourceSuffix(in: replacement, startKey: start))
    }

    @discardableResult
    func replaceItemSilentlyForRetentionCompaction(
        at index: Int,
        with compactedItem: AgentChatItem,
        retainedRawPayload: String
    ) -> Bool {
        guard items.indices.contains(index) else { return false }
        let previousItem = items[index]
        guard previousItem.id == compactedItem.id,
              previousItem != compactedItem,
              ephemeralToolResultPayloadByItemID[previousItem.id] == retainedRawPayload
        else {
            return false
        }

        if let owner = activeRunOwnership, let start = quietLedger.startKey(owner: owner),
           previousItem.sequenceIndex >= start || compactedItem.sequenceIndex >= start,
           previousItem.id != compactedItem.id || previousItem.sequenceIndex != compactedItem.sequenceIndex
           || (previousItem.kind != compactedItem.kind && !(previousItem.kind == .toolCall && compactedItem.kind == .toolResult))
        {
            quietLedger.invalidateRange(owner: owner)
        }
        suppressSourceItemsChanged = true
        items[index] = compactedItem
        suppressSourceItemsChanged = false
        if previousItem.kind != compactedItem.kind, previousItem.kind == .user || compactedItem.kind == .user {
            rebuildMessagePositions()
        }
        nextSequenceIndex = max(nextSequenceIndex, compactedItem.sequenceIndex + 1)
        updateToolCorrelationIndexes(
            previousItem: previousItem,
            updatedItem: compactedItem,
            at: index
        )
        sourceItemsRevision &+= 1
        derivedTranscriptSyncState = nil
        #if DEBUG
            test_incrementalRetentionCompactionCount += 1
        #endif
        assertSourceItemDerivedStateIsConsistent()
        return true
    }

    /// Compact any summary-only tool-result items in place and align
    /// `ephemeralToolResultPayloadByItemID` with the resulting live items.
    ///
    /// Used by captured-transcript apply paths so that when a stale captured
    /// presentation cannot be layered on top of newer live source items the
    /// live `toolResultJSON` is still reduced to its sanitized form (where
    /// policy requires it), the payload map only contains entries keyed by
    /// live item IDs, and stale payload entries for removed items are
    /// pruned. Mirrors the ephemeral-payload invariants that normal
    /// `AgentTabSession` mutation helpers preserve via `reconcileEphemeralPayloadMap`.
    func compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap() {
        if repairStoredSourceItemsIfNeeded(diagnosticContext: "compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap") {
            rebuildSourceItemDerivedState()
        }
        var alignedItems: [AgentChatItem] = []
        alignedItems.reserveCapacity(items.count)
        var alignedMap: [UUID: String] = [:]
        var itemsDidMutate = false
        for item in items {
            guard
                item.kind == .toolResult,
                let sanitized = AgentToolResultPersistencePolicy.sanitizedToolResult(for: item),
                sanitized.shouldRetainEphemeralRawPayload
            else {
                alignedItems.append(item)
                continue
            }
            let freshRetainedPayload: String? = {
                let raw = item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let persisted = sanitized.resultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !raw.isEmpty,
                      raw != persisted,
                      !AgentTranscriptToolNormalizer.isSummaryOnly(raw: raw)
                else {
                    return nil
                }
                return raw
            }()
            let existingRetainedPayload: String? = {
                let payload = ephemeralToolResultPayloadByItemID[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !payload.isEmpty else { return nil }
                return payload
            }()
            var compactedItem = item
            if compactedItem.toolResultJSON != sanitized.resultJSON {
                compactedItem.toolResultJSON = sanitized.resultJSON
                itemsDidMutate = true
            }
            if compactedItem.text != sanitized.text {
                compactedItem.text = sanitized.text
                itemsDidMutate = true
            }
            if compactedItem.toolIsError != sanitized.toolIsError {
                compactedItem.toolIsError = sanitized.toolIsError
                itemsDidMutate = true
            }
            alignedItems.append(compactedItem)
            if let retainedPayload = freshRetainedPayload ?? existingRetainedPayload {
                alignedMap[compactedItem.id] = retainedPayload
            }
        }
        if itemsDidMutate {
            sourceItemsRevision &+= 1
            derivedTranscriptSyncState = nil
            suppressSourceItemsChanged = true
            items = alignedItems
            suppressSourceItemsChanged = false
            syncNextSequenceIndexFromItems()
            liveItemIDs = Set(alignedItems.map(\.id))
            rebuildToolCorrelationIndexes()
        }
        replaceEphemeralToolResultPayloadMap(alignedMap, liveItemIDs: liveItemIDs)
        assertSourceItemDerivedStateIsConsistent()
    }

    /// Skips the full pass unless a result still holds the raw output it retains elsewhere.
    func compactFinishedToolResultsIfNeeded() {
        let payloads = ephemeralToolResultPayloadByItemID
        guard !payloads.isEmpty, items.contains(where: { item in
            guard let payload = payloads[item.id] else { return false }
            return item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines) == payload
        }) else { return }
        compactSummaryOnlyToolResultsAndAlignEphemeralPayloadMap()
    }

    func clearDerivedTranscriptCaches() {
        let previousAnchors = fullTranscriptProjection.rowAnchorIndex
        transcript = .empty
        baseTranscriptProjection = .empty
        fullTranscriptProjection = .empty
        workingTranscriptProjection = .empty
        transcriptProjection = .empty
        turnProjectionCaches = [:]
        archivedTranscriptSnapshot = .empty
        isCompressedHistoryRevealed = false
        transcriptCanonicalVisibleRowCount = 0
        transcriptProjectionCounts = .zero
        transcriptAnalyticsSnapshot = .init()
        transcriptPerformanceSnapshot = .empty
        rawToolResultPayloadRenderRevisionByItemID = [:]
        derivedTranscriptSyncState = nil
        reconcileQuietSourceIDs(previousAnchors: previousAnchors)
    }

    func replaceItems(_ items: [AgentChatItem]) {
        setItemsSilently(items, reason: .testOverride)
        pendingTurnRuntimeAnchors.removeAll()
        agentMessageRuntimeFootersByItemID.removeAll()
        deferredActiveAgentRunTimerRollback = nil
        pendingSourceItemsMutationSummary = nil
        onSourceItemsChanged?(self, .replaceAll)
        lastActivityAt = Date()
        isDirty = true
    }

    func reserveHostMarkerPlacement() -> AgentSessionLinkHostMarkerPlacement {
        defer { nextSequenceIndex += 1 }
        return .init(sequenceIndex: nextSequenceIndex, generation: hostMarkerSequenceGeneration)
    }

    @discardableResult
    func appendAcceptedHostMarker(_ marker: AgentChatItem, placement: AgentSessionLinkHostMarkerPlacement? = nil) -> Bool {
        guard !liveItemIDs.contains(marker.id), quietLedger.registerHostMarker(marker) else { return false }
        insertHostRow(marker, certifiedWakeID: quietLedger.hiddenSourceIDs.contains(marker.id) ? marker.id : nil, placement: placement)
        return true
    }

    func appendOperatorPresenceReceipt(_ event: OperatorPresenceAnnouncement, placement: AgentSessionLinkHostMarkerPlacement) {
        guard !liveItemIDs.contains(event.id) else { return }
        insertHostRow(.operatorPresence(event, acceptedAt: Date()), certifiedWakeID: nil, placement: placement)
    }

    private func insertHostRow(_ marker: AgentChatItem, certifiedWakeID: UUID?, placement: AgentSessionLinkHostMarkerPlacement?) {
        if let placement,
           placement.generation == hostMarkerSequenceGeneration,
           placement.sequenceIndex < nextSequenceIndex
        {
            let index = quietSourceSuffix(in: items, startKey: placement.sequenceIndex).startIndex
            if index == items.endIndex || items[index].sequenceIndex != placement.sequenceIndex {
                var placed = marker
                placed.sequenceIndex = placement.sequenceIndex
                placed.quietCheckInWakeID = certifiedWakeID
                var ordered = items
                ordered.insert(placed, at: index)
                // A confirmed marker fills its original key without rekeying any already published row.
                commitSourceItems(
                    ordered, dispatch: .notify(.structural), payloadUpdate: .preserveUnchangedRows,
                    localInputIdentity: .positionsOnly, diagnosticContext: "acceptedACPHostMarker",
                    preservesQuietRange: true, preservesQuietCertificates: true
                )
                lastActivityAt = Date()
                isDirty = true
                return
            }
        }
        // An accepted marker still belongs to this transcript after its reserved key is lost.
        appendItem(marker, certifiedWakeID: certifiedWakeID)
    }

    func appendItem(_ item: AgentChatItem) {
        appendItem(item, certifiedWakeID: nil)
    }

    private func appendItem(_ item: AgentChatItem, certifiedWakeID: UUID?) {
        if item.kind == .user, let owner = activeRunOwnership, claudeTerminalAnchor?.0 == owner {
            claudeTerminalAnchor = (owner, .exact(item.id))
        }
        if item.kind == .user {
            noteAcceptedTaskInput()
        }
        var newItem = item
        // Ordinary insertion cannot mint or resurrect proof from a captured row copy.
        newItem.quietCheckInWakeID = certifiedWakeID
        newItem.sequenceIndex = nextSequenceIndex
        nextSequenceIndex += 1
        let candidateItems = items + [newItem]
        if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: "appendItem") {
            if newItem.kind == .user {
                hasSentFirstMessage = true
                lastUserMessageAt = newItem.timestamp
                writerLiveStateDidChange?()
            }
            lastActivityAt = Date()
            isDirty = true
            return
        }
        let appendedIndex = items.count
        if newItem.kind == .user { indexedUserItemID = newItem.id }
        suppressSourceItemsChanged = true
        items.append(newItem)
        suppressSourceItemsChanged = false
        reconcileIncrementalEphemeralPayload(previousItem: nil, updatedItem: newItem)
        updatePeerAssistantPosition(newItem, at: appendedIndex)
        appendToolCorrelationIndexes(for: newItem, at: appendedIndex)
        finishIncrementalSourceItemsMutation(.append(index: appendedIndex, itemKind: newItem.kind))
        if newItem.kind == .user {
            hasSentFirstMessage = true
            lastUserMessageAt = newItem.timestamp
            writerLiveStateDidChange?()
        }
        lastActivityAt = Date()
        isDirty = true
    }

    func replaceItem(at index: Int, with updatedItem: AgentChatItem) {
        guard items.indices.contains(index) else { return }
        let previousItem = items[index]
        commitUpdatedItem(
            at: index,
            previous: previousItem,
            updated: updatedItem,
            mutation: .replace(index: index, previousKind: previousItem.kind, currentKind: updatedItem.kind),
            diagnosticContext: "replaceItem"
        )
    }

    private func commitUpdatedItem(
        at index: Int,
        previous previousItem: AgentChatItem,
        updated proposedItem: AgentChatItem,
        mutation: AgentSourceItemsMutation,
        diagnosticContext: String
    ) {
        let updatedItem = invalidatingQuietCertificate(in: proposedItem, previous: previousItem)
        guard updatedItem != previousItem else { return }
        if updatedItem.id != previousItem.id {
            var candidateItems = items
            candidateItems[index] = updatedItem
            if commitRepairedSourceItemsIfNeeded(candidateItems, diagnosticContext: diagnosticContext) {
                lastActivityAt = Date()
                isDirty = true
                return
            }
        }
        if let owner = activeRunOwnership, let start = quietLedger.startKey(owner: owner),
           previousItem.sequenceIndex >= start || updatedItem.sequenceIndex >= start,
           previousItem.id != updatedItem.id || previousItem.sequenceIndex != updatedItem.sequenceIndex
           || (previousItem.kind != updatedItem.kind && !(previousItem.kind == .toolCall && updatedItem.kind == .toolResult))
        {
            quietLedger.invalidateRange(owner: owner)
        }
        suppressSourceItemsChanged = true
        items[index] = updatedItem
        suppressSourceItemsChanged = false
        nextSequenceIndex = max(nextSequenceIndex, updatedItem.sequenceIndex + 1)
        reconcileIncrementalEphemeralPayload(previousItem: previousItem, updatedItem: updatedItem)
        if previousItem.kind == .user || updatedItem.kind == .user
            || previousItem.quietCheckInWakeID != updatedItem.quietCheckInWakeID
        {
            rebuildMessagePositions()
        } else {
            updatePeerAssistantPosition(updatedItem, at: index)
        }
        updateToolCorrelationIndexes(previousItem: previousItem, updatedItem: updatedItem, at: index)
        finishIncrementalSourceItemsMutation(previousItem.id == updatedItem.id ? mutation : .structural)
        lastActivityAt = Date()
        isDirty = true
    }

    func mutateItem(at index: Int, _ mutate: (inout AgentChatItem) -> Void) {
        guard items.indices.contains(index) else { return }
        let previousItem = items[index]
        var updatedItem = previousItem
        mutate(&updatedItem)
        commitUpdatedItem(
            at: index,
            previous: previousItem,
            updated: updatedItem,
            mutation: .mutate(index: index, itemKind: updatedItem.kind),
            diagnosticContext: "mutateItem"
        )
    }

    /// Fast-path streaming append for an active assistant bubble. Avoids retaining a pre-mutation
    /// copy for O(N) string equality or re-scanning duplicate IDs when only `.text` grows.
    @discardableResult
    func appendAssistantText(_ delta: String, at index: Int) -> Bool {
        guard !delta.isEmpty,
              items.indices.contains(index),
              items[index].kind == .assistant,
              items[index].isStreaming
        else {
            return false
        }
        let itemID = items[index].id
        let hadQuietCertificate = items[index].quietCheckInWakeID != nil
        suppressSourceItemsChanged = true
        items[index].text += delta
        if hadQuietCertificate {
            items[index].quietCheckInWakeID = nil
        }
        suppressSourceItemsChanged = false
        if hadQuietCertificate {
            invalidateQuietSourceCaches(for: itemID)
        }
        nextSequenceIndex = max(nextSequenceIndex, items[index].sequenceIndex + 1)
        finishIncrementalSourceItemsMutation(.mutate(index: index, itemKind: .assistant))
        lastActivityAt = Date()
        isDirty = true
        return true
    }

    @discardableResult
    func removeItem(at index: Int) -> AgentChatItem? {
        guard items.indices.contains(index) else { return nil }
        let removed = items[index]
        if removed.quietCheckInWakeID != nil { invalidateQuietSourceCaches(for: removed.id) }
        if let owner = activeRunOwnership, let start = quietLedger.startKey(owner: owner), removed.sequenceIndex >= start {
            quietLedger.invalidateRange(owner: owner)
        }
        localInputIndex.remove(at: index, itemID: removed.id)
        for token in Array(localComposerCandidates.keys) {
            guard var candidate = localComposerCandidates[token] else { continue }
            if candidate.itemID == removed.id { localComposerCandidates.removeValue(forKey: token) }
            else if let position = candidate.position, position > index {
                candidate.position = position - 1
                localComposerCandidates[token] = candidate
            }
        }
        suppressSourceItemsChanged = true
        items.remove(at: index)
        suppressSourceItemsChanged = false
        // A rolled-back optimistic user turn never became a retained local submission.
        // Keep provider-accepted evidence if a later UI cleanup removes its bubble.
        automationTurnAudit.removeAll { $0.turnID == removed.id && !$0.providerTurnAccepted }
        reconcileIncrementalEphemeralPayload(previousItem: removed, updatedItem: nil)
        rebuildMessagePositions()
        rebuildToolCorrelationIndexes()
        finishIncrementalSourceItemsMutation(.remove(index: index, itemKind: removed.kind))
        lastActivityAt = Date()
        isDirty = true
        return removed
    }

    func updateLastItem(_ mutate: (inout AgentChatItem) -> Void) {
        guard !items.isEmpty else { return }
        let index = items.count - 1
        let previousItem = items[index]
        var updatedItem = previousItem
        mutate(&updatedItem)
        commitUpdatedItem(
            at: index,
            previous: previousItem,
            updated: updatedItem,
            mutation: .replace(index: index, previousKind: previousItem.kind, currentKind: updatedItem.kind),
            diagnosticContext: "updateLastItem"
        )
    }
}
