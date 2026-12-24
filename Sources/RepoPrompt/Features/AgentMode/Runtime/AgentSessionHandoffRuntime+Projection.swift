import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts

extension AgentSessionHandoffRuntime {
    /// Returns the work's result, or nil when its bounded wait expires. The worker is not
    /// cancelled: captured-runtime cleanup can finish detached, while callers fence late writes.
    /// Only the cancellable stream read and deadline sleep belong to the racing task group.
    static func awaitProviderSwitchDeadline<Value: Sendable>(
        seconds: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds,
        expiry: (@Sendable () async -> Void)? = nil,
        work: @escaping @MainActor () async -> Value
    ) async -> Value? {
        let (stream, continuation) = AsyncStream<Value>.makeStream()
        Task { @MainActor in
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

    /// A staged handover keeps its original author; corrupt retained data must not acquire today's
    /// selected provider as its source.
    static func providerSwitchSource(
        _ session: AgentTabSession, descriptor: ProviderSwitchCarrierDescriptor?, modelName: @autoclosure () -> String
    ) -> AgentProviderHandover.Source? {
        guard session.pendingHandoff.providerSwitchDelivery != nil else {
            return try? .init(provider: session.selectedAgent.displayName, model: modelName())
        }
        return descriptor.flatMap { try? .init(provider: $0.sourceProvider, model: $0.sourceModel) }
    }

    /// Canonical retained-turn projection into the switch carriers. The preview, the forced-apply
    /// post-stop re-render and the automatic switch share this so all measure identical cutoff and
    /// fit semantics; only the transcript snapshot differs.
    static func providerSwitchProjectedCarriers(
        transcript: AgentTranscript, items: [AgentChatItem], nextSequence: Int,
        state: AgentSessionRunState?, originalSlot: AgentPendingHandoffState, stale: Bool,
        source: AgentProviderHandover.Source, reference: AgentProviderHandover.HistoryReference?,
        budget: AgentProviderHandover.Budget
    ) async throws -> (projection: AgentProviderHandover.Projection, full: AgentProviderHandover.Carrier, recent: AgentProviderHandover.Carrier?, wordLimit: Int?, cutoff: UUID?) {
        try await Task.detached(priority: .userInitiated) {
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
            let projection = try AgentProviderHandover.project(canonical)
            let full = AgentProviderHandover.history(projection, source: source, historyReference: reference)
            let recent = AgentProviderHandover.newestCompleteTurns(projection, source: source, historyReference: reference, budget: budget)
            let words = AgentProviderHandover.summaryWordLimit(for: projection, source: source, historyReference: reference, budget: budget)
            return (projection, full, recent, words, cutoff)
        }.value
    }
}

extension AgentSessionLinkExecutionRuntime {
    /// Fit for a handover whose carrying message is not written yet. `providerSwitchSendAdmission`
    /// measures the same limits again against the real message.
    func providerSwitchPreviewBudget(
        _ session: TabSession, destination: AgentProviderKind, model: String,
        instructions: [String], composedInput: String
    ) -> AgentProviderHandover.Budget {
        let pendingMessageBytes = pendingOverseerMessageRenderedBytes(for: session)
        return AgentProviderHandover.Budget(
            catalogWindow: providerSwitchCatalogWindow(agent: destination, model: model),
            instructions: instructions, composedInput: "\n\n" + composedInput, isPreview: true,
            codexCarrierScalars: destination == .codexExec
                ? AgentProviderHandover.codexCarrierAllowance(
                    composedInput: composedInput,
                    parkedNote: session.selfCompactState.parkedNote?.frame,
                    pendingOverseerMessageScalars: pendingMessageBytes
                ) : nil,
            antigravityCarrierBytes: destination == .antigravity
                ? AgentProviderHandover.antigravityCarrierAllowance(
                    composedInput: composedInput,
                    instructions: instructions,
                    pendingOverseerMessageBytes: pendingMessageBytes
                ) : nil
        )
    }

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
