import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptWorkspaceContext

@MainActor
extension AgentComposerActions {
    static func make(
        vm agentModeVM: AgentModeViewModel,
        subject: AgentComposerSubject,
        composerUI: AgentComposerUIStore,
        windowID: Int,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        openInWorkspace: @escaping () -> Void = {},
        reportFailure: @escaping (String) -> Void = { _ in }
    ) -> AgentComposerActions {
        let currentTabID: UUID? = if case let .tab(id) = subject { id } else { agentModeVM.currentTabID }
        let active = subject.isCurrent
        let initialTargetTabID: UUID? = active ? agentModeVM.currentTabID : currentTabID
        let initialHasExactSnapshot = currentTabID.flatMap { agentModeVM.composerSessionSnapshot(for: $0) } != nil
        let initialSubmitTarget: AgentComposerSubmitTarget? = initialTargetTabID.flatMap { tabID in
            agentModeVM.composerSessionSnapshot(for: tabID) != nil
                ? agentModeVM.makeComposerSubmitTarget(tabID: tabID, session: nil)
                : nil
        }

        func matchesCapturedSession(tabID: UUID, allowMissingWhenActive: Bool = false) -> Bool {
            let liveSnapshot = agentModeVM.composerSessionSnapshot(for: tabID)
            if liveSnapshot == nil {
                return allowMissingWhenActive && active && !initialHasExactSnapshot
            }
            guard let initialSubmitTarget,
                  let liveTarget = agentModeVM.makeComposerSubmitTarget(tabID: tabID, session: nil)
            else { return true }
            return liveTarget.expectedSourceTabSessionIdentity == initialSubmitTarget.expectedSourceTabSessionIdentity
        }

        func configure(agent: String? = nil, model: String? = nil, effort: String? = nil, parameters: [ACPModelParameterSelection] = []) {
            guard isCurrent(), !composerUI.isConfiguring, let tabID = currentTabID,
                  let snapshot = agentModeVM.composerSessionSnapshot(for: tabID)
            else { return }
            guard !snapshot.runState.isActive else {
                reportFailure("Wait for this run to settle before changing its model settings.")
                return
            }
            composerUI.isConfiguring = true
            Task { @MainActor in
                defer { composerUI.isConfiguring = false }
                guard isCurrent() else { return }
                guard let preflight = await agentModeVM.runtimeHost.w25PrepareComposerConfigure(
                    tabID: tabID,
                    parameters: parameters
                ) else { return }
                guard !preflight.isActive else {
                    reportFailure("Wait for this run to settle before changing its model settings.")
                    return
                }
                do {
                    try await agentModeVM.mcpConfigureSession(
                        tabID: tabID,
                        agentRaw: agent,
                        modelRaw: model,
                        reasoningEffortRaw: effort,
                        modelParameterSelections: preflight.selections,
                        requireInactiveRunState: true,
                        expectedTarget: preflight.transitionToken
                    )
                } catch {
                    if isCurrent() { reportFailure("Configuration refused: \(error.localizedDescription)") }
                }
            }
        }

        // Composer props carry the source session identity in submitTarget, so replacing
        // an idle session also invalidates the equatable view's retained actions.
        let attachmentAdmission: @MainActor (UUID) -> Bool = { [weak agentModeVM, weak composerUI] tabID in
            guard let agentModeVM, let composerUI, isCurrent() else { return false }
            return !composerUI.hasPendingSubmission(tabID: tabID)
                && tabID == (active ? agentModeVM.currentTabID : currentTabID)
        }
        return AgentComposerActions(
            queueMessage: { target, rawDraftSnapshot, delivery in
                let tabID = target.tabID
                await agentModeVM.w25_drainPendingDraftWrites()
                _ = await agentModeVM.runtimeHost.w25RefreshTabSnapshot(for: tabID)
                // Later keystrokes belong to the next draft. Only a replacement invalidates the reserved input.
                let cached = agentModeVM.runtimeHost.w25CachedDraftState(for: tabID)
                let replacement = max(cached.replacementSequence, agentModeVM.draftRestorationLedger.tabs[tabID]?.replacementSequence ?? 0)
                guard isCurrent(),
                      let liveSnapshot = agentModeVM.composerSessionSnapshot(for: tabID),
                      !composerUI.hasPendingSubmission(tabID: tabID),
                      let liveTarget = await agentModeVM.makeComposerSubmitTargetAsync(tabID: tabID, session: nil),
                      liveTarget == target,
                      initialSubmitTarget.map({
                          $0.expectedSourceTabSessionIdentity == liveTarget.expectedSourceTabSessionIdentity
                              && $0.expectedPersistentBindingIdentity == liveTarget.expectedPersistentBindingIdentity
                      }) ?? true,
                      composerUI.pendingQueueRestorationSequence[tabID].map({ $0 >= replacement })
                      ?? (
                          cached.snapshot.text.utf8.elementsEqual(rawDraftSnapshot.utf8)
                              || (liveSnapshot.draftText ?? "").utf8.elementsEqual(rawDraftSnapshot.utf8)
                      )
                else {
                    if delivery == .steerWhenReady,
                       agentModeVM.composerSessionSnapshot(for: tabID)?.runState.isActive != true
                    {
                        return .notEligible
                    }
                    return .refused(message: AgentModeViewModel.staleComposerSubmitTargetMessage)
                }
                return await agentModeVM.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: rawDraftSnapshot, delivery: delivery)
            },
            cancelQueuedMessage: { tabID, id in
                guard isCurrent() else { return false }
                return await agentModeVM.cancelQueuedComposerMessage(tabID: tabID, id: id)
            },
            promoteQueuedMessage: { tabID, id in
                guard isCurrent() else { return .blocked(message: AgentModeViewModel.staleComposerSubmitTargetMessage) }
                return await agentModeVM.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id)
            },
            toggleComputerUse: { tabID, identity in
                guard isCurrent() else { return }
                if !active, agentModeVM.currentTabID != tabID {
                    openInWorkspace()
                    return
                }
                await agentModeVM.toggleComputerUse(tabID: tabID, expectedSessionIdentity: identity)
            },
            storeDraft: { tabID, text, sequence in
                guard isCurrent() else { return }
                let minSequence = max(
                    agentModeVM.draftRestorationLedger.tabs[tabID]?.replacementSequence ?? 0,
                    agentModeVM.runtimeHost.w25CachedDraftState(for: tabID).replacementSequence
                )
                guard sequence >= minSequence else { return }
                agentModeVM.storeDraftText(for: tabID, text, acknowledgingThrough: sequence)
            },
            loadDraft: { tabID in
                guard isCurrent() else { return .init(text: "", restorationSequence: 0) }
                let cached = agentModeVM.runtimeHost.w25CachedDraftState(for: tabID)
                let text = !cached.snapshot.text.isEmpty
                    ? cached.snapshot.text
                    : (agentModeVM.tabDraftText[tabID]?.text
                        ?? agentModeVM.composerSessionSnapshot(for: tabID)?.draftText
                        ?? "")
                let restorationSequence = max(
                    cached.snapshot.restorationSequence,
                    agentModeVM.draftRestorationLedger.tabs[tabID]?.storedDraftSequence ?? 0
                )
                agentModeVM.draftRestorationLedger.acknowledge(tabID: tabID, through: restorationSequence)
                if restorationSequence > 0 {
                    let host = agentModeVM.runtimeHost
                    Task { await host.w25AcknowledgeDraftLedger(tabID: tabID, through: restorationSequence) }
                }
                return AgentComposerDraftSnapshot(text: text, restorationSequence: restorationSequence)
            },
            send: { attempt, text in
                guard isCurrent() else { return .rejected(.missingSession) }
                return agentModeVM.enqueuePresentedComposerInput(attempt, text: text, active: active, presentationStore: composerUI)
            },
            cancelRun: { target in
                guard isCurrent() else { return }
                _ = await agentModeVM.cancelAgentRun(target: target)
            },
            cancelBackground: { target in
                guard isCurrent() else { return }
                _ = await agentModeVM.cancelOracleBackground(target: target)
            },
            beginAttachmentPaste: { tabID in
                guard tabID == currentTabID,
                      attachmentAdmission(tabID),
                      matchesCapturedSession(tabID: tabID)
                else { return nil }
                return agentModeVM.beginDraftAttachmentIntake(tabID: tabID)
            },
            prepareFileAttachment: { tabID in
                guard tabID == currentTabID,
                      matchesCapturedSession(tabID: tabID, allowMissingWhenActive: true),
                      let intake = agentModeVM.prepareAttachmentIntake(
                          tabID: tabID,
                          allowCreatingSession: active,
                          admission: { attachmentAdmission(tabID) }
                      )
                else { return nil }
                return { urls in await intake(urls, []) }
            },
            acknowledgeAttachmentNotice: { notice in
                guard isCurrent(), notice.tabID == currentTabID,
                      matchesCapturedSession(tabID: notice.tabID),
                      let session = agentModeVM.sessions[notice.tabID]
                else { return }
                agentModeVM.acknowledgeAttachmentNotice(notice, session: session)
            },
            removePendingAttachment: { tabID, attachmentID in
                guard tabID == currentTabID,
                      attachmentAdmission(tabID),
                      matchesCapturedSession(tabID: tabID),
                      let snapshot = agentModeVM.composerSessionSnapshot(for: tabID),
                      !snapshot.bindingTransitionInProgress
                else { return }
                agentModeVM.removePendingFileAttachment(tabID: tabID, attachmentID: attachmentID)
            },
            commitTaggedFile: { tabID, suggestion, displayName in
                guard isCurrent() else { return }
                agentModeVM.commitPendingTaggedFile(
                    tabID: tabID,
                    relativePath: suggestion.relativePath,
                    displayName: displayName
                )
            },
            removeTaggedFile: { tabID, attachmentID in
                guard isCurrent() else { return }
                agentModeVM.removePendingTaggedFile(tabID: tabID, attachmentID: attachmentID)
            },
            agentWorkspaceLookupContext: { tabID in
                guard isCurrent() else {
                    return .init(rootScope: .sessionBoundWorkspace(canonicalRootPaths: [], physicalRootPaths: []), bindingProjection: nil)
                }
                guard let tabID else { return .visibleWorkspace }
                return await agentModeVM.agentWorkspaceLookupContext(tabID: tabID)
            },
            slashSkillSuggestions: { query in
                guard isCurrent() else { return [] }
                return await agentModeVM.slashSkillSuggestions(for: query, tabID: active ? nil : currentTabID)
            },
            modelOptions: { agent, includeClaudeEffortVariants in
                agentModeVM.modelOptions(for: agent, includeClaudeEffortVariants: includeClaudeEffortVariants)
            },
            canSelectAgentInCurrentChat: { agent in
                if active {
                    return agentModeVM.canSelectAgentInCurrentChat(agent)
                }
                let selectedAgent = currentTabID.flatMap { agentModeVM.composerSessionSnapshot(for: $0)?.selectedAgent }
                return !agentModeVM.isProviderPickerLocked(tabID: currentTabID) || agent == selectedAgent
            },
            selectAgentModel: { agent, rawModel in
                guard isCurrent() else { return }
                if !active {
                    if agentModeVM.requestProviderSwitchSelection(agent: agent, model: rawModel, tabID: currentTabID) { return }
                    let selectedAgent = currentTabID.flatMap { agentModeVM.composerSessionSnapshot(for: $0)?.selectedAgent }
                    guard agent == selectedAgent else {
                        openInWorkspace()
                        return
                    }
                    configure(model: rawModel)
                    return
                }
                if agentModeVM.requestProviderSwitchSelection(agent: agent, model: rawModel, tabID: currentTabID) { return }
                guard !composerUI.props.areModelControlsDisabled,
                      agentModeVM.canSelectAgentInCurrentChat(agent) else { return }
                AgentModelCatalog.updateLastUsedEffortIfEncoded(agentKind: agent, rawModel: rawModel)
                agentModeVM.selectedAgent = agent
                agentModeVM.selectModel(rawModel: rawModel)
            },
            reviewAgentModel: { agent, model, intent in
                guard isCurrent() else { return false }
                return agentModeVM.requestProviderSwitchSelection(agent: agent, model: model, tabID: currentTabID, cursorParameterIntent: intent)
            },
            reasoningEffortOptionsForCurrentSelection: {
                if active {
                    return agentModeVM.reasoningEffortOptionsForCurrentSelection()
                }
                guard let tabID = currentTabID,
                      let snapshot = agentModeVM.composerSessionSnapshot(for: tabID),
                      snapshot.selectedAgent == .codexExec
                else { return [] }
                let options = agentModeVM.modelOptions(for: .codexExec, includeClaudeEffortVariants: false)
                let normalizedRaw = AgentCodexSelectionPolicy.normalizedModelRaw(from: snapshot.selectedModelRaw)
                let option = options.first(where: {
                    $0.rawValue.caseInsensitiveCompare(normalizedRaw) == .orderedSame
                }) ?? options.first(where: {
                    $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame && $0.isProviderDefault
                }) ?? options.first(where: {
                    $0.rawValue.caseInsensitiveCompare(AgentModel.defaultModel.rawValue) != .orderedSame
                })
                return option?.supportedReasoningEfforts ?? []
            },
            selectReasoningEffort: { effort in
                guard isCurrent() else { return }
                if active { agentModeVM.selectReasoningEffort(effort) } else { configure(effort: effort?.rawValue) }
            },
            selectACPModelParameter: { target, openCodeDiscoveryKey in
                if active {
                    agentModeVM.selectACPModelParameter(target, openCodeDiscoveryKey: openCodeDiscoveryKey)
                } else if isCurrent() {
                    configure(parameters: [target])
                }
            },
            clearCursorModelParameter: { if active { agentModeVM.clearCursorModelParameter($0) } else { openInWorkspace() } },
            canMutateCursorModel: { tabID in
                guard isCurrent(),
                      let tabID,
                      tabID == agentModeVM.currentTabID,
                      matchesCapturedSession(tabID: tabID),
                      let snapshot = agentModeVM.composerSessionSnapshot(for: tabID),
                      !snapshot.runState.isActive,
                      !agentModeVM.isMCPControlled(tabID: tabID)
                else { return false }
                return agentModeVM.canSelectAgentInCurrentChat(.cursor)
            },
            setAutoEditEnabled: { enabled in
                guard isCurrent() else { return }
                if active {
                    agentModeVM.setAutoEditEnabled(enabled)
                } else if let tabID = currentTabID {
                    Task { await agentModeVM.runtimeHost.w25SetAutoEditEnabled(enabled, tabID: tabID) }
                }
            },
            setProviderPermissionLevel: { id in
                guard isCurrent() else { return }
                agentModeVM.setProviderPermissionLevel(id)
            },
            applyCodexToolSettingMutation: { mutation in
                guard isCurrent() else { return }
                agentModeVM.applyCodexToolSettingMutation(mutation)
            },
            applyClaudeToolSettingMutation: { mutation in
                guard isCurrent() else { return }
                agentModeVM.applyClaudeToolSettingMutation(mutation)
            },
            setClaudeEffortLevel: { level in
                guard isCurrent() else { return }
                if active { agentModeVM.setClaudeEffortLevel(level) } else { configure(effort: level.rawValue) }
            },
            openCLIProvidersSettings: {
                NotificationCenter.default.post(
                    name: .showCLIProvidersTab,
                    object: nil,
                    userInfo: ["windowID": windowID]
                )
            }
        )
    }
}
