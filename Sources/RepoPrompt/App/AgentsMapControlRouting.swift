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

    func controls(for target: Wire.Target) async -> Result<Wire.Controls, AgentsMapControlFailure> {
        await AgentsMapDirectSendRouting.controls(for: target)
    }

    func prepare(_ change: Wire.ControlChange, target: Wire.Target, current: Wire.Controls) async -> AgentsMapPreparedControl? {
        await AgentsMapDirectSendRouting.prepareControl(change, target: target, current: current)
    }
}

extension AgentsMapDirectSendRouting {
    private typealias Failure = AgentsMapControlFailure

    /// Bind a review to the writer incarnation and its actual configuration, not a cached Map
    /// projection. Do not include transient claims made by the native switch/arming operations.
    private static func revision(_ capture: HostCapture) -> String {
        let session = capture.session
        let presentation = capture.controlPresentation
        let fields = [
            capture.writer.identity.incarnationID.uuidString, String(capture.workspaceRevision),
            String(session.controlGeneration), String(session.sourceItemsRevision), String(session.isProviderSelectionLocked),
            String(session.mcpControlActivationGeneration), session.stopState.cancellationGeneration.uuidString,
            capture.host.scope.presentation.admissionAttachment(for: session)?.generation.uuidString ?? "-",
            presentation?.attachment?.generation.uuidString ?? "-", presentation?.focusGeneration.map { String($0) } ?? "-",
            String(GlobalSettingsStore.sharedOptionalFeatures().revision), String(CodexComputerUseActivation.switchOffCount),
            String(CodexComputerUseWorkflow.isEnabled)
        ]
        return Data(SHA256.hash(data: Data(fields.joined(separator: ":").utf8))).base64EncodedString()
    }

    private static func current(_ capture: HostCapture, revision expected: String) -> Bool {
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
              ),
              revision(capture) == expected else { return false }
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
        guard let presentation = capture.controlPresentation, presentation.focusIsCurrent(),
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

    static func controls(for target: Wire.Target) async -> Result<Wire.Controls, AgentsMapControlFailure> {
        let capture: HostCapture
        switch await resolveExactHost(expected: target, forControls: true) {
        case let .failure(error): return .failure(.init(status: .closedOrMissing, code: error.code))
        case let .success(value): capture = value
        }
        let session = capture.session
        let features = GlobalSettingsStore.sharedOptionalFeatures()
        let available = capture.executor.commands.modelAvailability()?.masked(by: features)
        let stamp = revision(capture)
        let own = available.map {
            AgentModelCatalogRuntime.shared.advertisedSelections(for: session.selectedAgent, availability: $0)
        } ?? []
        let modelID = currentModelID(session, choices: own)
        let armed = session.isCodexComputerUseArmed
        let ready = session.codexComputerUseArmingRequestID == nil && session.codexComputerUseRevocationDepth == 0
        var ids: [String] = []
        if let available, ready, !armed, idle(session), session.selectedAgent.optionalFeature.map(features.isOn) != false {
            ids = own.map(\.id.rawValue)
            ids += switchModelIDs(from: session.selectedAgent, availability: available, catalog: .shared) {
                capture.host.scope.handoff.automaticSwitchDestinations(for: session, among: $0)
            }
        }
        let presence = OperatorPresenceCoordinator.sharedMapPresence(endpoint: capture.endpoint).flatMap { Wire.Presence(rawValue: $0.rawValue) }
        guard current(capture, revision: stamp) else { return .failure(.init(status: .closedOrMissing, code: .targetChanged)) }
        do {
            return try .success(Wire.Controls(
                revision: stamp, modelID: modelID, modelIDs: ids, canSetModel: !ids.isEmpty,
                computerUseEnabled: armed, canSetComputerUse: armed ? canDisarm(session) : canArm(capture), presence: presence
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

        func isCurrent(availability: AgentModelCatalog.AvailabilityContext) -> Bool {
            guard let live = try? catalog.selection(selection.id.rawValue, availability: availability) else { return false }
            return live.option == selection.option && live.reasoningEffortRaw == selection.reasoningEffortRaw
                && catalog.productionGeneration(for: selection.agent) == generation
        }
    }

    private enum PreparedChange: Sendable {
        case model(ReviewedModel)
        case computerUse(Bool)
    }

    static func prepareControl(_ change: Wire.ControlChange, target: Wire.Target, current snapshot: Wire.Controls) async -> AgentsMapPreparedControl? {
        let revision = snapshot.revision
        func prepared(_ change: PreparedChange, review: AgentsMapConfirmation.Review?) -> AgentsMapPreparedControl {
            AgentsMapPreparedControl(confirm: {
                guard let review else { return .refused(.unauthorized) }
                return await AgentsMapConfirmation.present(replacing: false, review: review)
            }, commit: { reauthorize in
                await commitControl(change, target: target, revision: revision, reauthorize: reauthorize)
            })
        }
        if change == .computerUse(false) { return prepared(.computerUse(false), review: nil) }
        guard case let .success(capture) = await resolveExactHost(expected: target, forControls: true),
              current(capture, revision: snapshot.revision) else { return nil }
        let title = capture.host.workspaceActivation?.oversightTitle(for: capture.endpoint) ?? "Agent chat"
        let chat = String(title.prefix(120))
        switch change {
        case let .model(model):
            guard snapshot.modelIDs.contains(model), let available = capture.executor.commands.modelAvailability(),
                  let destination = ReviewedModel(model, availability: available.masked(by: GlobalSettingsStore.sharedOptionalFeatures()), catalog: .shared)
            else { return nil }
            let switching = destination.selection.agent != capture.session.selectedAgent
            let effect = "Change from \(snapshot.modelID) to \(model) for future turns."
                + (switching ? " This retires the current provider and prepares a handover. Chat history or a summary may be sent to the new provider on the next turn." : "")
            return prepared(.model(destination), review: .init(
                title: switching ? "Allow Map to switch providers?" : "Allow Map to change the model?",
                action: switching ? "Switch Provider" : "Change Model",
                chat: chat,
                sessionID: target.sessionID,
                effect: effect
            ))
        case .computerUse(true):
            guard canArm(capture) else { return nil }
            return prepared(.computerUse(true), review: .init(
                title: "Allow Map to turn on Computer Use?",
                action: "Turn On",
                chat: chat,
                sessionID: target.sessionID,
                effect: "Codex can see your screen and control apps on this Mac in this chat, including on future turns started from Map. No macOS permissions are granted by this confirmation."
            ))
        case .computerUse(false): return nil
        }
    }

    /// The automatic handover owns a composer claim. Its native switchRefusal checks idle
    /// ignoring only that claim. A same-provider change never owns a claim.
    static func modelLiveness(
        _ session: AgentTabSession, switching: Bool, isCurrent: Bool
    ) -> AgentSessionLinkSendLiveness {
        guard isCurrent, switching || idle(session), !session.isCodexComputerUseArmed,
              session.codexComputerUseArmingRequestID == nil, session.codexComputerUseRevocationDepth == 0
        else { return .unavailable }
        return .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false)
    }

    private static func commitControl(
        _ change: PreparedChange, target: Wire.Target, revision expected: String,
        reauthorize: @escaping @Sendable () async -> Wire.Reason.Code?
    ) async -> AgentsMapControlFailure? {
        let stale = Failure(status: .closedOrMissing, code: .targetChanged)
        guard case let .success(capture) = await resolveExactHost(expected: target, forControls: true) else { return stale }
        let session = capture.session
        let host = capture.host
        if let code = await reauthorize() {
            return .init(status: .error, code: code)
        }
        guard current(capture, revision: expected) else { return stale }
        @AgentSessionActor func authorize() async -> Bool {
            guard await reauthorize() == nil else { return false }
            return current(capture, revision: expected)
        }
        switch change {
        case let .model(destination):
            let agent = destination.selection.agent
            let model = destination.selection.id.rawValue
            guard idle(session), let candidate = capture.executor.agentSessionLinkModelCandidate(for: capture.endpoint),
                  agent.optionalFeature.map(GlobalSettingsStore.sharedOptionalFeatures().isOn) != false,
                  let availability = capture.executor.commands.modelAvailability(),
                  destination.isCurrent(availability: availability) else { return stale }
            let switching = agent != session.selectedAgent
            let outcome = await capture.executor.agentSessionLinkPerformSetModel(
                to: candidate, modelID: model,
                liveness: {
                    guard destination.isCurrent(availability: availability) else { return .unavailable }
                    return modelLiveness(session, switching: switching, isCurrent: current(capture, revision: expected))
                },
                availability: capture.executor.commands.modelAvailability,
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
                try await host.codexCoordinator.armCodexComputerUse(session: session, requestID: requestID) {
                    guard await authorize() else { return false }
                    return canArm(capture, requestID: requestID)
                }
                return nil
            } catch {
                return current(capture, revision: expected) ? .init(status: .error, code: .notSendable) : stale
            }
        }
    }
}
