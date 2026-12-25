import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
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
        let exactSession = currentTabID.flatMap { agentModeVM.sessions[$0] }
        let active = subject.isCurrent
        func configure(agent: String? = nil, model: String? = nil, effort: String? = nil, parameters: [ACPModelParameterSelection] = []) {
            guard isCurrent(), !composerUI.isConfiguring, let session = exactSession else { return }
            guard !session.runState.isActive else { reportFailure("Wait for this run to settle before changing its model settings.")
                return
            }
            let selections = AgentComposerProjection.merging(parameters, into: session.acpModelParameterSelections)
            let token = session.persistentBindingTransitionToken()
            composerUI.isConfiguring = true
            Task { @MainActor in
                defer { composerUI.isConfiguring = false }
                guard isCurrent() else { return }
                do { try await agentModeVM.mcpConfigureSession(
                    tabID: session.tabID,
                    agentRaw: agent,
                    modelRaw: model,
                    reasoningEffortRaw: effort,
                    modelParameterSelections: selections,
                    requireInactiveRunState: true,
                    expectedTarget: token
                ) } catch { if isCurrent() { reportFailure("Configuration refused: \(error.localizedDescription)") } }
            }
        }
        // Composer props carry the source session identity in submitTarget, so replacing
        // an idle session also invalidates the equatable view's retained actions.
        let cursorSession = active ? agentModeVM.activeSession : exactSession
        let queueBinding = cursorSession?.persistentSessionBindingIdentity
        let attachmentAdmission: @MainActor (UUID) -> Bool = { [weak agentModeVM, weak composerUI] tabID in
            guard let agentModeVM, let composerUI, isCurrent() else { return false }
            return !composerUI.hasPendingSubmission(tabID: tabID)
                && tabID == (active ? agentModeVM.currentTabID : currentTabID)
        }
        return AgentComposerActions(
            queueMessage: { target, rawDraftSnapshot, delivery in
                let tabID = target.tabID
                // Return keeps its ordinary admission checks unless this message has to wait.
                if delivery == .steerWhenReady, cursorSession.map({ agentModeVM.returnMustWait(for: $0) }) != true { return .notEligible }
                guard isCurrent(), let cursorSession, cursorSession === agentModeVM.sessions[tabID],
                      !composerUI.hasPendingSubmission(tabID: tabID),
                      cursorSession.persistentSessionBindingIdentity == queueBinding,
                      agentModeVM.makeComposerSubmitTarget(tabID: tabID, session: cursorSession) == target,
                      cursorSession.draftText.utf8.elementsEqual(rawDraftSnapshot.utf8)
                else {
                    return .refused(message: AgentModeViewModel.staleComposerSubmitTargetMessage)
                }
                return agentModeVM.enqueueComposerMessage(tabID: tabID, rawDraftSnapshot: rawDraftSnapshot, delivery: delivery)
            },
            cancelQueuedMessage: { tabID, id in
                guard isCurrent() else { return false }
                return agentModeVM.cancelQueuedComposerMessage(tabID: tabID, id: id)
            },
            promoteQueuedMessage: { tabID, id in
                guard isCurrent() else { return .blocked(message: AgentModeViewModel.staleComposerSubmitTargetMessage) }
                return agentModeVM.promoteQueuedComposerMessageToSteer(tabID: tabID, id: id)
            },
            toggleComputerUse: { tabID, identity in guard isCurrent() else { return }
                if !active, agentModeVM.currentTabID != tabID { openInWorkspace()
                    return
                }
                await agentModeVM.toggleComputerUse(tabID: tabID, expectedSessionIdentity: identity)
            },
            storeDraft: { tabID, text, sequence in
                guard isCurrent() else { return }
                guard sequence >= (agentModeVM.draftRuntime.ledger.tabs[tabID]?.replacementSequence ?? 0) else { return }
                agentModeVM.storeDraftText(for: tabID, text, acknowledgingThrough: sequence)
            },
            loadDraft: { tabID in guard isCurrent() else { return .init(text: "", restorationSequence: 0) }
                return agentModeVM.draftRuntime.loadSnapshot(tabID: tabID)
            },
            send: { attempt, text in
                guard isCurrent() else { return .rejected(.missingSession) }
                return agentModeVM.enqueuePresentedComposerInput(attempt, text: text, active: active, presentationStore: composerUI)
            },
            cancelRun: { target in guard isCurrent() else { return }
                _ = await agentModeVM.cancelAgentRun(target: target)
            },
            cancelBackground: { target in guard isCurrent() else { return }
                _ = await agentModeVM.cancelOracleBackground(target: target)
            },
            beginAttachmentPaste: { tabID in
                guard agentModeVM.sessions[tabID] === exactSession, attachmentAdmission(tabID) else { return nil }
                return exactSession?.beginDraftAttachmentIntake()
            },
            prepareFileAttachment: { tabID in
                guard tabID == currentTabID, agentModeVM.sessions[tabID] === exactSession,
                      let intake = agentModeVM.prepareAttachmentIntake(tabID: tabID, allowCreatingSession: active, admission: { attachmentAdmission(tabID) })
                else { return nil }
                return { urls in await intake(urls, []) }
            },
            acknowledgeAttachmentNotice: { notice in
                guard isCurrent(), let exactSession else { return }
                agentModeVM.acknowledgeAttachmentNotice(notice, session: exactSession)
            },
            removePendingAttachment: { tabID, attachmentID in
                guard tabID == currentTabID, attachmentAdmission(tabID), let exactSession,
                      agentModeVM.sessions[tabID] === exactSession, agentModeVM.allowsAttachmentIntake(exactSession)
                else { return }
                agentModeVM.removePendingFileAttachment(tabID: tabID, attachmentID: attachmentID)
            },
            commitTaggedFile: { tabID, suggestion, displayName in guard isCurrent() else { return }
                agentModeVM.commitPendingTaggedFile(
                    tabID: tabID,
                    relativePath: suggestion.relativePath,
                    displayName: displayName
                )
            },
            removeTaggedFile: { tabID, attachmentID in guard isCurrent() else { return }
                agentModeVM.removePendingTaggedFile(tabID: tabID, attachmentID: attachmentID)
            },
            agentWorkspaceLookupContext: { tabID in
                guard isCurrent() else { return .init(rootScope: .sessionBoundWorkspace(canonicalRootPaths: [], physicalRootPaths: []), bindingProjection: nil) }
                guard let tabID else { return .visibleWorkspace }
                return await agentModeVM.agentWorkspaceLookupContext(tabID: tabID)
            },
            slashSkillSuggestions: { query in guard isCurrent() else { return [] }
                return await agentModeVM.slashSkillSuggestions(for: query, tabID: active ? nil : currentTabID)
            },
            modelOptions: { agent, includeClaudeEffortVariants in
                agentModeVM.modelOptions(for: agent, includeClaudeEffortVariants: includeClaudeEffortVariants)
            },
            canSelectAgentInCurrentChat: { agent in active ? agentModeVM.canSelectAgentInCurrentChat(agent) : !agentModeVM.isProviderPickerLocked(tabID: currentTabID) || agent == exactSession?.selectedAgent },
            selectAgentModel: { agent, rawModel in
                guard isCurrent() else { return }
                if !active {
                    if agentModeVM.requestProviderSwitchSelection(agent: agent, model: rawModel, tabID: currentTabID) { return }
                    guard agent == exactSession?.selectedAgent else { openInWorkspace()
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
                active ? agentModeVM.reasoningEffortOptionsForCurrentSelection() : agentModeVM.codexCoordinator.reasoningEffortOptions(forModelRaw: exactSession?.selectedModelRaw ?? "", agentKind: exactSession?.selectedAgent ?? .codexExec)
            },
            selectReasoningEffort: { effort in guard isCurrent() else { return }
                if active { agentModeVM.selectReasoningEffort(effort) } else { configure(effort: effort?.rawValue) }
            },
            selectACPModelParameter: { target, openCodeDiscoveryKey in
                if active { agentModeVM.selectACPModelParameter(target, openCodeDiscoveryKey: openCodeDiscoveryKey) } else if isCurrent() { configure(parameters: [target]) }
            },
            clearCursorModelParameter: { if active { agentModeVM.clearCursorModelParameter($0) } else { openInWorkspace() } },
            canMutateCursorModel: { tabID in
                isCurrent() && agentModeVM.canMutateCursorComposerModel(expectedSession: cursorSession, expectedTabID: tabID)
            },
            setAutoEditEnabled: { enabled in guard isCurrent() else { return }
                if active { agentModeVM.setAutoEditEnabled(enabled) } else if let session = exactSession { _ = agentModeVM.interactionRuntime.setAutoEditEnabled(enabled, for: session) }
            },
            setProviderPermissionLevel: { id in guard isCurrent() else { return }
                agentModeVM.setProviderPermissionLevel(id)
            },
            applyCodexToolSettingMutation: { mutation in guard isCurrent() else { return }
                agentModeVM.applyCodexToolSettingMutation(mutation)
            },
            applyClaudeToolSettingMutation: { mutation in guard isCurrent() else { return }
                agentModeVM.applyClaudeToolSettingMutation(mutation)
            },
            setClaudeEffortLevel: { level in guard isCurrent() else { return }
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
