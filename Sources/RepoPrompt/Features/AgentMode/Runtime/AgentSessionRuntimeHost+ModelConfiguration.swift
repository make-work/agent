import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentSessionRuntimeHost {
    enum ModelDestinationPolicy: Equatable {
        case unrestricted, armedCodex, blocked

        func permitsModel(_ agent: AgentProviderKind, raw: String, inputModalities: [String]? = nil, cachedOnly: Bool) -> Bool {
            guard self == .armedCodex, agent == .codexExec else { return permits(agent, inputModalities: inputModalities) }
            let catalog = AgentModelCatalogRuntime.shared
            let inputs = inputModalities ?? catalog.codexInputModalities(for: raw)
                ?? catalog.codexRegistry.inputModalities(for: raw, cachedOnly: cachedOnly)
            return permits(agent, inputModalities: inputs)
        }

        func permits(_ agent: AgentProviderKind, inputModalities: [String]?) -> Bool {
            switch self {
            case .unrestricted: true
            case .blocked: false
            case .armedCodex: agent == .codexExec && inputModalities?.contains("image") != false
            }
        }
    }

    private func computerUseTeardownOrTransferInProgress(_ session: AgentTabSession) -> Bool {
        session.computerUseRevokingOrTransferring
            || codexCoordinator.codexControllerRetirementTaskByTabID[session.tabID]?.includesComputerUse == true
    }

    /// Detach invalidates a pending request synchronously. It must never revoke an activation to permit a switch.
    func computerUseAllowsProviderDetach(_ session: AgentTabSession) -> Bool {
        !session.isCodexComputerUseArmed && session.codexControllerFeatureState?.computerUseEnabled != true
            && !computerUseTeardownOrTransferInProgress(session)
    }

    /// Pure, session-actor eligibility. Arming probes belong to activation, never catalog projection.
    func modelDestinationPolicy(for session: AgentTabSession) -> ModelDestinationPolicy {
        guard session.codexComputerUseArmingRequestID == nil, !computerUseTeardownOrTransferInProgress(session) else { return .blocked }
        guard let activation = session.pendingCodexComputerUseActivation else {
            return session.codexControllerFeatureState?.computerUseEnabled == true ? .blocked : .unrestricted
        }
        guard activation.stayedOn, session.selectedAgent == .codexExec, session.parentSessionID == nil,
              CodexComputerUseWorkflow.isEnabled, codexCoordinator.featurePreferences().computerUseEnabled,
              session.selectedAgent.optionalFeature.map(GlobalSettingsStore.sharedOptionalFeatures().isOn) != false,
              !session.bindingTransitionInProgress, !session.isAwaitingWorkspaceAdoption,
              !session.subscriptionAccountBinding.blocksProviderOperations, session.stopState.activeManagedStopID == nil,
              !scope.handoff.hasPendingProviderSwitch(for: session),
              codexCoordinator.codexControllerRetirementTaskByTabID[session.tabID] == nil
        else { return .blocked }
        return .armedCodex
    }

    func permitsModelSelection(_ session: AgentTabSession, agent: AgentProviderKind, raw: String) -> Bool {
        modelDestinationPolicy(for: session).permitsModel(agent, raw: raw, cachedOnly: false)
    }

    /// Configure the exact admitted session without a presenter. The caller supplies its
    /// original authority fence so it is checked again after the provider transition.
    func configureMCPModel(
        for session: AgentTabSession,
        selection: AgentModelCatalog.NormalizedAgentSelection,
        reasoningEffortRaw: String?,
        parameters: [ACPModelParameterSelection],
        beforeCommit: (@AgentSessionActor () async -> Void)? = nil,
        requireAdmission: @AgentSessionActor () throws -> Void
    ) async throws {
        let activation = session.pendingCodexComputerUseActivation
        func requireProviderSwitchPermission() throws {
            guard activation == session.pendingCodexComputerUseActivation,
                  permitsModelSelection(session, agent: selection.agent, raw: selection.modelRaw)
            else { throw MCPError.invalidParams(AgentSessionLinkSendFailure.targetBusy.message) }
            let differs = selection.agent != session.selectedAgent || selection.modelRaw != session.selectedModelRaw
            if session.pendingHandoff.providerSwitchDelivery != nil, differs {
                throw MCPError.invalidParams(AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
            }
        }

        try requireAdmission()
        let previousAgent = session.selectedAgent
        if session.activeAgentSessionID != nil,
           selection.agent != previousAgent,
           !session.permitsMCPProviderSelection(selection.agent)
        {
            throw MCPError.invalidParams("This session is locked to \(previousAgent.displayName). Start a new session to change agents.")
        }
        try requireProviderSwitchPermission()
        try Self.validateMCPModelParameters(selectedAgent: selection.agent, selectedModelRaw: selection.modelRaw, parameters: parameters)
        if previousAgent != selection.agent {
            codexCoordinator.handleProviderSwitch(from: previousAgent, to: selection.agent, session: session)
            await claudeCoordinator.handleProviderIdentityTransition(session: session, from: previousAgent, to: selection.agent)
        }
        await beforeCommit?()
        try requireAdmission()
        try requireProviderSwitchPermission()
        session.selectedAgent = selection.agent
        session.selectedModelRaw = selection.modelRaw
        if selection.agent.usesClaudeNativeRuntime {
            // For native providers, an absent pin explicitly clears an inherited pin.
            session.selectedReasoningEffortRaw = reasoningEffortRaw
            session.selectedClaudeEffortRaw = reasoningEffortRaw
        } else if let reasoningEffortRaw {
            session.selectedReasoningEffortRaw = reasoningEffortRaw
        }
        if !parameters.isEmpty {
            session.storeMCPModelParameters(parameters)
        }
        if session.mcpControlContext != nil {
            session.permissionProfile = providerBindingService.permissionProfileForMCPActivation(
                isSubagent: true, provider: selection.agent.providerBindingID
            )
        }
        if !selection.agent.usesClaudeNativeRuntime {
            codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: reasoningEffortRaw != nil)
        }
        // Remember only an explicit Codex effort that survived normalization.
        if let reasoningEffortRaw, session.selectedAgent == .codexExec,
           let requested = CodexReasoningEffort.parse(reasoningEffortRaw),
           let accepted = CodexReasoningEffort.parse(session.selectedReasoningEffortRaw), requested == accepted
        {
            CodexAgentToolPreferences.setLastUsedReasoningEffort(accepted, forModelRaw: session.selectedModelRaw)
            codexCoordinator.recordLastUsedReasoningEffort(accepted, forModelRaw: session.selectedModelRaw)
        }
    }

    static func validateMCPModelParameters(
        selectedAgent: AgentProviderKind, selectedModelRaw: String, parameters: [ACPModelParameterSelection]
    ) throws {
        guard !parameters.isEmpty else { return }
        guard let providerID = selectedAgent.acpProviderID else {
            throw MCPError.invalidParams("Model parameters are supported only for ACP providers; cannot apply them to \(selectedAgent.displayName).")
        }
        let selectedModel = ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: providerID)
        guard parameters.allSatisfy({
            $0.providerID == providerID
                && ACPModelParameterIdentity.canonicalBaseModelRaw($0.baseModelRaw, providerID: providerID) == selectedModel
        }) else {
            throw MCPError.invalidParams("Model parameters do not match the configured \(selectedAgent.displayName) base model.")
        }
    }
}

extension AgentTabSession {
    func permitsMCPProviderSelection(_ candidate: AgentProviderKind) -> Bool {
        if pendingHandoff.providerSwitchDelivery != nil { return candidate == selectedAgent }
        return !isProviderSelectionLocked || candidate == selectedAgent
            || (selectedAgent.usesClaudeNativeRuntime && candidate.usesClaudeNativeRuntime)
    }

    /// Only call after model parameter identity and inactivity were validated.
    @discardableResult
    func storeMCPModelParameters(_ selections: [ACPModelParameterSelection]) -> Bool {
        recordAcceptedACPModelParameterWrite(selections)
        let updated = ACPModelParameterSelection.normalized(acpModelParameterSelections + selections)
        guard updated != acpModelParameterSelections else { return false }
        acpModelParameterSelections = updated
        isDirty = true
        return true
    }
}
