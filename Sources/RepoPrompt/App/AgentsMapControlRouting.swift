import CryptoKit
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

struct AgentsMapLiveControls: AgentsMapControlBackend {
    var controlsEnabled: Bool {
        GlobalSettingsStore.sharedOptionalFeatures().isOn(.agentsMapLiveState)
    }

    func sharedPresence() async -> Wire.Presence? {
        OperatorPresenceCoordinator.sharedMapPresence().flatMap { Wire.Presence(rawValue: $0.rawValue) }
    }

    func controls(for target: Wire.Target, v2: Bool, authorization: Authorization) async -> Result<Wire.ControlsV2, AgentsMapControlFailure> {
        await AgentsMapDirectSendRouting.controls(for: target, v2: v2, authorization: authorization)
    }

    func prepare(
        _ change: Wire.ControlChange, target: Wire.Target, current: Wire.Controls, authorization: Authorization
    ) async -> Result<AgentsMapPreparedControl, AgentsMapControlFailure> {
        await AgentsMapDirectSendRouting.prepareControl(change, target: target, current: current, authorization: authorization)
    }
}

extension AgentsMapDirectSendRouting {
    private typealias Failure = AgentsMapControlFailure
    typealias Authorization = AgentsMapConnection.ControlAuthorization

    private static func availability(_ capture: HostCapture) -> AgentModelCatalog.AvailabilityContext? {
        capture.executor.commands.modelAvailability()?.masked(by: GlobalSettingsStore.sharedOptionalFeatures())
    }

    private static func digest(_ fields: [String]) -> String {
        Data(SHA256.hash(data: Data(fields.joined(separator: ":").utf8))).base64EncodedString()
    }

    /// Bind a review to the writer incarnation and its actual configuration, not a cached Map
    /// projection. Do not include transient claims made by the native switch/arming operations.
    private static func configuration(_ capture: HostCapture, authorization: Authorization?) -> String {
        let session = capture.session
        var fields = [
            capture.writer.identity.incarnationID.uuidString, String(session.isProviderSelectionLocked),
            String(session.mcpControlActivationGeneration), session.stopState.cancellationGeneration.uuidString,
            session.stopState.explicitStopGeneration.uuidString,
            String(GlobalSettingsStore.sharedOptionalFeatures().revision), String(CodexComputerUseActivation.switchOffCount),
            String(CodexComputerUseWorkflow.isEnabled)
        ]
        if let authorization {
            fields += [
                authorization.connectionID.uuidString, authorization.generation.uuidString,
                String(session.modelConfigurationGeneration), String(session.pendingHandoffRevision),
                session.selectedAgent.rawValue, String(AgentModelCatalogRuntime.shared.contentsRevision(for: session.selectedAgent))
            ]
        }
        return digest(fields)
    }

    private static func revision(_ capture: HostCapture, authorization: Authorization?) -> String {
        let session = capture.session
        let config = configuration(capture, authorization: authorization)
        if authorization != nil, session.runState.isActive {
            return runningRevision(session, configuration: config)
        }
        let presentation = capture.controlPresentation
        let idle = digest([
            config, String(session.controlGeneration), String(session.sourceItemsRevision), String(capture.workspaceRevision),
            capture.host.scope.presentation.admissionAttachment(for: session)?.generation.uuidString ?? "-",
            presentation?.attachment?.generation.uuidString ?? "-", presentation?.focusGeneration.map { String($0) } ?? "-"
        ])
        return authorization == nil ? idle : "v2." + idle
    }

    static func runningRevision(_ session: AgentTabSession, configuration: String) -> String {
        let owner = session.activeRunOwnership
        return "v2." + digest([
            configuration, String(session.nextModelGeneration), owner?.attemptID.uuidString ?? "-",
            owner?.binding.generation.uuidString ?? "-", currentTurnRequestID(for: session)?.uuidString ?? "-"
        ])
    }

    private static func current(_ capture: HostCapture, revision expected: String, authorization: Authorization) -> Bool {
        hostIsCurrent(capture) && revision(capture, authorization: expected.hasPrefix("v2.") ? authorization : nil) == expected
            && authorization.isCurrent
    }

    private static func hostIsCurrent(_ capture: HostCapture) -> Bool {
        let target = capture.target
        guard !Task.isCancelled, GlobalSettingsStore.sharedOptionalFeatures().isOn(.agentsMapLiveState),
              capture.writer.isCurrent, capture.host.workspaceActivation?.isCurrent == true,
              !capture.host.route.isClosing, !capture.host.scope.isRetiring,
              hostTargetIsCurrent(
                  target,
                  endpoint: capture.endpoint,
                  session: capture.session,
                  host: capture.host,
                  workspaceRevision: capture.workspaceRevision
              ) else { return false }
        if let presentation = capture.controlPresentation {
            guard let window = MCPRoutingInventory.shared.snapshot.agentWindow(withID: target.windowID),
                  window.windowIdentity == presentation.window, window.workspaceID == target.workspaceID,
                  presentation.toolsAllowed() else { return false }
        } else if capture.isPresentedByVisualWindow || capture.host.workspaceActivation?.detachedWindowToolsEnabled == false {
            return false
        }
        return true
    }

    static func currentModelID(_ session: AgentTabSession, choices: [AgentModelCatalogRuntime.Selection]) -> String {
        let agent = session.selectedAgent
        let raw = session.selectedModelRaw
        let fallback = "\(agent.rawValue):\(raw)"
        guard let effort = session.persistedReasoningEffortRaw else { return fallback }
        if agent.usesClaudeTooling {
            let base = ClaudeModelSpecifier(raw: raw).baseModel
            return choices.first {
                $0.reasoningEffortRaw == effort && ClaudeModelSpecifier(raw: $0.storedModelRaw).baseModel == base
            }?.id.rawValue ?? fallback
        }
        guard agent == .codexExec else { return fallback }
        /// Only strip a suffix the advertised catalog has already identified as an effort.
        func base(_ choice: AgentModelCatalogRuntime.Selection) -> String {
            if let variant = choice.option.effortVariant {
                return variant.baseModelRaw
            }
            let model = choice.storedModelRaw
            guard let encoded = choice.reasoningEffortRaw, model.hasSuffix("-" + encoded) else { return model }
            return String(model.dropLast(encoded.count + 1))
        }
        let selectedBase = choices.first { $0.storedModelRaw == raw }.map(base) ?? raw
        return choices.first { base($0) == selectedBase && $0.reasoningEffortRaw == effort }?.id.rawValue ?? fallback
    }

    private static func idle(_ session: AgentTabSession) -> Bool {
        session.operationAdmissionFailureMessage == nil && !session.isAwaitingWorkspaceAdoption
            && AgentSessionLinkDeliveryReadiness.isLocallyIdle(session)
            && AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(session)
    }

    static func canDisarm(_ session: AgentTabSession) -> Bool {
        session.selectedAgent == .codexExec && session.parentSessionID == nil && session.isCodexComputerUseArmed
            && session.codexComputerUseArmingRequestID == nil && session.codexComputerUseRevocationDepth == 0 && idle(session)
    }

    static func armingOriginIsCurrent(
        _ session: AgentTabSession, presentation: AgentSessionPresentationRuntime,
        expected: AgentSessionPresentationRuntime.Attachment?, requestID: UUID?, enabled: Bool
    ) -> Bool {
        guard enabled, let expected, session.selectedAgent == .codexExec, session.parentSessionID == nil,
              !session.isCodexComputerUseArmed, session.codexComputerUseArmingRequestID == requestID,
              session.codexComputerUseRevocationDepth == 0,
              presentation.admissionAttachment(for: session) == expected else { return false }
        return idle(session)
    }

    private static func canArm(_ capture: HostCapture, requestID: UUID? = nil) -> Bool {
        let session = capture.session
        guard session.pendingHandoff == .init(), capture.host.scope.handoff.providerSwitchMutation?.tabID != session.tabID,
              let presentation = capture.controlPresentation, presentation.focusIsCurrent(),
              MCPRoutingInventory.shared.snapshot.agentWindow(withID: capture.target.windowID)?.activeWorkspace?.activeComposeTabID == session.tabID,
              armingOriginIsCurrent(
                  session,
                  presentation: capture.host.scope.presentation,
                  expected: presentation.attachment,
                  requestID: requestID,
                  enabled: CodexComputerUseWorkflow.isEnabled
              ) else { return false }
        return capture.host.codexCoordinator.computerUseAdmissionMessage(session: session) == nil
    }

    /// Only ask the handover owner about connected providers with advertised models.
    static func switchModelIDs(
        from source: AgentProviderKind, availability: AgentModelCatalog.AvailabilityContext,
        catalog: AgentModelCatalogRuntime, permitted: ([AgentProviderKind]) -> [AgentProviderKind]
    ) -> [String] {
        var candidates: [AgentProviderKind] = []
        var choices: [AgentProviderKind: [AgentModelCatalogRuntime.Selection]] = [:]
        for agent in AgentProviderKind.allCases where agent != source {
            let advertised = catalog.advertisedSelections(for: agent, availability: availability)
            guard !advertised.isEmpty else { continue }
            candidates.append(agent)
            choices[agent] = advertised
        }
        guard !candidates.isEmpty else { return [] }
        return permitted(candidates).flatMap { choices[$0]?.map(\.id.rawValue) ?? [] }
    }

    enum ModelRoute { case routine, review, changed }

    /// Use native execution IDs, never display groups or model prices.
    static func modelRoute(
        from current: AgentModelCatalogRuntime.Selection?, to destination: AgentModelCatalogRuntime.Selection
    ) -> ModelRoute {
        guard let current, current.agent == destination.agent else { return .changed }
        let source = current.storedModelRaw
        let raw = destination.storedModelRaw
        switch current.agent {
        case .codexExec:
            guard current.codexServiceTier == destination.codexServiceTier else { return .changed }
            return current.option.isPlaceholderDefault || destination.option.isPlaceholderDefault ? .review : .routine
        case .openCode:
            guard let before = AgentModelCatalog.openCodeRawProviderComponents(from: source),
                  let after = AgentModelCatalog.openCodeRawProviderComponents(from: raw) else { return .review }
            guard before.providerID.utf8.elementsEqual(after.providerID.utf8) else { return .changed }
            /// The grouping parser intentionally trims and folds empty path segments. Consent cannot.
            func simple(_ value: String, _ parts: (providerID: String, modelID: String)) -> Bool {
                guard !parts.modelID.contains("/"), !value.contains(where: \.isWhitespace),
                      ![".", ".."].contains(parts.modelID), ![".", ".."].contains(parts.providerID) else { return false }
                let path = parts.providerID + "/" + parts.modelID
                return value == path || value == "opencode/" + path
            }
            guard simple(source, before), simple(raw, after), source.hasPrefix("opencode/") == raw.hasPrefix("opencode/") else { return .review }
            return .routine
        case .claudeCode, .grokBuild, .kimiCode, .claudeCodeGLM:
            return current.option.isPlaceholderDefault || destination.option.isPlaceholderDefault ? .review : .routine
        case .customClaudeCompatible, .cursor, .antigravity, .devin:
            return .review
        }
    }

    static func modelIDs(
        _ choices: [AgentModelCatalogRuntime.Selection], policy: AgentSessionRuntimeHost.ModelDestinationPolicy,
        v2: Bool, after currentID: String? = nil
    ) -> [String] {
        guard policy != .blocked, v2 || policy == .unrestricted else { return [] }
        let source = currentID.flatMap { id in choices.first { $0.id.rawValue.utf8.elementsEqual(id.utf8) } }
        return choices.compactMap { choice in
            guard policy.permits(choice.agent, inputModalities: choice.option.inputModalities),
                  currentID == nil || modelRoute(from: source, to: choice) != .changed else { return nil }
            return choice.id.rawValue
        }
    }

    static func nextModelReady(_ session: AgentTabSession) -> Bool {
        !session.computerUseTransitionInProgress
            && (session.isCodexComputerUseArmed || session.codexControllerFeatureState?.computerUseEnabled != true)
            && session.stopState.activeManagedStopID == nil && !session.subscriptionAccountBinding.blocksProviderOperations
            && session.pendingHandoff == .init() && !session.isAwaitingWorkspaceAdoption
            && session.selectedAgent.optionalFeature.map(GlobalSettingsStore.sharedOptionalFeatures().isOn) != false
    }

    private static func nextModelReady(_ capture: HostCapture) -> Bool {
        let session = capture.session
        guard nextModelReady(session), capture.host.modelDestinationPolicy(for: session) != .blocked,
              capture.host.scope.handoff.providerSwitchMutation?.tabID != session.tabID else { return false }
        if let summary = capture.host.scope.handoff.providerSwitchSummary(for: session), summary.outcome == nil { return false }
        return true
    }

    static func controls(
        for target: Wire.Target, v2: Bool, authorization: Authorization
    ) async -> Result<Wire.ControlsV2, AgentsMapControlFailure> {
        let capture: HostCapture
        switch await resolveExactHost(expected: target, forControls: true) {
        case let .failure(error): return .failure(.init(status: .closedOrMissing, code: error.code))
        case let .success(value): capture = value
        }
        let session = capture.session
        let features = GlobalSettingsStore.sharedOptionalFeatures()
        let available = capture.executor.commands.modelAvailability()?.masked(by: features)
        let stamp = revision(capture, authorization: v2 ? authorization : nil)
        let own = available.map {
            AgentModelCatalogRuntime.shared.advertisedSelections(for: session.selectedAgent, availability: $0)
        } ?? []
        let modelID = currentModelID(session, choices: own)
        let armed = session.isCodexComputerUseArmed
        let policy = capture.host.modelDestinationPolicy(for: session)
        var ids: [String] = []
        if let available, idle(session), session.selectedAgent.optionalFeature.map(features.isOn) != false {
            ids = modelIDs(own, policy: policy, v2: v2)
            if policy == .unrestricted {
                ids += switchModelIDs(from: session.selectedAgent, availability: available, catalog: .shared) {
                    capture.host.scope.handoff.automaticSwitchDestinations(for: session, among: $0)
                }
            }
        }
        let turn = v2 ? activeTurn(session) : nil
        var nextIDs: [String] = []
        var pendingID: String?
        if turn != nil, nextModelReady(capture) {
            nextIDs = modelIDs(own, policy: policy, v2: v2, after: modelID)
            if let pending = pendingNextModel(for: session),
               pending.configuration == configuration(capture, authorization: authorization), nextIDs.contains(pending.modelID)
            {
                pendingID = pending.modelID
            }
        }
        let presence = OperatorPresenceCoordinator.sharedMapPresence(endpoint: capture.endpoint).flatMap { Wire.Presence(rawValue: $0.rawValue) }
        guard current(capture, revision: stamp, authorization: authorization) else {
            return .failure(.init(status: .closedOrMissing, code: .targetChanged))
        }
        do {
            let base = try Wire.Controls(
                revision: stamp, modelID: modelID, modelIDs: ids, canSetModel: !ids.isEmpty,
                computerUseEnabled: armed, canSetComputerUse: armed ? canDisarm(session) : canArm(capture), presence: presence
            )
            return try .success(Wire.ControlsV2(
                base: base, turnID: turn, canSetNextModel: !nextIDs.isEmpty, nextModelIDs: nextIDs, nextModelID: pendingID,
                modelChangeConfirmation: v2 && authorization.routineAllowed ? .routineAllowed : .required
            ))
        } catch {
            return .failure(.init(status: .error, code: .notSendable))
        }
    }

    /// Only the selected provider is pinned. Warming another catalog during review or
    /// handover cannot invalidate it. Re-recording under the same generation can still
    /// change an option or its decomposed effort, so the generation alone is insufficient.
    @AgentSessionActor
    final class ReviewedModel {
        let selection: AgentModelCatalogRuntime.Selection
        private let catalog: AgentModelCatalogRuntime
        private let generation: UInt64

        init?(_ model: String, availability: AgentModelCatalog.AvailabilityContext, catalog: AgentModelCatalogRuntime) {
            guard let id = AgentModelSelectionID.parse(model), id.rawValue == model,
                  let agent = AgentProviderKind(rawValue: id.agentRaw) else { return nil }
            let generation = catalog.productionGeneration(for: agent)
            guard let selection = try? catalog.selection(model, availability: availability),
                  catalog.productionGeneration(for: agent) == generation else { return nil }
            self.selection = selection
            self.catalog = catalog
            self.generation = generation
        }

        func permitted(in capture: HostCapture, revision: String) -> Bool {
            let session = capture.session
            return (!session.isCodexComputerUseArmed || revision.hasPrefix("v2."))
                && capture.host.modelDestinationPolicy(for: session).permits(selection.agent, inputModalities: selection.option.inputModalities)
        }

        func isCurrent(availability: AgentModelCatalog.AvailabilityContext) -> Bool {
            guard let live = try? catalog.selection(selection.id.rawValue, availability: availability) else { return false }
            return live.option == selection.option && live.reasoningEffortRaw == selection.reasoningEffortRaw
                && live.codexServiceTier == selection.codexServiceTier
                && catalog.productionGeneration(for: selection.agent) == generation
        }
    }

    private enum PreparedChange {
        case model(ReviewedModel, routine: Bool)
        case next(UUID, ReviewedModel, clear: Bool)
        case computerUse(Bool)
    }

    static func pendingNextModel(for session: AgentTabSession) -> AgentTabSession.NextModel? {
        guard let pending = session.nextModel, pending.owner == session.activeRunOwnership,
              pending.turnID == activeTurn(session) else { return nil }
        return pending
    }

    private static func activeTurn(_ session: AgentTabSession) -> UUID? {
        guard session.runState.isActive, !session.terminalCommitInProgress, let owner = session.activeRunOwnership,
              session.isCurrentRunAttemptForCurrentBinding(owner) else { return nil }
        return currentTurnRequestID(for: session)
    }

    static func prepareControl(
        _ change: Wire.ControlChange, target: Wire.Target, current snapshot: Wire.Controls, authorization: Authorization
    ) async -> Result<AgentsMapPreparedControl, AgentsMapControlFailure> {
        let revision = snapshot.revision
        let stale = Failure(status: .closedOrMissing, code: .targetChanged)
        func prepared(
            _ change: PreparedChange, routine: Bool = false, review: AgentsMapConfirmation.Review?
        ) -> Result<AgentsMapPreparedControl, AgentsMapControlFailure> {
            .success(AgentsMapPreparedControl(routineModel: routine, confirm: {
                guard let review else { return .refused(.unauthorized) }
                return await AgentsMapConfirmation.present(replacing: false, review: review)
            }, commit: { reauthorize in
                await commitControl(change, target: target, revision: revision, authorization: authorization, reauthorize: reauthorize)
            }))
        }
        if change == .computerUse(false) { return prepared(.computerUse(false), review: nil) }
        guard case let .success(capture) = await resolveExactHost(expected: target, forControls: true) else { return .failure(stale) }
        let session = capture.session
        if case let .nextModel(turn, _) = change, activeTurn(session) != turn {
            return .failure(.init(status: .closedOrMissing, code: .turnChanged))
        }
        guard current(capture, revision: revision, authorization: authorization) else { return .failure(stale) }
        let title = capture.host.workspaceActivation?.oversightTitle(for: capture.endpoint) ?? "Agent chat"
        let chat = String(title.prefix(120))
        switch change {
        case let .model(model), let .nextModel(_, model):
            guard let available = availability(capture), let destination = ReviewedModel(model, availability: available, catalog: .shared),
                  destination.permitted(in: capture, revision: revision)
            else { return .failure(stale) }
            let source = try? AgentModelCatalogRuntime.shared.selection(snapshot.modelID, availability: available)
            let scope = modelRoute(from: source, to: destination.selection)
            let routine = scope == .routine && nextModelReady(capture)
            if case let .nextModel(turn, _) = change {
                guard scope != .changed, nextModelReady(capture) else { return .failure(stale) }
                let clear = snapshot.modelID.utf8.elementsEqual(model.utf8)
                let effect = clear ? "Keep \(model) for future turns, including queued messages."
                    : "After this turn succeeds, use \(model) for future turns, including queued messages. This turn stays on \(snapshot.modelID)."
                return prepared(.next(turn, destination, clear: clear), routine: routine, review: .init(
                    title: clear ? "Allow Map to clear the next model?" : "Allow Map to set the next model?",
                    action: clear ? "Clear Next Model" : "Set Next Model", chat: chat, sessionID: target.sessionID, effect: effect
                ))
            }
            guard snapshot.modelIDs.contains(model) else { return .failure(stale) }
            let switching = destination.selection.agent != session.selectedAgent
            let effect = "Change from \(snapshot.modelID) to \(model) for future turns, including queued messages."
                + (switching ? " This retires the current provider and prepares a handover. Chat history or a summary may be sent to the new provider on the next turn." : "")
            let bypass = routine && revision.hasPrefix("v2.") && authorization.routineAllowed
            return prepared(.model(destination, routine: bypass), routine: routine, review: .init(
                title: switching ? "Allow Map to switch providers?" : "Allow Map to change the model?",
                action: switching ? "Switch Provider" : "Change Model",
                chat: chat,
                sessionID: target.sessionID,
                effect: effect
            ))
        case .computerUse(true):
            guard canArm(capture) else { return .failure(stale) }
            return prepared(.computerUse(true), review: .init(
                title: "Allow Map to turn on Computer Use?",
                action: "Turn On",
                chat: chat,
                sessionID: target.sessionID,
                effect: "Codex can see your screen and control apps on this Mac in this chat, including on future turns started from Map. No macOS permissions are granted by this confirmation."
            ))
        case .computerUse(false): return .failure(stale)
        }
    }

    /// The automatic handover owns a composer claim. Its native switchRefusal checks idle
    /// ignoring only that claim. A same-provider change never owns a claim.
    static func modelLiveness(
        _ session: AgentTabSession, switching: Bool, isCurrent: Bool
    ) -> AgentSessionLinkSendLiveness {
        guard isCurrent, switching || idle(session), !session.computerUseTransitionInProgress,
              !switching || !session.computerUseBlocksProviderSwitch
        else { return .unavailable }
        return .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
    }

    private static func commitControl(
        _ change: PreparedChange, target: Wire.Target, revision expected: String, authorization: Authorization,
        reauthorize: @escaping @Sendable () async -> Wire.Reason.Code?
    ) async -> AgentsMapControlFailure? {
        let stale = Failure(status: .closedOrMissing, code: .targetChanged)
        guard case let .success(capture) = await resolveExactHost(expected: target, forControls: true) else { return stale }
        let session = capture.session
        let host = capture.host
        if let code = await reauthorize() {
            return .init(status: .error, code: code)
        }
        if case let .next(turn, _, _) = change, activeTurn(session) != turn {
            return .init(status: .closedOrMissing, code: .turnChanged)
        }
        guard current(capture, revision: expected, authorization: authorization) else { return stale }
        @AgentSessionActor func authorize() async -> Bool {
            guard await reauthorize() == nil else { return false }
            return current(capture, revision: expected, authorization: authorization)
        }
        switch change {
        case let .next(turn, destination, clear):
            guard let owner = session.activeRunOwnership, nextModelReady(capture), destination.permitted(in: capture, revision: expected),
                  destination.selection.agent == session.selectedAgent, let available = availability(capture),
                  destination.isCurrent(availability: available) else { return stale }
            let config = configuration(capture, authorization: authorization)
            guard runningRevision(session, configuration: config) == expected, authorization.isCurrent else { return stale }
            let activation = session.pendingCodexComputerUseActivation
            session.nextModel = clear ? nil : .init(
                owner: owner, turnID: turn, modelID: destination.selection.id.rawValue, configuration: config
            ) { session in
                // Capture only value fences, the reviewed selection and a revocable grant. Never retain the host or CLI.
                guard authorization.isCurrent, GlobalSettingsStore.sharedOptionalFeatures().isOn(.agentsMapLiveState),
                      case let .success(live) = await resolveExactHost(expected: target, forControls: true),
                      await authorization.revalidate() else { return nil }
                return {
                    guard live.session === session, hostIsCurrent(live), nextModelReady(live),
                          session.pendingCodexComputerUseActivation == activation, destination.permitted(in: live, revision: expected),
                          configuration(live, authorization: authorization) == config,
                          let fresh = availability(live), destination.isCurrent(availability: fresh),
                          destination.selection.agent == session.selectedAgent, authorization.isCurrent else { return false }
                    _ = live.executor.agentSessionLinkCommitModel(destination.selection, command: live.writer)
                    return true
                }
            }
            return nil
        case let .model(destination, routine):
            let agent = destination.selection.agent
            let model = destination.selection.id.rawValue
            guard destination.permitted(in: capture, revision: expected), idle(session), let candidate = capture.executor.agentSessionLinkModelCandidate(for: capture.endpoint),
                  agent.optionalFeature.map(GlobalSettingsStore.sharedOptionalFeatures().isOn) != false,
                  let available = availability(capture), destination.isCurrent(availability: available) else { return stale }
            let switching = agent != session.selectedAgent
            let outcome = await capture.executor.agentSessionLinkPerformSetModel(
                to: candidate, modelID: model,
                liveness: {
                    guard destination.permitted(in: capture, revision: expected), !routine || nextModelReady(capture), let fresh = availability(capture),
                          destination.isCurrent(availability: fresh) else { return .unavailable }
                    return modelLiveness(session, switching: switching, isCurrent: current(capture, revision: expected, authorization: authorization))
                },
                availability: { availability(capture) },
                reauthorize: { await authorize() ? .committed : .linkRevoked }
            )
            switch outcome {
            case .accepted: return nil
            case .blocked(.endpointInvalidated), .blocked(.linkRevoked): return stale
            case .blocked: return .init(status: .busy, code: .notSendable)
            case .invalid, .refused, .switchRefused: return .init(status: .error, code: .notSendable)
            }
        case .computerUse(false):
            guard canDisarm(session) else { return stale }
            await host.codexCoordinator.revokeCodexComputerUse(session: session, reason: "map-off")
            if capture.writer.isCurrent {
                host.w25_refreshSnapshotCache(for: session)
            }
            return nil
        case .computerUse(true):
            guard canArm(capture) else { return stale }
            let requestID = UUID()
            session.codexComputerUseArmingRequestID = requestID
            host.w25_refreshSnapshotCache(for: session)
            defer {
                if session.codexComputerUseArmingRequestID == requestID {
                    session.codexComputerUseArmingRequestID = nil
                    if capture.writer.isCurrent {
                        host.w25_refreshSnapshotCache(for: session)
                    }
                }
            }
            do {
                try await host.codexCoordinator.armCodexComputerUse(
                    session: session, requestID: requestID, consentIsCurrent: { authorization.computerUseIsCurrent }
                ) {
                    guard await authorize() else { return false }
                    return canArm(capture, requestID: requestID)
                }
                return nil
            } catch {
                return current(capture, revision: expected, authorization: authorization) ? .init(status: .error, code: .notSendable) : stale
            }
        }
    }
}
