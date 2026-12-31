import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentSessionHandoffRuntime {
    struct ClaudeOverflowBannerProjection: Equatable {
        enum State: Equatable {
            case none
            case prepared
            case recovering(holdID: UUID)
            case offerContinueFresh(holdID: UUID, isBusy: Bool)
        }

        let state: State

        static let none = Self(state: .none)
    }

    func claudeOverflowBannerProjection(for session: AgentTabSession) -> ClaudeOverflowBannerProjection {
        if session.pendingHandoff.awaitsLocalClaudeOverflowInput {
            return .init(state: .prepared)
        }
        guard let hold = session.activeClaudeContextAutoWakeHold,
              session.providerSessionID != nil
        else { return .none }
        if session.selfCompactState.active?.claudeOverflowHoldID == hold.id {
            return .init(state: .recovering(holdID: hold.id))
        }
        return .init(state: .offerContinueFresh(
            holdID: hold.id,
            isBusy: session.runState.isActive || session.selfCompactState.active != nil
        ))
    }

    /// Returns the work's result, or nil when its bounded wait expires. The worker is not
    /// cancelled: captured-runtime cleanup can finish detached, while callers fence late writes.
    /// Only the cancellable stream read and deadline sleep belong to the racing task group.
    static func awaitProviderSwitchDeadline<Value: Sendable>(
        seconds: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds,
        expiry: (@Sendable () async -> Void)? = nil,
        work: @escaping @AgentSessionActor () async -> Value
    ) async -> Value? {
        let (stream, continuation) = AsyncStream<Value>.makeStream()
        Task {
            await continuation.yield(work())
            continuation.finish()
        }
        let result = await withTaskGroup(of: Value?.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                if let expiry {
                    await expiry()
                    return nil
                }
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        continuation.finish()
        return result
    }

    /// Synchronous and value-only: callers run it off the actor.
    nonisolated static func providerSwitchProjection(
        transcript: AgentTranscript, items: [AgentChatItem], nextSequence: Int,
        state: AgentSessionRunState?, originalSlot: AgentPendingHandoffState, stale: Bool
    ) throws -> (projection: AgentProviderHandover.Projection, cutoff: UUID?) {
        var canonical = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: transcript, workingItems: items, terminalState: state,
            nextSequenceIndex: nextSequence, policy: .canonical
        )
        // Only canonical retained anchors survive normalization/save/restore. A raw tail
        // can be one of import's three filtered meta tools and is not a durable cutoff.
        var anchors: [(id: UUID, sequence: Int, reason: String?)] = []
        var appliedNotices: [Int] = []
        for turn in canonical.turns {
            if let request = turn.request { anchors.append((request.id, request.sequenceIndex, nil)) }
            for activity in turn.allActivities {
                anchors.append((activity.id, activity.sequenceIndex, activity.recoveryDiagnostic?.reason))
                if activity.recoveryDiagnostic?.reason == "providerSwitch", activity.recoveryDiagnostic?.outcome == "applied" { appliedNotices.append(activity.sequenceIndex) }
            }
            for diagnostic in turn.summary?.recoveryDiagnostics ?? [] {
                anchors.append((diagnostic.id, diagnostic.sequenceIndex, diagnostic.reason))
                if diagnostic.reason == "providerSwitch", diagnostic.outcome == "applied" { appliedNotices.append(diagnostic.sequenceIndex) }
            }
        }
        let originalSequence = originalSlot.sourceItemID.flatMap { oldID in anchors.first(where: { $0.id == oldID })?.sequence }
        let ownAppliedSequence = appliedNotices.filter { sequence in originalSequence.map { sequence > $0 } ?? true }.max()
        func isOwnPendingNotice(_ sequence: Int, reason: String?) -> Bool {
            guard originalSlot.providerSwitchDelivery != nil, reason == "providerSwitch" else { return false }
            if let originalSequence { return sequence > originalSequence }
            // Nil/missing old cutoff must not erase older completed switches. The latest
            // applied notice identifies this still-pending transition without a new field.
            return ownAppliedSequence.map { sequence >= $0 } ?? false
        }
        let cutoff = (!stale && originalSlot.providerSwitchDelivery != nil) ? originalSlot.sourceItemID
            : anchors.filter { !isOwnPendingNotice($0.sequence, reason: $0.reason) }.max(by: { $0.sequence < $1.sequence })?.id
        let cutoffSequence = cutoff.flatMap { id in anchors.first(where: { $0.id == id })?.sequence }
        if let cutoffSequence {
            canonical.turns = canonical.turns.filter { turn in
                (turn.request?.sequenceIndex ?? turn.allActivities.first?.sequenceIndex ?? turn.summary?.recoveryDiagnostics?.first?.sequenceIndex ?? 0) <= cutoffSequence
            }
        }
        // Keep original ordinals, including retained compacted diagnostic anchors. Strip
        // this pending transition's own notices even when its original history was empty.
        for t in canonical.turns.indices {
            for s in canonical.turns[t].responseSpans.indices {
                canonical.turns[t].responseSpans[s].activities.removeAll { activity in
                    (cutoffSequence.map { activity.sequenceIndex > $0 } ?? false)
                        || isOwnPendingNotice(activity.sequenceIndex, reason: activity.recoveryDiagnostic?.reason)
                }
            }
            canonical.turns[t].summary?.recoveryDiagnostics?.removeAll { diagnostic in
                (cutoffSequence.map { diagnostic.sequenceIndex > $0 } ?? false)
                    || isOwnPendingNotice(diagnostic.sequenceIndex, reason: diagnostic.reason)
            }
        }
        return try (AgentProviderHandover.project(canonical), cutoff)
    }

    /// The text sent ahead of a message to a provider that has not seen this chat, fitted to the room
    /// left beside that message. Nothing here can refuse the message: history that cannot be carried
    /// is left out. A saved handover is a limit, so turns it omitted are never added back.
    static func providerSwitchSendText(
        transcript: AgentTranscript, items: [AgentChatItem], nextSequence: Int,
        state: AgentSessionRunState?, handoff: AgentPendingHandoffState, stale: Bool, isUncertain: Bool = false,
        reference: AgentProviderHandover.HistoryReference?, allowance: AgentProviderHandover.SendAllowance
    ) async -> (text: String, cutoff: UUID?) {
        await Task.detached(priority: .userInitiated) {
            guard let (projection, cutoff) = try? providerSwitchProjection(
                transcript: transcript, items: items, nextSequence: nextSequence,
                state: state, originalSlot: handoff, stale: stale
            ) else { return ("", handoff.sourceItemID) }
            var parts: [String] = []
            // Saved text that cannot be read is left out: the new model could take it for the user's words.
            if let saved = handoff.payload.flatMap(ProviderSwitchCarrierDescriptor.init),
               let source = try? AgentProviderHandover.Source(provider: saved.sourceProvider, model: saved.sourceModel)
            {
                let payload = AgentProviderHandover.updatingReference(in: handoff.payload ?? "", projection: projection, historyReference: reference)
                let isSummary = saved.mode == AgentProviderHandover.Mode.summary.rawValue
                if !(isSummary && allowance.fits(payload)), let carrier = AgentProviderHandover.fitted(
                    projection, firstTurn: isSummary ? .max : saved.firstCarriedTurn,
                    source: source, historyReference: reference, allowance: allowance
                ) {
                    parts.append(carrier)
                } else if allowance.fits(payload) {
                    // A summary, or text with no counterpart in the chat, goes as it was saved.
                    parts.append(payload)
                }
            }
            // An uncertain message may have been acted on even when part of its reply arrived.
            if isUncertain || (stale && projection.endsUnanswered), allowance.hasRoom { parts.append(undeliveredNote) }
            return (parts.map { $0 + "\n\n" }.joined(), cutoff)
        }.value
    }

    nonisolated static let undeliveredNote =
        "The user's previous message in this chat may not have been delivered, or may already have been acted on. Check before repeating its work."
}

extension AgentSessionLinkExecutionRuntime {
    /// Always for the destination: send admission checks the staged reference against that agent.
    func providerSwitchHistoryReference(
        _ session: TabSession, destination: AgentProviderKind
    ) -> AgentProviderHandover.HistoryReference? {
        let server = destination == .grokBuild
            ? RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName : MCPIntegrationHelper.repoPromptMCPServerName
        return session.activeAgentSessionID.flatMap {
            try? AgentProviderHandover.HistoryReference(
                server: server, sessionID: $0,
                historyAllowed: providerSwitchHistoryToolAllowed(session, destination: destination), indicesMatch: true
            )
        }
    }
}
