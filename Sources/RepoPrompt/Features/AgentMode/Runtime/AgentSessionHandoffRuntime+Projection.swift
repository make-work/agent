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

    struct ProviderSwitchBannerProjection: Equatable {
        let tabID: UUID
        let binding: AgentSessionRestorationBindingToken?
        let isCompletingInBackground: Bool
        var switchingTo: String?
        let showBackgroundFailureOutcome: Bool
        let hasPendingDelivery: Bool
        let handoverMode: AgentProviderHandover.Mode?
        let isUnconfirmed: Bool
        let selectedAgentDisplayName: String
        let canDiscard: Bool
        let hasMutationInFlight: Bool
        let isPreviewPresented: Bool
        let claudeOverflow: ClaudeOverflowBannerProjection
    }

    struct ProviderSwitchBannerActionTarget {
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        let handoff: AgentPendingHandoffState
        let agent: AgentProviderKind
        let model: String
    }

    struct ProviderSwitchSessionSnapshot: Equatable {
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        let stopFence: AgentRunStartStopFence
        let sourceAgent: AgentProviderKind
        let sourceModel: String
        let sourceReasoningEffort: String?
        let sourceClaudeEffort: String?
        let sourceParameters: [ACPModelParameterSelection]
        let originalHandoff: AgentPendingHandoffState
        let handoverMode: AgentProviderHandover.Mode?
        let draftText: String
        let selectedWorkflow: AgentWorkflowDefinition?
        let userWorkflowSelectionMutationGeneration: UInt64
        let isCodexComputerUseArmed: Bool
        let hasAssistantItem: Bool
        let pendingFileAttachments: [AgentFileAttachment]
        let pendingTaggedFileAttachments: [AgentTaggedFileAttachment]
        let sourceItemsRevision: Int
        let draftMutationGeneration: UInt64

        func matchesPickerSource(_ other: Self) -> Bool {
            tabID == other.tabID && sessionObjectID == other.sessionObjectID && binding == other.binding
                && stopFence == other.stopFence && originalHandoff == other.originalHandoff
                && sourceAgent == other.sourceAgent && sourceModel == other.sourceModel
                && sourceReasoningEffort == other.sourceReasoningEffort && sourceClaudeEffort == other.sourceClaudeEffort
                && sourceParameters == other.sourceParameters
        }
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

    func isProviderSwitchCompletingInBackground(
        for session: AgentTabSession,
        presentedPreviewID: UUID?
    ) -> Bool {
        guard let mutation = providerSwitchMutation,
              mutation.tabID == session.tabID,
              mutation.phase != .preparing,
              session.currentRestorationBindingToken == mutation.writer.restoration
        else { return false }
        return presentedPreviewID != mutation.previewID
    }

    func matchesSessionIdentity(
        tabID: UUID,
        sessionObjectID: ObjectIdentifier,
        binding: AgentSessionRestorationBindingToken?
    ) -> Bool {
        guard let session = scope?.sessions[tabID] else { return false }
        return ObjectIdentifier(session) == sessionObjectID
            && session.currentRestorationBindingToken == binding
    }

    struct SessionIdentitySnapshot: Equatable {
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?

        @AgentSessionActor
        func matches(_ session: AgentTabSession) -> Bool {
            session.tabID == tabID
                && ObjectIdentifier(session) == sessionObjectID
                && session.currentRestorationBindingToken == binding
        }
    }

    func providerSwitchBannerProjection(
        forTabID tabID: UUID,
        presentedPreviewID: UUID?,
        presentedPreview: SessionIdentitySnapshot?,
        backgroundOutcome: SessionIdentitySnapshot?,
        canDiscard: @AgentSessionActor (AgentTabSession) -> Bool
    ) -> ProviderSwitchBannerProjection? {
        guard let session = scope?.sessions[tabID] else { return nil }
        let hasPendingDelivery = session.pendingHandoff.providerSwitchDelivery != nil
        return ProviderSwitchBannerProjection(
            tabID: tabID,
            binding: session.currentRestorationBindingToken,
            isCompletingInBackground: isProviderSwitchCompletingInBackground(
                for: session, presentedPreviewID: presentedPreviewID
            ),
            showBackgroundFailureOutcome: backgroundOutcome?.matches(session) == true,
            hasPendingDelivery: hasPendingDelivery,
            handoverMode: AgentProviderHandover.displayMode(in: session.pendingHandoff.payload),
            isUnconfirmed: hasPendingDelivery && AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session),
            selectedAgentDisplayName: session.selectedAgent.displayName,
            canDiscard: hasPendingDelivery ? canDiscard(session) : false,
            hasMutationInFlight: providerSwitchMutation != nil,
            isPreviewPresented: presentedPreview?.matches(session) == true,
            claudeOverflow: claudeOverflowBannerProjection(for: session)
        )
    }

    func captureProviderSwitchBannerActionTarget(
        forTabID tabID: UUID,
        expectedSession: AgentTabSession? = nil
    ) -> ProviderSwitchBannerActionTarget? {
        guard providerSwitchMutation == nil,
              let session = scope?.sessions[tabID],
              expectedSession == nil || expectedSession === session,
              session.pendingHandoff.providerSwitchDelivery != nil
        else { return nil }
        return ProviderSwitchBannerActionTarget(
            tabID: tabID,
            sessionObjectID: ObjectIdentifier(session),
            binding: session.currentRestorationBindingToken,
            handoff: session.pendingHandoff,
            agent: session.selectedAgent,
            model: session.selectedModelRaw
        )
    }

    func matchesProviderSwitchBannerActionTarget(_ target: ProviderSwitchBannerActionTarget) -> Bool {
        guard let session = scope?.sessions[target.tabID] else { return false }
        return ObjectIdentifier(session) == target.sessionObjectID
            && session.currentRestorationBindingToken == target.binding
            && session.pendingHandoff == target.handoff
    }

    func captureProviderSwitchSessionSnapshot(for session: AgentTabSession) -> ProviderSwitchSessionSnapshot {
        ProviderSwitchSessionSnapshot(
            tabID: session.tabID,
            sessionObjectID: ObjectIdentifier(session),
            binding: session.currentRestorationBindingToken,
            stopFence: AgentRunStartStopFence(session: session),
            sourceAgent: session.selectedAgent,
            sourceModel: session.selectedModelRaw,
            sourceReasoningEffort: session.selectedReasoningEffortRaw,
            sourceClaudeEffort: session.selectedClaudeEffortRaw,
            sourceParameters: session.acpModelParameterSelections,
            originalHandoff: session.pendingHandoff,
            handoverMode: AgentProviderHandover.displayMode(in: session.pendingHandoff.payload),
            draftText: session.draftText,
            selectedWorkflow: session.selectedWorkflow,
            userWorkflowSelectionMutationGeneration: session.userWorkflowSelectionMutationGeneration,
            isCodexComputerUseArmed: session.isCodexComputerUseArmed,
            hasAssistantItem: session.items.contains(where: { $0.kind == .assistant }),
            pendingFileAttachments: session.pendingFileAttachments,
            pendingTaggedFileAttachments: session.pendingTaggedFileAttachments,
            sourceItemsRevision: session.sourceItemsRevision,
            draftMutationGeneration: session.draftMutationGeneration
        )
    }

    func providerSwitchForcedHandoverPayload(
        for session: AgentTabSession,
        source: AgentProviderHandover.Source,
        budget: AgentProviderHandover.Budget,
        originalHandoff: AgentPendingHandoffState,
        historyReference: AgentProviderHandover.HistoryReference?,
        selectedMode: AgentProviderHandover.Mode,
        generatedSummaryText: String?
    ) async -> (payload: String, cutoff: UUID?, revision: Int)? {
        let revision = session.sourceItemsRevision
        do {
            let result = try await Self.providerSwitchProjectedCarriers(
                transcript: session.transcript, items: session.items,
                nextSequence: session.nextSequenceIndex, state: session.runState,
                originalSlot: originalHandoff,
                stale: AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session),
                source: source, reference: historyReference, budget: budget
            )
            let carrier: AgentProviderHandover.Carrier? = switch selectedMode {
            case .history: result.full
            case .newestTurns: result.recent
            case .summary:
                try generatedSummaryText.map {
                    try AgentProviderHandover.summary($0, of: result.projection, source: source, historyReference: historyReference)
                }
            }
            guard let carrier, budget.fits(carrier) else { return nil }
            let rendered = await Task.detached(priority: .userInitiated) { AgentProviderHandover.render(carrier) }.value
            return (rendered, result.cutoff, revision)
        } catch {
            return nil
        }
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
            let (projection, cutoff) = try providerSwitchProjection(
                transcript: transcript, items: items, nextSequence: nextSequence,
                state: state, originalSlot: originalSlot, stale: stale
            )
            let full = AgentProviderHandover.history(projection, source: source, historyReference: reference)
            let recent = AgentProviderHandover.newestCompleteTurns(projection, source: source, historyReference: reference, budget: budget)
            let words = AgentProviderHandover.summaryWordLimit(for: projection, source: source, historyReference: reference, budget: budget)
            return (projection, full, recent, words, cutoff)
        }.value
    }

    /// Synchronous and value-only: callers run it off the actor.
    private nonisolated static func providerSwitchProjection(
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
