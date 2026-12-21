import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Owned by one live source binding. The existing lifecycle facade remains the attempt authority;
/// this value never looks up a session, repairs history, publishes, persists, or starts work.
@MainActor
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

    /// One candidate slot on the existing attempt, not a registry. A second distinct call or host
    /// execution irreversibly invalidates this exactly-one proof, even if transcript dedup merges it.
    private struct CodexAssociation {
        let callID: String
        let threadID: String
        let turnID: String
        let runID: UUID
        var hostID: UUID?
        var nativeID: UUID?
        var nativeCallSeen = false
        var nativeResultSeen = false
        var hostCallSeen = false
        var hostResultSeen = false
        var invalid = false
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
        case dispatch, repeatedInput, declaration, provider, proof, tracker, hostBusy, handoff, hostRequest, hostTool
        case other, progress, taskInput, correlation, interaction, discardedDelta, stream, event, status, tool
        case assistantText, nativeSequence, inventory, drain
        case rejectedUsage, rejectedMessage, rejectedThought, rejectedTitle, rejectedCommands, rejectedConfig, rejectedMode
    }

    private struct ACPInput: Equatable {
        let tracker: ObjectIdentifier
        let controller: ObjectIdentifier
        let drainGeneration: UInt64
    }

    /// Two closed streams, not an assertion that the provider UUID is the host UUID.
    private struct ACPDeclaration {
        let runID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let connectionID: UUID
        var input: ACPInput?
        var requests: UInt8 = 0
        var hostID: UUID?
        var acknowledgement: String?
        var rawID: Data?
        var nativeID: UUID?
        var progress: AIStreamResult.AntigravityToolEvidence.Progress?
        var completed = false
        var rowID: UUID?
        var idleEnd = false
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
        var hasOccurrence: Bool {
            firstVeto != nil
        }

        var rangeIsComplete = true
        var seal: Seal?
        var codexAssociation: CodexAssociation?
        var acp: ACPDeclaration?
        var declarationBodyEntries: UInt8 = 0
        var declarationHostInvocationID: UUID?
        var acceptedDeclarationInvocationID: UUID?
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
        guard let current = attempt, current.provider.quietMode == .selfNoopTool,
              let start = candidateStartKey(owner: current.owner),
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
        if current.provider == .antigravity {
            if result.type == "content" || result.type == "final_content" {
                noteDeclarationAssistantText(owner: owner, text: result.text ?? "")
            }
            if let tool = result.antigravityToolEvidence {
                noteACPTool(result, evidence: tool, owner: owner)
                return
            }
            if result.toolInvocationID != nil || result.toolName != nil || result.claudeToolUseID != nil
                || result.toolArgsJSON != nil || result.toolResultJSON != nil || result.toolArgs != nil
                || result.toolOutput != nil || result.toolIsError != nil
            {
                noteOccurrence(owner: owner, reason: .tool)
                return
            }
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
        case "harness_empty_output_reprompt_candidate":
            current.provider == .claudeCode && candidateStartKey(owner: owner) != nil
                && current.declarationBodyEntries == 1 && current.acceptedDeclarationInvocationID != nil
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
            noteOccurrence(owner: owner, reason: veto)
        }
    }

    private mutating func noteAntigravityNative(
        _ result: AIStreamResult, evidence: AIStreamResult.AntigravityQuietEvidence, owner: AgentRunOwnership
    ) {
        switch evidence {
        case .sessionInfo where result.type == "status":
            break
        case .idleStartEndTurn where result.type == "message_stop":
            guard result.stopReason == "end_turn", attempt?.acp?.completed == true, attempt?.acp?.idleEnd == false else {
                noteOccurrence(owner: owner, reason: .nativeSequence)
                return
            }
            attempt?.acp?.idleEnd = true
        case .rejectedUsage: noteOccurrence(owner: owner, reason: .rejectedUsage)
        case .rejectedMessage: noteOccurrence(owner: owner, reason: .rejectedMessage)
        case .rejectedThought: noteOccurrence(owner: owner, reason: .rejectedThought)
        case .rejectedTitle: noteOccurrence(owner: owner, reason: .rejectedTitle)
        case .rejectedCommands: noteOccurrence(owner: owner, reason: .rejectedCommands)
        case .rejectedConfig: noteOccurrence(owner: owner, reason: .rejectedConfig)
        case .rejectedMode: noteOccurrence(owner: owner, reason: .rejectedMode)
        case .sessionInfo, .idleStartEndTurn: noteOccurrence(owner: owner, reason: .stream)
        }
    }

    package func provider(owner: AgentRunOwnership) -> AgentSessionLinkPromptProviderContext? {
        attempt?.owner == owner ? attempt?.provider : nil
    }

    package func quietMode(owner: AgentRunOwnership) -> AgentQuietCheckInMode? {
        provider(owner: owner)?.quietMode
    }

    /// Exact correlation-string validation shared by quiet check-in native tool-use checks
    /// (matches `ToolInvocationContext.correlationString` without importing `MCP`).
    package nonisolated static func isValidCorrelationString(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return true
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

    /// Synchronous release only, after marking this exact wake and before the runner hands off input.
    package mutating func bindACPCatalogRoute(
        owner: AgentRunOwnership, wakeID: UUID, runID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity, connectionID: UUID
    ) {
        guard isOpen(owner: owner), provider(owner: owner) == .antigravity else { return }
        guard candidateStartKey(owner: owner) != nil, attempt?.routineWakeID == wakeID, attempt?.acp == nil,
              endpoint.tabID == owner.binding.tabID, endpoint.sessionID == owner.binding.persistentSessionID,
              endpoint.persistentBindingGeneration == owner.binding.persistentBindingGeneration,
              endpoint.bindingTransitionGeneration == owner.binding.bindingTransitionGeneration
        else {
            noteOccurrence(owner: owner, reason: .handoff)
            return
        }
        attempt?.acp = ACPDeclaration(runID: runID, endpoint: endpoint, connectionID: connectionID)
    }

    /// Unlike a reentrant acquisition check, a second actual ACP input on this owner is work.
    package mutating func noteACPProviderInputHandoff(
        owner: AgentRunOwnership, runID: UUID, tracker: ObjectIdentifier, controller: ObjectIdentifier, drainGeneration: UInt64
    ) {
        guard isOpen(owner: owner), provider(owner: owner) == .antigravity else { return }
        guard attempt?.acp?.input == nil else {
            noteOccurrence(owner: owner, reason: .repeatedInput)
            return
        }
        guard candidateStartKey(owner: owner) != nil, attempt?.baseline != nil, attempt?.acp?.runID == runID else {
            noteOccurrence(owner: owner, reason: .dispatch)
            return
        }
        attempt?.acp?.input = ACPInput(tracker: tracker, controller: controller, drainGeneration: drainGeneration)
    }

    package func ownsACPInput(
        owner: AgentRunOwnership, runID: UUID, tracker: ObjectIdentifier, controller: ObjectIdentifier, drainGeneration: UInt64
    ) -> Bool {
        guard isOpen(owner: owner), let acp = attempt?.acp else { return false }
        return acp.runID == runID && acp.input == ACPInput(tracker: tracker, controller: controller, drainGeneration: drainGeneration)
    }

    package mutating func invalidateACPInput(owner: AgentRunOwnership) {
        if attempt?.acp != nil { noteOccurrence(owner: owner, reason: .provider) }
    }

    package mutating func observeACPRequest(owner: AgentRunOwnership, kind: AgentHostRawToolRequestKind) {
        guard isOpen(owner: owner), provider(owner: owner) == .antigravity else { return }
        let count = min(2, (attempt?.acp?.requests ?? 0) + 1)
        attempt?.acp?.requests = count
        if kind != .provisionalEmptySelfNoop || count != 1 || attempt?.acp?.input == nil {
            noteOccurrence(owner: owner, reason: .hostRequest)
        }
    }

    /// Tracker delivery can lag body acceptance, but the ordered call must precede its result.
    package mutating func observeACPHost(
        owner: AgentRunOwnership, invocationID: UUID, windowID: Int?, connectionID: UUID?, exact: Bool, result: String?
    ) {
        guard isOpen(owner: owner), provider(owner: owner) == .antigravity else { return }
        guard exact, let acp = attempt?.acp, acp.input != nil, acp.requests == 1, acp.acknowledgement == nil,
              acp.endpoint.windowID == windowID, acp.connectionID == connectionID,
              attempt?.declarationHostInvocationID == nil || attempt?.declarationHostInvocationID == invocationID
        else {
            noteOccurrence(owner: owner, reason: .hostTool)
            return
        }
        if result == nil, acp.hostID == nil {
            attempt?.acp?.hostID = invocationID
        } else if let result, acp.hostID == invocationID, attempt?.acceptedDeclarationInvocationID == invocationID {
            // Only the app adapter's exact formatter-checked acknowledgement reaches this slot.
            attempt?.acp?.acknowledgement = result
        } else {
            noteOccurrence(owner: owner, reason: .hostTool)
        }
    }

    private mutating func noteACPTool(_ result: AIStreamResult, evidence: AIStreamResult.AntigravityToolEvidence, owner: AgentRunOwnership) {
        guard case let .selfNoop(raw, id, phase, named) = evidence, var acp = attempt?.acp,
              acp.input != nil, !raw.isEmpty, raw.count <= 256, !acp.completed, result.antigravityQuietEvidence == nil,
              result.text == nil, result.reasoning == nil, result.toolIsError != true,
              result.type == "event" ? (!named && result.toolInvocationID == nil && result.toolName == nil) : result.toolInvocationID == id
        else {
            noteOccurrence(owner: owner, reason: .tool)
            return
        }
        let matches = acp.rawID == raw && acp.nativeID == id && (result.type == "tool_result" || result.type == "event")
        switch phase {
        case let .start(progress) where named && acp.rawID == nil && result.type == "tool_call":
            acp.rawID = raw
            acp.nativeID = id
            acp.progress = progress
        case let .update(next) where matches && (acp.progress == nil || (acp.progress == .pending && next == .inProgress)):
            acp.progress = next
        case let .completed(hasOutput) where matches && (!hasOutput || result.type == "tool_result"):
            acp.completed = true
        default:
            noteOccurrence(owner: owner, reason: .nativeSequence)
            return
        }
        attempt?.acp = acp
    }

    package func acpRow(owner: AgentRunOwnership) -> (id: UUID?, host: UUID?, native: UUID?)? {
        guard candidateStartKey(owner: owner) != nil, let acp = attempt?.acp, acp.input != nil else { return nil }
        return (acp.rowID, acp.hostID, acp.nativeID)
    }

    package mutating func bindACPRow(owner: AgentRunOwnership, item: AgentChatItem) {
        guard let row = acpRow(owner: owner), let start = startKey(owner: owner) else { return }
        guard row.id == nil, item.kind == .toolCall, item.sequenceIndex >= start,
              item.toolName == MCPWindowToolName.selfNoop, let id = item.toolInvocationID, id == row.host || id == row.native
        else {
            noteOccurrence(owner: owner, reason: .correlation)
            return
        }
        attempt?.acp?.rowID = item.id
    }

    package mutating func noteOccurrence(owner: AgentRunOwnership, reason: Veto = .other) {
        guard isOpen(owner: owner), attempt?.firstVeto == nil else { return }
        attempt?.firstVeto = reason
    }

    /// Body entry, before quiet eligibility checks. Registration and canonical deduplication do not count.
    @discardableResult
    package mutating func enterDeclarationBody(owner: AgentRunOwnership, hostInvocationID: UUID) -> Bool {
        guard isOpen(owner: owner) else { return false }
        // Every physical entry counts, including a refused call on an unsupported provider.
        let entries = min(2, (attempt?.declarationBodyEntries ?? 0) + 1)
        attempt?.declarationBodyEntries = entries
        guard entries == 1, quietMode(owner: owner) == .selfNoopTool else {
            noteOccurrence(owner: owner, reason: .declaration)
            return false
        }
        if attempt?.provider == .antigravity {
            // The raw request was enqueued before dispatch but may still be in the tracker FIFO.
            guard let acp = attempt?.acp, acp.input != nil, !acp.idleEnd, acp.hostID == nil || acp.hostID == hostInvocationID,
                  candidateStartKey(owner: owner) != nil
            else {
                noteOccurrence(owner: owner, reason: .declaration)
                return false
            }
        }
        attempt?.declarationHostInvocationID = hostInvocationID
        return true
    }

    /// The caller supplies its captured registration origin and independently resolved live endpoint.
    /// Acceptance records intent only; the terminal observation cut independently proves completion.
    @discardableResult
    package mutating func acceptDeclarationBody(
        owner: AgentRunOwnership,
        hostInvocationID: UUID,
        wakeID: UUID,
        origin: AgentSelfMCPCallOrigin,
        currentEndpoint: DomainAgentSessionLinkEndpointIdentity,
        currentRunID: UUID?
    ) -> Bool {
        guard isOpen(owner: owner) else { return false }
        guard candidateStartKey(owner: owner) != nil, attempt?.routineWakeID == wakeID,
              attempt?.declarationBodyEntries == 1, attempt?.declarationHostInvocationID == hostInvocationID,
              attempt?.provider != .antigravity || (
                  attempt?.acp?.runID == origin.runID && attempt?.acp?.endpoint == origin.endpoint
                      && attempt?.acp?.idleEnd == false && attempt?.acceptedDeclarationInvocationID == nil
              ),
              origin.endpoint == currentEndpoint, origin.runID == currentRunID, origin.runAttemptID == owner.attemptID,
              currentEndpoint.tabID == owner.binding.tabID, currentEndpoint.sessionID == owner.binding.persistentSessionID,
              currentEndpoint.persistentBindingGeneration == owner.binding.persistentBindingGeneration,
              currentEndpoint.bindingTransitionGeneration == owner.binding.bindingTransitionGeneration
        else { noteOccurrence(owner: owner, reason: .declaration)
            return false
        }
        attempt?.acceptedDeclarationInvocationID = hostInvocationID
        return true
    }

    package func routineWakeID(owner: AgentRunOwnership) -> UUID? {
        attempt?.owner == owner ? attempt?.routineWakeID : nil
    }

    package func acceptedDeclarationInvocationID(owner: AgentRunOwnership) -> UUID? {
        attempt?.owner == owner ? attempt?.acceptedDeclarationInvocationID : nil
    }

    package func hasOrdinaryOccurrence(owner: AgentRunOwnership) -> Bool {
        attempt?.owner != owner || attempt?.hasOccurrence != false
    }

    package func declarationBodyEntryCardinality(owner: AgentRunOwnership) -> UInt8? {
        attempt?.owner == owner ? attempt?.declarationBodyEntries : nil
    }

    /// True once the attempt's `self_noop` declaration is accepted (and, on Antigravity,
    /// its native ACP tool call has completed), allowing closing assistant output.
    /// Pass `requireOpenTurn: true` at stream ingress so post-`end_turn` text still vetoes,
    /// and `false` when flushing already-accepted buffered deltas at the terminal barrier.
    package func allowsClosingAssistantText(owner: AgentRunOwnership, requireOpenTurn: Bool = true) -> Bool {
        guard let current = attempt, current.owner == owner, current.seal == nil,
              current.acceptedDeclarationInvocationID != nil else { return false }
        if current.provider == .antigravity {
            return current.acp?.completed == true && (!requireOpenTurn || current.acp?.idleEnd == false)
        }
        return true
    }

    package mutating func noteDeclarationAssistantText(owner: AgentRunOwnership, text: String) {
        guard isOpen(owner: owner), quietMode(owner: owner) != nil, !text.isEmpty else { return }
        if !allowsClosingAssistantText(owner: owner) {
            noteOccurrence(owner: owner, reason: attempt?.provider == .antigravity ? .assistantText : .declaration)
        }
    }

    package func declarationMaySeal(owner: AgentRunOwnership, canonicalInvocations: [UUID]) -> Bool {
        guard candidateStartKey(owner: owner) != nil, attempt?.declarationBodyEntries == 1,
              let accepted = attempt?.acceptedDeclarationInvocationID,
              attempt?.declarationHostInvocationID == accepted else { return false }
        return canonicalInvocations == [accepted]
    }

    private mutating func codexAssociation(
        owner: AgentRunOwnership,
        runID: UUID?,
        threadID: String?,
        callID: String?,
        turnID: String?
    ) -> CodexAssociation? {
        guard let current = attempt, current.owner == owner, current.seal == nil,
              current.provider == .codexExec, current.routineWakeID != nil else { return nil }
        guard let runID, let threadID, !threadID.isEmpty, let callID, !callID.isEmpty,
              let turnID, !turnID.isEmpty
        else { noteOccurrence(owner: owner)
            return nil
        }
        if var existing = current.codexAssociation {
            guard existing.runID == runID, existing.threadID == threadID,
                  existing.turnID == turnID, existing.callID == callID
            else {
                existing.invalid = true
                attempt?.codexAssociation = existing
                noteOccurrence(owner: owner)
                return nil
            }
            return existing
        }
        return CodexAssociation(callID: callID, threadID: threadID, turnID: turnID, runID: runID)
    }

    /// Native identity is correlation evidence only. The accepted host H and captured origin are
    /// still required independently. Missing/result-before-call/ambiguity cannot be repaired later.
    @discardableResult
    package mutating func observeCodexNativeCorrelation(
        owner: AgentRunOwnership,
        runID: UUID?,
        currentThreadID: String?,
        currentTurnID: String?,
        identityThreadID: String?,
        identityTurnID: String?,
        rawCallID: String?,
        nativeID: UUID?,
        isResult: Bool,
        isError: Bool
    ) -> Bool {
        guard isOpen(owner: owner) else { return false }
        guard let identityThreadID, let identityTurnID, let nativeID,
              identityThreadID == currentThreadID, identityTurnID == currentTurnID,
              let raw = rawCallID,
              var pair = codexAssociation(
                  owner: owner,
                  runID: runID,
                  threadID: currentThreadID,
                  callID: raw,
                  turnID: currentTurnID
              )
        else { noteOccurrence(owner: owner)
            return false
        }
        if (pair.nativeID != nil && pair.nativeID != nativeID) || (isResult && !pair.nativeCallSeen) || isError {
            pair.invalid = true
            noteOccurrence(owner: owner)
        }
        pair.nativeID = nativeID
        pair.nativeCallSeen = pair.nativeCallSeen || !isResult
        pair.nativeResultSeen = pair.nativeResultSeen || isResult
        attempt?.codexAssociation = pair
        return !pair.invalid
    }

    @discardableResult
    package mutating func observeCodexHostCorrelation(
        owner: AgentRunOwnership,
        runID: UUID?,
        currentThreadID: String?,
        currentTurnID: String?,
        contextInvocationID: UUID?,
        metadataInvocationID: UUID?,
        codexThreadID: String?,
        codexCallID: String?,
        hostID: UUID,
        isResult: Bool,
        isError: Bool
    ) -> Bool {
        guard isOpen(owner: owner) else { return false }
        guard contextInvocationID == hostID, metadataInvocationID == hostID,
              codexThreadID == currentThreadID
        else { noteOccurrence(owner: owner)
            return false
        }
        // Normal terminal drain retires the active turn before queued host delivery. A delayed
        // first host call may use only this attempt's accepted H and already exact native call +
        // result as its retired-turn witness. The association below still joins raw call/thread/run;
        // neither a signature nor an orphan host/native result can manufacture that proof.
        let nativePair = attempt?.codexAssociation
        let exactRetiredCall = !isResult && attempt?.acceptedDeclarationInvocationID == hostID
            && nativePair?.nativeCallSeen == true && nativePair?.nativeResultSeen == true
            && nativePair?.invalid == false
        let turnID = currentTurnID ?? ((isResult || exactRetiredCall) ? nativePair?.turnID : nil)
        guard var pair = codexAssociation(
            owner: owner,
            runID: runID,
            threadID: currentThreadID,
            callID: codexCallID,
            turnID: turnID
        ) else { return false }
        if (pair.hostID != nil && pair.hostID != hostID) || (isResult && !pair.hostCallSeen) || isError {
            pair.invalid = true
            noteOccurrence(owner: owner)
        }
        pair.hostID = hostID
        pair.hostCallSeen = pair.hostCallSeen || !isResult
        pair.hostResultSeen = pair.hostResultSeen || isResult
        attempt?.codexAssociation = pair
        return !pair.invalid
    }

    package func codexAssociationHasNativeResult(
        owner: AgentRunOwnership,
        hostID: UUID,
        runID: UUID?,
        threadID: String?
    ) -> Bool {
        guard isOpen(owner: owner), let pair = attempt?.codexAssociation,
              pair.runID == runID, pair.threadID == threadID, pair.hostID == hostID else { return false }
        return !pair.invalid && pair.hostCallSeen && pair.nativeCallSeen && pair.nativeResultSeen
    }

    package func codexAssociationIsComplete(
        owner: AgentRunOwnership,
        hostID: UUID,
        runID: UUID?,
        threadID: String?
    ) -> Bool {
        codexAssociationHasNativeResult(owner: owner, hostID: hostID, runID: runID, threadID: threadID)
            && attempt?.codexAssociation?.hostResultSeen == true
    }

    private func completeACPDeclaration(_ current: Attempt) -> Bool {
        guard let acp = current.acp, acp.requests == 1, let host = acp.hostID, acp.acknowledgement != nil,
              current.declarationBodyEntries == 1, current.declarationHostInvocationID == host,
              current.acceptedDeclarationInvocationID == host else { return false }
        return acp.idleEnd && acp.completed && acp.nativeID != nil && acp.rowID != nil
    }

    package func firstVeto(owner: AgentRunOwnership) -> Veto? {
        attempt?.owner == owner ? attempt?.firstVeto : nil
    }

    package func acpSealSummary(owner: AgentRunOwnership, normal: Bool, successor: Bool, stampAttempted: Bool) -> String? {
        guard let current = attempt, current.owner == owner, current.provider == .antigravity,
              let seal = current.seal, current.routineWakeID != nil || current.declarationBodyEntries != 0 else { return nil }
        let reason: String = if seal.isQuiet { "certified" }
        else if let veto = current.firstVeto { veto.rawValue }
        else if !current.rangeIsComplete { "range" }
        else if !normal || successor { "terminal" }
        else if !completeACPDeclaration(current) { "incomplete" }
        else { stampAttempted ? "stamp" : "range" }
        let acp = current.acp
        return "reason=\(reason) normal=\(normal) successor=\(successor) requests=\(acp?.requests ?? 0) bodies=\(current.declarationBodyEntries)"
            + " host=\(acp?.acknowledgement != nil) native=\(acp?.completed == true) idleEnd=\(acp?.idleEnd == true) stamped=\(seal.isQuiet)"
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
            && AgentSessionLinkPrompts.supportsQuietCheckIn(current.provider) && current.routineWakeID != nil
            && declarationRangeIsComplete(owner: owner, endKey: endKey, rangeIsComplete: rangeIsComplete, rows: rows)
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

    /// Use the canonical tool identity rule on the bounded attempt source, without rebuilding a
    /// transcript. Call/result echoes of one explicit invocation count once, independently of body
    /// cardinality. Missing/heuristically acquired identity cannot be repaired here.
    private func declarationRangeIsComplete(
        owner: AgentRunOwnership, endKey: Int, rangeIsComplete: Bool,
        rows: some Collection<AgentChatItem>
    ) -> Bool {
        guard let current = attempt, current.owner == owner, rangeIsComplete,
              current.startKey >= 0, endKey >= current.startKey else { return false }
        let acp = current.provider == .antigravity
        guard let canonical = current.acceptedDeclarationInvocationID, !acp || completeACPDeclaration(current) else { return false }
        var expectedKey = current.startKey
        var sawEnd = false
        var sourceIDs: Set<UUID> = []
        var executions: Set<UUID> = []
        var sawResult = false
        for row in rows {
            guard !sawEnd, row.sequenceIndex == expectedKey, row.sequenceIndex <= endKey,
                  !row.isStreaming, sourceIDs.insert(row.id).inserted else { return false }
            sawEnd = row.sequenceIndex == endKey
            if !sawEnd {
                let (next, overflow) = expectedKey.addingReportingOverflow(1)
                guard !overflow else { return false }
                expectedKey = next
            }
            if acp {
                guard !row.hasNonLocalProvenance, row.dispatchedProviderText == nil,
                      row.recoveryDiagnostic == nil, row.delegationDecisionBatch == nil,
                      row.workflow == nil, row.codexGoalMode == nil, !row.isLocalControlPlaneEcho,
                      row.userInputOrigin == nil, row.quietCheckInWakeID == nil,
                      row.attachments.isEmpty, row.taggedFileAttachments.isEmpty,
                      row.kind == .system || row.laneUpdateDisplayAttribution == nil else { return false }
                if row.kind == .toolResult {
                    guard !sawResult, row.id == current.acp?.rowID, row.toolInvocationID == current.acp?.nativeID,
                          let acknowledgement = current.acp?.acknowledgement, Self.isACPDeclarationResult(row, acknowledgement) else { return false }
                    sawResult = true
                    continue
                }
                guard row.kind == .thinking || row.kind == .system
                    || (sawResult && (row.kind == .assistant || row.kind == .assistantInline)),
                    row.toolName == nil, row.toolInvocationID == nil, row.toolArgsJSON == nil,
                    row.toolResultJSON == nil, row.toolIsError == nil else { return false }
            }
            switch row.kind {
            case .toolCall, .toolResult:
                guard AgentTranscriptToolNormalizer.normalizedToolName(row.toolName) == MCPWindowToolName.selfNoop,
                      let invocationID = row.toolInvocationID, invocationID == canonical,
                      row.toolIsError != true else { return false }
                executions.insert(invocationID)
                if row.kind == .toolResult, row.toolResultJSON != nil { sawResult = true }
            case .assistant, .assistantInline:
                // Tool mode relies on semantic ingress for temporal ordering: queued host
                // callbacks can materialize canonical H after allowed closing text.
                break
            case .thinking:
                break
            case .system:
                guard !acp || row.id == current.routineWakeID, hostMarkerIDs.contains(row.id),
                      row.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText else { return false }
            case .user, .error:
                return false
            }
        }
        return sawEnd && sawResult && (acp || declarationMaySeal(owner: owner, canonicalInvocations: Array(executions)))
    }

    /// A retention summary can preserve an observed success, never manufacture one.
    private static func isACPDeclarationResult(_ row: AgentChatItem, _ acpAcknowledgement: String) -> Bool {
        guard row.toolName == MCPWindowToolName.selfNoop, row.toolIsError == false, row.reasoning == nil else { return false }
        guard ACPToolCorrelationState.isPlaceholderToolArgs(row.toolArgsJSON)
            || ACPToolCorrelationState.isToolSummaryOnly(row.toolArgsJSON) else { return false }
        if row.toolResultJSON == acpAcknowledgement { return row.text == acpAcknowledgement }
        var original = row
        original.text = acpAcknowledgement
        original.toolResultJSON = acpAcknowledgement
        guard let summary = AgentToolResultPersistencePolicy.sanitizedToolResult(for: original),
              summary.shouldRetainEphemeralRawPayload, summary.resultJSON != nil else { return false }
        return row.text == summary.text && row.toolResultJSON == summary.resultJSON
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
