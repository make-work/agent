import RepoPromptMCPServer
import RepoPromptSettingsCore

// MARK: - Connection Management Components

import Combine
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Logging
import MCP
import Ontology
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

private let log = mcpConnectionManagerLog

extension ServerNetworkManager {
    private enum AgentsMapSendMethod: MCP.Method {
        static let name = AgentsMapDirectSend.method
        typealias Parameters = AgentsMapDirectSend.Document
        typealias Result = AgentsMapDirectSend.Response
    }

    private enum ExternalClientSendMethod: MCP.Method {
        static let name = ExternalClientSend.method
        typealias Parameters = ExternalClientSend.Request
        typealias Result = ExternalClientSend.Response
    }

    private enum ExternalSessionCreationMethod: MCP.Method {
        static let name = ExternalSessionCreation.method
        typealias Parameters = ExternalSessionCreation.Request
        typealias Result = AgentsMapDirectSend.Response
    }

    nonisolated static func directSendIdentityMatches(
        bootstrap: String?, initialized: String, hasRunBindingTicket: Bool = false
    ) -> Bool {
        let channels = DirectSocketClient.names
        guard channels.contains(initialized) || bootstrap.map({ channels.contains($0) }) == true else { return true }
        // A provider attempt and an independent direct client are disjoint roles.
        return !hasRunBindingTicket && bootstrap == initialized
    }

    func recordAgentsMapApprovedPeer(
        _ peer: MCPApprovalProcessIdentity,
        connectionID: UUID,
        clientName: String = AgentsMapDirectSend.clientName
    ) -> Bool {
        guard let generation = connectionLifecycleGenerationByID[connectionID],
              isCurrentConnection(connectionID, lifecycleGeneration: generation),
              bootstrapObservedPeerPIDByConnectionID[connectionID] == Int(peer.pid),
              bootstrapRunBindingTicketByConnectionID[connectionID] == nil,
              peer.effectiveUID == geteuid(),
              ServerController.bundledRepoPromptHelperIdentity(peerPID: peer.pid) == peer,
              isIndependentAgentsMapPeer(peer)
        else { return false }
        agentsMapApprovedPeers[connectionID] = DirectClientPeer(identity: peer, clientName: clientName)
        return true
    }

    func isIndependentAgentsMapPeer(_ peer: MCPApprovalProcessIdentity) -> Bool {
        var pid = peer.pid
        for _ in 0 ..< 16 {
            // Provider registrations are server-owned; do not select them by the advertised name.
            if expectedAgentPIDsByClient.values.contains(where: { $0.contains(pid) })
                || expectedAgentPIDsByRunID.values.contains(where: { $0.contains(pid) })
                || runPolicyStateByRunID.values.contains(where: { state in
                    state.expectedAgentPIDsByClient.values.contains { $0.contains(pid) }
                })
            {
                return false
            }
            guard let parent = parentPID(of: pid), parent >= 0, parent != pid else { return false }
            if parent <= 1 {
                return true
            }
            pid = parent
        }
        return false
    }

    private struct AgentsMapOrigin: Equatable {
        let windowID: Int?
        let runID: UUID?
        let livePurpose: MCPRunPurpose?
        let cachedPurpose: MCPRunPurpose?
        let routeConflict: Bool

        var hasRunEvidence: Bool {
            routeConflict || livePurpose.map { $0 != .unknown } == true || cachedPurpose.map { $0 != .unknown } == true
        }
    }

    private func agentsMapOrigin(_ connectionID: UUID) -> AgentsMapOrigin {
        let runID = runIDByConnectionID[connectionID]
        let cached = runID.flatMap { runPolicyStateByRunID[$0] }
        let routes = Set([
            presentationWindowByConnection[connectionID],
            resolvedPresentationWindowByConnection[connectionID],
            cached?.windowID,
            runID.flatMap { presentationWindowByRun[$0] }
        ].compactMap(\.self))
        return AgentsMapOrigin(
            windowID: routes.first, runID: runID, livePurpose: runPurposeByConnection[connectionID],
            cachedPurpose: cached?.purpose, routeConflict: routes.count > 1
        )
    }

    private func agentsMapConnectionIsAdmitted(_ connectionID: UUID, clientName: String) async -> Bool {
        guard isRunningState, let generation = connectionLifecycleGenerationByID[connectionID],
              isCurrentConnection(connectionID, lifecycleGeneration: generation),
              let connection = connections[connectionID] as? BootstrapSocketConnectionManager,
              bootstrapRunBindingTicketByConnectionID[connectionID] == nil,
              let approvedPeer = agentsMapApprovedPeers[connectionID], approvedPeer.clientName == clientName,
              await connection.hasApprovedInitialization()
        else { return false }
        let peer = approvedPeer.identity
        let origin = agentsMapOrigin(connectionID)
        guard origin.runID == nil, !origin.hasRunEvidence else { return false }
        let originAllowsExternal: Bool = {
            guard let windowID = origin.windowID else { return true }
            // Never substitute the requested target or the current frontmost window for the origin.
            guard let resources = MCPRoutingInventory.shared.snapshot.agentWindow(withID: windowID)?.route else { return false }
            guard !resources.isClosing else { return false }
            let contexts = resources.runRouteBindings
            // The ordinary tab resolver can release, hand over or install a binding. For this
            // gate, either an installed run context or an exact pending run mapping is evidence.
            return contexts.tabContextByConnectionID[connectionID]?.runID == nil
                && contexts.connectionIDToRunID[connectionID] == nil
        }()
        return originAllowsExternal && isRunningState
            && isCurrentConnection(connectionID, lifecycleGeneration: generation)
            && agentsMapOrigin(connectionID) == origin
            && bootstrapRunBindingTicketByConnectionID[connectionID] == nil
            && agentsMapApprovedPeers[connectionID] == approvedPeer
            && bootstrapObservedPeerPIDByConnectionID[connectionID] == Int(peer.pid)
            && ServerController.bundledRepoPromptHelperIdentity(peerPID: peer.pid) == peer
            && isIndependentAgentsMapPeer(peer)
    }

    func admittedDirectSendService(connectionID: UUID, clientName: String) async -> AgentsMapDirectSendService? {
        guard await agentsMapConnectionIsAdmitted(connectionID, clientName: clientName) else { return nil }
        if let existing = agentsMapDirectSendService { return existing }
        let created = AppDomainRuntimeComposition.makeAgentsMapDirectSendService()
        agentsMapDirectSendService = created
        return created
    }

    func handleAgentsMap(_ document: AgentsMapDirectSend.Document, connectionID: UUID) async -> AgentsMapDirectSend.Response {
        guard let service = await admittedDirectSendService(connectionID: connectionID, clientName: AgentsMapDirectSend.clientName),
              let socket = connections[connectionID] as? BootstrapSocketConnectionManager
        else { return AgentsMapDirectSendService.refusal(document, status: .error, code: .unauthorized, unknown: document.refusalAcceptanceUnknown) }
        guard case .connect = document else {
            let peer = AgentsMapDirectSendService.ControlPeer(isCurrent: { [weak self, weak socket] in
                guard let socket, await socket.canConfirm() else { return false }
                return await self?.agentsMapConnectionIsAdmitted(connectionID, clientName: AgentsMapDirectSend.clientName) == true
            }, whileConnected: { [weak socket] prompt in
                guard let socket else { return .refused(.connectionDenied) }
                return await socket.confirmWhileConnected(busy: .refused(.confirmationOpen), prompt) ?? .refused(.connectionDenied)
            })
            return await service.handle(document, controlPeer: peer)
        }
        let busy = AgentsMapDirectSendService.refusal(document, status: .busy, code: .confirmationOpen)
        return await socket.confirmWhileConnected(busy: busy) {
            await service.handle(document) { replacing in
                let decision = await AgentsMapConfirmation.present(replacing: replacing)
                return await socket.canConfirm() ? decision : .refused(.connectionDenied)
            }
        } ?? AgentsMapDirectSendService.refusal(document, status: .error, code: .connectionDenied)
    }

    func handleExternalCreation(_ request: ExternalSessionCreation.Request, connectionID: UUID) async -> AgentsMapDirectSend.Response {
        let denied = ExternalSessionCreation.Result(key: request.key, status: .refused, reason: .init(.unauthorized, acceptanceUnknown: request.retry))
        guard let service = await admittedDirectSendService(connectionID: connectionID, clientName: ExternalClientSend.clientName),
              let socket = connections[connectionID] as? BootstrapSocketConnectionManager else { return .creation(denied) }
        return await service.createExternalSession(request) { [weak self, weak socket] in
            guard let socket else { return denied }
            return await ExternalSessionWorkspace.create(
                request, epoch: service.epoch, store: AppDomainRuntimeComposition.shared.runtime.workspaceStore,
                whileConnected: { await socket.confirmWhileConnected($0) }
            ) { [weak self] in
                guard await socket.canConfirm() else { return false }
                return await self?.agentsMapConnectionIsAdmitted(connectionID, clientName: ExternalClientSend.clientName) == true
            }
        }
    }

    private enum OperatorPresenceMethod: MCP.Method {
        static let name = OperatorPresence.method
        typealias Parameters = OperatorPresence.SocketParameters
        typealias Result = OperatorPresence.Response
    }

    func admitOperatorPresence(connectionID: UUID) async -> Bool {
        guard await agentsMapConnectionIsAdmitted(connectionID, clientName: OperatorPresence.clientName) else { return false }
        return agentsMapApprovedPeers.removeValue(forKey: connectionID) != nil
    }

    func registerHandlers(for server: MCP.Server, connectionID: UUID) async {
        await server.withMethodHandler(OperatorPresenceMethod.self) { [weak self] params in
            guard GlobalSettingsStore.sharedOptionalFeatures().isOn(.operatorPresence),
                  await self?.admitOperatorPresence(connectionID: connectionID) == true
            else {
                return OperatorPresence.Response(requestID: nil, error: "unavailable")
            }
            return await OperatorPresenceRouting.handleAdmitted(params)
        }
        await server.withMethodHandler(AgentsMapSendMethod.self) { [weak self] document in
            await self?.handleAgentsMap(document, connectionID: connectionID)
                ?? AgentsMapDirectSendService.refusal(document, status: .error, code: .unauthorized, unknown: document.refusalAcceptanceUnknown)
        }
        await server.withMethodHandler(ExternalSessionCreationMethod.self) { [weak self] request in
            guard let self else {
                return AgentsMapDirectSend.Response.creation(.init(key: request.key, status: .refused, reason: .init(.unauthorized, acceptanceUnknown: request.retry)))
            }
            return await handleExternalCreation(request, connectionID: connectionID)
        }
        await server.withMethodHandler(ExternalClientSendMethod.self) { [weak self] request in
            guard let service = await self?.admittedDirectSendService(connectionID: connectionID, clientName: ExternalClientSend.clientName) else {
                let unknown = if case .receipt = request { true } else { false }
                return AgentsMapDirectSendService.refusal(request.legacyIdentity, status: .error, code: .unauthorized, unknown: unknown)
            }
            return await service.handleExternalClient(request)
        }

        // ------------------------------------------------------------------
        //  prompts/list
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListPrompts.self) { _ in
            connectionLog("Handling ListPrompts request for \(connectionID)")
            return await ListPrompts.Result(prompts: MCPPromptRegistry.listPrompts(agent: self.workflowPromptContext(for: connectionID)))
        }

        // ------------------------------------------------------------------
        //  prompts/get
        // ------------------------------------------------------------------
        await server.withMethodHandler(GetPrompt.self) { params in
            connectionLog("Handling GetPrompt request name=\(params.name) for \(connectionID)")
            let promptArguments = params.arguments?.mapValues { Value.string($0) }
            return try await MCPPromptRegistry.getPrompt(named: params.name, arguments: promptArguments, agent: self.workflowPromptContext(for: connectionID))
        }

        // ------------------------------------------------------------------
        //  resources/list
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListResources.self) { _ in
            connectionLog("Handling ListResources request for \(connectionID)")
            return ListResources.Result(
                resources: [
                    Resource(
                        name: "RepoPrompt Instructions",
                        uri: "repoprompt://instructions",
                        description: "Usage instructions for RepoPrompt MCP tools - read this to understand how to effectively use the available tools",
                        mimeType: "text/plain"
                    )
                ],
                nextCursor: nil
            )
        }

        // ------------------------------------------------------------------
        //  resources/templates/list
        // ------------------------------------------------------------------
        await server.withMethodHandler(ListResourceTemplates.self) { _ in
            connectionLog("Handling ListResourceTemplates request for \(connectionID)")
            return ListResourceTemplates.Result(templates: [], nextCursor: nil)
        }

        // ------------------------------------------------------------------
        //  resources/read
        // ------------------------------------------------------------------
        await server.withMethodHandler(ReadResource.self) { [weak self] params in
            guard let self else { throw MCPError.internalError("Server unavailable") }
            connectionLog("Handling ReadResource request for \(connectionID), uri=\(params.uri)")

            switch params.uri {
            case "repoprompt://instructions":
                let hydratedPolicy = await hydratePersistedAgentModePolicyForConnectionIfNeeded(
                    connectionID: connectionID,
                    reason: "resources/read-instructions"
                )
                let purpose = await effectivePolicyState(for: connectionID).purpose
                if hydratedPolicy {
                    mcpPolicyLog("hydrated policy before resources/read instructions connection=\(connectionID) purpose=\(purpose.rawValue)")
                }
                return ReadResource.Result(
                    contents: [
                        .text(RepoPromptMCPInstructions.text(for: purpose), uri: params.uri, mimeType: "text/plain")
                    ]
                )
            default:
                throw MCPError.invalidParams("Unknown resource URI: \(params.uri)")
            }
        }

        // ------------------------------------------------------------------
        //  tools/list  (UPDATED)
        // ------------------------------------------------------------------
        let listSocketIncarnation = runCatalogSocketIncarnation(for: connectionID)
        await server.withMethodHandler(ListTools.self) { [weak self] _ in
            guard let self, let listSocketIncarnation else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
            do {
                return try await handleListTools(incarnation: listSocketIncarnation)
            } catch is CatalogSampleRejected {
                throw MCPError.internalError(Self.runCatalogNotReadyDetail)
            }
        }

        // ------------------------------------------------------------------
        //  tools/call  (UPDATED)
        // ------------------------------------------------------------------
        await server.withMethodHandler(CallTool.self) { [weak self] params in
            guard let self else {
                return CallTool.Result(
                    content: [MCP.Tool.Content.text(text: "Server unavailable", annotations: nil, _meta: nil)],
                    isError: true
                )
            }

            return await handleCallTool(params, connectionID: connectionID)
        }
    }

    private struct CompletedCatalogList {
        let startup: MCPStartupCatalog?
        let result: ListTools.Result
        let completion: RunCatalogListCompletion
        let hydrated: Bool
        let runID: UUID?
        let shapingRoute: AgentSessionLinkRunCatalogRouteToken?
        let advertisementRevision: UInt64
        let offerExpiresAt: Date?
        let catalogStartProjectionRevision: UInt64
    }

    private static let runCatalogNotReadyDetail = "Tool catalog not ready. Please retry."

    private struct CatalogSampleRejected: Error {}
    private static let listReadinessTimeout: TimeInterval = 2

    private func catalogSampleRejected(_ stage: String, incarnation: RunCatalogSocketIncarnation, runID: UUID?) -> CatalogSampleRejected {
        #if DEBUG
            if let runID {
                let connectionID = incarnation.connectionID
                debugRecordRunRoutingEvent(
                    runID: runID, event: "catalog_list_sample_rejected", connectionID: connectionID,
                    fields: [
                        "stage": stage,
                        "has_successful_list": String(runCatalogListSuccessByConnectionID[connectionID]?.matches(incarnation, runID: runID) == true)
                    ]
                )
            }
        #endif
        return CatalogSampleRejected()
    }

    struct AntigravityListAdmissionToken: Equatable {
        let socket: RunCatalogSocketIncarnation
        let runID: UUID
        let routingGeneration: UInt64
        let admissionRevision: UUID
    }

    /// Verifies that a live socket belongs to an app-managed Antigravity run using either
    /// current run-owned Antigravity PID ancestry or exact current ticket ownership bound to
    /// run/policy/helper PID. Client name or submitted ticket alone never qualifies.
    func verifiedAntigravityListAdmissionToken(
        for incarnation: RunCatalogSocketIncarnation
    ) -> AntigravityListAdmissionToken? {
        guard runCatalogSocketIsCurrent(incarnation),
              let antigravityFamily = AgentProviderKind.antigravity.mcpClientNameHint
        else { return nil }
        let connectionID = incarnation.connectionID
        let admittedClientName: String? = if let admitted = clientIDByConnection[connectionID] {
            admitted
        } else if let context = identityContextByConnection[connectionID], context.hasHandshake {
            context.clientName
        } else {
            nil
        }
        guard let admittedClientName,
              MCPClientIdentity.sameFamily(admittedClientName, antigravityFamily),
              let runID = runIDByConnectionID[connectionID],
              admittedPolicyRunIDs.contains(runID),
              let state = runPolicyStateByRunID[runID],
              let routingGeneration = runRoutingAuthorityGenerationByRunID[runID],
              revocationFenceGenerationByRunID[runID] != routingGeneration,
              let observedPeerPID = bootstrapObservedPeerPIDByConnectionID[connectionID],
              observedPeerPID > 1
        else { return nil }
        if let receipt = state.cleanupReceipt, receipt.routeOwner != nil, !ownsRunRegistration(receipt) {
            return nil
        }

        let antigravityPIDs = expectedAgentPIDs(for: antigravityFamily)
            .intersection(expectedAgentPIDs(for: antigravityFamily, runID: runID))
        if !antigravityPIDs.isEmpty,
           isAncestor(expectedPIDs: antigravityPIDs, ofPid: pid_t(observedPeerPID))
        {
            return AntigravityListAdmissionToken(
                socket: incarnation,
                runID: runID,
                routingGeneration: routingGeneration,
                admissionRevision: state.admissionRevision
            )
        }

        if let ticket = bootstrapRunBindingTicketByConnectionID[connectionID],
           let receipt = state.cleanupReceipt,
           isCurrentTicket(ticket, receipt: receipt),
           let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID],
           connectionIDBySessionToken[sessionKey] == connectionID,
           let affinity = preferredLiveRunAffinity(for: antigravityFamily, sessionKey: sessionKey),
           affinity.runID == runID,
           let ticketOwner = affinity.ticketOwner,
           ticketOwner.policyID == receipt.policyID,
           ticketOwner.helperPID == observedPeerPID
        {
            return AntigravityListAdmissionToken(
                socket: incarnation,
                runID: runID,
                routingGeneration: routingGeneration,
                admissionRevision: state.admissionRevision
            )
        }

        return nil
    }

    private func isCurrentAntigravityListAdmission(_ token: AntigravityListAdmissionToken) -> Bool {
        verifiedAntigravityListAdmissionToken(for: token.socket) == token
    }

    private func handleListTools(incarnation: RunCatalogSocketIncarnation) async throws -> ListTools.Result {
        try Task.checkCancellation()
        if let admissionToken = verifiedAntigravityListAdmissionToken(for: incarnation) {
            let pacer = antigravityToolListPacer
            let outcome: MCPToolListAdmissionPacer.Outcome
            switch pacer.reserve(
                connectionID: incarnation.connectionID,
                runID: admissionToken.runID
            ) {
            case let .resolved(resolved):
                outcome = resolved
            case let .pending(ticket):
                #if DEBUG
                    if let beforeWait = debugBeforeAntigravityPacerWaitForTesting {
                        await beforeWait(incarnation.connectionID, admissionToken.runID)
                    }
                #endif
                outcome = await pacer.wait(for: ticket)
            }
            switch outcome {
            case .immediate, .paced, .overflowBypass, .maxWaitBypass:
                break
            case .cancelled:
                throw CancellationError()
            case .dropped:
                throw MCPError.internalError(Self.runCatalogNotReadyDetail)
            }
            try Task.checkCancellation()
            guard isCurrentAntigravityListAdmission(admissionToken) else {
                throw MCPError.internalError(Self.runCatalogNotReadyDetail)
            }
        }
        return try await listTools(incarnation: incarnation)
    }

    private func listTools(incarnation: RunCatalogSocketIncarnation) async throws -> ListTools.Result {
        let connectionID = incarnation.connectionID
        guard let runID = runIDByConnectionID[connectionID],
              let routingGeneration = runRoutingAuthorityGenerationByRunID[runID],
              let admissionRevision = runPolicyStateByRunID[runID]?.admissionRevision
        else {
            return try await listToolsOnce(incarnation: incarnation)
        }
        guard runCatalogListSuccessByConnectionID[connectionID]?.matches(incarnation, runID: runID) != true else {
            return try await listToolsOnce(incarnation: incarnation)
        }

        func canResample() -> Bool {
            runCatalogSocketIsCurrent(incarnation) && runIDByConnectionID[connectionID] == runID
                && runRoutingAuthorityGenerationByRunID[runID] == routingGeneration
                && runPolicyStateByRunID[runID]?.admissionRevision == admissionRevision
                && pendingPolicyApplicationIDByRunID[runID] == nil
                && pendingPolicyApplicationIDByConnectionID[connectionID] == nil
                && runCatalogListSuccessByConnectionID[connectionID]?.matches(incarnation, runID: runID) != true
        }

        // Approval and link activation can invalidate consecutive first-list samples. Give this
        // exact admission a short window to settle, with a fresh, fully qualified list each time.
        let clock = ContinuousClock()
        let start = clock.now
        let retryDeadline = start.advanced(by: .milliseconds(400))
        let readinessDeadline = start.advanced(by: .seconds(Self.listReadinessTimeout))
        var firstAttempt = true
        var retryDelays: ArraySlice<Duration> = [.zero, .milliseconds(25), .milliseconds(75), .milliseconds(150)]
        while true {
            do {
                if firstAttempt {
                    return try await listToolsOnce(incarnation: incarnation)
                }
                // Even an immediate retry may suspend past the original wait or
                // outlive the admission that qualified this first list.
                return try await listToolsOnce(
                    incarnation: incarnation, readinessDeadline: readinessDeadline, admissionIsCurrent: canResample
                )
            } catch {
                let invalidated = error is CatalogSampleRejected
                if !invalidated {
                    guard case let MCPError.internalError(detail) = error, detail == Self.runCatalogNotReadyDetail else { throw error }
                }
                try Task.checkCancellation()
                guard canResample() else { throw error }
                // A slow first sample can consume the entire settling window. Only a rejected
                // sample gets one fresh attempt, using what remains of the original readiness wait.
                let now = clock.now
                if firstAttempt, invalidated, now >= retryDeadline, now < readinessDeadline {
                    return try await listToolsOnce(incarnation: incarnation, readinessDeadline: readinessDeadline, admissionIsCurrent: canResample)
                }
                firstAttempt = false
                guard let delay = retryDelays.popFirst() else { throw error }
                let wakeAt = now.advanced(by: delay)
                guard wakeAt < retryDeadline else { throw error }
                if delay > .zero {
                    try await clock.sleep(until: wakeAt)
                    guard clock.now < retryDeadline, canResample() else { throw error }
                }
            }
        }
    }

    private func listToolsOnce(
        incarnation: RunCatalogSocketIncarnation,
        readinessDeadline: ContinuousClock.Instant? = nil,
        admissionIsCurrent: () -> Bool = { true }
    ) async throws -> ListTools.Result {
        guard runCatalogSocketIsCurrent(incarnation) else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let completed = try await listToolsWithinScope(incarnation: incarnation, readinessDeadline: readinessDeadline)
        try Task.checkCancellation()
        func resampleIsCurrent() -> Bool {
            (readinessDeadline.map { ContinuousClock.now < $0 } ?? true) && admissionIsCurrent()
        }
        func responseIsCurrent() -> Bool {
            resampleIsCurrent() && runCatalogSocketIsCurrent(incarnation) && runIDByConnectionID[incarnation.connectionID] == completed.runID
                && (completed.startup.map { startupCatalog(for: incarnation) === $0 } ?? true)
                && Self.catalogAdvertisementRevision == completed.advertisementRevision
                && (completed.offerExpiresAt.map { Date() < $0 } ?? true)
                && (completed.shapingRoute == nil || isCurrentCatalogRouteToken(completed.shapingRoute))
        }
        if let commitList = completed.completion.commitList {
            guard responseIsCurrent() else {
                throw catalogSampleRejected("response", incarnation: incarnation, runID: completed.runID)
            }
            guard let projection = commitList(self) else {
                throw catalogSampleRejected("commit", incarnation: incarnation, runID: completed.runID)
            }
            // Commit and return without a suspension or another fallible check. Delivery is
            // revision-ordered, and post-list refreshes independently qualify current ownership.
            let needsRelist = completed.completion.needsRelist || completed.hydrated
            let runID = completed.runID
            Task {
                await deliverRunCatalogObservation(projection)
                await finishCatalogList(incarnation: incarnation, runID: runID, needsRelist: needsRelist)
            }
        } else {
            guard resampleIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
            await finishCatalogList(
                incarnation: incarnation,
                runID: completed.runID,
                needsRelist: completed.completion.needsRelist || completed.hydrated
            )
            try Task.checkCancellation()
            guard responseIsCurrent() else {
                throw catalogSampleRejected("response_after_relist", incarnation: incarnation, runID: completed.runID)
            }
            guard !completed.completion.requiresRetry else {
                throw catalogSampleRejected("catalog_observation", incarnation: incarnation, runID: completed.runID)
            }
            if let retained = completed.completion.retainedReadyCatalog {
                let runID = retained.projection.runID
                guard isEnabledState, runCatalogObservationByRunID[runID]?.projection == retained.projection, retained.projection.isReady,
                      runCatalogCausalWatermarkByRunID[runID] == retained.watermark, Self.catalogAdvertisementRevision == retained.advertisementRevision,
                      pendingPolicyApplicationIDByRunID[runID] == nil, pendingPolicyApplicationIDByConnectionID[incarnation.connectionID] == nil
                else {
                    throw catalogSampleRejected("retained_catalog", incarnation: incarnation, runID: completed.runID)
                }
            }
            // Follow-up crosses actors. A new list may have installed evidence while this
            // response had no qualified commit of its own.
            if completed.shapingRoute == nil,
               let runID = completed.runID, let observation = runCatalogObservationByRunID[runID],
               observation.origin == .completeList,
               observation.routeToken?.connectionID == incarnation.connectionID,
               observation.projectionRevision > completed.catalogStartProjectionRevision,
               isCurrentCatalogRouteToken(observation.routeToken)
            {
                throw MCPError.internalError(Self.runCatalogNotReadyDetail)
            }
        }
        if let route = completed.shapingRoute {
            runCatalogListSuccessByConnectionID[incarnation.connectionID] = .init(socket: incarnation, runID: route.runID)
            if let startup = completed.startup {
                runPolicyStateByRunID[route.runID]?.cleanupReceipt?.routeOwner?.runRouteBindings.withdraw(startup)
            }
        } else {
            // Even a list returned in the route-less interval replaces the client's prior offer.
            runCatalogListSuccessByConnectionID.removeValue(forKey: incarnation.connectionID)
        }
        return completed.result
    }

    private func finishCatalogList(incarnation: RunCatalogSocketIncarnation, runID: UUID?, needsRelist: Bool) async {
        if needsRelist, runCatalogSocketIsCurrent(incarnation), runIDByConnectionID[incarnation.connectionID] == runID {
            await notifyToolListChanged(connectionID: incarnation.connectionID)
        }
    }

    private func listToolsWithinScope(incarnation: RunCatalogSocketIncarnation, readinessDeadline: ContinuousClock.Instant?) async throws -> CompletedCatalogList {
        let connectionID = incarnation.connectionID
        let initialRunID = runIDByConnectionID[connectionID]
        connectionLog("Handling ListTools request for \(connectionID)")
        let clientIdentifier = clientIdentifier(forConnection: connectionID)

        // Handshake warmup is opportunistic; always prove readiness for this response.
        // Use ensureWindowBindingIfUnambiguous to treat nil as single-window fallback,
        // preventing failures for clients that call tools/list before explicit window selection.
        let windowID = await ensureWindowBindingIfUnambiguous(connectionID: connectionID, reason: "tools/list")
        guard runCatalogSocketIsCurrent(incarnation) else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let timeout = readinessDeadline.map { ContinuousClock.now.duration(to: $0) / Duration.seconds(1) } ?? Self.listReadinessTimeout
        guard timeout > 0 else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let startup = startupCatalog(for: incarnation)
        let isReady = await MCPToolCatalogReadiness.shared.awaitReady(windowID: windowID, timeout: timeout, startup: startup)
        if readinessDeadline != nil { try Task.checkCancellation() }
        guard runCatalogSocketIsCurrent(incarnation) else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        guard isReady, readinessDeadline.map({ ContinuousClock.now < $0 }) ?? true else {
            connectionLog(
                "Tool catalog not ready for tools/list - failing closed for connection \(connectionID) "
                    + "window=\(windowID.map(String.init) ?? "ambiguous")"
            )
            throw MCPError.internalError(Self.runCatalogNotReadyDetail)
        }

        // Opportunistic persisted hydration for resumed agent-mode sessions.
        // Persisted routing metadata may restore window/run mapping, and cached
        // run policy (if available) can restore gated tool visibility.
        let hydrated = await hydratePersistedAgentModePolicyForConnectionIfNeeded(
            connectionID: connectionID,
            reason: "tools/list",
            deferRelist: true
        )

        guard runCatalogSocketIsCurrent(incarnation) else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let offerRunID = runIDByConnectionID[connectionID]
        guard initialRunID == offerRunID || (initialRunID == nil && hydrated) else {
            throw MCPError.internalError(Self.runCatalogNotReadyDetail)
        }
        func listOwnerIsCurrent() -> Bool {
            runCatalogSocketIsCurrent(incarnation) && runIDByConnectionID[connectionID] == offerRunID
        }
        let resolvedOfferRoute: AgentSessionLinkRunCatalogRouteToken? = if let startup {
            startup.route
        } else if let offerRunID {
            await authoritativeRunCatalogRouteToken(for: offerRunID)
        } else {
            nil
        }
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        // Earlier readiness and hydration hops completed before we sampled the catalog.
        let firstList = offerRunID.map { runCatalogListSuccessByConnectionID[connectionID]?.matches(incarnation, runID: $0) != true } ?? false
        let catalogStartWatermark = offerRunID.map { currentOrInitializeRunCatalogCausalWatermark(for: $0) }
        let catalogStartProjectionRevision = offerRunID.map { runCatalogObservationByRunID[$0]?.projectionRevision ?? 0 }
        #if DEBUG
            let offerRoute: AgentSessionLinkRunCatalogRouteToken? = if let transform = debugCatalogOfferRouteForTesting {
                transform(resolvedOfferRoute)
            } else {
                resolvedOfferRoute
            }
        #else
            let offerRoute = resolvedOfferRoute
        #endif
        // Settings can invalidate the sample before the per-run relist is delivered.
        let advertisementRevision = Self.catalogAdvertisementRevision
        let offerInputs: MCPRunCatalogOfferInputs? = if let offerRoute {
            await runCatalogOfferInputs(route: offerRoute)
        } else {
            nil
        }
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let disabled = if let startup { startup.disabled } else { await ToolAvailability.disabledTools() }
        // Only an Agent connection has a grant to check, and grants live on the main thread.
        let scopeExpiry: Date? = if let startup {
            startup.scopeExpiry
        } else if let offerRoute {
            await Self.runCatalogScopeOfferExpiry(grantedTo: offerRoute.observerEndpoint.sessionID)
        } else {
            nil
        }
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let linkExpiry: Date? = if let endpoint = offerRoute?.observerEndpoint {
            await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.catalogConsentExpiresAt(endpoint: endpoint)
        } else {
            nil
        }
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let offerExpiresAt = [scopeExpiry, linkExpiry].compactMap(\.self).min()
        // Sample expiry and revision barriers before any grant/role facts used for shaping.
        let sessionLinkGrantSnapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID, startup: startup)
        guard listOwnerIsCurrent(), resolvedOfferRoute == nil || sessionLinkGrantSnapshot?.routeToken == resolvedOfferRoute else {
            throw catalogSampleRejected("grant_snapshot", incarnation: incarnation, runID: offerRunID)
        }
        let policy = effectivePolicyState(for: connectionID)
        let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
            restricted: policy.restricted,
            additional: policy.additional.union(
                sessionLinkGrantSnapshot?.additionalGrants ?? []
            ),
            taskLabelKind: policy.taskLabelKind,
            allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools,
            hasExactAgentSessionLinkGrant: sessionLinkGrantSnapshot?.hasAnyActiveLink == true,
            canBecomeOverseer: sessionLinkGrantSnapshot?.canListBecomeOverseer == true,
            hasActivatedOverseer: sessionLinkGrantSnapshot?.hasActivatedOverseer == true
        )
        // The domain host owns canonical filtering; this app shell retains only
        // purpose-specific schema/description and client annotation projection.
        let routeSupport = await resolvedRouteToolSupport(
            forConnection: connectionID, windowID: presentationWindowByConnection[connectionID] ?? windowID, startup: startup
        )
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let advertisement = await domainHost.advertisedCatalog(
            MCPDomainCatalogAdvertisementRequest(
                isGloballyEnabled: isEnabledState,
                disabledToolNames: disabled,
                policy: domainPolicy,
                agentSessionLinkSurface: sessionLinkGrantSnapshot?.toolSurface ?? .full, routeToolSupport: routeSupport,
                hasActiveAgentRoute: isCurrentCatalogRouteToken(sessionLinkGrantSnapshot?.routeToken)
            )
        )
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        #if DEBUG
            var hiddenToolReasons: [String: Int] = [:]
            var hiddenToolSamples: [String] = []
            for (toolName, reason) in advertisement.hiddenReasonsByToolName.sorted(by: { $0.key < $1.key }) {
                hiddenToolReasons[reason.rawValue, default: 0] += 1
                guard hiddenToolSamples.count < 20 else { continue }
                hiddenToolSamples.append("\(toolName):\(reason.rawValue)")
            }
        #endif

        var tools: [MCP.Tool] = []
        tools.reserveCapacity(advertisement.definitions.count)
        for definition in advertisement.definitions {
            let schemaValue = try await cachedSchema(
                for: definition.name,
                schema: definition.inputSchema,
                purpose: policy.purpose,
                agentSessionLinkSurface: sessionLinkGrantSnapshot?.toolSurface ?? .full, routeToolSupport: routeSupport
            )
            guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
            let description = advertisedToolDescription(
                for: definition.name,
                baseDescription: definition.description,
                purpose: policy.purpose
            )

            tools.append(
                .init(
                    name: definition.name,
                    description: description,
                    inputSchema: schemaValue,
                    annotations: CodexMCPToolAnnotationProjection.project(
                        definition.annotations.mcpAnnotations,
                        clientIdentifier: clientIdentifier
                    )
                )
            )
        }

        #if DEBUG
            debugPolicyDiagnostic("toolsList", connectionID: connectionID, policy: policy, extra: [
                "advertisedToolCount": String(tools.count),
                "hiddenReasons": hiddenToolReasons.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ","),
                "hiddenSamples": hiddenToolSamples.joined(separator: ",")
            ])
        #endif
        #if DEBUG
            if let shape = debugReturnedCatalogToolsForTesting {
                tools = shape(tools, sessionLinkGrantSnapshot?.hasActiveOutboundLink == true)
            }
        #endif
        guard listOwnerIsCurrent() else { throw MCPError.internalError(Self.runCatalogNotReadyDetail) }
        let returnedSessionLinkPresence = tools.contains { $0.name == MCPWindowToolName.agentSessionLink }
        let qualifiedOfferExpiry = offerRoute == sessionLinkGrantSnapshot?.routeToken ? offerExpiresAt : nil
        #if DEBUG
            if sessionLinkGrantSnapshot?.routeToken == nil,
               let beforeRoutelessCompletion = debugBeforeRoutelessCatalogListCompletionByConnectionIDForTesting.removeValue(forKey: connectionID)
            {
                await beforeRoutelessCompletion()
            }
        #endif
        let completion = try await completeRunCatalogObservation(
            connectionID: connectionID,
            incarnation: incarnation,
            initialRouteToken: sessionLinkGrantSnapshot?.routeToken,
            returnedSessionLinkPresence: returnedSessionLinkPresence,
            returnedSurface: AgentSessionLinkCatalogSurface.fingerprint(tools),
            returnedCatalog: Dictionary(grouping: tools, by: \.name),
            // Capture barriers and deadlines must belong to the exact route used for shaping.
            offerInputs: offerRoute == sessionLinkGrantSnapshot?.routeToken ? offerInputs : nil,
            offerExpiresAt: qualifiedOfferExpiry,
            firstList: firstList,
            catalogStartWatermark: catalogStartWatermark,
            catalogStartProjectionRevision: catalogStartProjectionRevision,
            startup: startup
        )
        if let startup, await !(startup.hasActiveCatalog()) {
            throw catalogSampleRejected("startup_registration", incarnation: incarnation, runID: offerRunID)
        }
        #if DEBUG
            if completion.commitList != nil, let beforeCommit = debugBeforeCatalogResponseCommitForTesting {
                debugBeforeCatalogResponseCommitForTesting = nil
                await beforeCommit()
            }
        #endif
        connectionLog("Returning \(tools.count) available tools for \(connectionID)")
        return CompletedCatalogList(
            startup: startup,
            result: ListTools.Result(tools: tools),
            completion: completion,
            hydrated: hydrated,
            runID: offerRunID,
            shapingRoute: sessionLinkGrantSnapshot?.routeToken,
            advertisementRevision: advertisementRevision,
            offerExpiresAt: qualifiedOfferExpiry,
            catalogStartProjectionRevision: catalogStartProjectionRevision ?? 0
        )
    }

    /// Update the enabled state and notify clients
    func setEnabled(_ enabled: Bool) async {
        // Only do something if the state actually changes
        guard isEnabledState != enabled else { return }

        Self.catalogAdvertisementDidChange()
        for runID in Array(runCatalogCausalWatermarkByRunID.keys) {
            advanceRunCatalogCausalWatermark(for: runID)
        }
        isEnabledState = enabled
        var invalidations: [AgentSessionLinkRunCatalogProjection] = []
        if !enabled {
            for (runID, observation) in runCatalogObservationByRunID where observation.origin != .retirement {
                invalidations.append(prepareRunCatalogObservation(
                    runID: runID,
                    routeToken: observation.routeToken,
                    hasAgentSessionLink: nil,
                    returnedSurface: observation.returnedSurface,
                    origin: .invalidation
                ))
            }
        }
        if self === Self.shared { await MainActor.run { ToolAvailabilityStore.shared.objectWillChange.send() } }
        for projection in invalidations {
            await deliverRunCatalogObservation(projection)
        }
        log.notice("RepoPrompt MCP enabled state changed to: \(enabled)")

        let liveSockets = connections.keys.compactMap { runCatalogSocketIncarnation(for: $0) }
        for incarnation in liveSockets {
            enqueueToolListChangedNotification(for: incarnation, force: false)
        }
    }

    /// Notify every connected client that the advertised tool catalogue
    /// has changed (e.g. user enabled/disabled a tool in Settings).
    func broadcastToolListChanged() async {
        await broadcastToolListChanged(affectedWindowIDs: nil)
    }

    /// Notify clients affected by a tool catalogue change.
    ///
    /// Pass `nil` (or an empty set) for global invalidation; pass explicit window IDs to scope
    /// invalidation and notifications to those windows plus unbound/ambiguous clients.
    func broadcastToolListChanged(affectedWindowIDs: Set<Int>?) async {
        let scopedWindows: Set<Int>? = if let affectedWindowIDs, !affectedWindowIDs.isEmpty {
            affectedWindowIDs
        } else {
            nil
        }
        if let scopedWindows {
            connectionLog("Broadcasting ToolListChanged notification to windows \(scopedWindows.sorted()) and unbound clients")
        } else {
            connectionLog("Broadcasting ToolListChanged notification to all clients")
        }
        invalidateToolSchemaCache()
        for runID in Array(runCatalogCausalWatermarkByRunID.keys) {
            if let scopedWindows,
               let targetWindow = broadcastTargetWindowID(forRunID: runID),
               !scopedWindows.contains(targetWindow)
            {
                continue
            }
            advanceRunCatalogCausalWatermark(for: runID)
        }
        for connectionID in connections.keys {
            if let scopedWindows,
               let targetWindow = broadcastTargetWindowID(forConnection: connectionID),
               !scopedWindows.contains(targetWindow)
            {
                continue
            }
            guard let incarnation = runCatalogSocketIncarnation(for: connectionID) else { continue }
            enqueueToolListChangedNotification(for: incarnation, force: false)
        }
    }

    private func broadcastTargetWindowID(forRunID runID: UUID) -> Int? {
        let policyWindow = runPolicyStateByRunID[runID]?.windowID
        let runWindow = presentationWindowByRun[runID]
        if let policyWindow, let runWindow, policyWindow != runWindow {
            return nil
        }
        if let resolved = policyWindow ?? runWindow {
            return resolved
        }
        if let observedWindow = runCatalogObservationByRunID[runID]?.observerEndpoint?.windowID {
            return observedWindow
        }
        let connectionWindows = Set(runIDByConnectionID.compactMap { connectionID, mappedRunID -> Int? in
            guard mappedRunID == runID else { return nil }
            return connectionPresentationWindowID(for: connectionID)
        })
        return connectionWindows.count == 1 ? connectionWindows.first : nil
    }

    private func connectionPresentationWindowID(for connectionID: UUID) -> Int? {
        let explicitWindow = presentationWindowByConnection[connectionID]
        let resolvedWindow = resolvedPresentationWindowByConnection[connectionID]
        if let explicitWindow, let resolvedWindow, explicitWindow != resolvedWindow {
            return nil
        }
        return explicitWindow ?? resolvedWindow
    }

    private func broadcastTargetWindowID(forConnection connectionID: UUID) -> Int? {
        if let runID = runIDByConnectionID[connectionID] {
            return broadcastTargetWindowID(forRunID: runID)
        }
        return connectionPresentationWindowID(for: connectionID)
    }

    @discardableResult
    func enqueueToolListChangedNotification(
        for incarnation: RunCatalogSocketIncarnation,
        force: Bool = false
    ) -> Task<Void, Never>? {
        guard runCatalogSocketIsCurrent(incarnation), connections[incarnation.connectionID] != nil else {
            return nil
        }
        var state = toolListChangedDeliveryByIncarnation[incarnation] ?? ToolListChangedDeliveryState()
        if force {
            state.pendingForcedCount += 1
        } else {
            state.hasPendingOrdinary = true
        }
        if let existingTask = state.drainTask {
            toolListChangedDeliveryByIncarnation[incarnation] = state
            return existingTask
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await drainToolListChanged(for: incarnation)
        }
        state.drainTask = task
        toolListChangedDeliveryByIncarnation[incarnation] = state
        return task
    }

    private func drainToolListChanged(for incarnation: RunCatalogSocketIncarnation) async {
        while true {
            guard var state = toolListChangedDeliveryByIncarnation[incarnation] else { return }
            guard runCatalogSocketIsCurrent(incarnation),
                  let manager = connections[incarnation.connectionID]
            else {
                toolListChangedDeliveryByIncarnation.removeValue(forKey: incarnation)
                return
            }

            let shouldSendForced = state.pendingForcedCount > 0
            let shouldSendOrdinary = !shouldSendForced && state.hasPendingOrdinary
            guard shouldSendForced || shouldSendOrdinary else {
                toolListChangedDeliveryByIncarnation.removeValue(forKey: incarnation)
                return
            }

            // Clear pending state BEFORE awaiting send so invalidations arriving during
            // delivery schedule one follow-up rather than being lost.
            if shouldSendForced {
                state.pendingForcedCount -= 1
            } else {
                state.hasPendingOrdinary = false
            }
            state.isSending = true
            toolListChangedDeliveryByIncarnation[incarnation] = state

            #if DEBUG
                if let beforeSend = debugBeforeToolListChangedSendForTesting {
                    await beforeSend(incarnation.connectionID)
                }
            #endif
            guard runCatalogSocketIsCurrent(incarnation),
                  let currentManager = connections[incarnation.connectionID],
                  ObjectIdentifier(currentManager as AnyObject) == ObjectIdentifier(manager as AnyObject)
            else {
                toolListChangedDeliveryByIncarnation.removeValue(forKey: incarnation)
                return
            }
            await currentManager.notifyToolListChanged()

            guard var postState = toolListChangedDeliveryByIncarnation[incarnation] else { return }
            postState.isSending = false
            guard runCatalogSocketIsCurrent(incarnation) else {
                toolListChangedDeliveryByIncarnation.removeValue(forKey: incarnation)
                return
            }
            if postState.pendingForcedCount > 0 || postState.hasPendingOrdinary {
                toolListChangedDeliveryByIncarnation[incarnation] = postState
                continue
            }
            toolListChangedDeliveryByIncarnation.removeValue(forKey: incarnation)
            return
        }
    }

    func cancelToolListChangedDelivery(forConnectionID connectionID: UUID) {
        let matching = toolListChangedDeliveryByIncarnation.keys.filter { $0.connectionID == connectionID }
        for incarnation in matching {
            if let removed = toolListChangedDeliveryByIncarnation.removeValue(forKey: incarnation) {
                removed.drainTask?.cancel()
            }
        }
    }

    func cancelAllToolListChangedDeliveries() {
        let deliveries = toolListChangedDeliveryByIncarnation
        toolListChangedDeliveryByIncarnation.removeAll()
        for state in deliveries.values {
            state.drainTask?.cancel()
        }
    }
}
