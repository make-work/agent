import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime

extension AgentPersistentBindingTransitionToken {
    @AgentSessionActor
    func matches(_ session: AgentTabSession) -> Bool {
        session.tabID == tabID && ObjectIdentifier(session) == sessionIdentity
            && session.persistentSessionBindingIdentity == binding
            && session.bindingTransitionGeneration == transitionGeneration
            && session.sourceItemsRevision == sourceItemsRevision
    }
}

struct AgentPersistedHydrationCommitToken: Equatable {
    let transition: AgentPersistentBindingTransitionToken
    let requestedSessionID: UUID
}

/// Reads and commits persisted payloads for an exact runtime incarnation. Optional display
/// updates pass through the presentation owner; no attached UI is needed to earn readiness.
@AgentSessionActor
enum AgentSessionHydrationRuntime {
    /// An operation-local capture made before reading storage. A binding token alone survives
    /// removal/reacquisition of the same object; the existing writer incarnation does not.
    @AgentSessionActor
    struct Attempt {
        let writer: AgentSessionRuntimeStore.Writer
        let transition: AgentPersistentBindingTransitionToken

        static func capture(
            _ session: AgentTabSession,
            in scope: AgentSessionRuntimeStore.Scope,
            transition: AgentPersistentBindingTransitionToken
        ) -> Attempt? {
            guard let binding = transition.binding,
                  let workspaceID = binding.workspaceID,
                  case let .unique(writer) = scope.resolveWriter(sessionID: binding.sessionID, expectedWorkspaceID: workspaceID),
                  writer.scope === scope, writer.session === session
            else { return nil }
            let attempt = Self(writer: writer, transition: transition)
            return attempt.ownsBinding ? attempt : nil
        }

        /// Revision drift is classified separately, and field application itself advances the
        /// revision. Neither permits an old operation to acquire a successor's writer.
        var ownsBinding: Bool {
            let session = writer.session
            return writer.isCurrent && !writer.scope.isRetiring
                && session.tabID == transition.tabID
                && ObjectIdentifier(session) == transition.sessionIdentity
                && session.persistentSessionBindingIdentity == transition.binding
                && session.bindingTransitionGeneration == transition.transitionGeneration
        }

        var isCurrent: Bool {
            ownsBinding && transition.matches(writer.session)
        }
    }

    enum ReadOutcome {
        case payload(AgentSessionHydrationPayload)
        case missing
        case failed(Error)
        case cancelled(Error?)
        // Candidates only: the caller checks its exact load operation before settling.
        case sourceSuperseded
        case localProjection(Error?)
        case obsolete
    }

    /// Runs on the caller's task so cancellation retains the loader's existing meaning.
    /// Reading never grants readiness; the same writer must separately commit its outcome.
    static func read(
        _ request: AgentSessionHydrationRequest,
        attempt: Attempt,
        dataService: AgentSessionDataService
    ) async -> ReadOutcome {
        guard attempt.ownsBinding,
              request.tabID == attempt.transition.tabID,
              request.sessionID == attempt.transition.binding?.sessionID,
              request.workspace.id == attempt.writer.identity.workspaceID
        else { return .obsolete }
        do {
            let payload = try await dataService.preparePersistedHydration(request)
            guard attempt.ownsBinding else { return .obsolete }
            // Revision drift is interpreted before cancellation/nil. A cancelled drift keeps
            // the local projection without manufacturing a terminal restoration proof.
            guard attempt.isCurrent else {
                return Task.isCancelled ? .localProjection(nil) : .sourceSuperseded
            }
            guard !Task.isCancelled else { return .cancelled(nil) }
            return payload.map(ReadOutcome.payload) ?? .missing
        } catch {
            print("[AgentSessionHydrationRuntime] Failed to load session: \(error)")
            guard attempt.ownsBinding else { return .obsolete }
            guard attempt.isCurrent else { return .localProjection(error) }
            return error is CancellationError || Task.isCancelled ? .cancelled(error) : .failed(error)
        }
    }

    /// Commits only the original writer's terminal proof, before its compatibility latch.
    /// Source supersession also requires the caller's exact load operation. When presented,
    /// the corresponding presentation attempt must still be current.
    @discardableResult
    static func settleTerminal(_ attempt: Attempt, reason: AgentSessionRestorationReadiness.Failure) -> Bool {
        let canSettle = reason == .sourceRevisionSuperseded
            ? attempt.ownsBinding && !attempt.isCurrent
            : attempt.isCurrent
        guard canSettle else { return false }
        let session = attempt.writer.session
        session.recordRestorationTerminal(reason)
        session.hasLoadedPersistedState = true
        attempt.writer.scope.drafts.takeUnsentText(for: session)
        return true
    }

    /// Evidence of a full field application, qualified to one binding. Callers finish
    /// synchronous provider repairs before publishing readiness through the existing authority.
    struct AppliedPayload {
        fileprivate let attempt: Attempt
        fileprivate let recoveredQueueEntries: [AgentQueuedDraft]

        @AgentSessionActor
        @discardableResult
        func commitReadiness() -> Bool {
            guard attempt.ownsBinding else { return false }
            let session = attempt.writer.session
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            guard session.qualifiedRestorationReadiness.isAuthoritative else { return false }
            session.hasLoadedPersistedState = true
            let scope = attempt.writer.scope
            if !recoveredQueueEntries.isEmpty,
               recoveredQueueEntries.allSatisfy({ $0.queuedID == nil }),
               let recoveredDraft = session.composerState.unsentDraft
            {
                let workspaceID = attempt.writer.identity.workspaceID
                if scope.drafts.unsentTextStore.isRead(workspaceID) {
                    scope.drafts.unsentTextStore.drop(session.tabID, in: workspaceID) { entry in
                        entry.owner == nil && entry.draft.queuedID == nil && entry.draft == recoveredDraft
                    }
                }
            }
            scope.drafts.takeUnsentText(for: session)
            if !recoveredQueueEntries.isEmpty,
               !session.composerState.recoveredQueue.isEmpty,
               attempt.ownsBinding,
               !scope.isRetiring
            {
                AgentSessionHydrationRuntime.scheduleRecoveredQueueHandoffIfStoreOpen(
                    attempt: attempt,
                    recoveredEntries: recoveredQueueEntries
                )
            }
            scope.persistence.savePendingName(for: session)
            scope.installedInteractions?.adoptReadyApprovalPayload(for: session)
            if attempt.ownsBinding, session.oversight.periodicIdleWakeEnabled || session.wantsOracleWake(),
               let runtime = scope.linkExecution,
               let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID)
            {
                runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
            }
            return true
        }
    }

    private struct PersistedDraftSignature: Equatable {
        let text: String
        let attachments: [AgentFileAttachment]
        let tags: [AgentTaggedFileAttachment]
        let workflowID: String?
        let workflowName: String?

        init(_ draft: AgentQueuedDraft) {
            text = draft.text
            attachments = draft.attachments
            tags = draft.tags
            workflowID = draft.workflowID
            workflowName = draft.workflowName
        }
    }

    #if DEBUG
        static var test_activeRecoveredQueueHandoffTask: Task<Bool, Never>?
    #endif

    /// Starts the one-time handoff from the chat file's `pendingComposerQueueRecovery` into
    /// `AgentUnsentTextStore` when the workspace's unsent-text store is open. Cold background
    /// targets without an opened unsent-text store keep `recoveredQueue` on the chat untouched.
    private static func scheduleRecoveredQueueHandoffIfStoreOpen(
        attempt: Attempt,
        recoveredEntries: [AgentQueuedDraft]
    ) {
        let scope = attempt.writer.scope
        let session = attempt.writer.session
        let drafts = scope.drafts
        let store = drafts.unsentTextStore
        let workspaceID = attempt.writer.identity.workspaceID
        let tabID = session.tabID
        guard session.pendingInstructions.isEmpty,
              let draft = session.composerState.unsentDraft
        else { return }
        if !store.hasRecordedInput(for: tabID, in: workspaceID) {
            store.record(draft, for: tabID, in: workspaceID, by: drafts, shownIn: session)
        }
        guard store.hasRecordedInput(for: tabID, in: workspaceID) else { return }
        let task = Task {
            await handoffRecoveredQueueToUnsentText(
                attempt: attempt,
                recoveredEntries: recoveredEntries
            )
        }
        #if DEBUG
            test_activeRecoveredQueueHandoffTask = task
        #else
            _ = task
        #endif
    }

    /// Two-step crash-safe handoff on open: persist the recovered composer state in
    /// `UnsentText.json`, verify the write hit disk, then clear `recoveredQueue` and save the chat.
    @discardableResult
    static func handoffRecoveredQueueToUnsentText(
        attempt: Attempt,
        recoveredEntries: [AgentQueuedDraft]
    ) async -> Bool {
        let scope = attempt.writer.scope
        let session = attempt.writer.session
        let drafts = scope.drafts
        let store = drafts.unsentTextStore
        let workspaceID = attempt.writer.identity.workspaceID
        let tabID = session.tabID
        guard attempt.ownsBinding, !scope.isRetiring,
              session.pendingInstructions.isEmpty,
              !session.composerState.recoveredQueue.isEmpty,
              let initialDraft = session.composerState.unsentDraft
        else { return false }

        let dedupID = recoveredEntries.compactMap(\.queuedID).first

        func recordForHandoff(_ draft: AgentQueuedDraft) -> Bool {
            var candidate = draft
            if let dedupID {
                candidate.queuedID = dedupID
                store.drop(tabID, in: workspaceID) {
                    $0.owner === drafts && ($0.draft.queuedID == nil || $0.draft.queuedID == dedupID)
                }
            }
            store.record(candidate, for: tabID, in: workspaceID, by: drafts, shownIn: session)
            return store.hasRecordedInput(for: tabID, in: workspaceID)
        }

        func restorePlainEntryIfNeeded() async {
            guard let dedupID else { return }
            store.drop(tabID, in: workspaceID) { $0.draft.queuedID == dedupID }
            if attempt.ownsBinding, !scope.isRetiring {
                drafts.composerInputChanged(session)
            }
            await store.synchronize(workspaceID)
        }

        func completePlainEntryAfterHandoff() async {
            guard let dedupID else { return }
            store.completeRecoveredTakeover([dedupID], for: tabID, in: workspaceID)
            if attempt.ownsBinding, !scope.isRetiring {
                drafts.composerInputChanged(session)
            }
            await store.synchronize(workspaceID)
        }

        var persistedDraft = initialDraft
        guard recordForHandoff(persistedDraft) else { return false }

        // Retry once if the user edited the composer while the initial UnsentText.json write ran.
        for _ in 0 ..< 2 {
            await store.synchronize(workspaceID)
            guard attempt.ownsBinding, !scope.isRetiring else { return false }
            guard let unsentURL = await unsentTextFileURL(workspaceID: workspaceID, scope: scope) else {
                await restorePlainEntryIfNeeded()
                return false
            }
            let signature = PersistedDraftSignature(persistedDraft)
            let onDisk = await Task.detached(priority: .utility) {
                Self.unsentTextFileContains(signature, tabID: tabID, at: unsentURL)
            }.value
            guard onDisk else {
                await restorePlainEntryIfNeeded()
                return false
            }
            guard attempt.ownsBinding, !scope.isRetiring, session.pendingInstructions.isEmpty else {
                await restorePlainEntryIfNeeded()
                return false
            }
            guard !session.composerState.recoveredQueue.isEmpty else {
                if let dedupID {
                    store.drop(tabID, in: workspaceID) { $0.draft.queuedID == dedupID }
                    await store.synchronize(workspaceID)
                }
                return false
            }
            guard let currentDraft = session.composerState.unsentDraft else {
                if let dedupID {
                    store.drop(tabID, in: workspaceID) { $0.draft.queuedID == dedupID }
                    await store.synchronize(workspaceID)
                }
                return false
            }
            if currentDraft == persistedDraft {
                drafts.suppressingComposerInputChanges(for: tabID) {
                    session.composerState.recoveredQueue.removeAll()
                }
                session.isDirty = true
                await scope.persistence.flushSave(for: tabID)
                if attempt.ownsBinding, !scope.isRetiring, session.isDirty {
                    scope.persistence.scheduleSave(for: session)
                }
                await completePlainEntryAfterHandoff()
                return true
            }
            persistedDraft = currentDraft
            guard recordForHandoff(persistedDraft) else {
                await restorePlainEntryIfNeeded()
                return false
            }
        }
        await restorePlainEntryIfNeeded()
        return false
    }

    private static func unsentTextFileURL(
        workspaceID: UUID,
        scope: AgentSessionRuntimeStore.Scope
    ) async -> URL? {
        guard let composition = scope.persistence.composition,
              !composition.isSuppressed(),
              let workspace = await composition.readWorkspace(withID: workspaceID),
              !workspace.isEphemeral
        else { return nil }
        return WorkspaceSessionLocation(
            workspace,
            root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).directory.appendingPathComponent(AgentUnsentTextStore.filename)
    }

    private nonisolated static func unsentTextFileContains(
        _ signature: PersistedDraftSignature,
        tabID: UUID,
        at url: URL
    ) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: data),
              let entries = saved[tabID.uuidString]
        else { return false }
        return entries.contains { PersistedDraftSignature($0) == signature }
    }

    struct Selection: Equatable {
        let agent: AgentProviderKind
        let modelRaw: String
        let explicitReasoningEffortRaw: String?
    }

    nonisolated static func selection(
        for payload: AgentSessionHydrationPayload,
        availability: AgentModelCatalog.AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]?
    ) -> Selection {
        let persisted = payload.persistedSession
        let agent = payload.normalizedSelection.agent
        var model = payload.normalizedSelection.modelRaw
        var effort: String?
        if agent == .codexExec,
           let raw = persisted.agentModel, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            model = AgentCodexSelectionPolicy.normalizedModelRaw(from: raw)
            effort = CodexReasoningEffort.parse(persisted.agentReasoningEffort)?.rawValue
                ?? CodexModelSpecifier(raw: raw).reasoningEffort?.rawValue
        }
        // A provider that is switched off has no valid models. Its chats keep what they saved.
        if agent.switchedOffMessage == nil,
           !AgentModelCatalog.isValid(rawModel: model, for: agent, availability: availability, codexDynamicModels: codexDynamicModels)
        {
            model = AgentModelCatalog.defaultModelRaw(for: agent, availability: availability, codexDynamicModels: codexDynamicModels)
        }
        return .init(agent: agent, modelRaw: model, explicitReasoningEffortRaw: effort)
    }

    /// Commits an app-composed hydration through its original writer. Provider repair owners
    /// remain concrete dependencies; presentation is optional and cannot grant readiness.
    /// The cold saved-target loader deliberately keeps its separate apply/readiness path.
    @discardableResult
    static func commit(
        _ payload: AgentSessionHydrationPayload,
        attempt: Attempt,
        selection: Selection,
        codexPolicy: AgentCodexSelectionPolicy,
        indexedPlacement: AgentSessionIndexEntry?,
        codex: CodexAgentModeCoordinator,
        claude: ClaudeAgentModeCoordinator,
        availableWorkflows: [AgentWorkflowDefinition]? = nil
    ) -> Bool {
        let scope = attempt.writer.scope
        let session = attempt.writer.session
        guard let applied = apply(
            payload, attempt: attempt, selection: selection, codexPolicy: codexPolicy,
            indexedPlacement: indexedPlacement, usage: scope.usage, availableWorkflows: availableWorkflows
        ) else { return false }
        // Field application advances the source revision. Subsequent stages must check the
        // incarnation/binding, not the pre-application source revision. Recheck after each
        // synchronous external callback; this does not fence mutations inside those owners.
        guard attempt.ownsBinding else { return false }
        scope.attachments.repairRetainedAttachmentPathsAfterHydration(session, sessionID: payload.sessionID)
        guard attempt.ownsBinding else { return false }
        scope.presentation.hydrationProjected(session, event: .sortDate(payload.lastUserMessageAt))
        guard attempt.ownsBinding else { return false }
        if session.selectedAgent == .codexExec {
            codex.reconcilePersistedCodexCommandStatusIfNeeded(session: session)
        }
        guard attempt.ownsBinding else { return false }
        scope.presentation.hydrationProjected(session, event: .restored(payload.restoredIndexEntry))
        guard attempt.ownsBinding else { return false }
        if payload.needsReloadMigrationSave { scope.persistence.scheduleSave(for: session) }
        guard applied.commitReadiness() else { return false }
        if attempt.ownsBinding, session.selectedAgent.usesClaudeTooling {
            _ = claude.currentClaudeEffortLevel(for: session)
        }
        return true
    }

    static func restoreLinkState(from persisted: AgentSession, to session: AgentTabSession) {
        session.oversight.autoWakeOnUpdates = persisted.autoWakeOnOversightUpdates
        session.oversight.autoWakeTargetSessionIDs = persisted.agentSessionLinkAutoWakeTargetSessionIDs
        session.oversight.routineWakeIntervalEnabled = persisted.routineWakeIntervalEnabled
        session.oversight.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(persisted.routineWakeIntervalSeconds)
        session.oversight.periodicIdleWakeEnabled = persisted.periodicIdleWakeEnabled
        session.oversight.periodicIdleWakeAllowsStandalone = persisted.periodicIdleWakeAllowsStandalone == true
        session.oversight.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(persisted.periodicIdleWakeIntervalSeconds)
    }

    static func restoreCodexMetadata(from persisted: AgentSession, to session: AgentTabSession) {
        if persisted.codexConversationID == nil || session.codexConversationID != persisted.codexConversationID || session.codexRolloutPath != persisted.codexRolloutPath {
            session.clearCodexConversationIdentity()
        }
        session.codexConversationID = persisted.codexConversationID
        session.codexRolloutPath = persisted.codexRolloutPath
        session.codexInstructionMode = persisted.codexInstructionMode
        session.codexContextWindowSelectionRaw = persisted.codexContextWindowSelection
        session.codexWindowResumeThreadID = session.matchingCodexWindowResumeThreadID(persisted.codexWindowResumeThreadID)
        session.subscriptionAccountBinding = persisted.subscriptionAccountBinding
        session.providerCleanupHandle = persisted.resolvedProviderCleanupHandle
        session.codexModel = persisted.codexModel
        session.codexReasoningEffort = persisted.codexReasoningEffort
        session.codexContextUsage = AgentContextUsage(
            modelContextWindow: persisted.codexContextWindow,
            lastTotalTokens: persisted.codexLastTotalTokens,
            totalTotalTokens: persisted.codexTotalTotalTokens
        )
        if session.selectedAgent == .codexExec {
            session.codexNeedsReconnect = persisted.codexConversationID != nil || persisted.codexRolloutPath != nil
        }
    }

    @discardableResult
    static func apply(
        _ payload: AgentSessionHydrationPayload,
        attempt: Attempt,
        selection: Selection,
        codexPolicy: AgentCodexSelectionPolicy,
        indexedPlacement: AgentSessionIndexEntry?,
        usage: AgentSessionUsageRuntime,
        availableWorkflows: [AgentWorkflowDefinition]? = nil
    ) -> AppliedPayload? {
        let session = attempt.writer.session
        let expected = attempt.transition
        guard attempt.isCurrent,
              expected.binding?.sessionID == payload.sessionID,
              payload.persistedSession.id == payload.sessionID,
              expected.binding?.workspaceID.map({ $0 == payload.sourceWorkspaceID }) ?? true,
              payload.persistedSession.workspaceID.map({ $0 == payload.sourceWorkspaceID }) ?? true
        else { return nil }
        let persisted = payload.persistedSession
        session.setItemsSilently(payload.canonicalLiveItems, reason: .persistedSessionHydration)
        // Replacement may sanitize raw tool payloads. There is no suspension or competing
        // writer between it and this application of the matching prepared transcript.
        // The prepared presentation was built from the restored fields and the import policy,
        // not from the session's pre-hydration fields. A later mutation invalidates this proof.
        let preparedSyncState: AgentDerivedTranscriptSyncState? = if payload.canReusePreparedTranscript {
            .init(
                sourceItemsRevision: session.sourceItemsRevision,
                nextSequenceIndex: payload.transcript.nextSequenceIndex,
                runState: payload.normalizedRunState,
                selectedAgent: payload.normalizedSelection.agent,
                hidePendingQuestionToolCall: payload.preparedWithPendingQuestionUI
            )
        } else {
            nil
        }
        AgentSessionTranscriptRuntime.apply(
            payload.builtPresentation,
            preparedHydrationSyncState: preparedSyncState,
            to: session
        )
        if !payload.canReusePreparedTranscript { session.derivedTranscriptSyncState = nil }
        session.hasSentFirstMessage = payload.transcript.turns.contains { $0.request != nil }
        session.parentSessionID = persisted.parentSessionID
        session.createdByOverseerSessionID = persisted.createdByOverseerSessionID
        session.ownedSubagentOf = persisted.ownedSubagentOf
        // The index wins when placement changed while the payload was being read.
        session.organizationalParentID = indexedPlacement?.organizationalParentID ?? persisted.organizationalParentID
        session.delegationScopeID = indexedPlacement?.delegationScopeID ?? persisted.delegationScopeID
        session.isMCPOriginated = persisted.isMCPOriginated
        session.originWorkflowID = persisted.originWorkflowID
        session.originWorkflowDisplayName = persisted.originWorkflowDisplayName
        session.lastRunStartedAt = persisted.lastRunStartedAt
        session.worktreeBindings = persisted.worktreeBindings
        session.worktreeMergeOperations = persisted.worktreeMergeOperations
        session.nextSequenceIndex = payload.transcript.nextSequenceIndex
        session.lastActivityAt = persisted.savedAt
        session.lastUserMessageAt = payload.lastUserMessageAt
        session.selectedAgent = selection.agent
        session.selectedModelRaw = selection.modelRaw
        session.acpModelParameterSelections = persisted.acpModelParameterSelections
        session.transcriptAnalyticsSnapshot.selectedAgent = selection.agent
        session.autoEditEnabled = persisted.autoEditEnabled
        restoreLinkState(from: persisted, to: session)
        if selection.agent == .claudeCode,
           let pinned = ClaudeAgentModeCoordinator.validatedMCPPinnedEffort(
               modelRaw: selection.modelRaw, agentKind: selection.agent,
               pinnedEffortRaw: persisted.agentReasoningEffort
                   ?? ClaudeModelSpecifier(raw: selection.modelRaw).explicitEffortLevel?.rawValue,
               isMCPOriginated: persisted.isMCPOriginated
           )
        {
            session.selectedReasoningEffortRaw = pinned.rawValue
        } else if selection.agent == .codexExec {
            session.selectedModelRaw = AgentCodexSelectionPolicy.normalizedModelRaw(from: selection.modelRaw)
            session.selectedReasoningEffortRaw = codexPolicy.reasoningEffort(
                modelRaw: selection.modelRaw, explicitRaw: selection.explicitReasoningEffortRaw
            )?.rawValue
        } else {
            session.selectedReasoningEffortRaw = nil
        }
        // A pending seed approves an exact provider/model tuple, not the catalog fallback.
        if persisted.pendingHandoffProviderSwitchDelivery != nil,
           let rawAgent = persisted.agentKind, let agent = AgentProviderKind(rawValue: rawAgent),
           let model = persisted.agentModel, !model.isEmpty
        {
            session.selectedAgent = agent
            session.selectedModelRaw = model
        }
        session.runState = payload.normalizedRunState
        session.providerSessionID = persisted.providerSessionID
        session.providerCleanupHandle = persisted.resolvedProviderCleanupHandle
        session.providerTokenUsageByTurn = persisted.providerTokenUsageByTurn
        session.automationTurnAudit = persisted.automationTurnAudit
        session.pendingHandoff = .init(
            payload: persisted.pendingHandoffPayload, createdAt: persisted.pendingHandoffCreatedAt,
            sourceItemID: persisted.pendingHandoffSourceItemID,
            defersProviderLockUntilSend: persisted.pendingHandoffDefersProviderLockUntilSend,
            isStagedForSend: false,
            awaitsLocalClaudeOverflowInput: persisted.pendingHandoffAwaitsLocalClaudeOverflowInput == true && persisted.pendingHandoffPayload?.isEmpty == false,
            executionLocationFailure: persisted.pendingHandoffExecutionLocationFailure,
            providerSwitchDelivery: persisted.pendingHandoffProviderSwitchDelivery
        )
        restoreCodexMetadata(from: persisted, to: session)
        session.selfCompactState = persisted.selfCompactState ?? .init()
        session.selfCompactPersistenceWarning = persisted.selfCompactPersistenceWarning
        session.contextWindowCapacity = persisted.contextWindowCapacity
        session.claudeWakeCompactionSpentConversation = persisted.claudeWakeCompactionSpentConversation
        session.claudeAutoCompactWindowTokens = nil
        switch session.selectedAgent {
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            session.contextCompactedAt = session.providerTokenUsageByTurn.last(where: { $0.contextCompacted })?.timestamp
            if session.codexContextUsage?.lastTotalTokens == nil || session.contextCompactedAt != nil {
                let capacity = usage.claudeContextUsageEstimator.verifiedCapacity(reported: nil, session: session)
                let displayedWindow = session.codexContextUsage?.modelContextWindow ?? capacity
                if var rebuilt = AgentSessionUsageRuntime.contextUsageFromClaudeProviderTokens(
                    session.providerTokenUsageByTurn, modelContextWindow: capacity
                ) {
                    rebuilt.modelContextWindow = displayedWindow
                    session.codexContextUsage = rebuilt
                } else if !session.providerTokenUsageByTurn.isEmpty, let displayedWindow {
                    session.codexContextUsage = AgentContextUsage(modelContextWindow: displayedWindow, lastTotalTokens: nil, totalTotalTokens: nil)
                } else {
                    session.codexContextUsage = nil
                }
            }
        case .codexExec, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            break
        }
        session.contextUsageSnapshot = ContextUsageSnapshot.fromAgentContextUsage(
            session.codexContextUsage, source: .persistedTurns,
            confidence: session.codexContextUsage?.lastTotalTokens != nil ? .bestEffort : .inferred,
            compactedAt: session.contextCompactedAt
        )
        if payload.needsReloadMigrationSave { session.isDirty = true }
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling ? persisted.agentReasoningEffort : nil
        guard attempt.ownsBinding else { return nil }
        // A saved queue is editable recovery only. Reopening a session never schedules a send.
        var recoveredQueueEntries: [AgentQueuedDraft] = []
        if var entries = payload.persistedSession.pendingComposerQueueRecovery, !entries.isEmpty,
           session.pendingInstructions.isEmpty, session.composerState.recoveredQueue.isEmpty
        {
            let missing = payload.unavailableQueuedFiles
            if !missing.isEmpty {
                for index in entries.indices {
                    entries[index].removeUnavailableFiles(missing)
                }
                entries.removeAll { $0.text.isEmpty && $0.attachments.isEmpty && $0.tags.isEmpty && $0.workflowID == nil }
                session.attachmentNotice = (UUID(), "Could not restore \(missing.count) queued file(s). Reattach them before sending.")
                session.isDirty = true
            }
            let workflow: AgentWorkflowDefinition? = if entries.count == 1, session.selectedWorkflow == nil, let id = entries.first?.workflowID {
                {
                    let candidates = availableWorkflows ?? AgentWorkflowStore.sharedAllWorkflowsSnapshot()
                    return candidates.first { $0.id == id }
                }()
            } else {
                nil
            }
            guard attempt.writer.scope.drafts.restoreRejectedSubmission(
                session: session, draftText: entries.map { $0.reviewText(selecting: workflow?.id) }
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n"),
                attachments: entries.flatMap(\.attachments), taggedFiles: entries.flatMap(\.tags), workflow: workflow,
                workflowMutationGeneration: session.userWorkflowSelectionMutationGeneration,
                message: "Recovered queued messages for review"
            ), attempt.ownsBinding else { return nil }
            let returned = entries.indices.filter { entries[$0].pendingAgentsMapMessage == true }
            for index in returned {
                entries[index].pendingAgentsMapMessage = nil
            }
            session.composerState.recoveredQueue = entries
            recoveredQueueEntries = entries
            session.noteReturnedAgentsMapMessages(returned.count)
        }
        // No suspension separates currency verification and the full field application.
        // The caller retains this proof while completing synchronous provider repairs.
        return AppliedPayload(attempt: attempt, recoveredQueueEntries: recoveredQueueEntries)
    }
}
