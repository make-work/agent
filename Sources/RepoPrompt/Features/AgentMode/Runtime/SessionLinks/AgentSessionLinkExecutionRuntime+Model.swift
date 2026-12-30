import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentSessionLinkExecutionRuntime {
    /// Configuration-only snapshot from the unique runtime writer. Labels never warm provider
    /// configuration, and agreeing sidebar replicas do not become additional command owners.
    func agentSessionLinkModelCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkEndpointCandidate? {
        agentSessionLinkRuntimeCandidate(for: endpoint, displayName: nil)
    }

    func agentSessionLinkOversightCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        let title = scope?.executableHost?.workspaceActivation?.oversightTitle(for: endpoint)
            ?? scope?.persistence.composition?.displayName(endpoint.tabID)
            ?? AgentSessionRestoreSupport.normalizedSessionTitle(nil)
        return agentSessionLinkRuntimeCandidate(for: endpoint, displayName: title, includeLocation: includeLocation)
    }

    func canonicalOversightLocationLabel(for session: AgentTabSession) -> String? {
        guard let host = scope?.executableHost, host.route.identity.kind == .independent,
              let activation = host.workspaceActivation else { return nil }
        let binding = AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
            in: session.worktreeBindings, fallbackWorkspacePath: activation.oversightPrimaryRoot
        )
        return AgentMonitorLocationLabelFormatter.label(
            worktreeLabel: binding.map { AgentWorktreeLabelFormatter.label(for: $0.summary) },
            workspaceName: activation.oversightWorkspaceName
        )
    }

    func canonicalOversightLocationProjection(forTabID tabID: UUID) -> AgentSessionLinkLocationProjection? {
        guard let session = sessions[tabID], let label = canonicalOversightLocationLabel(for: session),
              let endpoint = agentSessionLinkObserverEndpoint(tabID: tabID) else { return nil }
        return .init(endpoint: endpoint, label: label)
    }

    func agentSessionLinkRuntimeCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, displayName: String?, includeLocation: Bool = false
    ) -> AgentSessionLinkEndpointCandidate? {
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = sessions[endpoint.tabID] else { return nil }
        return AgentSessionLinkEndpointCandidate(
            windowID: routeID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: endpoint.sessionID, persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
            isTopLevel: session.parentSessionID == nil,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isClosing: AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: endpoint.sessionID),
            isMCPControlled: session.mcpControlContext != nil, isMCPOriginated: session.isMCPOriginated,
            roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(
                taskLabelKind: session.mcpControlContext?.taskLabelKind
            ),
            displayName: displayName ?? "",
            providerDisplayName: displayName == nil ? session.selectedAgent.rawValue : session.selectedAgent.displayName,
            locationLabel: includeLocation ? canonicalOversightLocationLabel(for: session) : nil,
            restorationReadiness: session.qualifiedRestorationReadiness,
            isDeletionInProgress: AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: endpoint.sessionID),
            parentSessionID: session.parentSessionID, createdByOverseerSessionID: session.createdByOverseerSessionID
        )
    }

    struct SetModelCommand {
        let candidate: AgentSessionLinkEndpointCandidate
        let modelID: String
        let liveness: AgentSessionLinkSendLivenessProbe
        let availability: MainRead<AgentModelCatalog.AvailabilityContext?>
        var roleSelectionProvider: AgentMCPSelectionResolver.RoleSelectionProvider?
        let reauthorize: SendCommitAuthorization
    }

    /// The exact writer owns the final suspension and synchronous configuration commit. Catalog
    /// availability is a host resource input; neither a presenter nor a window index elects the writer.
    func agentSessionLinkPerformSetModel(
        to candidate: AgentSessionLinkEndpointCandidate,
        modelID: String,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        availability: @escaping MainRead<AgentModelCatalog.AvailabilityContext?>,
        roleSelectionProvider: AgentMCPSelectionResolver.RoleSelectionProvider? = nil,
        reauthorize: @escaping SendCommitAuthorization
    ) async -> AgentSessionLinkModelOutcome {
        await perform(SetModelCommand(
            candidate: candidate, modelID: modelID, liveness: liveness,
            availability: availability, roleSelectionProvider: roleSelectionProvider, reauthorize: reauthorize
        ))
    }

    func perform(_ setModelCommand: SetModelCommand) async -> AgentSessionLinkModelOutcome {
        let (candidate, modelID, liveness) = (setModelCommand.candidate, setModelCommand.modelID, setModelCommand.liveness)
        let (availability, roleSelectionProvider, reauthorize) = (setModelCommand.availability, setModelCommand.roleSelectionProvider, setModelCommand.reauthorize)
        guard let verified = verifyTargetIdentity(candidate),
              liveness().permitsDelivery, !Task.isCancelled else { return .blocked(.endpointInvalidated) }
        let command = verified.command
        let session = verified.session
        let activation = session.pendingCodexComputerUseActivation
        if Self.otherAgent(in: modelID, than: session) != nil {
            return await agentSessionLinkSwitchProvider(
                to: modelID, candidate: candidate, command: command,
                liveness: liveness, availability: availability, reauthorize: reauthorize
            )
        }
        if let failure = agentSessionLinkModelReadiness(session) { return .blocked(failure) }
        guard let admittedAvailability = availability() else { return .blocked(.endpointHost) }
        let admittedModelID: String
        func invalid(_ detail: String, code: String = "model_catalog_admission_failed") -> AgentSessionLinkModelOutcome {
            Self.modelRefusal(detail, code: code, session: session, availability: availability() ?? admittedAvailability)
        }
        if AgentModelCatalog.TaskLabelKind(rawValue: modelID.lowercased()) != nil {
            do {
                // Resolve a role once, before the final lease hop, just like agent_run.
                let workspaceID = command.identity.workspaceID
                let resolved = try await MainActor.run { () throws -> (agentRaw: String?, modelRaw: String?) in
                    let selection = try AgentMCPSelectionResolver.resolve(
                        modelID: modelID, availability: admittedAvailability, workspaceID: workspaceID,
                        roleSelectionProvider: roleSelectionProvider
                    )
                    return (selection.agentRaw, selection.modelRaw)
                }
                guard let agent = resolved.agentRaw, let raw = resolved.modelRaw else {
                    return invalid("No available model for the requested role.", code: "model_role_unavailable")
                }
                admittedModelID = AgentModelSelectionID(agentRaw: agent, modelRaw: raw).rawValue
            } catch { return invalid("Role resolution failed: " + error.localizedDescription, code: "model_role_unavailable") }
        } else { admittedModelID = modelID }
        if Self.otherAgent(in: admittedModelID, than: session) != nil {
            return invalid("A role label cannot change agent (current: \(session.selectedAgent.rawValue)). To switch, pass its exact model_id: \(admittedModelID).", code: "model_agent_mismatch")
        }
        do {
            _ = try AgentModelCatalogRuntime.shared.selection(admittedModelID, availability: admittedAvailability)
        } catch let error as AgentModelCatalogRuntime.AdmissionError { return invalid(error.message, code: error.diagnosticCode) }
        catch { return invalid("Model catalogue admission failed.") }

        let commit = await reauthorize()
        guard commit == .committed else { return .blocked(commit.refusal) }
        // Last suspension above. Recheck the originating incarnation and exact endpoint, not a
        // newly resolved writer, before any configuration assignment.
        guard !Task.isCancelled, liveness().permitsDelivery, command.isCurrent,
              agentSessionLinkObserverEndpoint(tabID: candidate.tabID) == candidate.domainEndpoint
        else { return .blocked(.endpointInvalidated) }
        if let failure = agentSessionLinkModelReadiness(session) { return .blocked(failure) }
        guard availability() == admittedAvailability else {
            return invalid("Destination model availability changed. Refresh agent_manage.list_agents and retry.", code: "model_availability_changed")
        }
        if Self.otherAgent(in: admittedModelID, than: session) != nil {
            return invalid("The target agent changed. Refresh agent_manage.list_agents and choose a same-agent model_id.", code: "model_agent_changed")
        }
        do {
            let selection = try AgentModelCatalogRuntime.shared.selection(admittedModelID, availability: admittedAvailability)
            guard activation == session.pendingCodexComputerUseActivation,
                  command.writer.scope.executableHost?.modelDestinationPolicy(for: session)
                  .permits(selection.agent, inputModalities: selection.option.inputModalities) ?? !session.computerUseBlocksProviderSwitch
            else { return .blocked(.targetNotIdle) }
            return .accepted(agentSessionLinkCommitModel(selection, command: command))
        } catch let error as AgentModelCatalogRuntime.AdmissionError { return invalid(error.message, code: error.diagnosticCode) }
        catch { return invalid("Model catalogue admission failed.") }
    }

    /// An exact ID for another agent. The handoff runtime owns the switch; this supplies the link's
    /// readiness, catalog and authority checks.
    private func agentSessionLinkSwitchProvider(
        to modelID: String,
        candidate: AgentSessionLinkEndpointCandidate,
        command: AgentSessionRuntimeStore.Command,
        liveness: @escaping AgentSessionLinkSendLivenessProbe,
        availability: @escaping @AgentSessionActor () -> AgentModelCatalog.AvailabilityContext?,
        reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        let session = command.writer.session
        switch agentSessionLinkModelReadiness(session) {
        case let failure? where [.targetNotIdle, .targetLoading].contains(failure):
            return .blocked(failure)
        case let failure? where [.providerSwitchUnconfirmed, .providerHandoverNeedsReview].contains(failure):
            return .switchRefused(code: failure.rawValue, detail: failure.message)
        default: break // Switch admission reports every other block with its reason.
        }
        guard let admittedAvailability = availability(), let handoff = scope?.handoff else { return .blocked(.endpointHost) }
        let selection: AgentModelCatalogRuntime.Selection
        do {
            selection = try AgentModelCatalogRuntime.shared.selection(modelID, availability: admittedAvailability)
        } catch {
            let admission = error as? AgentModelCatalogRuntime.AdmissionError
            return Self.modelRefusal(
                admission?.message ?? "Model catalogue admission failed.",
                code: admission?.diagnosticCode ?? "model_catalog_admission_failed",
                session: session, availability: admittedAvailability
            )
        }
        return await handoff.switchProviderAutomatically(
            to: selection, command: command,
            recheck: { [weak self] in
                guard let self, liveness().permitsDelivery, command.isCurrent,
                      agentSessionLinkObserverEndpoint(tabID: candidate.tabID) == candidate.domainEndpoint
                else { return .blocked(.endpointInvalidated) }
                guard availability() == admittedAvailability,
                      (try? AgentModelCatalogRuntime.shared.selection(modelID, availability: admittedAvailability)) != nil
                else {
                    return Self.modelRefusal(
                        "Destination model availability changed. Refresh agent_manage.list_agents and retry.",
                        code: "model_availability_changed", session: session, availability: availability() ?? admittedAvailability
                    )
                }
                return nil
            },
            reauthorize: reauthorize
        )
    }

    static func otherAgent(in modelID: String, than session: TabSession) -> AgentProviderKind? {
        guard let id = AgentModelSelectionID.parse(modelID), id.rawValue == modelID,
              let agent = AgentProviderKind(rawValue: id.agentRaw), agent != session.selectedAgent else { return nil }
        return agent
    }

    private static func modelRefusal(
        _ detail: String, code: String, session: TabSession, availability: AgentModelCatalog.AvailabilityContext
    ) -> AgentSessionLinkModelOutcome {
        let alternatives = AgentModelCatalogRuntime.shared.modelIDs(for: session.selectedAgent, availability: availability)
        return .refused(
            code: code,
            detail: detail + " Usable same-agent model_ids: [" + alternatives.joined(separator: ", ")
                + "]. Next: agent_manage {op: list_agents, roles_only: false} in the destination workspace.",
            alternatives: alternatives
        )
    }

    /// Delegation effort changes use the same exact writer as link model changes. The scope lease
    /// remains separate authority and is rechecked immediately before the synchronous commit.
    func delegationSetReasoningEffort(
        command: AgentSessionRuntimeStore.Command,
        effort: String,
        isStillAuthorized: @AgentSessionActor () -> Bool
    ) -> SessionAdminLifecycleOutcome {
        guard command.writer.scope === scope, command.isCurrent else {
            return .blocked("The target session has no current runtime writer.")
        }
        let session = command.writer.session
        guard agentSessionLinkModelReadiness(session) == nil else {
            return .blocked("The target is running; change effort when it is idle.")
        }
        let allowed: [String] = if session.selectedAgent.usesClaudeTooling {
            AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: session.selectedModelRaw, agentKind: session.selectedAgent
            ).map(\.rawValue)
        } else if session.selectedAgent == .codexExec {
            codexCoordinator?.reasoningEffortOptions(
                forModelRaw: session.selectedModelRaw, agentKind: session.selectedAgent
            ).map(\.rawValue) ?? []
        } else {
            []
        }
        guard !allowed.isEmpty else {
            return .invalid("The target's provider/model has no selectable effort.")
        }
        guard allowed.contains(effort) else {
            return .invalid("Unsupported effort '\(effort)' for the target's model. Supported: \(allowed.joined(separator: ", ")).")
        }
        guard isStillAuthorized(), command.isCurrent else {
            return .blocked("Delegated authority or the runtime writer ended before the change.")
        }
        guard command.writer.scope.executableHost?.permitsModelSelection(
            session, agent: session.selectedAgent, raw: session.selectedModelRaw
        ) ?? !session.computerUseBlocksProviderSwitch else {
            return .blocked(AgentSessionLinkSendFailure.targetBusy.message)
        }
        let usesClaude = session.selectedAgent.usesClaudeTooling
        let changed = usesClaude ? session.selectedClaudeEffortRaw != effort : session.selectedReasoningEffortRaw != effort
        if changed {
            session.selectedReasoningEffortRaw = effort
            if usesClaude { session.selectedClaudeEffortRaw = effort }
            session.isDirty = true
            command.writer.scope.persistence.scheduleSave(for: session)
            command.writer.scope.presentation.reasoningEffortChanged(session)
            if command.writer.isCurrent { command.writer.scope.mcp.handleObservedMCPStateChange(for: session) }
        }
        return .applied(changed: changed, fields: ["effort": effort, "model": session.selectedModelRaw])
    }

    private func agentSessionLinkModelReadiness(_ session: TabSession) -> AgentSessionLinkSendFailure? {
        AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        ))
    }

    /// Both idle admission and post-publication promotion have fenced this exact writer without suspension.
    func agentSessionLinkCommitModel(
        _ selection: AgentModelCatalogRuntime.Selection,
        command: AgentSessionRuntimeStore.Command
    ) -> AgentSessionLinkModelReceipt {
        let writer = command.writer
        let session = writer.session
        let changed = session.selectedModelRaw != selection.storedModelRaw
            || session.selectedReasoningEffortRaw != selection.reasoningEffortRaw
        if changed {
            session.selectedModelRaw = selection.storedModelRaw
            session.selectedReasoningEffortRaw = selection.reasoningEffortRaw
            session.isDirty = true
            writer.scope.persistence.scheduleSave(for: session)
            writer.scope.presentation.modelConfigurationChanged(session, selection: selection)
            Task {
                guard writer.isCurrent else { return }
                writer.scope.mcp.handleObservedMCPStateChange(for: session)
            }
        }
        return AgentSessionLinkModelReceipt(
            modelID: selection.id.rawValue, modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw, changed: changed
        )
    }
}
