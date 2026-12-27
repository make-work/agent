import CryptoKit
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Frozen payload construction and configured-creation stamps. Provider coordinators and
/// presentation objects do not participate in serializing a session's owned state.
@AgentSessionActor
package enum AgentSessionPayloadBuilder {
    package enum ConfigurationEncodingError: LocalizedError {
        case invalidJSONObject

        package var errorDescription: String? {
            switch self {
            case .invalidJSONObject:
                "The prepared session could not be encoded as a configuration object."
            }
        }
    }

    package static func queuedDrafts(_ session: AgentTabSession) -> [AgentQueuedDraft]? {
        let entries = session.composerState.recoveredQueue + session.pendingInstructions.compactMap { instruction -> AgentQueuedDraft? in
            guard let fence = instruction.stopFence, fence.binding == session.persistentSessionBindingIdentity else { return nil }
            return AgentQueuedDraft(instruction)
        } + session.directFollowUpDrafts
        return entries.isEmpty ? nil : entries
    }

    /// A message on its way out stays in the saved queue until the saved transcript has its row.
    private static func savedQueue(_ session: AgentTabSession, beside transcript: AgentTranscript?) -> [AgentQueuedDraft]? {
        let sending = session.composerState.dispatching.filter { instruction in
            instruction.stopFence?.binding == session.persistentSessionBindingIdentity
                && instruction.queuedTurn.map { transcript?.hasRequest($0.id) == true } != true
        }
        let entries = sending.compactMap(AgentQueuedDraft.init) + (queuedDrafts(session) ?? [])
        return entries.isEmpty ? nil : entries
    }

    /// A new start must save "sending" before it can write, so only an ended run attempt saves "ready" again.
    private static func savedProviderSwitchDelivery(_ session: AgentTabSession) -> AgentProviderSwitchDelivery? {
        session.pendingHandoff.providerSwitchDispatch?.runOwnership == nil
            ? session.pendingHandoff.providerSwitchDelivery
            : AgentSessionLinkDeliveryReadiness.providerSwitchDelivery(session)
    }

    package static func makePayload(
        session: AgentTabSession, sessionID: UUID, workspaceID: UUID,
        name: String, snapshot: AgentPersistableTranscriptSnapshot
    ) -> AgentSession {
        var agentSession = AgentSession(
            id: sessionID,
            workspaceID: workspaceID,
            composeTabID: session.tabID,
            name: name,
            items: [],
            transcript: snapshot.transcript,
            itemCount: snapshot.canonicalVisibleRowCount,
            transcriptProjectionCounts: snapshot.projectionCounts,
            lastUserMessageAt: snapshot.lastUserMessageAt,
            agentKind: session.selectedAgent.rawValue,
            agentModel: session.selectedModelRaw,
            agentReasoningEffort: session.persistedReasoningEffortRaw,
            acpModelParameterSelections: session.acpModelParameterSelections,
            lastRunState: session.runState.rawValue,
            originWorkflowID: session.originWorkflowID,
            originWorkflowDisplayName: session.originWorkflowDisplayName,
            lastRunStartedAt: session.lastRunStartedAt,
            providerSessionID: session.providerSessionID,
            providerCleanupHandle: ProviderConversationCleanupHandle.resolved(
                provider: session.selectedAgent.rawValue,
                explicit: session.providerCleanupHandle,
                providerSessionID: session.providerSessionID,
                codexConversationID: session.codexConversationID,
                codexRolloutPath: session.codexRolloutPath
            ),
            subscriptionAccountBinding: session.subscriptionAccountBinding,
            autoEditEnabled: persistedAutoEditEnabled(session),
            autoWakeOnOversightUpdates: session.oversight.autoWakeOnUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: session.oversight.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: session.oversight.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: session.oversight.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: session.oversight.periodicIdleWakeEnabled,
            periodicIdleWakeAllowsStandalone: session.oversight.periodicIdleWakeAllowsStandalone ? true : nil,
            periodicIdleWakeIntervalSeconds: session.oversight.periodicIdleWakeIntervalSeconds,
            providerTokenUsageByTurn: session.providerTokenUsageByTurn,
            automationTurnAudit: session.automationTurnAudit,
            parentSessionID: session.parentSessionID,
            createdByOverseerSessionID: session.createdByOverseerSessionID,
            ownedSubagentOf: session.ownedSubagentOf,
            organizationalParentID: session.organizationalParentID,
            delegationScopeID: session.delegationScopeID,
            pendingHandoffProviderSwitchDelivery: savedProviderSwitchDelivery(session),
            pendingHandoffPayload: session.pendingHandoff.payload,
            pendingHandoffAwaitsLocalClaudeOverflowInput: session.pendingHandoff.awaitsLocalClaudeOverflowInput ? true : nil,
            pendingHandoffCreatedAt: session.pendingHandoff.createdAt,
            pendingHandoffSourceItemID: session.pendingHandoff.sourceItemID,
            pendingHandoffDefersProviderLockUntilSend: session.pendingHandoff.defersProviderLockUntilSend,
            pendingHandoffExecutionLocationFailure: session.pendingHandoff.executionLocationFailure,
            selfCompactState: session.selfCompactState.active == nil && session.selfCompactState.latest == nil
                ? nil : session.selfCompactState,
            isMCPOriginated: session.isMCPOriginated,
            worktreeBindings: session.worktreeBindings,
            worktreeMergeOperations: session.worktreeMergeOperations
        )
        if session.storageCache == nil { session.storageCache = AgentToolResultPersistencePolicy.StorageCache() }
        agentSession.storageCache = session.storageCache
        agentSession.pendingComposerQueueRecovery = savedQueue(session, beside: snapshot.transcript)
        saveUnwrittenMapSteers(session, in: &agentSession)
        applyCodexPersistence(from: session, to: &agentSession)
        return agentSession
    }

    /// Only the live transcript shows optimistic Map rows. A restart returns their text for review.
    private static func saveUnwrittenMapSteers(_ session: AgentTabSession, in payload: inout AgentSession) {
        var pending = session.pendingACPSteeringInstructions
        if let batch = session.acpSteeringAttemptLedger?.inFlight, !batch.writeReceipt.hasWriteAdmission {
            pending += batch.entries
        }
        var ids = Set(pending.compactMap { entry in
            entry.runtimeInputAdmission?.externalInputFence == nil ? nil : entry.managed?.attributedItemID
        })
        guard !ids.isEmpty, var transcript = payload.transcript, let counts = payload.transcriptProjectionCounts else { return }
        var drafts: [AgentQueuedDraft] = []
        var visible = 0
        for index in transcript.turns.indices.reversed() {
            guard let request = transcript.turns[index].request, ids.remove(request.id) != nil,
                  let draft = request.toItem().agentsMapDraft else { continue }
            drafts.append(draft)
            if transcript.turns[index].retentionTier != .archived { visible += 1 }
            if transcript.turns[index].hasOnlyItsRequest {
                transcript.turns.remove(at: index)
            } else {
                transcript.turns[index].request = nil
            }
            if ids.isEmpty { break }
        }
        guard !drafts.isEmpty else { return }
        payload.pendingComposerQueueRecovery = Array(drafts.reversed()) + (payload.pendingComposerQueueRecovery ?? [])
        payload.transcript = transcript
        payload.lastUserMessageAt = AgentTranscriptIO.lastUserInteractionDate(in: transcript)
        payload.transcriptProjectionCounts = .init(
            canonicalVisibleRowCount: counts.canonicalVisibleRowCount - drafts.count,
            defaultPresentedRowCount: counts.defaultPresentedRowCount - visible
        )
        payload.itemCount = payload.transcriptProjectionCounts?.canonicalVisibleRowCount
    }

    /// Owned children can be restored outside MCP control. The forced runtime value is not
    /// their user preference, including during archive's required save.
    private static func persistedAutoEditEnabled(_ session: AgentTabSession) -> Bool {
        guard session.ownedSubagentOf != nil, let context = session.mcpControlContext,
              context.forceAutoEditEnabled else { return session.autoEditEnabled }
        return context.autoEditEnabledBeforeOverride
    }

    /// Freeze the actual initial payload. Write bookkeeping is excluded; unordered UUID targets
    /// are normalized. The receipt pins this payload; post-write checks separately cover runtime
    /// configuration and the existing transcript/persistence source revisions.
    package static func creationConfigurationStamp(for payload: AgentSession) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var object = try JSONSerialization.jsonObject(with: encoder.encode(payload)) as? [String: Any] else {
            throw ConfigurationEncodingError.invalidJSONObject
        }
        object.removeValue(forKey: "savedAt")
        object.removeValue(forKey: "fileURL")
        if let targets = object["agentSessionLinkAutoWakeTargetSessionIDs"] as? [String] {
            object["agentSessionLinkAutoWakeTargetSessionIDs"] = targets.sorted()
        }
        let canonical = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Data(SHA256.hash(data: canonical))
    }

    /// Source revision fences protect the transcript. Explicitly reread persisted configuration
    /// after the writer awaits, since ordinary UI property setters do not all advance that revision.
    package static func refreshCreationConfiguration(from session: AgentTabSession, name: String, payload: inout AgentSession) {
        payload.name = name
        payload.agentKind = session.selectedAgent.rawValue
        payload.agentModel = session.selectedModelRaw
        payload.agentReasoningEffort = session.persistedReasoningEffortRaw
        payload.acpModelParameterSelections = ACPModelParameterSelection.normalized(session.acpModelParameterSelections)
        payload.lastRunState = session.runState.rawValue
        payload.providerSessionID = session.providerSessionID
        payload.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
            provider: session.selectedAgent.rawValue, explicit: session.providerCleanupHandle,
            providerSessionID: session.providerSessionID, codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        payload.autoEditEnabled = persistedAutoEditEnabled(session)
        payload.autoWakeOnOversightUpdates = session.oversight.autoWakeOnUpdates
        payload.agentSessionLinkAutoWakeTargetSessionIDs = session.oversight.autoWakeTargetSessionIDs
        payload.routineWakeIntervalEnabled = session.oversight.routineWakeIntervalEnabled
        payload.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(session.oversight.routineWakeIntervalSeconds)
        payload.periodicIdleWakeEnabled = session.oversight.periodicIdleWakeEnabled
        payload.periodicIdleWakeAllowsStandalone = session.oversight.periodicIdleWakeAllowsStandalone ? true : nil
        payload.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(session.oversight.periodicIdleWakeIntervalSeconds)
        payload.parentSessionID = session.parentSessionID
        payload.createdByOverseerSessionID = session.createdByOverseerSessionID
        payload.ownedSubagentOf = session.ownedSubagentOf
        payload.organizationalParentID = session.organizationalParentID
        payload.delegationScopeID = session.delegationScopeID
        payload.isMCPOriginated = session.isMCPOriginated
        payload.pendingComposerQueueRecovery = savedQueue(session, beside: payload.transcript)
        payload.originWorkflowID = session.originWorkflowID
        payload.originWorkflowDisplayName = session.originWorkflowDisplayName
        payload.lastRunStartedAt = session.lastRunStartedAt
        payload.worktreeBindings = session.worktreeBindings
        payload.worktreeMergeOperations = session.worktreeMergeOperations
        payload.pendingHandoffProviderSwitchDelivery = savedProviderSwitchDelivery(session)
        payload.pendingHandoffPayload = session.pendingHandoff.payload
        payload.pendingHandoffAwaitsLocalClaudeOverflowInput = session.pendingHandoff.awaitsLocalClaudeOverflowInput ? true : nil
        payload.pendingHandoffCreatedAt = session.pendingHandoff.createdAt
        payload.pendingHandoffSourceItemID = session.pendingHandoff.sourceItemID
        payload.pendingHandoffDefersProviderLockUntilSend = session.pendingHandoff.defersProviderLockUntilSend
        payload.pendingHandoffExecutionLocationFailure = session.pendingHandoff.executionLocationFailure
        applyCodexPersistence(from: session, to: &payload)
    }

    package static func applyCodexPersistence(
        from session: AgentTabSession,
        to agentSession: inout AgentSession
    ) {
        agentSession.codexConversationID = session.codexConversationID
        agentSession.codexRolloutPath = session.codexRolloutPath
        agentSession.codexInstructionMode = session.codexInstructionMode
        agentSession.providerCleanupHandle = ProviderConversationCleanupHandle.resolved(
            provider: session.selectedAgent.rawValue,
            explicit: session.providerCleanupHandle,
            providerSessionID: session.providerSessionID,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        )
        agentSession.codexModel = session.codexModel
        agentSession.codexReasoningEffort = session.codexReasoningEffort
        agentSession.codexContextWindowSelection = session.codexContextWindowSelectionRaw
        agentSession.codexWindowResumeThreadID = session.codexWindowResumeThreadID
        agentSession.codexContextWindow = session.codexContextUsage?.modelContextWindow
        agentSession.contextWindowCapacity = session.contextWindowCapacity
        agentSession.claudeWakeCompactionSpentConversation = session.claudeWakeCompactionSpentConversation
        agentSession.codexLastTotalTokens = session.codexContextUsage?.lastTotalTokens
        agentSession.codexTotalTotalTokens = session.codexContextUsage?.totalTotalTokens
    }
}

package struct AgentPersistableTranscriptSnapshot {
    package let transcript: AgentTranscript
    package let projectionCounts: AgentTranscriptProjectionCounts
    package let canonicalVisibleRowCount: Int
    package let lastUserMessageAt: Date?

    package init(
        transcript: AgentTranscript,
        projectionCounts: AgentTranscriptProjectionCounts,
        canonicalVisibleRowCount: Int,
        lastUserMessageAt: Date?
    ) {
        self.transcript = transcript
        self.projectionCounts = projectionCounts
        self.canonicalVisibleRowCount = canonicalVisibleRowCount
        self.lastUserMessageAt = lastUserMessageAt
    }
}
