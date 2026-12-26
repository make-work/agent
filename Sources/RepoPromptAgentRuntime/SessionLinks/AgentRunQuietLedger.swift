import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Owned by one live source binding. The existing lifecycle facade remains the attempt authority;
/// this value never looks up a session, repairs history, publishes, persists, or starts work.
@AgentSessionActor
package struct AgentRunQuietLedger {
    package struct Seal: Equatable {
        package let ownership: AgentRunOwnership
        package let isQuiet: Bool
        package let facts: AgentRunQuietFacts?

        package init(ownership: AgentRunOwnership, isQuiet: Bool, facts: AgentRunQuietFacts?) {
            self.ownership = ownership
            self.isQuiet = isQuiet
            self.facts = facts
        }
    }

    package struct Baseline {
        package let turnID: UUID
        package let local: AgentTranscriptQuietLocalTurn
        package let sourceRevision: Int

        package init(turnID: UUID, local: AgentTranscriptQuietLocalTurn, sourceRevision: Int) {
            self.turnID = turnID
            self.local = local
            self.sourceRevision = sourceRevision
        }
    }

    package enum Veto: String {
        case dispatch, repeatedInput, provider, proof, tracker, hostBusy, handoff, hostRequest
        case other, progress, taskInput, interaction, stream, event, status, tool
        case assistantText, nativeSequence, inventory, drain, rejectedUpdate
    }

    /// The one ACP prompt this attempt may send, bound to the objects that must still own it at the end.
    private struct ACPInput: Equatable {
        let runID: UUID
        let tracker: ObjectIdentifier
        let controller: ObjectIdentifier
        let drainGeneration: UInt64
    }

    private struct Attempt {
        let owner: AgentRunOwnership
        let serial: UInt64?
        let startKey: Int
        let provider: AgentSessionLinkPromptProviderContext
        let openingFacts: AgentRunQuietFacts?
        var baseline: Baseline?
        var routineWakeID: UUID?
        var markerProducerFinished = false
        var firstVeto: Veto?
        /// Which provider message caused `firstVeto`, by type name only.
        var firstVetoKind: String?
        var hasOccurrence: Bool {
            firstVeto != nil
        }

        var rangeIsComplete = true
        var seal: Seal?
        /// Bytes of the closing token matched by assistant output so far.
        var matchedTokenBytes = 0
        var acpInput: ACPInput?
        var idleStartEndTurn = false
    }

    private var attempt: Attempt?
    private var lastEndedOwner: AgentRunOwnership?
    package private(set) var facts: AgentRunQuietFacts?
    package private(set) var hostMarkerIDs: Set<UUID> = []
    package private(set) var hiddenSourceIDs: Set<UUID> = []
    package private(set) var displayMaskRevision: UInt64 = 0

    /// Nonzero initial facts are useful for deterministic exhaustion tests, not restoration.
    package init(initialFacts: AgentRunQuietFacts = .zero) {
        facts = initialFacts
    }

    /// A transient input to local projection, derived from the sole attempt authority.
    /// It is never a certificate and never enters canonical source or persistence.
    package typealias DisplayCandidate = AgentRunQuietDisplayCandidate

    package var displayCandidate: DisplayCandidate? {
        guard let current = attempt, let start = candidateStartKey(owner: current.owner),
              let wakeID = current.routineWakeID, let baseline = current.baseline else { return nil }
        return .init(owner: current.owner, startKey: start, wakeID: wakeID, turnID: baseline.turnID, local: baseline.local)
    }

    package func candidateStartKey(owner: AgentRunOwnership) -> Int? {
        guard let current = attempt, current.owner == owner, current.seal == nil,
              current.routineWakeID != nil, !current.hasOccurrence, current.rangeIsComplete,
              facts != nil, AgentSessionLinkPrompts.supportsQuietCheckIn(current.provider)
        else { return nil }
        return current.startKey
    }

    package func startKey(owner: AgentRunOwnership) -> Int? {
        attempt?.owner == owner && attempt?.seal == nil ? attempt?.startKey : nil
    }

    package mutating func noteAcceptedStream(_ result: AIStreamResult, owner: AgentRunOwnership) {
        guard let current = attempt, current.owner == owner, current.seal == nil else { return }
        if result.toolInvocationID != nil || result.toolName != nil || result.claudeToolUseID != nil
            || result.toolArgsJSON != nil || result.toolResultJSON != nil || result.toolArgs != nil
            || result.toolOutput != nil || result.toolIsError != nil
        {
            noteOccurrence(owner: owner, reason: .tool)
            return
        }
        switch result.type {
        case "content": noteAssistantDelta(owner: owner, text: result.text ?? "")
        case "final_content": noteAssistantMessage(owner: owner, text: result.text ?? "")
        default: break
        }
        if current.provider == .antigravity {
            if let evidence = result.antigravityQuietEvidence {
                noteAntigravityNative(result, evidence: evidence, owner: owner)
                return
            }
            if result.type == "message_stop" { noteOccurrence(owner: owner, reason: .inventory) }
        }
        let neutral: Bool = switch result.type {
        case "content", "final_content", "reasoning", "usage", "message_stop", "transport_activity":
            true
        case "lifecycle":
            ["initialized", "completed"].contains(result.text ?? "")
        case "session_state_changed":
            ["running", "idle"].contains(result.text?.lowercased() ?? "")
        case "system":
            ["Agent initialized", "Agent completed"].contains(result.text ?? "")
                || (current.provider != .antigravity && result.text == "Agent cancelled")
        case "event":
            false // Unknown activity is never evidence of silence, even without text.
        case "status":
            current.provider == .claudeCode && result.text?.hasPrefix("Permission mode:") == true
        default:
            false
        }
        if !neutral {
            let veto: Veto = switch result.type {
            case "event": .event
            case "status": .status
            case "tool_call", "tool_result": .tool
            default: .stream
            }
            noteOccurrence(owner: owner, reason: veto, kind: result.providerMessageKind ?? result.type)
        }
    }

    private mutating func noteAntigravityNative(
        _ result: AIStreamResult, evidence: AIStreamResult.AntigravityQuietEvidence, owner: AgentRunOwnership
    ) {
        switch evidence {
        case .sessionInfo where result.type == "status":
            break
        case .idleStartEndTurn where result.type == "message_stop":
            guard result.stopReason == "end_turn", attempt?.idleStartEndTurn == false else {
                noteOccurrence(owner: owner, reason: .nativeSequence)
                return
            }
            attempt?.idleStartEndTurn = true
        case .rejectedTool: noteOccurrence(owner: owner, reason: .tool)
        case .rejectedUpdate: noteOccurrence(owner: owner, reason: .rejectedUpdate)
        case .sessionInfo, .idleStartEndTurn: noteOccurrence(owner: owner, reason: .stream)
        }
    }

    /// Streamed output may only spell the closing token. This sees text the transcript later drops
    /// or replaces, and it unveils the candidate at the first byte that does not belong.
    package mutating func noteAssistantDelta(owner: AgentRunOwnership, text: String) {
        guard isOpen(owner: owner), let current = attempt, !current.hasOccurrence, !text.isEmpty else { return }
        guard !current.idleStartEndTurn,
              let matched = AgentQuietCheckInMode.matchedTokenBytes(current.matchedTokenBytes, appending: text)
        else {
            noteOccurrence(owner: owner, reason: .assistantText)
            return
        }
        attempt?.matchedTokenBytes = matched
    }

    /// A complete message is authoritative and may replace streamed output, so it must be the whole token.
    package mutating func noteAssistantMessage(owner: AgentRunOwnership, text: String) {
        guard isOpen(owner: owner), let current = attempt, !current.hasOccurrence else { return }
        guard !current.idleStartEndTurn, AgentQuietCheckInMode.isExactToken(text) else {
            noteOccurrence(owner: owner, reason: .assistantText)
            return
        }
        attempt?.matchedTokenBytes = AgentQuietCheckInMode.tokenBytes.count
    }

    package func provider(owner: AgentRunOwnership) -> AgentSessionLinkPromptProviderContext? {
        attempt?.owner == owner ? attempt?.provider : nil
    }

    package func quietMode(owner: AgentRunOwnership) -> AgentQuietCheckInMode? {
        provider(owner: owner)?.quietMode
    }

    package func isOpen(owner: AgentRunOwnership) -> Bool {
        attempt?.owner == owner && attempt?.seal == nil
    }

    /// Only the authoritative begin funnel calls this. Re-entry cannot clear accepted occurrences.
    package mutating func begin(owner: AgentRunOwnership, startKey: Int, provider: AgentSessionLinkPromptProviderContext, baseline: Baseline? = nil) {
        guard attempt?.owner != owner, lastEndedOwner != owner else { return }
        if let previous = attempt, previous.seal == nil { advance(quiet: false) }
        let serial = facts.flatMap { value -> UInt64? in
            let (next, overflow) = value.settledThrough.addingReportingOverflow(1)
            return overflow ? nil : next
        }
        if serial == nil {
            facts = nil
        }
        attempt = Attempt(owner: owner, serial: serial, startKey: startKey, provider: provider, openingFacts: facts, baseline: baseline)
    }

    /// Qualification (idleFollowUp, no attention, first physical acquisition, no replay) belongs to
    /// the winning physical fence. Non-routine/replayed dispatch must noteOccurrence instead.
    package mutating func markRoutineWake(owner: AgentRunOwnership, wakeID: UUID) {
        guard isOpen(owner: owner) else { return }
        if let marked = attempt?.routineWakeID, marked != wakeID {
            noteOccurrence(owner: owner, reason: .dispatch)
        } else {
            attempt?.routineWakeID = wakeID
        }
    }

    package func canStartRoutineWake(owner: AgentRunOwnership, sourceRevision: Int) -> Bool {
        guard let attempt, attempt.owner == owner, attempt.seal == nil, attempt.routineWakeID == nil,
              !attempt.hasOccurrence, attempt.rangeIsComplete, facts != nil,
              attempt.baseline?.sourceRevision == sourceRevision
        else { return false }
        return AgentSessionLinkPrompts.supportsQuietCheckIn(attempt.provider)
    }

    /// The existing winning transport fence is the authority; no dispatch/owner journal is kept.
    package mutating func recordPhysicalDispatch(owner: AgentRunOwnership, wakeID: UUID, routineQuietMode: AgentQuietCheckInMode?, alreadyAcquired: Bool, sourceRevision: Int? = nil) {
        guard let current = attempt, current.owner == owner, current.seal == nil else { return }
        if alreadyAcquired {
            // Same-owner/same-wake reentry is idempotent. An acquired replay onto any other owner
            // cannot borrow the prior owner's origin, even when its frozen claim still qualifies.
            if current.routineWakeID != wakeID || (routineQuietMode != nil && routineQuietMode != current.provider.quietMode) {
                noteOccurrence(owner: owner, reason: .dispatch)
            }
        } else if routineQuietMode != nil, routineQuietMode == current.provider.quietMode, current.routineWakeID == nil,
                  !current.hasOccurrence, current.rangeIsComplete, facts != nil
        {
            if current.baseline?.sourceRevision != sourceRevision {
                attempt?.baseline = nil
                if current.provider == .antigravity {
                    noteOccurrence(owner: owner, reason: .dispatch)
                }
            }
            markRoutineWake(owner: owner, wakeID: wakeID)
        } else {
            noteOccurrence(owner: owner, reason: .dispatch)
        }
    }

    /// Unlike a reentrant acquisition check, a second actual ACP input on this owner is work.
    package mutating func noteACPProviderInputHandoff(
        owner: AgentRunOwnership, runID: UUID, tracker: ObjectIdentifier, controller: ObjectIdentifier, drainGeneration: UInt64
    ) {
        guard isOpen(owner: owner), provider(owner: owner) == .antigravity else { return }
        guard attempt?.acpInput == nil else {
            noteOccurrence(owner: owner, reason: .repeatedInput)
            return
        }
        guard candidateStartKey(owner: owner) != nil, attempt?.baseline != nil else {
            noteOccurrence(owner: owner, reason: .dispatch)
            return
        }
        attempt?.acpInput = ACPInput(runID: runID, tracker: tracker, controller: controller, drainGeneration: drainGeneration)
    }

    package func ownsACPInput(
        owner: AgentRunOwnership, runID: UUID, tracker: ObjectIdentifier, controller: ObjectIdentifier, drainGeneration: UInt64
    ) -> Bool {
        guard isOpen(owner: owner), let input = attempt?.acpInput else { return false }
        return input == ACPInput(runID: runID, tracker: tracker, controller: controller, drainGeneration: drainGeneration)
    }

    package mutating func invalidateACPInput(owner: AgentRunOwnership) {
        if provider(owner: owner) == .antigravity, candidateStartKey(owner: owner) != nil {
            noteOccurrence(owner: owner, reason: .provider)
        }
    }

    package mutating func noteOccurrence(owner: AgentRunOwnership, reason: Veto = .other, kind: String? = nil) {
        guard isOpen(owner: owner), attempt?.firstVeto == nil else { return }
        attempt?.firstVeto = reason
        attempt?.firstVetoKind = kind
    }

    package func routineWakeID(owner: AgentRunOwnership) -> UUID? {
        attempt?.owner == owner ? attempt?.routineWakeID : nil
    }

    package func hasOrdinaryOccurrence(owner: AgentRunOwnership) -> Bool {
        attempt?.owner != owner || attempt?.hasOccurrence != false
    }

    package func firstVeto(owner: AgentRunOwnership) -> Veto? {
        attempt?.owner == owner ? attempt?.firstVeto : nil
    }

    package func firstVetoKind(owner: AgentRunOwnership) -> String? {
        attempt?.owner == owner ? attempt?.firstVetoKind : nil
    }

    /// Diagnostics only, independent of transcript content and IDs.
    package func sealSummary(owner: AgentRunOwnership, normal: Bool, successor: Bool, stampAttempted: Bool) -> String? {
        guard let current = attempt, current.owner == owner, let seal = current.seal, current.routineWakeID != nil else { return nil }
        let reason: String = if seal.isQuiet { "certified" }
        else if let veto = current.firstVeto { veto.rawValue }
        else if !current.rangeIsComplete { "range" }
        else if !normal || successor { "terminal" }
        else if current.matchedTokenBytes != AgentQuietCheckInMode.tokenBytes.count { "text" }
        else { stampAttempted ? "stamp" : "range" }
        return "provider=\(current.provider.rawValue) reason=\(reason) normal=\(normal) successor=\(successor)"
            + " token=\(current.matchedTokenBytes) idleEnd=\(current.idleStartEndTurn) stamped=\(seal.isQuiet)"
            + (current.firstVetoKind.map { " kind=\($0)" } ?? "")
    }

    package mutating func invalidateRange(owner: AgentRunOwnership) {
        guard isOpen(owner: owner) else { return }
        attempt?.rangeIsComplete = false
    }

    package func baseline(owner: AgentRunOwnership) -> Baseline? {
        attempt?.owner == owner ? attempt?.baseline : nil
    }

    package func canCertify(owner: AgentRunOwnership, terminalState: AgentSessionRunState, normal: Bool, hasSuccessor: Bool, endKey: Int, rangeIsComplete: Bool, rows: some Collection<AgentChatItem>) -> Bool {
        guard let current = attempt, current.owner == owner, current.seal == nil else { return false }
        return facts != nil && current.serial != nil && normal && terminalState == .completed && !hasSuccessor
            && !current.hasOccurrence && current.rangeIsComplete
            && (current.provider != .antigravity || (current.acpInput != nil && current.idleStartEndTurn))
            && AgentSessionLinkPrompts.supportsQuietCheckIn(current.provider) && current.routineWakeID != nil
            && quietRangeIsComplete(current, endKey: endKey, rangeIsComplete: rangeIsComplete, rows: rows)
    }

    /// Synchronous terminal-barrier operation. Default false until each native ingress is qualified.
    /// The caller has already passed its second exact ownership/drain guard; there is no await here.
    @discardableResult
    package mutating func settle(
        owner: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        classifiesQuietCheckIn: Bool = false,
        hasSuccessor: Bool = false,
        endKey: Int,
        rangeIsComplete: Bool = false,
        rows: some Collection<AgentChatItem>
    ) -> Seal? {
        guard let current = attempt, current.owner == owner else { return nil }
        if let seal = current.seal {
            return seal
        }
        let quiet = canCertify(
            owner: owner,
            terminalState: terminalState,
            normal: classifiesQuietCheckIn,
            hasSuccessor: hasSuccessor,
            endKey: endKey,
            rangeIsComplete: rangeIsComplete,
            rows: rows
        )
        if quiet, let wakeID = current.routineWakeID,
           hostMarkerIDs.contains(wakeID) || !current.markerProducerFinished,
           hiddenSourceIDs.insert(wakeID).inserted
        {
            displayMaskRevision &+= 1
        }
        advance(quiet: quiet)
        let seal = Seal(ownership: owner, isQuiet: quiet, facts: facts)
        attempt?.seal = seal
        return seal
    }

    /// The finished rows decide. They must be this attempt's complete, contiguous, local source and
    /// hold nothing but thinking, this wake's own marker and assistant rows that spell the token.
    private func quietRangeIsComplete(
        _ current: Attempt, endKey: Int, rangeIsComplete: Bool, rows: some Collection<AgentChatItem>
    ) -> Bool {
        guard rangeIsComplete, current.startKey >= 0, endKey >= current.startKey else { return false }
        var matchedBytes = 0
        var expectedKey = current.startKey
        var sawEnd = false
        var sourceIDs: Set<UUID> = []
        for row in rows {
            guard !sawEnd, row.sequenceIndex == expectedKey, row.sequenceIndex <= endKey,
                  !row.isStreaming, sourceIDs.insert(row.id).inserted else { return false }
            sawEnd = row.sequenceIndex == endKey
            if !sawEnd {
                let (next, overflow) = expectedKey.addingReportingOverflow(1)
                guard !overflow else { return false }
                expectedKey = next
            }
            guard !row.hasNonLocalProvenance, row.dispatchedProviderText == nil,
                  row.recoveryDiagnostic == nil, row.delegationDecisionBatch == nil,
                  row.workflow == nil, row.codexGoalMode == nil, !row.isLocalControlPlaneEcho,
                  row.userInputOrigin == nil, row.quietCheckInWakeID == nil,
                  row.attachments.isEmpty, row.taggedFileAttachments.isEmpty,
                  row.toolName == nil, row.toolInvocationID == nil, row.toolArgsJSON == nil,
                  row.toolResultJSON == nil, row.toolIsError == nil,
                  row.kind == .system || row.laneUpdateDisplayAttribution == nil else { return false }
            switch row.kind {
            case .assistant, .assistantInline:
                guard let matched = AgentQuietCheckInMode.matchedTokenBytes(matchedBytes, appending: row.text) else { return false }
                matchedBytes = matched
            case .thinking:
                break
            case .system:
                guard row.id == current.routineWakeID, hostMarkerIDs.contains(row.id),
                      row.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText else { return false }
            case .toolCall, .toolResult, .user, .error:
                return false
            }
        }
        return sawEnd && matchedBytes == AgentQuietCheckInMode.tokenBytes.count
    }

    /// Call from the successful central lifecycle end with its captured authoritative owner.
    /// That proof is required even with a missing ledger begin; a stale end is not a known end.
    /// No unbounded ended-attempt journal is needed because the lifecycle rejects old ownership.
    @discardableResult
    package mutating func end(owner: AgentRunOwnership, authoritativeOwner: AgentRunOwnership?) -> Bool {
        guard authoritativeOwner == owner, lastEndedOwner != owner else { return false }
        if let current = attempt {
            guard current.owner == owner else { return false }
            if current.seal == nil { advance(quiet: false) }
        } else {
            advance(quiet: false)
        }
        attempt = nil
        lastEndedOwner = owner
        return true
    }

    /// Status, not ownership release, selects the cutoff during synchronous terminal handoff.
    package func sourceFacts(owner: AgentRunOwnership?, capturedState: AgentSessionRunState) -> AgentRunQuietFacts? {
        if let current = attempt, capturedState.isActive {
            guard current.owner == owner else { return nil }
            return current.openingFacts
        }
        return facts
    }

    /// Only the endpoint/readiness-fenced captured acceptance registers canonical host provenance.
    @discardableResult
    package mutating func registerHostMarker(_ row: AgentChatItem) -> Bool {
        guard row.kind == .system, row.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText else { return false }
        return hostMarkerIDs.insert(row.id).inserted
    }

    /// Mutation owner proves these materialized source rows AND retained source anchors retired.
    /// Pass only actual retired row/anchor IDs, never absent IDs found by scanning this projection.
    /// Absence from a working suffix, claim store or pending-wake slot is not retirement proof.
    package mutating func retireSourceIDs(_ ids: Set<UUID>) {
        let count = hiddenSourceIDs.count
        hiddenSourceIDs.subtract(ids)
        hostMarkerIDs.subtract(ids)
        if hiddenSourceIDs.count != count { displayMaskRevision &+= 1 }
    }

    /// Producer settlement proves no admissible callback (including queued MainActor work) remains.
    package mutating func retireUnmaterializedWake(_ wakeID: UUID) {
        if attempt?.routineWakeID == wakeID { attempt?.markerProducerFinished = true }
        guard !hostMarkerIDs.contains(wakeID) else { return }
        if hiddenSourceIDs.remove(wakeID) != nil { displayMaskRevision &+= 1 }
    }

    /// Existing mutation owners supply indexed materialization/retention proof, not a history scan.
    /// Never infer retirement for an unmaterialized wake from its absence in a source projection.
    package mutating func reconcileSourceIDs(wasMaterialized: (UUID) -> Bool, isRetained: (UUID) -> Bool) {
        guard !hiddenSourceIDs.isEmpty || !hostMarkerIDs.isEmpty else { return }
        let count = hiddenSourceIDs.count
        hiddenSourceIDs = hiddenSourceIDs.filter { !wasMaterialized($0) || isRetained($0) }
        hostMarkerIDs = hostMarkerIDs.filter { !wasMaterialized($0) || isRetained($0) }
        if hiddenSourceIDs.count != count { displayMaskRevision &+= 1 }
    }

    /// Reload loses MATERIALIZED verdict proof; rows reappear. Still-admissible unmaterialized
    /// marker exclusions remain in this same projection until their producer or binding retires.
    /// A surviving binding must NOT reset its aggregate facts.
    package mutating func discardSourceProof(isMaterialized: (UUID) -> Bool) {
        let registered = hostMarkerIDs
        let count = hiddenSourceIDs.count
        hiddenSourceIDs = hiddenSourceIDs.filter { !registered.contains($0) && !isMaterialized($0) }
        hostMarkerIDs.removeAll()
        if hiddenSourceIDs.count != count { displayMaskRevision &+= 1 }
        if attempt?.seal == nil { attempt?.rangeIsComplete = false }
    }

    private mutating func advance(quiet: Bool) {
        guard let previous = facts else { return }
        let (next, overflow) = previous.settledThrough.addingReportingOverflow(1)
        guard !overflow else {
            facts = nil
            return
        }
        facts = AgentRunQuietFacts(settledThrough: next, ordinaryThrough: quiet ? previous.ordinaryThrough : next)
    }
}
