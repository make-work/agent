import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDesignSystem
import RepoPromptWorkspaceContext

@MainActor
extension AgentComposerActions {
    /// SwiftUI can deliver the previous editor's last change or departure after a workspace switch.
    func storeLoadedDraft(
        _ tabID: UUID, _ text: String, _ sequence: UInt64,
        loaded: (tabID: UUID, workspaceID: UUID?)?, in viewModel: AgentModeViewModel?
    ) {
        guard let loaded, loaded.tabID == tabID, loaded.workspaceID == viewModel?.workspaceManager?.activeWorkspaceID else { return }
        storeDraft(tabID, text, sequence)
    }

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
        let modelOwner = agentModeVM.modelSelectionOwner(for: currentTabID)
        let defaultsHost = active && modelOwner == nil && agentModeVM.canPickNewChatDefaults
            ? ObjectIdentifier(agentModeVM.runtimeHost) : nil
        /// A menu acts only on the chat it was opened for.
        func canUseSettingsMenu() -> Bool {
            isCurrent() && (!active || agentModeVM.currentTabID == currentTabID)
                && agentModeVM.modelSelectionOwner(for: currentTabID) == modelOwner
        }
        func canUseModelMenu() -> Bool {
            canUseSettingsMenu() && (modelOwner != nil || (
                defaultsHost == ObjectIdentifier(agentModeVM.runtimeHost) && agentModeVM.canPickNewChatDefaults
            ))
        }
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
                guard canUseModelMenu() else { return }
                guard let preflight = await agentModeVM.runtimeHost.w25PrepareComposerConfigure(
                    tabID: tabID,
                    parameters: parameters
                ) else { return }
                guard canUseModelMenu() else { return }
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
        let showsTab: @MainActor (UUID) -> Bool = { [weak agentModeVM] tabID in
            guard let agentModeVM, isCurrent() else { return false }
            return tabID == (active ? agentModeVM.currentTabID : currentTabID)
        }
        let attachmentAdmission: @MainActor (UUID) -> Bool = { [weak composerUI] tabID in
            composerUI?.hasPendingSubmission(tabID: tabID) == false && showsTab(tabID)
        }
        return AgentComposerActions(
            queueMessage: { target, text, sequence in
                guard isCurrent() else { return false }
                return agentModeVM.moveComposerInputToQueue(target, text: text, acknowledgingThrough: sequence, delivery: .afterTurn)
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
                let minSequence = agentModeVM.runtimeHost.w25CachedDraftState(for: tabID).replacementSequence
                guard sequence >= minSequence else { return }
                agentModeVM.storeDraftText(for: tabID, text, acknowledgingThrough: sequence)
            },
            loadDraft: { tabID in
                guard isCurrent() else { return .init(text: "", restorationSequence: 0) }
                let snapshot = agentModeVM.runtimeHost.w25CachedDraftState(
                    for: tabID,
                    fallbackText: agentModeVM.tabDraftText[tabID]?.text
                        ?? agentModeVM.composerSessionSnapshot(for: tabID)?.draftText ?? ""
                ).snapshot
                let restorationSequence = snapshot.restorationSequence
                if restorationSequence > 0 {
                    agentModeVM.runtimeHost.w25EnqueueDraftOp { host in
                        host.w25AcknowledgeDraftLedger(tabID: tabID, through: restorationSequence)
                    }
                }
                return AgentComposerDraftSnapshot(text: snapshot.text, restorationSequence: restorationSequence)
            },
            send: { attempt, text, sequence, waits in
                guard isCurrent() else { return .rejected(.missingSession) }
                return agentModeVM.enqueuePresentedComposerInput(
                    attempt, text: text, active: active, presentationStore: composerUI,
                    acknowledgingThrough: sequence, waits: waits
                )
            },
            cancelRun: { target in
                guard isCurrent() else { return }
                _ = await agentModeVM.cancelAgentRun(target: target)
            },
            cancelBackground: { target in
                guard isCurrent() else { return }
                _ = await agentModeVM.cancelOracleBackground(target: target)
            },
            prepareFileAttachment: { tabID in
                // A message sent while the file is read is refused, so it must not cost the file.
                guard tabID == currentTabID,
                      attachmentAdmission(tabID),
                      matchesCapturedSession(tabID: tabID, allowMissingWhenActive: true),
                      let intake = agentModeVM.prepareAttachmentIntake(
                          tabID: tabID,
                          allowCreatingSession: active,
                          admission: { showsTab(tabID) }
                      )
                else { return nil }
                return { urls in
                    let hold = urls.isEmpty ? nil : agentModeVM.beginDraftAttachmentIntake(tabID: tabID)
                    return Task { @MainActor in
                        defer { hold?.cancel() }
                        await intake(urls, [])
                    }
                }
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
                guard canUseModelMenu() else { return }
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
                agentModeVM.selectAgentModel(agent, rawModel: rawModel)
            },
            switchAgentModel: { agent, model, cursorParameter in
                guard canUseModelMenu() else { return false }
                return agentModeVM.requestProviderSwitchSelection(agent: agent, model: model, tabID: currentTabID, cursorParameter: cursorParameter)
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
                guard canUseModelMenu() else { return }
                if active { agentModeVM.selectReasoningEffort(effort) } else { configure(effort: effort?.rawValue) }
            },
            selectACPModelParameter: { target, openCodeDiscoveryKey in
                guard canUseModelMenu() else { return }
                if active {
                    agentModeVM.selectACPModelParameter(target, openCodeDiscoveryKey: openCodeDiscoveryKey)
                } else {
                    configure(parameters: [target])
                }
            },
            clearCursorModelParameter: { identity in
                guard canUseModelMenu() else { return }
                if active { agentModeVM.clearCursorModelParameter(identity) } else { openInWorkspace() }
            },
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
                guard canUseSettingsMenu() else { return }
                agentModeVM.setAutoEditEnabled(enabled, tabID: currentTabID)
            },
            setProviderPermissionLevel: { id in
                guard canUseSettingsMenu() else { return }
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
                guard canUseSettingsMenu() else { return }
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
