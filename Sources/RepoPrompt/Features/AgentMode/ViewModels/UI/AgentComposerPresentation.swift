import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Presentation selection, not a writer or an activation request.
enum AgentComposerSubject: Equatable {
    case currentTab
    case tab(UUID)
    var isCurrent: Bool {
        self == .currentTab
    }

    /// CC's editor belongs to its explicit subject, not whichever tab its owner window shows.
    func ownsEditor(tabID: UUID, ownerCurrentTabID: UUID?) -> Bool {
        switch self {
        case .currentTab: tabID == ownerCurrentTabID
        case let .tab(id): tabID == id
        }
    }
}

/// One projection for the workspace and exact inactive sessions.
@MainActor
enum AgentComposerProjection {
    static let providerControlsProjection = AgentProviderControlsProjection()

    static func merging(_ updates: [ACPModelParameterSelection], into held: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
        var selections = held
        for update in updates {
            selections.removeAll { $0.identity == update.identity }
            selections.append(update)
        }
        return selections
    }

    static func props(
        vm: AgentModeViewModel?,
        subject: AgentComposerSubject,
        tabID explicitID: UUID? = nil
    ) -> AgentComposerProps {
        let tabID: UUID? = switch subject {
        case .currentTab: explicitID ?? vm?.currentTabID
        case let .tab(id): id
        }
        return props(
            vm: vm,
            subject: subject,
            tabID: tabID,
            sessionSnapshot: tabID.flatMap { vm?.composerSessionSnapshot(for: $0) }
        )
    }

    static func props(
        vm: AgentModeViewModel?,
        subject: AgentComposerSubject,
        tabID: UUID?,
        sessionSnapshot: AgentComposerSessionSnapshot?
    ) -> AgentComposerProps {
        let current = subject.isCurrent
        let session: AgentTabSession? = tabID.flatMap { vm?.sessions[$0] }
        let agent = current ? (vm?.selectedAgent ?? .claudeCode) : (sessionSnapshot?.selectedAgent ?? .claudeCode)
        let model = current ? (vm?.selectedModelRaw ?? AgentModel.defaultModel.rawValue) : (sessionSnapshot?.selectedModelRaw ?? AgentModel.defaultModel.rawValue)
        let effort = current ? vm?.selectedReasoningEffortRaw : sessionSnapshot?.selectedReasoningEffortRaw
        let state = current ? (vm?.runState ?? .idle) : (sessionSnapshot?.runState ?? .idle)
        let controlled = sessionSnapshot?.isMCPControlledOrOriginated ?? false
        let availability = vm?.agentAvailabilityContext ?? .current
        let available = AgentModelCatalog.isAgentAvailable(agent, availability: availability)
        let acp = vm?.acpModelParameterControls(session: session, agent: agent, model: model) ?? []
        return AgentComposerProps(
            computerUse: sessionSnapshot.flatMap { vm?.computerUseComposerProps(snapshot: $0) } ?? .hidden,
            imageAttachmentNotice: sessionSnapshot?.imageAttachmentNotice,
            submitDisabledReason: vm?.composerSubmitDisabledReason(tabID: tabID, snapshot: sessionSnapshot),
            currentTabID: tabID,
            submitTarget: current ? vm?.makeComposerSubmitTarget(tabID: tabID, session: session) : session.flatMap { vm?.makeComposerSubmitTarget(tabID: tabID, session: $0) },
            attachments: .init(
                scopeTabID: tabID,
                attachments: current ? (vm?.pendingFileAttachments ?? []) : (sessionSnapshot?.pendingFileAttachments ?? []),
                taggedFileAttachments: current ? (vm?.pendingTaggedFileAttachments ?? []) : (sessionSnapshot?.pendingTaggedFileAttachments ?? [])
            ),
            runState: state,
            cancelTarget: vm?.composerRunCancelTarget(tabID: tabID),
            backgroundCancelTarget: vm?.composerOracleBackgroundCancelTarget(tabID: tabID),
            isAgentBusy: current ? (vm?.isAgentBusy ?? false) : state.isActive,
            isWaitingForInstruction: current ? (vm?.isWaitingForInstruction ?? false) : state == .waitingForUser,
            canUseLinkedAgentSession: vm?.hasLinkedAgentSession(for: tabID) ?? false,
            isCurrentTabMCPControlled: current ? (vm?.isMCPControlled(tabID: tabID) ?? false) : controlled,
            areModelControlsDisabled: (current ? (vm?.isMCPControlled(tabID: tabID) ?? false) : controlled) || (sessionSnapshot?.runState.isActive == true && (agent == .cursor || !acp.isEmpty)) || (!current && state.isActive),
            providerControls: current ? vm?.activeProviderControlsBinding : providerControlsProjection.controlsBinding(
                selectedAgent: agent, selectedModelRaw: model,
                claudeEffortLevel: sessionSnapshot?.claudeEffortLevel,
                permissionProfile: sessionSnapshot?.permissionProfile ?? .userConfigured, isSubagent: sessionSnapshot?.parentSessionID != nil,
                externallyManagedReason: controlled ? "This session's permissions are managed." : nil
            ),
            isCodexRunActive: agent == .codexExec && (tabID.map { vm?.isTabRunning($0) == true } ?? false),
            hasAvailableAgentProviders: vm?.hasAvailableAgentProviders ?? true,
            canSendWithCurrentProvider: current ? (vm?.canSendWithCurrentProvider ?? false) : available && !(agent == .codexExec && CodexManagedSessionFence.shared.isFenced),
            unavailableSelectedAgentMessage: current ? vm?.unavailableSelectedAgentMessage : (available ? nil : agent.switchedOffMessage ?? "Connect \(agent.displayName) in Settings before sending."),
            selectedAgent: agent, selectedModelRaw: model,
            selectedModelDisplayName: current ? (vm?.selectedModelDisplayName ?? model) : (vm?.inputBarModelDisplayName(rawModel: model, agentKind: agent) ?? model),
            selectedReasoningEffortRaw: effort,
            selectedReasoningEffortDisplayName: current ? (vm?.selectedReasoningEffortDisplayName ?? "") : (effort.flatMap { CodexReasoningEffort.parse($0)?.displayName } ?? effort ?? ""),
            acpModelParameterControls: acp,
            availableAgents: vm?.availableAgents ?? AgentProviderKind.allCases.filter { AgentModelCatalog.isAgentAvailable($0, availability: availability) },
            isProviderPickerLockedForCurrentTab: vm?.isProviderPickerLocked(tabID: tabID) ?? false,
            lockedAgentSelectionMessage: !current && state.isActive ? "Wait for this run to settle before changing model settings." : vm?.lockedAgentSelectionMessage(tabID: tabID),
            autoEditEnabled: current ? (vm?.autoEditEnabled ?? false) : (sessionSnapshot?.autoEditEnabled ?? false),
            stagedSlashCommand: vm?.stagedSlashCommandProps(tabID: tabID),
            draftRestorationEvent: vm?.draftRestorationEvent.flatMap { event in
                current || event.tabID == tabID ? AgentDraftRestorationProps(event) : nil
            },
            fileTagLookupContextIdentity: vm?.agentWorkspaceLookupContextIdentity(tabID: tabID, session: session) ?? AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindings: []).identity,
            // Exact-session editors also observe canonical text. A single window-wide
            // restoration event can be overwritten by another tab before CC's throttled refresh.
            draftText: current ? nil : (sessionSnapshot?.draftText ?? tabID.flatMap { vm?.runtimeHost.w25CachedDraftState(for: $0).snapshot.text }),
            draftReplacementSequence: tabID.map { id in
                max(
                    vm?.runtimeHost.w25CachedDraftState(for: id).replacementSequence ?? 0,
                    vm?.ui.statusPills.cachedDraftReplacementSequence(for: id) ?? 0
                )
            } ?? 0,
            canQueueWhileRunning: sessionSnapshot?.canQueueWhileRunning ?? false,
            returnMustWait: sessionSnapshot?.returnMustWait ?? false,
            hasSelectedWorkflow: current ? (vm?.selectedWorkflow != nil) : (sessionSnapshot?.hasSelectedWorkflow ?? false),
            queuedMessages: sessionSnapshot?.queuedMessages ?? []
        )
    }
}
