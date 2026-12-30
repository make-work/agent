import CryptoKit
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentModeViewModel {
    typealias ProviderSwitchAdmission = AgentSessionHandoffRuntime.ProviderSwitchAdmission
    private typealias ProviderSwitchLiveness = @MainActor () -> Bool

    func providerSwitchTransitionAdmission(
        _ session: TabSession, ownsComposerClaim: Bool = false, resolvingHandoff: PendingHandoffState? = nil
    ) -> ProviderSwitchAdmission {
        guard let tabID = w25_tabID(for: session),
              let cache = runtimeHost.w25_cachedProviderSwitchTab(for: tabID),
              cache.sessionObjectID == ObjectIdentifier(session)
        else {
            return .hard(AgentSessionLinkSendFailure.endpointInvalidated.message)
        }
        if let resolvingHandoff, cache.sessionSnapshot.originalHandoff == resolvingHandoff {
            return ownsComposerClaim
                ? cache.resolvingTransitionAdmissionOwningClaim
                : cache.resolvingTransitionAdmission
        }
        return ownsComposerClaim
            ? cache.defaultTransitionAdmissionOwningClaim
            : cache.defaultTransitionAdmission
    }

    func providerSwitchTransitionBlocker(
        _ session: TabSession, ownsComposerClaim: Bool = false, resolvingHandoff: PendingHandoffState? = nil
    ) -> String? {
        switch providerSwitchTransitionAdmission(
            session, ownsComposerClaim: ownsComposerClaim, resolvingHandoff: resolvingHandoff
        ) {
        case .clear: return nil
        case let .hard(message): return message
        case let .forceable(cause):
            let name = w25_tabID(for: session).flatMap {
                runtimeHost.w25_cachedProviderSwitchTab(for: $0)?.selectedAgentDisplayName
            } ?? selectedAgent.displayName
            return cause.message(provider: name)
        }
    }

    enum ProviderSwitchDeadline: Hashable {
        case forcedStop, retirementTail, idleProbe, previewAugmentation
    }

    private func providerSwitchAwaitDeadline<Value: Sendable>(
        _ kind: ProviderSwitchDeadline, work: @escaping @MainActor () async -> Value
    ) async -> Value? {
        #if DEBUG
            let seconds = kind == .forcedStop || kind == .retirementTail
                ? test_providerSwitchStopDeadlineSeconds : AgentRunStopState.managedStopDeadlineSeconds
            let expiry = test_providerSwitchDeadlineGates[kind]
        #else
            let seconds = AgentRunStopState.managedStopDeadlineSeconds
            let expiry: (@Sendable () async -> Void)? = nil
        #endif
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
}

extension AgentModeViewModel {
    struct ProviderSwitchChoice {
        let mode: AgentProviderHandover.Mode
        var carrier: AgentProviderHandover.Carrier?
        var retainedPayload: String?
        var retainedOmissions: String?
        var unavailable: String?
        var hidden = false
        var bytes: Int {
            retainedPayload?.utf8.count ?? carrier?.utf8Bytes ?? 0
        }

        var label: String {
            switch mode { case .history: "Full history"
            case .newestTurns: "Recent turns"
            case .summary: "Summary" }
        }

        var omissions: String? {
            if retainedPayload != nil { return retainedOmissions }
            guard let carrier else { return nil }
            var parts: [String] = []
            if let range = carrier.omittedOlderTurns { parts.append("\(range.count) older turns") }
            if carrier.hasToolOutputOmission { parts.append("tool outputs") }
            if carrier.hasImageOmission { parts.append("images") }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    /// UI-only captured evidence. Neither its lifetime nor a completed projection authorizes a send.
    enum ProviderSwitchCursorParameterIntent {
        case select(ACPModelParameterSelection)
        case clear(ACPModelParameterIdentity)

        func applying(to selections: [ACPModelParameterSelection], model: String) -> [ACPModelParameterSelection]? {
            guard let parameters = ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: model) else { return nil }
            switch self {
            case let .select(selection):
                guard selection.providerID == .cursor,
                      selection.identity.canonicalBaseModelRaw == ACPModelParameterIdentity.canonicalBaseModelRaw(model, providerID: .cursor),
                      let definition = parameters.definition(configID: selection.configID), definition.kind == selection.kind,
                      definition.choice(matching: selection.valueRaw) != nil else { return nil }
                return ACPModelParameterSelection.normalized(selections + [selection])
            case let .clear(identity):
                guard identity.providerID == .cursor,
                      identity.canonicalBaseModelRaw == ACPModelParameterIdentity.canonicalBaseModelRaw(model, providerID: .cursor),
                      parameters.definition(kind: identity.kind) != nil else { return nil }
                return selections.filter { $0.identity != identity }
            }
        }
    }

    struct ProviderSwitchComposition: Equatable {
        let draft: String
        let workflow: AgentWorkflowDefinition?
        let workflowRevision: UInt64
        let computerUseArmed: Bool
        let includesInterview: Bool
        let interviewPreference: Bool
        let includeCleanupGuidance: Bool
        let images: [AgentFileAttachment]
        let taggedFiles: [AgentTaggedFileAttachment]

        var summaryContext: AgentSessionHandoffRuntime.ProviderSwitchSummaryContext {
            .init(
                interviewPreference: interviewPreference, includeCleanupGuidance: includeCleanupGuidance,
                computerUseArmed: computerUseArmed, images: images, taggedFiles: taggedFiles
            )
        }
    }

    private func providerSwitchComposition(
        _ snapshot: AgentSessionHandoffRuntime.ProviderSwitchSessionSnapshot,
        destination: AgentProviderKind
    ) -> ProviderSwitchComposition {
        .init(
            draft: snapshot.draftText.trimmingCharacters(in: .whitespacesAndNewlines),
            workflow: snapshot.selectedWorkflow, workflowRevision: snapshot.userWorkflowSelectionMutationGeneration,
            computerUseArmed: destination == .codexExec && snapshot.isCodexComputerUseArmed,
            includesInterview: interviewFirst && !snapshot.hasAssistantItem,
            interviewPreference: interviewFirst,
            includeCleanupGuidance: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance(),
            images: snapshot.pendingFileAttachments, taggedFiles: snapshot.pendingTaggedFileAttachments
        )
    }

    struct ProviderSwitchGeneratedSummary {
        let text: String
        let sourceRevision: Int
        let cutoff: UUID?
        let sourceProvider: String
        let sourceModel: String
    }

    struct ProviderSwitchPreview: Identifiable {
        let id: UUID
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        let workspaceID: UUID?
        let stopFence: AgentRunStartStopFence
        let sourceAgent: AgentProviderKind
        let sourceModel: String
        let sourceReasoningEffort: String?
        let sourceClaudeEffort: String?
        let source: AgentProviderHandover.Source?
        let originalHandoff: PendingHandoffState
        fileprivate let originalDescriptor: ProviderSwitchCarrierDescriptor?
        let destination: AgentProviderKind
        let model: String
        let cursorParameterIntent: ProviderSwitchCursorParameterIntent?
        let sourceParameters: [ACPModelParameterSelection]
        let composition: ProviderSwitchComposition
        var sourceRevision: Int
        var draftRevision: UInt64
        var instructions: [String]
        let instructionProvenance: [String]
        var cutoff: UUID?
        var projection: AgentProviderHandover.Projection?
        var budget: AgentProviderHandover.Budget?
        var historyReference: AgentProviderHandover.HistoryReference?
        var generatedSummary: ProviderSwitchGeneratedSummary?
        var choices: [ProviderSwitchChoice] = []
        var selected: AgentProviderHandover.Mode?
        var explicitSelection: AgentProviderHandover.Mode?
        var wordLimit: Int?
        var building = true
        var updated = false
        var failure: String?
        var generationItemID: UUID?
        var generationFinished = false
        @AgentSessionActor
        func matches(_ session: TabSession) -> Bool {
            let token = session.currentRestorationBindingToken
            return session.tabID == tabID && ObjectIdentifier(session) == sessionObjectID
                && token == binding
        }

        var isReview: Bool {
            originalHandoff.providerSwitchDelivery != nil
        }

        var chosen: ProviderSwitchChoice? {
            choices.first { $0.mode == selected }
        }

        fileprivate var hostIdentity: AgentSessionRuntimeHost.W25ProviderSwitchPreviewIdentity {
            .init(
                id: id,
                tabID: tabID,
                sessionObjectID: sessionObjectID,
                binding: binding,
                stopFence: stopFence,
                sourceAgent: sourceAgent,
                sourceModel: sourceModel,
                sourceReasoningEffort: sourceReasoningEffort,
                sourceClaudeEffort: sourceClaudeEffort,
                originalHandoff: originalHandoff,
                sourceParameters: sourceParameters,
                sourceRevision: sourceRevision,
                draftRevision: draftRevision,
                destination: destination,
                model: model,
                instructions: instructions,
                instructionProvenance: instructionProvenance,
                isReview: isReview
            )
        }
    }

    struct ProviderSwitchTarget {
        let id = UUID()
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        var destination: AgentProviderKind?

        func matches(_ cache: W25ProviderSwitchTabCache) -> Bool {
            cache.tabID == tabID && cache.sessionObjectID == sessionObjectID && cache.binding == binding
        }
    }

    func providerSwitchBannerProjection(forTabID tabID: UUID?) -> AgentSessionHandoffRuntime.ProviderSwitchBannerProjection? {
        guard let tabID,
              let cache = runtimeHost.w25_cachedProviderSwitchTab(for: tabID)
        else { return nil }
        let preparing = providerSwitchPreparation?.matches(cache) == true
        let isCompletingInBackground = providerSwitchMutation.map { mutation in
            mutation.tabID == tabID
                && mutation.sessionObjectID == cache.sessionObjectID
                && mutation.binding == cache.binding
                && mutation.previewID != providerSwitchPreview?.id
        } ?? false
        let showBackgroundFailureOutcome = providerSwitchBackgroundOutcome?.matches(cache) == true
        let isPreviewPresented = providerSwitchPreview.map { preview in
            preview.tabID == tabID
                && preview.sessionObjectID == cache.sessionObjectID
                && preview.binding == cache.binding
        } ?? false
        let canDiscard: Bool = if cache.hasPendingDelivery, let session = sessions[tabID] {
            providerSwitchDiscardBlocker(session) == nil
        } else {
            false
        }
        return AgentSessionHandoffRuntime.ProviderSwitchBannerProjection(
            tabID: tabID,
            binding: cache.binding,
            isCompletingInBackground: preparing || isCompletingInBackground,
            switchingTo: preparing ? providerSwitchPreparation?.destination?.displayName : nil,
            showBackgroundFailureOutcome: showBackgroundFailureOutcome,
            hasPendingDelivery: cache.hasPendingDelivery,
            handoverMode: cache.sessionSnapshot.handoverMode,
            isUnconfirmed: cache.isUnconfirmed,
            selectedAgentDisplayName: cache.selectedAgentDisplayName,
            canDiscard: canDiscard,
            hasMutationInFlight: preparing || providerSwitchMutation != nil,
            isPreviewPresented: isPreviewPresented,
            claudeOverflow: cache.claudeOverflow
        )
    }

    func isProviderSwitchPreviewPresented(forTabID tabID: UUID?) -> Bool {
        guard let tabID, let preview = providerSwitchPreview, preview.tabID == tabID,
              let snapshot = runtimeHost.w25_cachedTabSnapshot(for: tabID)
        else { return false }
        return snapshot.sessionObjectID == preview.sessionObjectID
            && snapshot.currentRestorationBindingToken == preview.binding
    }

    func providerSwitchIsCompletingInBackground(_ session: TabSession) -> Bool {
        guard let tabID = w25_tabID(for: session),
              sessions[tabID] === session else { return false }
        return providerSwitchBannerProjection(forTabID: tabID)?.isCompletingInBackground == true
    }

    /// UI-only interception. The shared picker/MCP selection predicate deliberately stays locked.
    func providerSwitchPickerRequiresPreview(_ agent: AgentProviderKind, session: TabSession) -> Bool {
        if let tabID = w25_tabID(for: session),
           let snapshot = runtimeHost.w25_cachedTabSnapshot(for: tabID),
           snapshot.sessionObjectID == ObjectIdentifier(session),
           snapshot.hasPendingHandoffProviderSwitch
        {
            return true
        }
        return !canSelectAgentInCurrentChat(agent)
    }

    @discardableResult
    func requestProviderSwitchSelection(agent: AgentProviderKind, model: String, tabID: UUID?, cursorParameterIntent: ProviderSwitchCursorParameterIntent? = nil) -> Bool {
        guard let tabID, let session = sessions[tabID], currentTabID == tabID else { return false }
        // Consume repeat clicks, including ones that would otherwise write a model directly.
        guard providerSwitchMutation?.tabID != tabID, providerSwitchPreview?.tabID != tabID,
              providerSwitchPreparation?.tabID != tabID else { return true }
        guard providerSwitchPickerRequiresPreview(agent, session: session) else { return false }
        let host = runtimeHost
        guard providerSwitchMutation == nil, providerSwitchPreview == nil,
              let cache = host.w25_cachedProviderSwitchTab(for: tabID),
              cache.sessionObjectID == ObjectIdentifier(session) else { return true }
        let target = ProviderSwitchTarget(tabID: tabID, sessionObjectID: cache.sessionObjectID, binding: cache.binding, destination: agent)
        let workspaceID = workspaceManager?.activeWorkspaceID
        let clickedDraft = host.w25CachedDraftText(for: tabID)
        providerSwitchBackgroundOutcome = nil
        providerSwitchPreparation = target
        host.w25_setOpenProviderSwitchPreviewTargetSync((tabID, agent))
        Task { @MainActor [weak self, weak host] in
            guard let self, providerSwitchPreparation?.id == target.id else { return }
            defer {
                if providerSwitchPreparation?.id == target.id {
                    providerSwitchPreparation = nil
                    if providerSwitchPreview == nil { host?.w25_setOpenProviderSwitchPreviewTargetSync(nil) }
                }
            }
            let live: ProviderSwitchLiveness = { [weak self, weak host] in
                guard let self, let host else { return false }
                return runtimeHost === host && workspaceManager?.activeWorkspaceID == workspaceID
                    && currentTabID == tabID && providerSwitchPreparation?.id == target.id
                    && providerSwitchPreview == nil && !Task.isCancelled
            }
            guard live() else { return }
            await w25_drainPendingDraftWrites()
            guard live() else { return }
            // Include editor writes queued before the click, without retargeting a changed chat.
            guard let drained = runtimeHost.w25_cachedProviderSwitchTab(for: tabID), target.matches(drained) else { return }
            let source = drained.sessionSnapshot
            if source.matchesPickerSource(cache.sessionSnapshot), source.draftText == clickedDraft,
               source.sourceItemsRevision == cache.sourceItemsRevision || drained.defaultTransitionAdmission != .clear,
               await performProviderSwitchSelection(cache: drained, agent: agent, model: model, cursorParameterIntent: cursorParameterIntent, live: live) { return }
            if providerSwitchPreparation?.id == target.id, runtimeHost === host,
               workspaceManager?.activeWorkspaceID == workspaceID,
               let latest = runtimeHost.w25_cachedProviderSwitchTab(for: tabID), target.matches(latest)
            {
                providerSwitchBackgroundOutcome = target
            }
        }
        return true
    }

    private func performProviderSwitchSelection(
        cache: W25ProviderSwitchTabCache, agent: AgentProviderKind, model: String,
        cursorParameterIntent: ProviderSwitchCursorParameterIntent?, live: @escaping ProviderSwitchLiveness
    ) async -> Bool {
        #if DEBUG
            await test_beforeProviderSwitchSelectionBuild?()
        #endif
        guard live(), let preview = await captureProviderSwitchPreview(
            agent: agent, model: model, tabID: cache.tabID, cursorParameterIntent: cursorParameterIntent,
            pickerCache: cache
        ), live() else { return false }
        // Review may resolve an uncertain delivery. A picker click must never authorize that.
        guard cache.defaultTransitionAdmission == .clear, providerSwitchPreviewAdmission(preview) == .clear else {
            providerSwitchPreparation = nil
            await presentProviderSwitchPreview(preview)
            return true
        }
        guard let built = await buildProviderSwitchPreview(preview, live: live), live(),
              await providerSwitchPreviewIsCurrentAuthoritative(built), live() else { return false }
        guard built.failure == nil else { return false }
        // A narrower handover is a prior content choice. Never silently expand it
        // when its reference or budget prevents reusing the approved payload.
        let needsRetainedPayload = built.isReview && built.originalDescriptor?.mode != AgentProviderHandover.Mode.history.rawValue
        guard providerSwitchPreviewAdmission(built) == .clear,
              !needsRetainedPayload || built.chosen?.retainedPayload != nil,
              built.generationItemID == nil, built.chosen != nil,
              Self.providerSwitchSelection(choices: built.choices, explicit: nil, retained: nil) != nil
        else {
            providerSwitchPreview = built
            return true
        }
        return await applyProviderSwitch(built, discard: false, requiresPresentedPreview: false, pickerSource: cache.sessionSnapshot)
    }

    /// Capture banner intent before its task hop; a later binding or slot is not the clicked chat.
    @discardableResult
    func requestProviderSwitchBannerAction(forTabID tabID: UUID, discard: Bool) -> Task<Bool, Never>? {
        guard providerSwitchMutation == nil else { return nil }
        return requestProviderSwitchBannerAction(
            target: runtimeHost.w25_cachedProviderSwitchTab(for: tabID)?.bannerActionTarget,
            discard: discard
        )
    }

    /// Capture banner intent before its task hop; a later binding or slot is not the clicked chat.
    @discardableResult
    func requestProviderSwitchBannerAction(for session: TabSession, discard: Bool) -> Task<Bool, Never>? {
        guard providerSwitchMutation == nil,
              let tabID = w25_tabID(for: session),
              let cache = runtimeHost.w25_cachedProviderSwitchTab(for: tabID),
              cache.sessionObjectID == ObjectIdentifier(session)
        else { return nil }
        return requestProviderSwitchBannerAction(
            target: cache.bannerActionTarget,
            discard: discard
        )
    }

    private func requestProviderSwitchBannerAction(
        target: AgentSessionHandoffRuntime.ProviderSwitchBannerActionTarget?,
        discard: Bool
    ) -> Task<Bool, Never>? {
        guard let target, providerSwitchPreparation?.tabID != target.tabID else { return nil }
        let host = runtimeHost
        let workspaceID = workspaceManager?.activeWorkspaceID
        return Task { @MainActor [weak self, weak host] in
            #if DEBUG
                if let beforeAction = self?.test_beforeProviderSwitchBannerAction {
                    await beforeAction()
                }
            #endif
            guard let self, let host, runtimeHost === host,
                  workspaceManager?.activeWorkspaceID == workspaceID,
                  await host.w25_matchesProviderSwitchBannerActionTarget(target),
                  providerSwitchPreparation?.tabID != target.tabID
            else { return false }
            if discard {
                return await discardProviderSwitchHandover(tabID: target.tabID, expectedBannerTarget: target)
            }
            return await openProviderSwitchPreview(
                agent: target.agent,
                model: target.model,
                tabID: target.tabID,
                expectedBannerTarget: target
            ) != nil
        }
    }

    @discardableResult
    func openProviderSwitchPreview(agent: AgentProviderKind, model: String, tabID: UUID, updated: Bool = false, cursorParameterIntent: ProviderSwitchCursorParameterIntent? = nil, retainingSummary: ProviderSwitchGeneratedSummary? = nil, explicitSelection: AgentProviderHandover.Mode? = nil, expectedBannerTarget: AgentSessionHandoffRuntime.ProviderSwitchBannerActionTarget? = nil) async -> UUID? {
        guard var preview = await captureProviderSwitchPreview(
            agent: agent, model: model, tabID: tabID, cursorParameterIntent: cursorParameterIntent,
            updated: updated, retainingSummary: retainingSummary, expectedBannerTarget: expectedBannerTarget
        ), providerSwitchPreparation?.tabID != tabID else { return nil }
        preview.explicitSelection = explicitSelection
        providerSwitchBackgroundOutcome = nil
        await presentProviderSwitchPreview(preview)
        return preview.id
    }

    private func captureProviderSwitchPreview(
        agent: AgentProviderKind, model: String, tabID: UUID, cursorParameterIntent: ProviderSwitchCursorParameterIntent?,
        updated: Bool = false, retainingSummary: ProviderSwitchGeneratedSummary? = nil,
        expectedBannerTarget: AgentSessionHandoffRuntime.ProviderSwitchBannerActionTarget? = nil,
        pickerCache: W25ProviderSwitchTabCache? = nil
    ) async -> ProviderSwitchPreview? {
        let host = runtimeHost
        guard let opened = await host.w25_providerSwitchOpenSnapshot(
            tabID: tabID,
            destination: agent,
            modelDisplayName: { [weak self] rawModel, kind in
                self?.inputBarModelDisplayName(rawModel: rawModel, agentKind: kind) ?? rawModel
            },
            expectedBannerTarget: expectedBannerTarget
        ), runtimeHost === host else { return nil }
        if let pickerCache, opened.sessionSnapshot != pickerCache.sessionSnapshot {
            // A streaming turn can advance during capture. Only a forced review may
            // follow it, and only on the original binding, provider and handover.
            guard case .forceable = pickerCache.defaultTransitionAdmission,
                  opened.sessionSnapshot.matchesPickerSource(pickerCache.sessionSnapshot) else { return nil }
        }
        return makeProviderSwitchPreview(
            from: opened.sessionSnapshot,
            instructions: opened.instructions,
            instructionProvenance: opened.instructionProvenance,
            agent: agent,
            model: model,
            source: opened.source,
            descriptor: opened.descriptor,
            updated: updated,
            cursorParameterIntent: cursorParameterIntent,
            retainingSummary: retainingSummary
        )
    }

    private func presentProviderSwitchPreview(_ preview: ProviderSwitchPreview) async {
        providerSwitchPreview = preview
        let live: ProviderSwitchLiveness = { [weak self] in
            self?.providerSwitchPreview?.id == preview.id && self?.providerSwitchPreview?.building == true
                && self?.providerSwitchPreview?.failure == nil
        }
        let built = await buildProviderSwitchPreview(preview, live: live)
        guard live() else { return }
        guard var built else {
            refreshProviderSwitchPreviewAfterDrift(preview)
            return
        }
        // A user can make a selection while a sheet is rebuilding.
        built.explicitSelection = providerSwitchPreview?.explicitSelection
        built.selected = Self.providerSwitchSelection(choices: built.choices, explicit: built.explicitSelection, retained: built.selected)
        providerSwitchPreview = built
    }

    private func makeProviderSwitchPreview(
        from snapshot: AgentSessionHandoffRuntime.ProviderSwitchSessionSnapshot,
        instructions: [String],
        instructionProvenance: [String],
        agent: AgentProviderKind,
        model: String,
        source: AgentProviderHandover.Source?,
        descriptor: ProviderSwitchCarrierDescriptor?,
        updated: Bool = false,
        cursorParameterIntent: ProviderSwitchCursorParameterIntent? = nil,
        retainingSummary: ProviderSwitchGeneratedSummary? = nil
    ) -> ProviderSwitchPreview {
        let destinationModel = model.isEmpty ? defaultModelRaw(for: agent) : model
        return ProviderSwitchPreview(
            id: UUID(), tabID: snapshot.tabID, sessionObjectID: snapshot.sessionObjectID, binding: snapshot.binding,
            workspaceID: workspaceManager?.activeWorkspaceID,
            stopFence: snapshot.stopFence, sourceAgent: snapshot.sourceAgent,
            sourceModel: snapshot.sourceModel, sourceReasoningEffort: snapshot.sourceReasoningEffort,
            sourceClaudeEffort: snapshot.sourceClaudeEffort, source: source, originalHandoff: snapshot.originalHandoff, originalDescriptor: descriptor,
            destination: agent, model: destinationModel, cursorParameterIntent: cursorParameterIntent,
            sourceParameters: snapshot.sourceParameters,
            composition: providerSwitchComposition(snapshot, destination: agent), sourceRevision: snapshot.sourceItemsRevision,
            draftRevision: snapshot.draftMutationGeneration,
            instructions: instructions,
            instructionProvenance: instructionProvenance,
            generatedSummary: retainingSummary, updated: updated
        )
    }

    private func providerSwitchSession(for preview: ProviderSwitchPreview) -> TabSession? {
        guard workspaceManager?.activeWorkspaceID == preview.workspaceID,
              let snapshot = runtimeHost.w25_cachedTabSnapshot(for: preview.tabID),
              snapshot.sessionObjectID == preview.sessionObjectID,
              snapshot.currentRestorationBindingToken == preview.binding,
              let session = sessions[preview.tabID],
              ObjectIdentifier(session) == preview.sessionObjectID
        else { return nil }
        return session
    }

    private func providerSwitchPreviewIdentityIsCurrent(_ preview: ProviderSwitchPreview) -> Bool {
        providerSwitchSession(for: preview) != nil
    }

    private func providerSwitchPreviewIsCurrent(_ preview: ProviderSwitchPreview, content: Bool = true) -> Bool {
        guard workspaceManager?.activeWorkspaceID == preview.workspaceID,
              let cache = runtimeHost.w25_cachedProviderSwitchTab(for: preview.tabID),
              cache.sessionObjectID == preview.sessionObjectID,
              cache.binding == preview.binding
        else { return false }
        let snap = cache.sessionSnapshot
        let metadataMatches = snap.sourceAgent == preview.sourceAgent
            && snap.sourceModel == preview.sourceModel
            && snap.sourceReasoningEffort == preview.sourceReasoningEffort
            && snap.sourceClaudeEffort == preview.sourceClaudeEffort
            && snap.originalHandoff == preview.originalHandoff
            && preview.stopFence.binding == cache.stopFence.binding
            && preview.stopFence.cancellationGeneration == cache.stopFence.cancellationGeneration
            && snap.sourceParameters == preview.sourceParameters
        if !content {
            return metadataMatches
        }
        let instructionsMatch: Bool = if cache.previewDestinationForInstructions == preview.destination,
                                         let cachedInstructions = cache.instructionsForPreviewDestination
        {
            cachedInstructions == preview.instructions
        } else if cache.sessionSnapshot.sourceAgent == preview.destination {
            !cache.instructionsForCurrentAgent.isEmpty && cache.instructionsForCurrentAgent == preview.instructions
        } else {
            true
        }
        return metadataMatches
            && cache.sourceItemsRevision == preview.sourceRevision
            && cache.draftMutationGeneration == preview.draftRevision
            && providerSwitchComposition(snap, destination: preview.destination) == preview.composition
            && instructionsMatch
    }

    private func providerSwitchPreviewIsCurrentAuthoritative(_ preview: ProviderSwitchPreview, content: Bool = true) async -> Bool {
        guard workspaceManager?.activeWorkspaceID == preview.workspaceID else { return false }
        if !content {
            return await runtimeHost.w25_providerSwitchMetadataMatches(preview.hostIdentity)
        }
        guard let check = await runtimeHost.w25_providerSwitchContentSnapshot(preview.hostIdentity) else { return false }
        return check.metadataMatches
            && check.revisionMatches
            && providerSwitchComposition(check.snapshot, destination: preview.destination) == preview.composition
            && check.instructionsMatch
    }

    private func providerSwitchGenerationSourceIsCurrent(
        _ preview: ProviderSwitchPreview,
        snapshot: AgentSessionHandoffRuntime.ProviderSwitchSessionSnapshot,
        provenance: [String]
    ) -> Bool {
        guard providerSwitchPreviewIsCurrent(preview, content: false) else { return false }
        let composition = providerSwitchComposition(snapshot, destination: preview.destination)
        // Draft/workflow and owed one-shot content may refit the result. includesInterview is
        // derived from history: Generate's first assistant does not change the preference.
        return composition.computerUseArmed == preview.composition.computerUseArmed
            && composition.interviewPreference == preview.composition.interviewPreference
            && composition.includeCleanupGuidance == preview.composition.includeCleanupGuidance
            && composition.images == preview.composition.images
            && composition.taggedFiles == preview.composition.taggedFiles
            && provenance == preview.instructionProvenance
    }

    func providerSwitchDiscardBlocker(_ session: TabSession) -> String? {
        guard let tabID = w25_tabID(for: session),
              let cache = runtimeHost.w25_cachedProviderSwitchTab(for: tabID),
              cache.sessionObjectID == ObjectIdentifier(session)
        else { return AgentSessionLinkSendFailure.providerHandoverNeedsReview.message }
        let snapshot = cache.sessionSnapshot
        let preview = makeProviderSwitchPreview(
            from: snapshot,
            instructions: cache.instructionsForCurrentAgent,
            instructionProvenance: cache.provenanceForCurrentAgent,
            agent: snapshot.sourceAgent,
            model: snapshot.sourceModel,
            source: nil,
            descriptor: nil
        )
        return providerSwitchDiscardBlocker(preview)
    }

    /// Discard clears only the exact local slot. Content/budget drift is irrelevant, but
    /// binding, lifecycle, relocation and all live-work admission gates remain mandatory.
    func providerSwitchDiscardBlocker(_ preview: ProviderSwitchPreview, owningMutationID: UUID? = nil) -> String? {
        guard providerSwitchPreviewIsCurrent(preview, content: false),
              preview.isReview, let session = providerSwitchSession(for: preview),
              providerSwitchExactOwnerProbe != nil,
              runtimeHost.w25_cachedProviderSwitchTab(for: preview.tabID)?.isExactProviderSwitchOwner == true
        else { return AgentSessionLinkSendFailure.providerHandoverNeedsReview.message }
        if let mutation = providerSwitchMutation, mutation.id != owningMutationID {
            return AgentSessionLinkSendFailure.targetBusy.message
        }
        return providerSwitchTransitionBlocker(session, ownsComposerClaim: owningMutationID != nil, resolvingHandoff: preview.originalHandoff)
    }

    func providerSwitchPreviewBlocker(_ preview: ProviderSwitchPreview) -> String? {
        providerSwitchPreviewAdmission(preview).message(provider: preview.sourceAgent.displayName)
    }

    /// The sheet's one admission read: identity/intent/failure are hard, live state classifies.
    func providerSwitchPreviewAdmission(_ preview: ProviderSwitchPreview) -> ProviderSwitchAdmission {
        let needsReview = ProviderSwitchAdmission.hard(AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
        guard providerSwitchPreviewIsCurrent(preview), let session = providerSwitchSession(for: preview) else { return needsReview }
        if providerSwitchMutation != nil { return .hard(AgentSessionLinkSendFailure.targetBusy.message) }
        if runtimeHost.w25_cachedProviderSwitchTab(for: preview.tabID)?.sessionSnapshot.isCodexComputerUseArmed == true {
            return .hard("computer_use_armed")
        }
        if let intent = preview.cursorParameterIntent,
           preview.destination != .cursor || intent.applying(to: preview.sourceParameters, model: preview.model) == nil
        {
            return needsReview
        }
        if preview.source == nil || (preview.isReview && preview.originalDescriptor == nil) {
            return needsReview
        }
        if let failure = preview.failure { return .hard(failure) }
        return providerSwitchTransitionAdmission(session, resolvingHandoff: preview.originalHandoff)
    }

    /// UI preference only; never persisted and never used as delivery evidence.
    func selectProviderSwitchChoice(_ mode: AgentProviderHandover.Mode, previewID: UUID) {
        guard let preview = providerSwitchPreview, preview.id == previewID,
              preview.generationItemID == nil,
              Self.providerSwitchSelection(choices: preview.choices, explicit: mode, retained: nil) == mode
        else { return }
        providerSwitchPreview?.explicitSelection = mode
        providerSwitchPreview?.selected = mode
    }

    static func providerSwitchSelection(
        choices: [ProviderSwitchChoice], explicit: AgentProviderHandover.Mode?, retained: AgentProviderHandover.Mode?
    ) -> AgentProviderHandover.Mode? {
        [explicit, retained, .history, .newestTurns].compactMap(\.self).first { mode in
            choices.contains { $0.mode == mode && !$0.hidden && $0.unavailable == nil && $0.bytes > 0 }
        }
    }

    private func buildProviderSwitchPreview(
        _ preview: ProviderSwitchPreview, live: @escaping ProviderSwitchLiveness
    ) async -> ProviderSwitchPreview? {
        func failed(_ message: String) -> ProviderSwitchPreview {
            var result = preview
            result.building = false
            result.failure = message
            return result
        }
        guard let session = providerSwitchSession(for: preview) else { return nil }
        guard let source = preview.source else {
            return failed(AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
        }
        let host = runtimeHost
        guard let inputs = await host.w25_providerSwitchBuildInputs(
            tabID: preview.tabID,
            expectedSessionObjectID: preview.sessionObjectID,
            expectedBinding: preview.binding
        ), runtimeHost === host, live() else { return nil }
        let originalSlot = preview.originalHandoff
        let composition = preview.composition
        let wrapped = await composeProviderSwitchPreviewDraft(composition, destination: preview.destination, session: session)
        guard live() else { return nil }
        let stage: String?? = await providerSwitchAwaitDeadline(.previewAugmentation) {
            let initial = await self.augmentUserMessageForProviderSend(
                wrapped, attachments: composition.images,
                taggedFileAttachments: composition.taggedFiles, agent: preview.destination,
                session: session, ignoresPendingHandoff: true, shouldPublishCatalog: live
            )
            guard live() else { return nil as String? }
            return await self.buildInitialThreadMessageIfNeeded(
                tabID: preview.tabID, session: session, initialMessage: initial,
                assumeFreshProvider: preview.destination == .codexExec || preview.destination == .antigravity
            )
        }
        guard live() else { return nil }
        guard let composed = stage ?? nil else { return failed(AgentSessionLinkSendFailure.targetNotIdle.message) }
        guard runtimeHost === host, await providerSwitchPreviewIsCurrentAuthoritative(preview) else { return nil }
        guard let budgetAndRef = await host.w25_providerSwitchBudgetAndReference(
            tabID: preview.tabID,
            expectedSessionObjectID: preview.sessionObjectID,
            destination: preview.destination,
            model: preview.model,
            instructions: preview.instructions,
            composedInput: composed
        ), runtimeHost === host, live() else { return nil }
        let budget = budgetAndRef.budget
        let reference = budgetAndRef.reference
        do {
            let result = try await AgentSessionHandoffRuntime.providerSwitchProjectedCarriers(
                transcript: inputs.transcript, items: inputs.items, nextSequence: inputs.nextSequence, state: inputs.state,
                originalSlot: originalSlot, stale: inputs.stale, source: source, reference: reference,
                budget: budget
            )
            guard live(), runtimeHost === host, await providerSwitchPreviewIsCurrentAuthoritative(preview) else { return nil }
            guard let postProjection = await host.w25_providerSwitchPostProjection(
                tabID: preview.tabID,
                expectedSessionObjectID: preview.sessionObjectID,
                descriptor: preview.originalDescriptor,
                destination: preview.destination,
                summaryContext: preview.composition.summaryContext,
                isReview: preview.isReview
            ), runtimeHost === host, live() else { return nil }
            var preview = preview
            preview.projection = result.projection
            preview.budget = budget
            preview.historyReference = reference
            preview.cutoff = result.cutoff
            preview.wordLimit = preview.isReview ? nil : result.wordLimit
            // A newest-turns suffix that covers every projected turn carries the same body as full
            // history; two identical rows are noise, so drop it whenever full history also fits.
            let recentDuplicatesFull = result.recent.map {
                $0.turnIndices == result.full.turnIndices
                    && $0.omittedOlderTurns == nil
                    && $0.hasToolOutputOmission == result.full.hasToolOutputOmission
                    && $0.hasImageOmission == result.full.hasImageOmission
            } ?? false
            preview.choices = [
                .init(mode: .history, carrier: result.full, unavailable: budget.fits(result.full) ? nil : "Full history doesn't fit."),
                .init(mode: .newestTurns, carrier: result.recent, unavailable: result.recent == nil ? "the last turn alone doesn't fit" : nil, hidden: recentDuplicatesFull && budget.fits(result.full)),
                .init(mode: .summary, unavailable: preview.isReview ? AgentSessionLinkSendFailure.providerHandoverNeedsReview.message : (result.wordLimit == nil ? "no room for a summary" : nil), hidden: !preview.isReview)
            ]
            if !inputs.stale, let payload = originalSlot.payload, let descriptor = preview.originalDescriptor,
               postProjection.readReferenceIsCurrent,
               let mode = AgentProviderHandover.Mode(rawValue: descriptor.mode),
               budget.fits(payload: payload, mode: mode)
            {
                var index = preview.choices.firstIndex(where: { $0.mode == mode && !$0.hidden })
                if index == nil, mode == .newestTurns,
                   let hiddenIndex = preview.choices.firstIndex(where: { $0.mode == .newestTurns })
                {
                    // The saved carrier may predate a budget that now fits full history; when it
                    // differs from the fresh suffix it is real approved content, so un-hide the
                    // row rather than retaining it under the Full history label.
                    if let carrier = preview.choices[hiddenIndex].carrier,
                       payload != AgentProviderHandover.render(carrier)
                    {
                        preview.choices[hiddenIndex].hidden = false
                        index = hiddenIndex
                    }
                }
                if index == nil, mode == .newestTurns {
                    index = preview.choices.firstIndex(where: { $0.mode == .history })
                }
                if let index {
                    preview.choices[index].retainedPayload = payload
                    preview.choices[index].retainedOmissions = descriptor.omissions.isEmpty ? nil : descriptor.omissions.joined(separator: ", ")
                    preview.choices[index].unavailable = nil
                    preview.selected = preview.choices[index].mode
                }
            }
            if let summary = preview.generatedSummary {
                fitProviderSwitchSummary(summary, into: &preview)
            } else if let summary = postProjection.reusableSummary,
                      summary.destination == preview.destination, summary.model == preview.model
            {
                if case let .generated(text, revision)? = summary.outcome, revision == preview.sourceRevision {
                    fitProviderSwitchSummary(.init(
                        text: text, sourceRevision: revision, cutoff: preview.cutoff,
                        sourceProvider: source.provider, sourceModel: source.model
                    ), into: &preview)
                } else if summary.outcome == nil {
                    preview.generationItemID = summary.requestRowID
                }
            }
            preview.selected = Self.providerSwitchSelection(
                choices: preview.choices, explicit: preview.explicitSelection, retained: preview.selected
            )
            preview.building = false
            return preview
        } catch {
            return failed(error.localizedDescription)
        }
    }

    private func refreshProviderSwitchPreviewAfterDrift(_ preview: ProviderSwitchPreview) {
        guard providerSwitchPreview?.id == preview.id else { return }
        providerSwitchPreview?.building = false
        providerSwitchPreview?.failure = AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
        guard providerSwitchPreviewIdentityIsCurrent(preview) else { return }
        queueProviderSwitchPreviewRefresh(preview)
    }

    private func queueProviderSwitchPreviewRefresh(_ preview: ProviderSwitchPreview) {
        guard let session = providerSwitchSession(for: preview) else { return }
        let host = runtimeHost
        providerSwitchPreview?.building = true
        Task { @MainActor [weak self, weak host] in
            guard let self, let host, providerSwitchPreview?.id == preview.id else { return }
            #if DEBUG
                await test_beforeProviderSwitchPreviewRefresh?(session)
            #endif
            guard providerSwitchPreview?.id == preview.id else { return }
            guard runtimeHost === host,
                  workspaceManager?.activeWorkspaceID == preview.workspaceID,
                  let refreshed = await host.w25_providerSwitchRefreshRetainSnapshot(
                      tabID: preview.tabID,
                      expectedSessionObjectID: preview.sessionObjectID,
                      expectedBinding: preview.binding,
                      destination: preview.destination
                  )
            else {
                providerSwitchPreview?.building = false
                providerSwitchPreview?.failure = AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
                return
            }
            let snap = refreshed.snapshot
            let composition = providerSwitchComposition(snap, destination: preview.destination)
            let canRetain = snap.sourceItemsRevision == preview.sourceRevision
                && snap.sourceAgent == preview.sourceAgent
                && snap.sourceModel == preview.sourceModel
                && snap.sourceReasoningEffort == preview.sourceReasoningEffort
                && snap.sourceClaudeEffort == preview.sourceClaudeEffort
                && snap.sourceParameters == preview.sourceParameters
                && composition.computerUseArmed == preview.composition.computerUseArmed
                && composition.includesInterview == preview.composition.includesInterview
                && composition.interviewPreference == preview.composition.interviewPreference
                && composition.includeCleanupGuidance == preview.composition.includeCleanupGuidance
                && composition.images == preview.composition.images && composition.taggedFiles == preview.composition.taggedFiles
                && refreshed.provenance == preview.instructionProvenance
            await openProviderSwitchPreview(agent: preview.destination, model: preview.model, tabID: preview.tabID, updated: true, cursorParameterIntent: preview.cursorParameterIntent, retainingSummary: canRetain ? preview.generatedSummary : nil, explicitSelection: providerSwitchPreview?.explicitSelection)
        }
    }

    func providerSwitchPreviewDidChange(_ session: TabSession) {
        guard providerSwitchPreview != nil else { return }
        Task { [weak self] in
            await self?.providerSwitchPreviewDidChangeAsync(session)
        }
    }

    func providerSwitchPreviewDidChangeAsync(_ session: TabSession) async {
        await w25_drainPendingDraftWrites()
        guard let preview = providerSwitchPreview,
              ObjectIdentifier(session) == preview.sessionObjectID,
              !preview.building, preview.generationItemID == nil, providerSwitchMutation == nil
        else { return }
        let host = runtimeHost
        guard let check = await host.w25_providerSwitchContentSnapshot(preview.hostIdentity) else { return }
        guard runtimeHost === host,
              let latest = providerSwitchPreview, latest.id == preview.id,
              !latest.building, latest.generationItemID == nil, providerSwitchMutation == nil
        else { return }
        let isCurrent = workspaceManager?.activeWorkspaceID == latest.workspaceID
            && check.metadataMatches
            && check.revisionMatches
            && providerSwitchComposition(check.snapshot, destination: latest.destination) == latest.composition
            && check.instructionsMatch
        guard !isCurrent else { return }
        // Identity loss is not refreshable configuration drift. Keep the original intent blocked.
        guard providerSwitchPreviewIdentityIsCurrent(latest) else {
            providerSwitchPreview?.failure = AgentSessionLinkSendFailure.providerHandoverNeedsReview.message
            return
        }
        queueProviderSwitchPreviewRefresh(latest)
    }

    func cancelProviderSwitchPreview() {
        if let mutation = providerSwitchMutation, mutation.phase == .preparing,
           mutation.previewID == providerSwitchPreview?.id
        {
            Task { [weak host = runtimeHost] in
                await host?.w25_endProviderSwitchMutationIfPreparing(mutation.id)
            }
        }
        providerSwitchPreview = nil
    }

    func providerSwitchPayload(_ id: UUID, mode: AgentProviderHandover.Mode) async -> String? {
        guard let preview = providerSwitchPreview, preview.id == id else { return nil }
        let payload = await providerSwitchPayload(preview, mode: mode)
        return providerSwitchPreview?.id == id ? payload : nil
    }

    private func providerSwitchPayload(_ preview: ProviderSwitchPreview, mode: AgentProviderHandover.Mode) async -> String? {
        guard let choice = preview.choices.first(where: { $0.mode == mode }) else { return nil }
        if let payload = choice.retainedPayload { return payload }
        guard let carrier = choice.carrier else { return nil }
        let payload = await Task.detached(priority: .userInitiated) { AgentProviderHandover.render(carrier) }.value
        guard await providerSwitchPreviewIsCurrentAuthoritative(preview) else { return nil }
        return payload
    }

    private func providerSwitchHasExactOwner(_ session: TabSession) async -> Bool {
        await providerSwitchExactOwnerProbe?(session) ?? false
    }

    private func providerSwitchClaim(_ preview: ProviderSwitchPreview, discard: Bool = false, allowsPendingStartWithdrawal: Bool = true) async -> AgentComposerSubmitClaim? {
        guard await providerSwitchPreviewIsCurrentAuthoritative(preview, content: !discard),
              let session = providerSwitchSession(for: preview),
              await providerSwitchHasExactOwner(session)
        else { return nil }
        return await claimProviderLifecycleMutation(tabID: preview.tabID, session: session, allowsPendingStartWithdrawal: allowsPendingStartWithdrawal)
    }

    func claimProviderLifecycleMutation(_ session: TabSession, allowsPendingStartWithdrawal: Bool) async -> AgentComposerSubmitClaim? {
        guard let tabID = w25_tabID(for: session) else { return nil }
        return await claimProviderLifecycleMutation(tabID: tabID, session: session, allowsPendingStartWithdrawal: allowsPendingStartWithdrawal)
    }

    private func claimProviderLifecycleMutation(tabID: UUID, session: TabSession, allowsPendingStartWithdrawal: Bool) async -> AgentComposerSubmitClaim? {
        guard let target = await makeComposerSubmitTargetAsync(tabID: tabID, session: session) else { return nil }
        let rawDraft = await runtimeHost.w25_draftText(forTabID: tabID)
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: rawDraft
        )
        guard case let .claimed(claim) = await claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false, allowsPendingStartWithdrawal: allowsPendingStartWithdrawal) else { return nil }
        return claim
    }

    /// Explicit Generate is one ordinary source run. It never consumes the composer's workflow or
    /// attachments, never claims local authorship, and never applies or queues a provider switch.
    func generateProviderSwitchHandover(_ id: UUID) async {
        guard let preview = providerSwitchPreview, preview.id == id, !preview.isReview,
              let words = preview.wordLimit,
              providerSwitchPreviewBlocker(preview) == nil, let claim = await providerSwitchClaim(preview) else { return }
        await performGenerateProviderSwitchHandover(id: id, preview: preview, words: words, claim: claim)
        await releaseComposerSubmitClaim(claim)
    }

    private func performGenerateProviderSwitchHandover(
        id: UUID,
        preview: ProviderSwitchPreview,
        words: Int,
        claim: AgentComposerSubmitClaim
    ) async {
        let host = runtimeHost
        let rowID = UUID()
        let request = AgentSessionHandoffRuntime.ProviderSwitchSummaryRequest(
            rowID: rowID, destination: preview.destination, model: preview.model, wordLimit: words,
            stopFence: preview.stopFence, context: preview.composition.summaryContext
        )
        #if DEBUG
            let idleExpiry = test_providerSwitchDeadlineGates[.idleProbe]
            let testIdleProbe = test_providerSwitchIdleProbe
            let testGenerate = test_providerSwitchGeneration
            let testStart = test_providerSwitchGenerationStart
        #endif
        guard let result = await host.w25_generateProviderSwitchHandover(
            tabID: preview.tabID,
            expectedSessionObjectID: preview.sessionObjectID,
            request: request,
            claim: claim,
            idleDeadlineSeconds: AgentRunStopState.managedStopDeadlineSeconds,
            idleExpiry: {
                #if DEBUG
                    return idleExpiry
                #else
                    return nil
                #endif
            }(),
            testIdleProbe: {
                #if DEBUG
                    return testIdleProbe
                #else
                    return nil
                #endif
            }(),
            testGenerate: {
                #if DEBUG
                    return testGenerate
                #else
                    return nil
                #endif
            }(),
            testStart: {
                #if DEBUG
                    return testStart
                #else
                    return nil
                #endif
            }(),
            isPreviewStillCurrent: { [weak self, weak host] in
                guard let self, let host, runtimeHost === host,
                      providerSwitchPreview?.id == id else { return false }
                return providerSwitchPreviewIsCurrent(preview)
            },
            onIdleFailure: { [weak self] failure in
                if self?.providerSwitchPreview?.id == id {
                    self?.providerSwitchPreview?.failure = failure
                }
            },
            onMarkGenerationStarted: { [weak self] in
                self?.providerSwitchPreview?.generationItemID = rowID
                self?.providerSwitchPreview?.selected = .summary
            }
        ) else { return }
        guard providerSwitchPreview?.id == id, providerSwitchPreview?.generationItemID == rowID else { return }
        switch result {
        case .started:
            return
        case .refused:
            providerSwitchPreview?.generationItemID = nil
            providerSwitchPreview?.selected = preview.selected
        case let .failed(message):
            providerSwitchPreview?.generationItemID = nil
            if let index = providerSwitchPreview?.choices.firstIndex(where: { $0.mode == .summary }) {
                providerSwitchPreview?.choices[index].unavailable = message
            }
        }
    }

    func providerSwitchGenerationSettled(_ session: TabSession) {
        guard let preview = providerSwitchPreview,
              ObjectIdentifier(session) == preview.sessionObjectID,
              workspaceManager?.activeWorkspaceID == preview.workspaceID,
              let rowID = preview.generationItemID, !preview.generationFinished else { return }
        let host = runtimeHost
        Task { @MainActor [weak self, weak host] in
            guard let self, let host, runtimeHost === host,
                  let currentPreview = providerSwitchPreview,
                  currentPreview.id == preview.id,
                  !currentPreview.generationFinished,
                  workspaceManager?.activeWorkspaceID == preview.workspaceID
            else { return }
            guard let info = await host.w25_providerSwitchGenerationSettledInfo(
                tabID: preview.tabID,
                expectedSessionObjectID: preview.sessionObjectID,
                expectedBinding: preview.binding,
                expectedHandoff: preview.originalHandoff,
                destination: preview.destination
            ) else { return }
            guard info.matchesOriginalHandoff,
                  let result = info.summary,
                  result.requestRowID == rowID
            else {
                providerSwitchPreview?.generationFinished = true
                refreshProviderSwitchPreviewAfterDrift(preview)
                return
            }
            guard let outcome = result.outcome else { return }
            providerSwitchPreview?.generationFinished = true
            guard providerSwitchGenerationSourceIsCurrent(preview, snapshot: info.snapshot, provenance: info.instructionProvenance) else {
                refreshProviderSwitchPreviewAfterDrift(preview)
                return
            }
            let settledRevision = info.sourceItemsRevision
            #if DEBUG
                defer { test_providerSwitchGenerationRebuildDidFinish?() }
            #endif
            guard runtimeHost === host,
                  providerSwitchPreview?.id == preview.id,
                  workspaceManager?.activeWorkspaceID == preview.workspaceID,
                  await host.w25_providerSwitchGenerationSettledCheck(
                      tabID: preview.tabID,
                      expectedSessionObjectID: preview.sessionObjectID,
                      expectedBinding: preview.binding,
                      expectedHandoff: preview.originalHandoff,
                      expectedRevision: nil
                  ),
                  let preOpen = await host.w25_providerSwitchRefreshRetainSnapshot(
                      tabID: preview.tabID,
                      expectedSessionObjectID: preview.sessionObjectID,
                      expectedBinding: preview.binding,
                      destination: preview.destination
                  ) else { return }
            guard providerSwitchGenerationSourceIsCurrent(preview, snapshot: preOpen.snapshot, provenance: preOpen.provenance) else {
                refreshProviderSwitchPreviewAfterDrift(preview)
                return
            }
            let openedID = await openProviderSwitchPreview(agent: preview.destination, model: preview.model, tabID: preview.tabID, updated: true, cursorParameterIntent: preview.cursorParameterIntent)
            guard let openedID, var current = providerSwitchPreview, current.id == openedID,
                  current.tabID == preview.tabID,
                  current.sessionObjectID == preview.sessionObjectID,
                  current.binding == preview.binding,
                  current.originalHandoff == preview.originalHandoff, !current.isReview,
                  current.projection != nil, current.budget != nil,
                  runtimeHost === host,
                  await host.w25_providerSwitchGenerationSettledCheck(
                      tabID: preview.tabID,
                      expectedSessionObjectID: preview.sessionObjectID,
                      expectedBinding: preview.binding,
                      expectedHandoff: preview.originalHandoff,
                      expectedRevision: settledRevision
                  ),
                  let postOpen = await host.w25_providerSwitchRefreshRetainSnapshot(
                      tabID: preview.tabID,
                      expectedSessionObjectID: preview.sessionObjectID,
                      expectedBinding: preview.binding,
                      destination: preview.destination
                  ) else { return }
            guard providerSwitchGenerationSourceIsCurrent(preview, snapshot: postOpen.snapshot, provenance: postOpen.provenance) else {
                refreshProviderSwitchPreviewAfterDrift(current)
                return
            }
            guard let index = current.choices.firstIndex(where: { $0.mode == .summary }) else { return }
            switch outcome {
            case let .generated(text, sourceRevision):
                if sourceRevision == settledRevision, let source = current.source {
                    fitProviderSwitchSummary(.init(
                        text: text, sourceRevision: sourceRevision, cutoff: current.cutoff,
                        sourceProvider: source.provider, sourceModel: source.model
                    ), into: &current)
                }
            case let .unavailable(reason):
                current.choices[index].unavailable = reason
            }
            providerSwitchPreview = current
        }
    }

    private func fitProviderSwitchSummary(_ summary: ProviderSwitchGeneratedSummary, into preview: inout ProviderSwitchPreview) {
        guard !preview.isReview, preview.sourceRevision == summary.sourceRevision, preview.cutoff == summary.cutoff,
              let source = preview.source, source.provider == summary.sourceProvider, source.model == summary.sourceModel,
              let projection = preview.projection, let budget = preview.budget,
              let index = preview.choices.firstIndex(where: { $0.mode == .summary }),
              let carrier = try? AgentProviderHandover.summary(summary.text, of: projection, source: source, historyReference: preview.historyReference)
        else {
            preview.generatedSummary = nil
            return
        }
        preview.generatedSummary = summary
        preview.choices[index].carrier = budget.fits(carrier) ? carrier : nil
        preview.choices[index].unavailable = budget.fits(carrier) ? nil : "the summary is too large"
        if budget.fits(carrier), !preview.choices[index].hidden { preview.selected = .summary }
    }

    /// One claimed, same-identity mutation for Switch/Replace and Discard. Native retirement is
    /// irreversible; rollback restores resumable references, never resurrects shutdown controllers.
    @discardableResult
    func applyProviderSwitch(_ id: UUID, discard: Bool = false, force: Bool = false) async -> Bool {
        guard let preview = providerSwitchPreview, preview.id == id else { return false }
        return await applyProviderSwitch(preview, discard: discard, force: force, requiresPresentedPreview: true)
    }

    @discardableResult
    func discardProviderSwitchHandover(
        tabID: UUID,
        expectedBannerTarget: AgentSessionHandoffRuntime.ProviderSwitchBannerActionTarget? = nil
    ) async -> Bool {
        let host = runtimeHost
        guard let opened = await host.w25_providerSwitchOpenSnapshot(
            tabID: tabID,
            destination: nil,
            modelDisplayName: { _, _ in "" },
            requirePendingDelivery: true,
            expectedBannerTarget: expectedBannerTarget
        ), runtimeHost === host else { return false }
        // Discard needs exact local ownership, not a valid source descriptor or a rendered sheet.
        var preview = makeProviderSwitchPreview(
            from: opened.sessionSnapshot,
            instructions: opened.instructions,
            instructionProvenance: opened.instructionProvenance,
            agent: opened.sessionSnapshot.sourceAgent,
            model: opened.sessionSnapshot.sourceModel,
            source: nil,
            descriptor: nil
        )
        preview.building = false
        return await applyProviderSwitch(preview, discard: true, requiresPresentedPreview: false)
    }

    private func applyProviderSwitch(
        _ preview: ProviderSwitchPreview, discard: Bool, force: Bool = false, requiresPresentedPreview: Bool,
        pickerSource: AgentSessionHandoffRuntime.ProviderSwitchSessionSnapshot? = nil
    ) async -> Bool {
        let id = preview.id
        let preparationID = pickerSource == nil ? nil : providerSwitchPreparation?.id
        // Force only bypasses the source's own liveness; every hard blocker still refuses.
        let forcing = force && !discard && !preview.isReview
        guard !preview.building,
              preview.generationItemID == nil,
              discard
              ? providerSwitchDiscardBlocker(preview) == nil
              : providerSwitchPreviewAdmission(preview).isAdmissible(forcing: forcing),
              discard ? preview.isReview : (preview.chosen != nil && preview.chosen?.unavailable == nil),
              // This claim owns a lifecycle mutation, not an input waiting to start. Forced
              // quiescence withdraws queued input through Stop without cancelling its own claim.
              let claim = await providerSwitchClaim(preview, discard: discard, allowsPendingStartWithdrawal: false)
        else { return false }

        let parameters: AgentSessionHandoffRuntime.ProviderSwitchDestination.ParameterChange?
        if !discard, let intent = preview.cursorParameterIntent {
            // Discovery can replace the catalog while the composer claim is pending.
            guard let selections = intent.applying(to: preview.sourceParameters, model: preview.model) else {
                await releaseComposerSubmitClaim(claim)
                return false
            }
            let writes: [ACPModelParameterSelection] = switch intent {
            case let .select(selection): [selection]
            case let .clear(identity): preview.sourceParameters.filter { $0.identity == identity }
            }
            parameters = .init(writes: writes, selections: selections)
        } else {
            parameters = nil
        }

        providerSwitchBackgroundOutcome = nil
        #if DEBUG
            let stopDeadlineSeconds = test_providerSwitchStopDeadlineSeconds
            let forcedStopExpiry = test_providerSwitchDeadlineGates[.forcedStop]
            let retirementTailExpiry = test_providerSwitchDeadlineGates[.retirementTail]
            let idleProbeExpiry = test_providerSwitchDeadlineGates[.idleProbe]
            let testForceStop = test_providerSwitchForceStop
            let testIdleProbe = test_providerSwitchIdleProbe
            let testRetirement = test_providerSwitchRetirement
            let testBeforeSave = test_providerSwitchBeforeSave
        #else
            let stopDeadlineSeconds = AgentRunStopState.managedStopDeadlineSeconds
        #endif
        let request = AgentSessionRuntimeHost.W25ApplyProviderSwitchRequest(
            identity: preview.hostIdentity,
            discard: discard,
            forcing: forcing,
            requiresPresentedPreview: requiresPresentedPreview,
            pickerSource: pickerSource,
            source: preview.source,
            budget: preview.budget,
            historyReference: preview.historyReference,
            selectedMode: preview.selected ?? .history,
            chosenLabel: preview.chosen?.label ?? "Full history",
            initialCutoff: preview.cutoff,
            generatedSummaryText: preview.generatedSummary?.text,
            destinationParameters: parameters,
            destinationDisplayName: inputBarModelDisplayName(rawModel: preview.model, agentKind: preview.destination),
            stopDeadlineSeconds: stopDeadlineSeconds,
            idleDeadlineSeconds: AgentRunStopState.managedStopDeadlineSeconds,
            forcedStopExpiry: {
                #if DEBUG
                    return forcedStopExpiry
                #else
                    return nil
                #endif
            }(),
            retirementTailExpiry: {
                #if DEBUG
                    return retirementTailExpiry
                #else
                    return nil
                #endif
            }(),
            idleProbeExpiry: {
                #if DEBUG
                    return idleProbeExpiry
                #else
                    return nil
                #endif
            }(),
            testForceStop: {
                #if DEBUG
                    return testForceStop
                #else
                    return nil
                #endif
            }(),
            testIdleProbe: {
                #if DEBUG
                    return testIdleProbe
                #else
                    return nil
                #endif
            }(),
            testRetirement: {
                #if DEBUG
                    return testRetirement
                #else
                    return nil
                #endif
            }(),
            testBeforeSave: {
                #if DEBUG
                    return testBeforeSave
                #else
                    return nil
                #endif
            }()
        )
        let exactOwnerProbe = providerSwitchExactOwnerProbe
        let callbacks = AgentSessionRuntimeHost.W25ApplyProviderSwitchCallbacks(
            notifyObjectWillChange: { [weak self] in
                self?.objectWillChange.send()
            },
            isPreviewCurrent: { [weak self] content, _ in
                guard let self else { return false }
                if let preparationID, providerSwitchPreparation?.id != preparationID || currentTabID != preview.tabID || providerSwitchPreview != nil { return false }
                return content
                    ? providerSwitchPreviewIsCurrent(preview, content: true)
                    : providerSwitchPreviewIdentityIsCurrent(preview)
            },
            isPreviewStillPresented: { [weak self] in
                self?.providerSwitchPreview?.id == id
            },
            hasExactOwner: { session in
                exactOwnerProbe?(session) == true
            },
            isDiscardAllowed: { [weak self] mutationID in
                self?.providerSwitchDiscardBlocker(preview, owningMutationID: mutationID) == nil
            },
            presentFailure: { [weak self] message, mutationID in
                guard let self else { return false }
                if !requiresPresentedPreview {
                    // The picker reports a single background outcome after releasing the claim.
                    return !discard && providerSwitchPreparation?.id == preparationID && providerSwitchPreviewIdentityIsCurrent(preview)
                }
                if providerSwitchPreview?.id == id {
                    providerSwitchPreview?.failure = message
                } else if providerSwitchMutation?.id == mutationID, providerSwitchPreviewIdentityIsCurrent(preview) {
                    providerSwitchBackgroundOutcome = .init(
                        tabID: preview.tabID,
                        sessionObjectID: preview.sessionObjectID,
                        binding: preview.binding
                    )
                } else {
                    return false
                }
                return true
            },
            renderInitialPayload: { [weak self] in
                await self?.providerSwitchPayload(preview, mode: preview.selected ?? .history)
            },
            cancelRunForForceStop: { [weak self] tabID in
                await self?.cancelAgentRun(tabID: tabID, completion: .terminalTeardownCompleted)
            },
            clearPreviewIfMatching: { [weak self] in
                guard let self,
                      let current = providerSwitchPreview,
                      current.tabID == preview.tabID,
                      current.sessionObjectID == preview.sessionObjectID,
                      current.binding == preview.binding
                else { return }
                providerSwitchPreview = nil
            }
        )
        let applied = await runtimeHost.w25_applyProviderSwitch(
            request,
            claim: claim,
            approvalStore: applyEditsApprovalStore,
            callbacks: callbacks
        )
        await releaseComposerSubmitClaim(claim)
        return applied
    }
}
