import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptShared

struct AgentsMapDirectSendRoutingBackend: AgentsMapDirectSendBackend {
    func resolve(_ lookup: AgentsMapDirectSend.Lookup, epoch: UUID) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.resolve(lookup, epoch: epoch)
    }

    func resolveCreation(_ lookup: AgentsMapDirectSend.Lookup, epoch: UUID) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.resolve(lookup, epoch: epoch, includeResidentTarget: true)
    }

    func pending(_ target: AgentsMapDirectSend.PendingTarget, epoch: UUID) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.pending(target, epoch: epoch)
    }

    func submit(
        id: UUID,
        target: AgentsMapDirectSend.Target,
        text: String,
        when: AgentsMapDirectSend.SubmitWhen?,
        metadata: AgentExternalInputMetadata
    ) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.submit(id: id, expected: target, text: text, when: when, metadata: metadata)
    }

    func respond(
        id: UUID,
        target: AgentsMapDirectSend.Target,
        interactionID: UUID,
        answer: AgentsMapDirectSend.RespondAnswer
    ) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.respond(id: id, expected: target, interactionID: interactionID, answer: answer)
    }

    func stop(id: UUID, target: AgentsMapDirectSend.Target, turnID: UUID) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.stop(id: id, expected: target, turnID: turnID)
    }

    func create(
        id: UUID,
        workspaceID: UUID,
        text: String,
        metadata: AgentExternalInputMetadata,
        epoch: UUID
    ) async -> AgentsMapDirectSend.Response {
        await AgentsMapDirectSendRouting.create(id: id, workspaceID: workspaceID, text: text, metadata: metadata, epoch: epoch)
    }
}

/// App-owned target resolution and dispatch for local direct sends.
///
/// Every direct-send operation resolves through one windowless host resolver backed by
/// `AgentSessionRuntimeStore`. When no visual windows are open (`MCPRoutingInventory`), the entire
/// resolve/pending/submit/respond/stop/create path runs without touching `WindowStatesManager`.
/// When a visual window presents the host, an async presentation overlay supplies its visual
/// `window_id`, live open-tab ownership, and explicit window-tools switch while dispatch still
/// runs through the same host executor. Nothing here loads a session or opens a window.
@AgentSessionActor
enum AgentsMapDirectSendRouting {
    typealias Wire = AgentsMapDirectSend

    struct CaptureFailure: Error {
        let code: Wire.Reason.Code
        let committedSessionID: UUID?
        init(_ code: Wire.Reason.Code, committedSessionID: UUID? = nil) {
            self.committedSessionID = committedSessionID
            self.code = code
        }
    }

    struct HostCapture {
        let target: Wire.Target
        let session: AgentTabSession
        let host: AgentSessionRuntimeHost
        let executor: AgentSessionLinkExecutionRuntime
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let writer: AgentSessionRuntimeStore.Command
        let workspaceRevision: UInt64
        let isPresentedByVisualWindow: Bool
        let controlPresentation: ControlPresentation?
    }

    struct ControlPresentation {
        let window: ObjectIdentifier
        let focusGeneration: Int?
        let attachment: AgentSessionPresentationRuntime.Attachment?
        let toolsAllowed: @Sendable () -> Bool
        let focusIsCurrent: @Sendable () -> Bool
    }

    static func resolve(_ lookup: Wire.Lookup, epoch: UUID) async -> Wire.Response {
        await resolve(lookup, epoch: epoch, includeResidentTarget: false)
    }

    static func resolve(_ lookup: Wire.Lookup, epoch: UUID, includeResidentTarget: Bool) async -> Wire.Response {
        let request = Wire.Request.resolve(lookup)
        switch await captureHost(
            sessionID: lookup.sessionID,
            workspaceID: lookup.workspaceID,
            tabID: lookup.tabID,
            epoch: epoch
        ) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(capture):
            if let (status, code) = AgentSessionResidentInput(runtime: capture.executor).refusal(for: capture.session) {
                if includeResidentTarget, ExternalSessionCreation.Result.isResident(status) {
                    return .resolve(status: status, target: capture.target, reason: .init(code))
                }
                return AgentsMapDirectSendService.refusal(request, status: status, code: code)
            }
            return .resolve(status: .ready, target: capture.target, reason: nil)
        }
    }

    static func pending(_ pendingTarget: Wire.PendingTarget, epoch: UUID) async -> Wire.Response {
        let request = Wire.Request.pending(pendingTarget)
        let captured: HostCapture
        switch pendingTarget {
        case let .lookup(lookup):
            switch await captureHost(
                sessionID: lookup.sessionID,
                workspaceID: lookup.workspaceID,
                tabID: lookup.tabID,
                epoch: epoch
            ) {
            case let .failure(failure):
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
            case let .success(found):
                captured = found
            }
        case let .target(expected):
            switch await resolveExactHost(expected: expected) {
            case let .failure(failure):
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
            case let .success(found):
                captured = found
            }
        }
        if let interaction = pendingInteraction(for: captured.session, scope: captured.host.scope) {
            return .pending(status: .waiting, target: captured.target, interaction: interaction, reason: nil)
        }
        return .pending(status: .none, target: captured.target, interaction: nil, reason: nil)
    }

    static func submit(
        id: UUID,
        expected: Wire.Target,
        text: String,
        when: Wire.SubmitWhen? = nil,
        metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        let request = Wire.Request.submit(id: id, target: expected, text: text, when: when)
        let captured: HostCapture
        switch await resolveExactHost(expected: expected) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(found):
            captured = found
        }
        return await submitOnHost(captured, id: id, text: text, when: when, metadata: metadata)
    }

    static func respond(
        id: UUID,
        expected: Wire.Target,
        interactionID: UUID,
        answer: Wire.RespondAnswer
    ) async -> Wire.Response {
        let request = Wire.Request.respond(id: id, target: expected, interactionID: interactionID, answer: answer)
        let captured: HostCapture
        switch await resolveExactHost(expected: expected) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(found):
            captured = found
        }
        let session = captured.session
        let scope = captured.host.scope

        // Protected technical/permission approval cards are strictly manual-only in the Mac app.
        if matchesProtectedManualPrompt(interactionID: interactionID, on: session) {
            return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
        }
        guard let current = pendingInteraction(for: session, scope: scope) else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .interactionGone)
        }
        guard current.id == interactionID else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .interactionChanged)
        }
        guard current.kind == .question else {
            return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
        }
        guard case let .question(options, text) = answer else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
        }
        guard let interactions = scope.installedInteractions else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }

        if let pendingAsk = session.pendingAskUser, pendingAsk.interaction.id == interactionID {
            let interaction = pendingAsk.interaction
            guard interaction.questions.count == 1, let question = interaction.questions.first else {
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
            }
            let drafts: [String: AgentAskUserDraft]
            do {
                let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !options.isEmpty {
                    let structured = AgentAskUserAnswer(
                        answers: [],
                        selectedOptions: options,
                        customResponse: trimmed.isEmpty ? nil : trimmed,
                        skipped: false
                    )
                    drafts = try interaction.drafts(from: [question.id: structured])
                } else {
                    guard !trimmed.isEmpty else {
                        return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
                    }
                    drafts = try interaction.drafts(fromFlatAnswers: [question.id: [trimmed]])
                }
            } catch {
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
            }
            guard captured.writer.isCurrent, !hasManualApprovalBlocker(on: session) else {
                return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
            }
            do {
                guard try interactions.submitAskUserResponse(
                    command: captured.writer,
                    interactionID: interactionID,
                    draftsByQuestionID: drafts
                ) else {
                    let code: Wire.Reason.Code = pendingInteraction(for: session, scope: scope) == nil
                        ? .interactionGone : .interactionChanged
                    return AgentsMapDirectSendService.refusal(request, status: .error, code: code)
                }
            } catch {
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
            }
            scope.presentation.makeRunHooks().requestUIRefresh(session, true)
            return .receipt(
                id: id, status: .sent, accepted: true, persisted: false, dispatched: true,
                transcriptItemID: interactionID.uuidString, target: expected, reason: nil
            )
        }

        if let pendingInput = session.pendingUserInputRequest, pendingInput.id == interactionID {
            guard !pendingInput.questions.contains(where: { $0.isSecret || $0.isLegacyMCPToolApproval }) else {
                return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
            }
            guard pendingInput.questions.count == 1, let question = pendingInput.questions.first else {
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
            }
            let validLabels = Set(question.options.map(\.label))
            var answers: [String] = []
            for option in options {
                let trimmedOption = option.trimmingCharacters(in: .whitespacesAndNewlines)
                guard validLabels.contains(trimmedOption) else {
                    return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
                }
                answers.append(trimmedOption)
            }
            let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedText.isEmpty {
                if validLabels.contains(trimmedText) {
                    if !answers.contains(trimmedText) { answers.append(trimmedText) }
                } else if question.options.isEmpty || question.isOtherOptionEnabled {
                    answers.append(trimmedText)
                } else {
                    return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
                }
            }
            guard !answers.isEmpty else {
                return AgentsMapDirectSendService.refusal(request, status: .error, code: .invalidRequest)
            }
            guard captured.writer.isCurrent, !hasManualApprovalBlocker(on: session) else {
                return AgentsMapDirectSendService.refusal(request, status: .needsApproval, code: .manualApprovalRequired)
            }
            guard session.codexController != nil,
                  interactions.submitUserInputResponse(
                      command: captured.writer,
                      requestID: interactionID,
                      response: AgentRequestUserInputResponse(answersByQuestionID: [question.id: answers])
                  )
            else {
                let code: Wire.Reason.Code = pendingInteraction(for: session, scope: scope) == nil
                    ? .interactionGone : .interactionChanged
                return AgentsMapDirectSendService.refusal(request, status: .error, code: code)
            }
            scope.presentation.makeRunHooks().requestUIRefresh(session, true)
            return .receipt(
                id: id, status: .sent, accepted: true, persisted: false, dispatched: true,
                transcriptItemID: interactionID.uuidString, target: expected, reason: nil
            )
        }

        let code: Wire.Reason.Code = pendingInteraction(for: session, scope: scope) == nil
            ? .interactionGone : .interactionChanged
        return AgentsMapDirectSendService.refusal(request, status: .error, code: code)
    }

    static func stop(id: UUID, expected: Wire.Target, turnID: UUID) async -> Wire.Response {
        let request = Wire.Request.stop(id: id, target: expected, turnID: turnID)
        let captured: HostCapture
        switch await resolveExactHost(expected: expected) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(found):
            captured = found
        }
        let session = captured.session
        guard session.runState.isActive else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .notRunning)
        }
        guard currentTurnRequestID(for: session) == turnID else {
            return AgentsMapDirectSendService.refusal(request, status: .error, code: .turnChanged)
        }
        guard let execution = captured.host.scope.execution else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }
        await execution.cancelRun(
            tabID: session.tabID,
            session: session,
            intent: .userStop,
            completion: .terminalPublished,
            origin: .explicitStop
        )
        return .receipt(
            id: id, status: .stopped, accepted: true, persisted: false, dispatched: true,
            transcriptItemID: turnID.uuidString, target: expected, reason: nil
        )
    }

    static func create(
        id: UUID,
        workspaceID: UUID,
        text: String,
        metadata: AgentExternalInputMetadata,
        epoch: UUID
    ) async -> Wire.Response {
        let result = await publishResident(workspaceID: workspaceID, input: nil, admitted: { true })
        let request = Wire.Request.create(id: id, workspaceID: workspaceID, text: text)
        let published: PublishedResident
        switch result {
        case let .success(created): published = created
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: failure.code == .persistenceFailed ? .error : .closedOrMissing, code: failure.code)
        }
        let command = published.command
        let generation = published.configurationGeneration
        switch await captureHost(sessionID: command.identity.sessionID, workspaceID: workspaceID, tabID: command.writer.session.tabID, epoch: epoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(captured):
            guard command.isCurrent, captured.writer.identity == command.identity else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
            }
            return await submitOnHost(captured, id: id, text: text, when: nil, metadata: metadata, firstTurnOnly: true) { [weak session = captured.session] in
                session?.modelConfigurationGeneration == generation && session?.computerUseBlocksProviderSwitch == false
            }
        }
    }

    /// The caller owns peer authorization and workspace opening. This path can only use an active host.
    static func createResident(
        _ input: ExternalSessionCreation.Request, workspaceID: UUID, epoch: UUID,
        folder: DomainWorkspaceAuthorityClient.AgentFolder? = nil, expectedRoots: [String]? = nil,
        admitted: @escaping @Sendable () async -> Bool
    ) async -> ExternalSessionCreation.Result {
        typealias Reply = ExternalSessionCreation.Result
        let published: PublishedResident
        switch await publishResident(workspaceID: workspaceID, input: input, folder: folder, expectedRoots: expectedRoots, admitted: admitted) {
        case let .failure(failure):
            guard let id = failure.committedSessionID else {
                return Reply(key: input.key, status: .refused, reason: .init(failure.code))
            }
            return Reply(
                key: input.key,
                status: .partial,
                workspaceID: workspaceID,
                sessionID: id,
                deepLink: AgentSessionDeepLink.canonicalSessionURL(workspaceID: workspaceID, sessionID: id),
                readiness: .closedOrMissing,
                delivery: input.message == nil ? nil : .notSent,
                reason: .init(failure.code)
            )
        case let .success(created): published = created
        }
        let command = published.command
        let id = command.identity.sessionID
        let session = command.writer.session
        let tab = session.tabID
        let agent = session.selectedAgent
        let generation = published.configurationGeneration
        let selectionIsCurrent: AgentSessionResidentInput.TargetCheck = { [weak session] in
            agent.switchedOffMessage == nil && session?.modelConfigurationGeneration == generation && session?.computerUseBlocksProviderSwitch == false
        }
        let link = AgentSessionDeepLink.canonicalSessionURL(workspaceID: workspaceID, sessionID: id)
        var delivery: Reply.Delivery? = input.message == nil ? nil : .notSent
        var reason: Wire.Reason?
        func result(_ status: Wire.Status, _ target: Wire.Target?, _ failure: Wire.Reason?) -> Reply {
            let issue = reason ?? failure
            return Reply(
                key: input.key,
                status: issue == nil ? .created : .partial,
                workspaceID: workspaceID,
                sessionID: id,
                deepLink: link,
                readiness: status,
                target: target,
                delivery: delivery,
                reason: issue
            )
        }
        if let message = input.message {
            guard case let .success(capture) = await captureHost(sessionID: id, workspaceID: workspaceID, tabID: tab, epoch: epoch),
                  command.isCurrent, capture.writer.identity == command.identity, selectionIsCurrent()
            else {
                return result(.closedOrMissing, nil, .init(.targetChanged))
            }
            let receipt = await submitOnHost(
                capture, id: input.key, text: message, when: nil,
                metadata: .init(origin: .externalClient, requestId: input.key), firstTurnOnly: true, isCurrent: selectionIsCurrent
            )
            (delivery, reason) = creationDelivery(for: receipt)
        }
        switch await captureHost(sessionID: id, workspaceID: workspaceID, tabID: tab, epoch: epoch) {
        case let .failure(failure): return result(.closedOrMissing, nil, .init(failure.code))
        case let .success(capture):
            guard command.isCurrent, capture.writer.identity == command.identity else {
                return result(.closedOrMissing, nil, .init(.targetChanged))
            }
            if let (status, code) = AgentSessionResidentInput(runtime: capture.executor).refusal(for: capture.session) {
                return result(status, capture.target, Reply.isResident(status) ? nil : .init(code))
            }
            return result(.ready, capture.target, nil)
        }
    }

    /// A saved row is accepted even when provider dispatch was never attempted.
    nonisolated static func creationDelivery(for receipt: Wire.Response) -> (ExternalSessionCreation.Result.Delivery, Wire.Reason?) {
        guard case let .receipt(_, status, _, _, dispatched, _, _, failure) = receipt else {
            return (.unknown, .init(.outcomeUnknown, acceptanceUnknown: true))
        }
        if dispatched { return (.sent, failure) }
        if status == .queued { return (.queued, failure) }
        guard let failure else { return (.unknown, .init(.outcomeUnknown, acceptanceUnknown: true)) }
        return (failure.acceptanceUnknown || failure.code == .outcomeUnknown ? .unknown : .notSent, failure)
    }

    static func hasCreationHost(workspaceID: UUID) -> Bool {
        !creationHosts(workspaceID: workspaceID).isEmpty
    }

    private static func creationHosts(workspaceID: UUID) -> [AgentSessionRuntimeHost] {
        AgentSessionRuntimeStore.shared.retainedExecutionHosts.filter { candidate in
            candidate.route.identity.kind == .independent
                && !candidate.route.isClosing
                && !candidate.scope.isRetiring
                && candidate.workspaceActivation?.isCurrent == true
                && candidate.workspaceActivation?.retainedCarrierSessionID == nil
                && candidate.workspaceActivation?.key.owner.workspaceID == workspaceID
        }
    }

    private typealias PublishedResident = (command: AgentSessionRuntimeStore.Command, configurationGeneration: UInt64)

    private static func publishResident(
        workspaceID: UUID, input: ExternalSessionCreation.Request?, folder: DomainWorkspaceAuthorityClient.AgentFolder? = nil,
        expectedRoots: [String]? = nil, admitted: @escaping @Sendable () async -> Bool
    ) async -> Result<PublishedResident, CaptureFailure> {
        guard await admitted() else { return .failure(.init(.unauthorized)) }
        let inventory = MCPRoutingInventory.shared.snapshot
        guard !inventory.isTerminating, !Task.isCancelled, input?.retry != true,
              input?.workspaceID.map({ $0 == workspaceID }) != false, input?.folder == folder?.input else { return .failure(.init(.targetUnavailable)) }
        let hosts = creationHosts(workspaceID: workspaceID)
        guard input == nil || hosts.count <= 1 else { return .failure(.init(.ambiguousTarget)) }
        guard let host = hosts.first, let activation = host.workspaceActivation,
              let workspace = activation.workspaceLease?.snapshot else { return .failure(.init(.workspaceNotActive)) }

        if let expectedRoots, workspace.document.metadata.repoPaths != expectedRoots { return .failure(.init(.targetChanged)) }
        if let folder, await !(folder.isCurrent(in: workspace.document.metadata.repoPaths)) { return .failure(.init(.targetChanged)) }
        let createOverlay: WindowStatesManager.AgentsMapCreateVisualOverlay? = if !inventory.windows.isEmpty {
            await WindowStatesManager.shared.agentsMapCreateVisualOverlay(workspaceID: workspaceID)
        } else {
            nil
        }
        if let createOverlay, createOverlay.hasVisualWindow {
            guard createOverlay.allAllowDirectSend() else {
                return .failure(.init(.windowToolsDisabled))
            }
        } else {
            guard activation.detachedWindowToolsEnabled != false else {
                return .failure(.init(.windowToolsDisabled))
            }
        }

        let selection: ExternalSessionModel?
        if let input {
            guard let availability = activation.modelAvailability,
                  let resolved = ExternalSessionModel.resolve(
                      input,
                      preferredAgent: createOverlay?.preferredAgent,
                      preferredModel: createOverlay?.preferredModelRaw,
                      availability: availability
                  )
            else { return .failure(.init(.modelUnavailable)) }
            selection = resolved
        } else {
            selection = nil
        }
        func ownsDestination() -> Bool {
            guard !MCPRoutingInventory.shared.snapshot.isTerminating,
                  activation.owns(scope: host.scope, route: host.route), !host.scope.isRetiring, !Task.isCancelled else { return false }
            guard let selection else { return true }
            guard let current = activation.modelAvailability else { return false }
            if let createOverlay, createOverlay.hasVisualWindow {
                guard createOverlay.allAllowDirectSend() else { return false }
            } else if activation.detachedWindowToolsEnabled == false { return false }
            return selection.agent.switchedOffMessage == nil && AgentModelCatalog.isAgentAvailable(selection.agent, availability: current)
        }
        func matchesPlacement(_ candidate: DomainWorkspaceSnapshot) -> Bool {
            ownsDestination() && candidate.health.acceptsMutations && candidate.hasSamePlacement(as: workspace)
        }
        let allocation = AgentSessionCreationClaim(workspaceID: workspaceID)
        let created: AgentHostSessionCreation
        do {
            created = try await AgentHostSessionCreation.publish(
                on: host,
                allocation: allocation,
                kind: .directSend,
                name: input?.name,
                connectionID: nil,
                validateSource: {
                    guard ownsDestination(),
                          let current = await activation.authority.canonicalWorkspaceSnapshot(workspaceID)
                    else { return false }
                    if let folder, await !(folder.isCurrent(in: current.document.metadata.repoPaths)) { return false }
                    return matchesPlacement(current)
                },
                sourceIsCurrent: ownsDestination,
                provesSource: matchesPlacement
            )
        } catch {
            return .failure(.init(.persistenceFailed))
        }
        let session = created.command.writer.session
        // A chat the user starts from Map follows their setting. Outside clients keep Auto-edit on.
        if input == nil { session.autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled() }
        if let selection {
            selection.configure(session)
        } else if let preferredAgent = createOverlay?.preferredAgent {
            session.selectedAgent = preferredAgent
            if let preferredModelRaw = createOverlay?.preferredModelRaw {
                session.selectedModelRaw = preferredModelRaw
            }
        } else if let models = activation.modelAvailability {
            let normalized = AgentModelCatalog.normalizeSelection(agentRaw: nil, modelRaw: nil, availability: models)
            session.selectedAgent = normalized.agent
            session.selectedModelRaw = normalized.modelRaw
        }
        // Seed the same defaults startup would otherwise write after the first save. The provisional
        // writer cannot schedule a save, so use the coordinator's read-only effort resolver.
        if session.selectedAgent.usesClaudeNativeRuntime {
            session.selectedClaudeEffortRaw = host.claudeCoordinator.displayedClaudeEffortLevel(for: session).rawValue
        } else if session.selectedAgent.acpProviderID != nil {
            ACPIntegratedAgentModeRunner.applyDefaultModel(for: session, agentKind: session.selectedAgent)
        }
        // Capture before the first save. Changing effort and changing it back still invalidates this launch.
        let generation = session.modelConfigurationGeneration
        let committedCommand: AgentSessionRuntimeStore.Command
        do {
            guard await admitted() else {
                await created.discardIfProvisional()
                return .failure(.init(.unauthorized))
            }
            guard ownsDestination() else {
                await created.discardIfProvisional()
                return .failure(.init(.targetChanged))
            }
            committedCommand = try await created.commitConfiguredCreation()
        } catch {
            let writer = created.command.writer
            if input != nil, session.qualifiedRestorationReadiness == .authoritative(writer.restoration, .freshBindingDurablyCreated) {
                return .failure(.init(.targetChanged, committedSessionID: created.command.identity.sessionID))
            }
            await created.discardIfProvisional()
            return .failure(.init(.persistenceFailed))
        }
        if !MCPRoutingInventory.shared.snapshot.windows.isEmpty {
            await WindowStatesManager.shared.agentsMapSyncCreatedSessionPresentation(
                host: host, workspaceID: workspaceID
            )
        }
        if session.modelConfigurationGeneration != generation || (selection != nil && !ownsDestination()) {
            return .failure(.init(.targetChanged, committedSessionID: committedCommand.identity.sessionID))
        }
        return .success((committedCommand, generation))
    }

    // MARK: - Pending interaction projection & safety boundary

    static func currentTurnRequestID(for session: AgentTabSession) -> UUID? {
        session.currentTurnRequestID
    }

    /// Opaque UUID of the active pending interaction in the exact priority order of
    /// `pendingInteraction(for:scope:)` / `mcpPendingInteraction(for:)`, without reading prompt text.
    static func pendingInteractionID(for session: AgentTabSession) -> UUID? {
        if let review = session.pendingApplyEditsReview { return review.id }
        if let request = session.pendingCodexHookReview { return request.id }
        if let review = session.pendingWorktreeMergeReview { return review.id }
        if let approval = session.pendingApproval { return approval.id }
        if let request = session.pendingPermissionsRequest { return request.id }
        if let request = session.pendingMCPElicitationRequest { return request.id }
        if let request = session.pendingUserInputRequest { return request.id }
        if let pendingAsk = session.pendingAskUser { return pendingAsk.interaction.id }
        return nil
    }

    private static func hasManualApprovalBlocker(on session: AgentTabSession) -> Bool {
        session.pendingCodexHookReview != nil
            || session.pendingWorktreeMergeReview != nil
            || session.pendingApplyEditsReview != nil
            || session.pendingApproval != nil
            || session.pendingPermissionsRequest != nil
            || session.pendingMCPElicitationRequest != nil
            || !session.queuedMCPElicitationRequests.isEmpty
            || (session.pendingUserInputRequest?.questions.contains(where: { $0.isSecret || $0.isLegacyMCPToolApproval }) == true)
    }

    private static func matchesProtectedManualPrompt(interactionID: UUID, on session: AgentTabSession) -> Bool {
        if session.pendingCodexHookReview?.id == interactionID
            || session.pendingWorktreeMergeReview?.id == interactionID
            || session.pendingApplyEditsReview?.id == interactionID
            || session.pendingApproval(matching: interactionID) != nil
            || session.pendingPermissionsRequest?.id == interactionID
            || session.pendingMCPElicitationRequest?.id == interactionID
            || session.queuedMCPElicitationRequests.contains(where: { $0.id == interactionID })
        {
            return true
        }
        if let pendingInput = session.pendingUserInputRequest, pendingInput.id == interactionID,
           pendingInput.questions.contains(where: { $0.isSecret || $0.isLegacyMCPToolApproval })
        {
            return true
        }
        return false
    }

    private static func pendingInteraction(
        for session: AgentTabSession,
        scope: AgentSessionRuntimeStore.Scope
    ) -> Wire.PendingInteraction? {
        if let review = session.pendingApplyEditsReview {
            return .init(
                id: review.id,
                kind: .approval,
                text: "Review and approve pending edits to \(review.path).",
                freeText: false,
                multiple: false,
                options: [
                    .init(id: "accept", label: "accept", description: "Apply the pending edits"),
                    .init(id: "decline", label: "decline", description: "Reject the pending edits"),
                    .init(id: "cancel", label: "cancel", description: "Cancel without applying edits")
                ]
            )
        }
        guard let interaction = scope.mcp.mcpPendingInteraction(for: session) else { return nil }
        switch interaction.kind {
        case .instruction:
            return nil
        case .hookApproval, .approval, .mcpElicitation:
            let promptText = interaction.prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (promptText?.isEmpty == false ? promptText : nil) ?? interaction.title ?? ""
            return .init(
                id: interaction.id,
                kind: .approval,
                text: text,
                freeText: false,
                multiple: false,
                options: interaction.options.map {
                    .init(id: $0.label, label: $0.label, description: $0.description)
                }
            )
        case .userInput:
            let request = session.pendingUserInputRequest
            let isProtected = request?.questions.contains(where: { $0.isSecret || $0.isLegacyMCPToolApproval }) == true
            if isProtected {
                return .init(
                    id: interaction.id,
                    kind: .approval,
                    text: interaction.prompt ?? interaction.title ?? "",
                    freeText: false,
                    multiple: false,
                    options: (interaction.fields.first?.options ?? []).map {
                        .init(id: $0.label, label: $0.label, description: $0.description)
                    }
                )
            }
            let firstField = interaction.fields.first
            let text = if let request, request.questions.count > 1 {
                request.questions.map(\.question).joined(separator: "\n")
            } else {
                firstField?.prompt ?? interaction.prompt ?? interaction.title ?? ""
            }
            let freeText = (firstField?.allowsOther ?? false) || (firstField?.options.isEmpty ?? true)
            let options = (firstField?.options ?? []).map {
                Wire.PendingInteractionOption(id: $0.label, label: $0.label, description: $0.description)
            }
            return .init(
                id: interaction.id,
                kind: .question,
                text: text,
                freeText: freeText,
                multiple: false,
                options: options
            )
        case .question:
            if let pendingAsk = session.pendingAskUser {
                let ask = pendingAsk.interaction
                if ask.questions.count == 1, let q = ask.questions.first {
                    return .init(
                        id: ask.id,
                        kind: .question,
                        text: q.question,
                        freeText: q.allowsCustom,
                        multiple: q.allowsMultiple,
                        options: q.options.map { .init(id: $0.label, label: $0.label, description: $0.description) }
                    )
                }
                let current = pendingAsk.currentQuestion ?? ask.questions.first
                return .init(
                    id: ask.id,
                    kind: .question,
                    text: ask.questions.map(\.question).joined(separator: "\n"),
                    freeText: current?.allowsCustom ?? false,
                    multiple: current?.allowsMultiple ?? false,
                    options: (current?.options ?? []).map { .init(id: $0.label, label: $0.label, description: $0.description) }
                )
            }
            let firstField = interaction.fields.first
            let text = firstField?.prompt ?? interaction.prompt ?? interaction.title ?? ""
            let freeText = firstField?.allowsCustom ?? firstField?.allowsOther ?? false
            let multiple = firstField?.allowsMultiple ?? false
            let options = (firstField?.options ?? []).map {
                Wire.PendingInteractionOption(id: $0.label, label: $0.label, description: $0.description)
            }
            return .init(
                id: interaction.id,
                kind: .question,
                text: text,
                freeText: freeText,
                multiple: multiple,
                options: options
            )
        }
    }

    // MARK: - Single windowless host resolver

    static func resolveExactHost(expected: Wire.Target, forControls: Bool = false) async -> Result<HostCapture, CaptureFailure> {
        switch await captureHost(
            sessionID: expected.sessionID,
            workspaceID: expected.workspaceID,
            tabID: expected.tabID,
            epoch: expected.appEpoch, forControls: forControls
        ) {
        case let .failure(failure):
            return .failure(failure)
        case let .success(captured):
            guard captured.target == expected else {
                // A successor visual window adopting the same host retires the prior window's ID.
                if captured.isPresentedByVisualWindow, captured.target.windowID != expected.windowID {
                    return .failure(.init(.targetUnavailable))
                }
                return .failure(.init(.targetChanged))
            }
            return .success(captured)
        }
    }

    private static func captureHost(
        sessionID: UUID, workspaceID: UUID?, tabID: UUID?, epoch: UUID, forControls: Bool = false
    ) async -> Result<HostCapture, CaptureFailure> {
        guard !MCPRoutingInventory.shared.snapshot.isTerminating else { return .failure(.init(.targetUnavailable)) }
        let host: AgentSessionRuntimeHost
        let session: AgentTabSession
        let resolvedWorkspaceID: UUID
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID) {
        case .conflicting:
            return .failure(.init(.ambiguousTarget))
        case .unavailable:
            return .failure(.init(.targetUnavailable))
        case let .unique(writer):
            guard let canonicalHost = writer.currentCanonicalHost,
                  canonicalHost.route.identity.kind == .independent,
                  !canonicalHost.route.isClosing, !canonicalHost.scope.isRetiring,
                  let activation = canonicalHost.workspaceActivation, activation.isCurrent,
                  let ownerWorkspaceID = activation.key.owner.workspaceID
            else {
                return .failure(.init(.targetUnavailable))
            }
            host = canonicalHost
            session = writer.session
            resolvedWorkspaceID = ownerWorkspaceID
        }
        guard let activation = host.workspaceActivation else {
            return .failure(.init(.targetUnavailable))
        }

        // Placement can suspend while a window disables tools. Read the window policy last.
        let carrier = await activation.authority.agentCarrierPlacement(
            .init(workspaceID: resolvedWorkspaceID, contextID: session.tabID), sessionID: sessionID
        )
        let effectiveWindowID: Int
        let isPresentedByVisualWindow: Bool
        var controlPresentation: ControlPresentation?
        if !MCPRoutingInventory.shared.snapshot.windows.isEmpty {
            let overlay = await WindowStatesManager.shared.agentsMapVisualOverlay(
                host: host,
                workspaceID: resolvedWorkspaceID,
                tabID: session.tabID,
                sessionID: sessionID,
                isRetainedCarrier: activation.retainedCarrierSessionID != nil,
                controlSession: forControls ? ObjectIdentifier(session) : nil
            )
            controlPresentation = overlay.controlPresentation
            if overlay.presentingWindowIsAmbiguous {
                return .failure(.init(.ambiguousTarget))
            }
            if overlay.hasHeadlessOwningWindow {
                return .failure(.init(.targetUnavailable))
            }
            if let presentingWindowID = overlay.presentingWindowID {
                guard overlay.presentingWindowWorkspaceInitialized,
                      let activeWorkspaceID = overlay.presentingWindowWorkspaceID,
                      workspaceID.map({ $0 == activeWorkspaceID }) != false
                else {
                    return .failure(.init(.workspaceNotActive))
                }
                guard tabID.map({ $0 == session.tabID }) != false else {
                    return .failure(.init(.targetChanged))
                }
                guard AgentSessionMCPRuntime.isMCPResidentAppOwned(session) else {
                    return .failure(.init(.targetNotResident))
                }
                guard (overlay.toolsAllowed ?? activation.detachedWindowToolsEnabled) != false else {
                    return .failure(.init(.windowToolsDisabled))
                }
                guard overlay.presentingWindowOwnsOpenTab else {
                    return .failure(.init(.targetChanged))
                }
                effectiveWindowID = presentingWindowID
                isPresentedByVisualWindow = true
            } else {
                guard workspaceID.map({ $0 == resolvedWorkspaceID }) != false else {
                    return .failure(.init(.workspaceNotActive))
                }
                guard tabID.map({ $0 == session.tabID }) != false else {
                    return .failure(.init(.targetChanged))
                }
                guard AgentSessionMCPRuntime.isMCPResidentAppOwned(session) else {
                    return .failure(.init(.targetNotResident))
                }
                guard (overlay.toolsAllowed ?? activation.detachedWindowToolsEnabled) != false else {
                    return .failure(.init(.windowToolsDisabled))
                }
                effectiveWindowID = host.routeID
                isPresentedByVisualWindow = false
            }
        } else {
            guard workspaceID.map({ $0 == resolvedWorkspaceID }) != false else {
                return .failure(.init(.workspaceNotActive))
            }
            guard tabID.map({ $0 == session.tabID }) != false else {
                return .failure(.init(.targetChanged))
            }
            guard AgentSessionMCPRuntime.isMCPResidentAppOwned(session) else {
                return .failure(.init(.targetNotResident))
            }
            guard activation.detachedWindowToolsEnabled != false else {
                return .failure(.init(.windowToolsDisabled))
            }
            effectiveWindowID = host.routeID
            isPresentedByVisualWindow = false
        }

        guard session.permitsBoundOperationAndSave,
              !session.bindingTransitionInProgress,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              let executor = host.scope.linkExecution,
              let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, endpoint.windowID == host.routeID,
              let generation = endpoint.persistentBindingGeneration,
              let writer = executor.admit(endpoint: endpoint), writer.writer.session === session
        else { return .failure(.init(.targetUnavailable)) }
        guard let target = try? Wire.Target(
            windowID: effectiveWindowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
            sessionID: sessionID, appEpoch: epoch, persistentBindingGeneration: generation,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration
        ) else { return .failure(.init(.targetChanged)) }
        guard let carrier, carrier.placement != .absent, target.workspaceID == resolvedWorkspaceID,
              host.workspaceActivation === activation, activation.isCurrent else { return .failure(.init(.targetChanged)) }
        guard carrier.placement == .openTab else { return .failure(.init(.ambiguousTarget)) }
        // The canonical read suspended, so the live target must still be the one it described.
        guard writer.isCurrent, hostTargetIsCurrent(
            target, endpoint: endpoint, session: session, host: host, workspaceRevision: carrier.workspaceRevision
        ) else { return .failure(.init(.targetChanged)) }
        return .success(HostCapture(
            target: target, session: session, host: host, executor: executor, endpoint: endpoint,
            writer: writer, workspaceRevision: carrier.workspaceRevision,
            isPresentedByVisualWindow: isPresentedByVisualWindow, controlPresentation: controlPresentation
        ))
    }

    /// Final synchronous fence. Uses only lock-backed inventory and session-runtime state so it
    /// never hops to main. The admitted writer keeps its host when a window opens on it mid-send.
    static func hostTargetIsCurrent(
        _ target: Wire.Target, endpoint: DomainAgentSessionLinkEndpointIdentity, session: AgentTabSession,
        host: AgentSessionRuntimeHost, workspaceRevision: UInt64
    ) -> Bool {
        let inventory = MCPRoutingInventory.shared.snapshot
        guard !inventory.isTerminating,
              case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                  sessionID: target.sessionID, expectedWorkspaceID: target.workspaceID
              ), writer.session === session, writer.currentCanonicalHost === host
        else { return false }
        if inventory.windows.isEmpty {
            guard host.workspaceActivation?.detachedWindowToolsEnabled != false else { return false }
        } else if let window = inventory.window(withID: target.windowID), !window.isClosing {
            guard window.activeWorkspace(owningTab: target.tabID) != nil else { return false }
        }
        return host.workspaceActivation?.stillCarriesOpenTab(
            tabID: target.tabID, sessionID: target.sessionID, provenAt: workspaceRevision
        ) == true
            && host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint
            && AgentSessionMCPRuntime.isMCPResidentAppOwned(session) && !session.bindingTransitionInProgress
            && session.persistentSessionBindingIdentity?.generation == target.persistentBindingGeneration
            && String(session.bindingTransitionGeneration) == target.bindingTransitionGeneration
            && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: target.sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: target.sessionID)
    }

    static func submitOnHost(
        _ captured: HostCapture,
        id: UUID,
        text: String,
        when: Wire.SubmitWhen?,
        metadata: AgentExternalInputMetadata,
        firstTurnOnly: Bool = false,
        isCurrent: @escaping AgentSessionResidentInput.TargetCheck = { true }
    ) async -> Wire.Response {
        let expected = captured.target
        let endpoint = captured.endpoint
        let workspaceRevision = captured.workspaceRevision
        let context = AgentSessionResidentInput.Context(
            environment: { [weak executor = captured.executor, weak session = captured.session] in
                guard let executor, let session else { return nil }
                return executor.commands.managedInputEnvironment(session)
            },
            claimIdleTurn: { [weak executor = captured.executor, weak session = captured.session] in
                guard let executor, let session else { return nil }
                return executor.claimEmptyComposer(sessionID: expected.sessionID, tabID: expected.tabID, session: session)
            },
            // Revalidate canonical tab ownership and live tool-switch policy after each save or
            // queue wait; skips WindowStatesManager completely when no windows are open.
            revalidate: { [weak host = captured.host] in
                guard let host, let activation = host.workspaceActivation,
                      await activation.authority.agentCarrierPlacement(
                          .init(workspaceID: expected.workspaceID, contextID: expected.tabID), sessionID: expected.sessionID
                      )?.placement == .openTab else { return false }
                #if DEBUG
                    await activation.test_afterMapPlacement?()
                #endif
                let inventory = MCPRoutingInventory.shared.snapshot
                guard !inventory.isTerminating else { return false }
                if !inventory.windows.isEmpty {
                    let overlay = await WindowStatesManager.shared.agentsMapVisualOverlay(
                        host: host,
                        workspaceID: expected.workspaceID,
                        tabID: expected.tabID,
                        sessionID: expected.sessionID,
                        isRetainedCarrier: activation.retainedCarrierSessionID != nil
                    )
                    guard (overlay.toolsAllowed ?? activation.detachedWindowToolsEnabled) != false,
                          !overlay.presentingWindowIsAmbiguous, !overlay.hasHeadlessOwningWindow,
                          overlay.presentingWindowID == nil || overlay.presentingWindowOwnsOpenTab else { return false }
                } else if activation.detachedWindowToolsEnabled == false {
                    return false
                }
                return host.workspaceActivation === activation && activation.isCurrent
            },
            firstTurnOnly: firstTurnOnly
        )
        return await AgentSessionResidentInput(runtime: captured.executor).submitDirectSend(
            session: captured.session, endpoint: endpoint, incarnation: expected, requestID: id, text: text,
            when: when, writer: captured.writer, externalInputMetadata: metadata, context: context
        ) { [weak host = captured.host, weak session = captured.session] in
            guard let host, let session, isCurrent() else { return false }
            return hostTargetIsCurrent(
                expected, endpoint: endpoint, session: session, host: host, workspaceRevision: workspaceRevision
            )
        }
    }

    // MARK: - Live-state projection capture

    struct OpenWindowLiveStateDescriptor {
        let scope: AgentSessionRuntimeStore.Scope
        let workspaceID: UUID
        let workspaceName: String
        let primaryRepoPath: String?
        let isSystemWorkspace: Bool
        let activeTabID: UUID?
        let fallbackActiveSessionID: UUID?
        let tabName: @Sendable (UUID) -> String?
        let savedName: @Sendable (UUID) -> String?
    }

    static func captureLiveStateContent(
        openWindows: [OpenWindowLiveStateDescriptor?],
        runtimeStore: AgentSessionRuntimeStore
    ) async -> AgentsMapLiveStateProjection.Content {
        var windows: [AgentsMapLiveStateProjection.WindowEntry] = []
        var openScopes: [UUID: AgentSessionRuntimeStore.Scope] = [:]
        var sessions: [String: AgentsMapLiveStateProjection.SessionEntry] = [:]
        var busyParents: Set<UUID> = []

        // 1. Open windows and their loaded sessions.
        for case let window? in openWindows {
            openScopes[window.workspaceID] = window.scope
            let activeSessionID: UUID? = window.activeTabID.flatMap { tabID in
                window.scope.sessions[tabID]?.activeAgentSessionID ?? window.fallbackActiveSessionID
            }
            windows.append(.init(
                workspaceID: window.workspaceID.uuidString,
                workspaceName: window.workspaceName,
                primaryRepoPath: window.primaryRepoPath,
                isSystemWorkspace: window.isSystemWorkspace,
                isWindowless: false,
                activeTabID: window.activeTabID?.uuidString,
                activeSessionID: activeSessionID?.uuidString
            ))

            for session in window.scope.sessions.values {
                guard let sessionID = session.activeAgentSessionID else { continue }
                let key = sessionID.uuidString
                if sessions[key] != nil,
                   case let .unique(writer) = runtimeStore.resolveWriter(sessionID: sessionID),
                   writer.session !== session
                {
                    continue
                }
                let name = window.tabName(session.tabID)
                    ?? window.savedName(sessionID)
                    ?? "Untitled"
                let row = makeLiveStateSessionEntry(session: session, workspaceID: window.workspaceID, name: name)
                sessions[key] = row
                if row.settled == false, let parent = session.parentSessionID { busyParents.insert(parent) }
            }
        }

        // 2. Windowless-loaded workspaces and retained execution hosts.
        var windowlessWorkspaceIDs: Set<UUID> = []
        for host in runtimeStore.retainedExecutionHosts {
            guard host.route.identity.kind == .independent, !host.route.isClosing, !host.scope.isRetiring,
                  let activation = host.workspaceActivation, activation.isCurrent,
                  activation.owns(scope: host.scope, route: host.route),
                  let workspaceID = activation.key.owner.workspaceID
            else { continue }

            let boundSessions = host.scope.sessions.values.lazy.filter { $0.activeAgentSessionID != nil }
            let metadata = activation.workspaceLease?.snapshot.document.metadata
            let openScope = openScopes[workspaceID]
            if openScope == nil,
               !boundSessions.isEmpty,
               metadata?.isEphemeral != true,
               windowlessWorkspaceIDs.insert(workspaceID).inserted
            {
                let rawPrimaryRoot = activation.oversightPrimaryRoot
                    ?? metadata?.canonicalLoadableRepoPaths.first
                windows.append(.init(
                    workspaceID: workspaceID.uuidString,
                    workspaceName: activation.oversightWorkspaceName ?? metadata?.name ?? "Untitled Project",
                    primaryRepoPath: rawPrimaryRoot.map { ($0 as NSString).expandingTildeInPath },
                    isSystemWorkspace: metadata?.isSystemWorkspace ?? false,
                    isWindowless: true,
                    activeTabID: nil,
                    activeSessionID: nil
                ))
            }

            for session in boundSessions {
                // An adopted host may still have the title from before the open tab's rename.
                guard openScope?.sessions[session.tabID] !== session, let sessionID = session.activeAgentSessionID else { continue }
                let key = sessionID.uuidString
                if sessions[key] != nil,
                   case let .unique(writer) = runtimeStore.resolveWriter(sessionID: sessionID),
                   writer.session !== session
                {
                    continue
                }
                let name = activation.oversightTitle(tabID: session.tabID, sessionID: sessionID)
                    ?? activation.savedTitle
                    ?? "Agent Session"
                let row = makeLiveStateSessionEntry(session: session, workspaceID: workspaceID, name: name)
                sessions[key] = row
                if row.settled == false, let parent = session.parentSessionID { busyParents.insert(parent) }
            }
        }

        // Use each direct child's local activity before applying parent overrides.
        for id in busyParents {
            sessions[id.uuidString]?.settled = false
        }
        return .init(windows: windows, sessions: sessions)
    }

    static func makeLiveStateSessionEntry(
        session: AgentTabSession,
        workspaceID: UUID,
        name: String
    ) -> AgentsMapLiveStateProjection.SessionEntry {
        let pendingKind: String? = if let kind = liveStatePendingInteractionKind(for: session) {
            kind.rawValue
        } else if session.pendingCodexHookReview != nil {
            DomainAgentSessionLinkPendingInteractionKind.review.rawValue
        } else {
            nil
        }
        let hasPendingInteraction = pendingKind != nil
            || session.waitingPrompt != nil
            || session.runState == .waitingForApproval
            || session.runState == .waitingForQuestion
            || session.runState == .waitingForUser

        let pendingInteractionID = pendingInteractionID(for: session)?.uuidString
        let activeTurnID: String? = session.runState.isActive
            ? currentTurnRequestID(for: session)?.uuidString
            : nil
        let currentStep: String? = session.runState.isActive
            ? AgentsMapLiveStateProjection.sanitizeCurrentStep(session.runningStatusText)
            : nil

        let contextUsed = session.contextUsageSnapshot?.used
        let contextLimit = session.contextUsageSnapshot?.window ?? session.identityValidContextWindowCapacity
        let lastTurnID = session.transcript.turns.last?.id.uuidString
        let lastReplyAt = liveStateLastReplyTimestamp(for: session)
            .map(AgentsMapLiveStateProjection.formatISO8601UTC)

        let terminal = session.runLifecycle.lastEndedTurn
        let outcome: String? = switch terminal?.state {
        case .completed: "finished"
        case .cancelled: "interrupted"
        case .failed: "failed"
        default: nil
        }
        return .init(
            workspaceID: workspaceID.uuidString,
            tabID: session.tabID.uuidString,
            name: name,
            runState: session.runState.rawValue,
            hasPendingInteraction: hasPendingInteraction,
            pendingKind: pendingKind,
            pendingInteractionID: pendingInteractionID,
            activeTurnID: activeTurnID,
            currentStep: currentStep,
            contextUsed: contextUsed,
            contextLimit: contextLimit,
            lastTurnID: lastTurnID,
            lastReplyAt: lastReplyAt,
            agentKind: session.selectedAgent.rawValue,
            agentModel: session.selectedModelRaw,
            agentReasoningEffort: session.persistedReasoningEffortRaw,
            settled: AgentSessionLinkDeliveryReadiness.isLocallyIdle(session),
            lastOutcome: outcome, terminalID: terminal?.id
        )
    }

    private static func liveStatePendingInteractionKind(
        for session: AgentTabSession
    ) -> DomainAgentSessionLinkPendingInteractionKind? {
        if session.pendingApproval != nil { return .approval }
        if session.pendingPermissionsRequest != nil { return .permission }
        if session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil {
            return .review
        }
        if session.pendingAskUser != nil { return .question }
        if session.pendingUserInputRequest != nil || session.pendingMCPElicitationRequest != nil {
            return .input
        }
        return nil
    }

    private static func liveStateLastReplyTimestamp(for session: AgentTabSession) -> Date? {
        var latest: Date?
        if let lastTurn = session.transcript.turns.last,
           lastTurn.conclusionActivityID != nil || lastTurn.completedAt != nil || !lastTurn.responseSpans.isEmpty
        {
            latest = lastTurn.completedAt
                ?? lastTurn.responseSpans.last?.completedAt
                ?? lastTurn.responseSpans.last?.lastActivityAt
                ?? lastTurn.lastActivityAt
        }
        // Check only a small bounded tail of working items; never read message text.
        if let tailAssistantDate = session.items.reversed().prefix(32).first(where: { $0.kind == .assistant })?.timestamp {
            if let existing = latest {
                latest = max(existing, tailAssistantDate)
            } else {
                latest = tailAssistantDate
            }
        }
        return latest
    }
}

extension WindowStatesManager {
    @AgentSessionActor
    static func makeAgentsMapLiveStateSessionEntry(
        session: AgentTabSession,
        workspaceID: UUID,
        name: String
    ) -> AgentsMapLiveStateProjection.SessionEntry {
        AgentsMapDirectSendRouting.makeLiveStateSessionEntry(
            session: session,
            workspaceID: workspaceID,
            name: name
        )
    }

    struct AgentsMapVisualWindowOverlay {
        let presentingWindowID: Int?
        let presentingWindowIsAmbiguous: Bool
        let hasHeadlessOwningWindow: Bool
        let presentingWindowWorkspaceInitialized: Bool
        let presentingWindowWorkspaceID: UUID?
        let presentingWindowOwnsOpenTab: Bool
        /// With no current owner, read the last departing window's setting after the actor hop.
        let toolsAllowed: Bool?
        var controlPresentation: AgentsMapDirectSendRouting.ControlPresentation?
    }

    struct AgentsMapCreateVisualOverlay {
        let hasVisualWindow: Bool
        let allAllowDirectSend: @Sendable () -> Bool
        let preferredAgent: AgentProviderKind?
        let preferredModelRaw: String?
    }

    /// Snapshot of visual-window presentation facts for one canonical execution host.
    /// Called only when open windows exist; windowless direct sends never hop to main.
    func agentsMapVisualOverlay(
        host: AgentSessionRuntimeHost,
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        isRetainedCarrier: Bool,
        controlSession: ObjectIdentifier? = nil
    ) -> AgentsMapVisualWindowOverlay {
        let hostOwners = allWindows.filter {
            !$0.isClosing && $0.agentModeViewModel.runtimeHost === host
        }
        let visualOwners = hostOwners.filter { $0.nsWindow != nil }
        let hasHeadlessOwningWindow = hostOwners.count > visualOwners.count
        if visualOwners.count > 1 {
            return AgentsMapVisualWindowOverlay(
                presentingWindowID: nil,
                presentingWindowIsAmbiguous: true,
                hasHeadlessOwningWindow: hasHeadlessOwningWindow,
                presentingWindowWorkspaceInitialized: false,
                presentingWindowWorkspaceID: nil,
                presentingWindowOwnsOpenTab: false,
                toolsAllowed: false
            )
        }
        if let window = visualOwners.first {
            let isUnique = agentsMapVisualWindow(withID: window.windowID) === window
            let manager = window.workspaceManager
            let ownsOpenTab = Self.agentsMapWindowOwnsOpenTab(
                workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, in: manager
            )
            return AgentsMapVisualWindowOverlay(
                presentingWindowID: window.windowID,
                presentingWindowIsAmbiguous: !isUnique,
                hasHeadlessOwningWindow: hasHeadlessOwningWindow,
                presentingWindowWorkspaceInitialized: manager.isInitialized,
                presentingWindowWorkspaceID: manager.activeWorkspaceID,
                presentingWindowOwnsOpenTab: ownsOpenTab,
                toolsAllowed: !window.mcpServer.windowToolsExplicitlyDisabled,
                controlPresentation: controlSession.map { identity in
                    let vm = window.agentModeViewModel
                    let current = vm.currentTabID == tabID && vm.sessions[tabID].map(ObjectIdentifier.init) == identity
                        && !vm.isAwaitingWorkspaceAdoption && !vm.workspaceSwitchInFlight
                    let generation = current ? vm.sessionActivationGeneration : nil
                    return .init(
                        window: ObjectIdentifier(window), focusGeneration: generation,
                        attachment: current ? vm.runPresentationAttachments[identity] : nil,
                        toolsAllowed: { [weak server = window.mcpServer] in server?.windowToolsExplicitlyDisabled == false },
                        focusIsCurrent: { [weak vm] in generation != nil && vm?.sessionActivationGeneration == generation }
                    )
                }
            )
        }
        let workspaceOwners = isRetainedCarrier ? allWindows.filter {
            !$0.isClosing && $0.workspaceManager.activeWorkspaceID == workspaceID
        } : []
        return AgentsMapVisualWindowOverlay(
            presentingWindowID: nil,
            presentingWindowIsAmbiguous: false,
            hasHeadlessOwningWindow: hasHeadlessOwningWindow,
            presentingWindowWorkspaceInitialized: false,
            presentingWindowWorkspaceID: nil,
            presentingWindowOwnsOpenTab: false,
            toolsAllowed: workspaceOwners.isEmpty ? nil : workspaceOwners.allSatisfy { !$0.mcpServer.windowToolsExplicitlyDisabled }
        )
    }

    func agentsMapCreateVisualOverlay(workspaceID: UUID) -> AgentsMapCreateVisualOverlay {
        let matchingWindows = allWindows.filter {
            !$0.isClosing && $0.nsWindow != nil && $0.workspaceManager.isInitialized
                && $0.workspaceManager.activeWorkspaceID == workspaceID
        }
        let firstModel = matchingWindows.first?.agentModeViewModel
        let servers = matchingWindows.map(\.mcpServer)
        return AgentsMapCreateVisualOverlay(
            hasVisualWindow: !matchingWindows.isEmpty,
            allAllowDirectSend: { servers.allSatisfy { !$0.windowToolsExplicitlyDisabled } },
            preferredAgent: firstModel?.selectedAgent,
            preferredModelRaw: firstModel?.selectedModelRaw
        )
    }

    func agentsMapSyncCreatedSessionPresentation(host: AgentSessionRuntimeHost, workspaceID: UUID) async {
        let targets = allWindows.filter {
            !$0.isClosing && (
                $0.agentModeViewModel.runtimeHost === host
                    || $0.workspaceManager.activeWorkspaceID == workspaceID
            )
        }
        for window in targets {
            _ = await window.domainWorkspacePresentationBridge?.refreshForAgentAdmission()
        }
    }

    private static func agentsMapWindowOwnsOpenTab(
        workspaceID: UUID, tabID: UUID, sessionID: UUID, in manager: WorkspaceManagerViewModel
    ) -> Bool {
        guard manager.isInitialized, manager.activeWorkspaceID == workspaceID,
              let owner = manager.composeTabCarrierWorkspace(workspaceID: workspaceID),
              !owner.workspace.composeTabsDecodeWasLossy
        else { return false }
        let claims = manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID])
        guard claims.count == 1, let claim = claims.first else { return false }
        return claim.stashedTabID == nil && claim.workspaceID == workspaceID
            && claim.tab.id == tabID && claim.tab.activeAgentSessionID == sessionID
    }
}
